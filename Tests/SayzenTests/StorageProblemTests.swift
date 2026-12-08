import CryptoKit
import Foundation
import XCTest
@testable import Sayzen

/// Saved files that couldn't be read at launch: the main window is told which (get_profile's storage_problems), and
/// starting over sets each aside, kept byte for byte, before anything new is written.
@MainActor final class StorageProblemTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-storage-problems-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func set(aside name: String) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix(name + ".unreadable-") }
    }
    private func problems(_ backend: AppBackend) async throws -> [[String: Any]] {
        let value = try await backend.invoke("get_profile", [:])
        let profile = try XCTUnwrap(value as? [String: Any])
        return try XCTUnwrap(profile["storage_problems"] as? [[String: Any]])
    }

    func testAFileIsSetAsideBesideItselfAndNeverOverwritten() throws {
        let file = directory.appendingPathComponent("settings.json")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try Data("first".utf8).write(to: file)
        let first = try XCTUnwrap(try LocalStore.setAside(file, at: date))
        try Data("second".utf8).write(to: file)
        let second = try XCTUnwrap(try LocalStore.setAside(file, at: date))
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.lastPathComponent.hasPrefix("settings.unreadable-") && first.pathExtension == "json")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "first")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "second")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(try LocalStore.setAside(file, at: date), "nothing to move")
    }

    func testUnreadableSettingsAreToldAndStartingOverKeepsThemAndSavesAgain() async throws {
        let unreadable = Data("{ not json".utf8), unreadableSettings = Data("[1, 2".utf8)
        try unreadable.write(to: directory.appendingPathComponent("frontend-state.json"))
        try unreadableSettings.write(to: directory.appendingPathComponent("settings.json"))
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        let backend = AppBackend(model: model, migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent.sqlite")))

        let before = try await problems(backend)
        XCTAssertEqual(before.map { $0["part"] as? String }, ["settings"])
        XCTAssertEqual(before.first?["files"] as? [String], ["frontend-state.json", "settings.json"])
        do { _ = try await backend.invoke("complete_onboarding", [:]); XCTFail("an unreadable file is not overwritten") }
        catch { XCTAssertEqual((error as? LocalCommandError)?.code, "corrupt_state") }

        _ = try await backend.invoke("storage_start_over", ["part": "settings"])
        let value = try await backend.invoke("get_profile", [:])
        let profile = try XCTUnwrap(value as? [String: Any])
        XCTAssertEqual((profile["storage_problems"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(profile["has_completed_onboarding"] as? Bool, true, "the person isn't sent back through onboarding")
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(try set(aside: "frontend-state").first)), unreadable)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(try set(aside: "settings").first)), unreadableSettings)
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("frontend-state.json"))) as? [String: Any])
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("settings.json").path))
        _ = try await backend.invoke("complete_onboarding", [:])

        // A fresh launch reads what was written.
        let again = AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false),
                               migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent.sqlite")))
        let after = try await problems(again)
        XCTAssertEqual(after.count, 0)
    }

    func testAnUnreadableHistoryStartsOverOnlyWhenTheFileItselfIsTheProblem() async throws {
        let sealed = Data((0..<64).map { UInt8($0) })
        try sealed.write(to: directory.appendingPathComponent("history.enc"))
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false, credentials: .ephemeral())
        let backend = AppBackend(model: model, migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent.sqlite")))
        let before = try await problems(backend)
        XCTAssertEqual(before.first?["part"] as? String, "history")
        XCTAssertEqual(before.first?["cause"] as? String, "unreadable")

        _ = try await backend.invoke("storage_start_over", ["part": "history"])
        let after = try await problems(backend)
        XCTAssertEqual(after.count, 0)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(try set(aside: "history").first)), sealed, "the old History is kept as it was")
        XCTAssertTrue(model.history.isEmpty)
    }

    func testHistoryWhoseKeyCouldNotBeHadIsNotReplaced() async throws {
        let sealed = Data((0..<64).map { UInt8($0) })
        try sealed.write(to: directory.appendingPathComponent("history.enc"))
        try Data("sealed".utf8).write(to: directory.appendingPathComponent("credentials.sealed"))
        let unavailable = CredentialStore(file: directory.appendingPathComponent("credentials.sealed"), master: { throw StorageError.credentialsUnavailable })
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false, credentials: unavailable)
        let backend = AppBackend(model: model, migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent.sqlite")))
        let before = try await problems(backend)
        XCTAssertEqual(before.first?["cause"] as? String, "keychain")
        do { _ = try await backend.invoke("storage_start_over", ["part": "history"]); XCTFail("a History whose key may come back is kept") }
        catch { XCTAssertEqual((error as? LocalCommandError)?.code, "keychain") }
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("history.enc")), sealed)
        XCTAssertTrue(try set(aside: "history").isEmpty)
    }

    func testOnlyTheMainWindowMayRevealOrStartOver() {
        XCTAssertTrue(WebCoordinator.mainWindowCommands.contains("storage_reveal"))
        XCTAssertTrue(WebCoordinator.mainWindowCommands.contains("storage_start_over"))
    }
}
