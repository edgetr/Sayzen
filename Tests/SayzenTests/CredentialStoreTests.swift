import CryptoKit
import Foundation
import Security
import XCTest
@testable import Sayzen

/// The sealed credentials file and the move from Sayzen 1.0.0's keychain items, with the master key and the
/// old items in memory. No keychain is touched (KeychainHelperTests covers the keychain itself).
@MainActor final class CredentialStoreTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent(CredentialStore.fileName) }
    private let master = SymmetricKey(size: .bits256)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-credentials-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func store(key: SymmetricKey? = nil) -> CredentialStore {
        let key = key ?? master
        return CredentialStore(file: file, master: { key })
    }

    func testSecretsAreSealedAndReadBackAfterARelaunch() throws {
        try store().write(Data("sk-or-secret-value".utf8), account: "openrouter-api-key")
        let sealed = try Data(contentsOf: file)
        XCTAssertNil(sealed.range(of: Data("sk-or-secret-value".utf8)))
        XCTAssertNil(sealed.range(of: Data("openrouter".utf8)))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        let relaunched = store()
        XCTAssertEqual(try relaunched.read("openrouter-api-key"), Data("sk-or-secret-value".utf8))
        try relaunched.remove("openrouter-api-key")
        XCTAssertNil(try store().read("openrouter-api-key"))
    }

    func testAnotherMasterKeyLeavesTheFileAlone() throws {
        try store().write(Data("sk-ant".utf8), account: "anthropic-api-key")
        let before = try Data(contentsOf: file)
        let other = store(key: SymmetricKey(size: .bits256))
        XCTAssertThrowsError(try other.read("anthropic-api-key")) { XCTAssertEqual($0 as? StorageError, .credentialsUnreadable) }
        XCTAssertThrowsError(try other.write(Data("replacement".utf8), account: "anthropic-api-key"))
        XCTAssertThrowsError(try other.historyKey(create: true))
        XCTAssertFalse(other.contains("anthropic-api-key"))
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testWithoutTheMasterKeyNothingIsReadMovedOrWritten() throws {
        let unavailable = CredentialStore(file: file, master: { throw MasterKey.Failure.unavailable("denied") })
        XCTAssertThrowsError(try unavailable.read("openai-api-key")) { XCTAssertEqual($0 as? StorageError, .credentialsUnavailable) }
        XCTAssertThrowsError(try unavailable.write(Data("x".utf8), account: "openai-api-key"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testProductionStoreHasNoLegacyKeychainImport() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Sayzen/Credentials.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("LegacyKeychain("), "production must never adopt same-user planted generic-password items")
        XCTAssertFalse(source.contains("moveLegacy(into:"))
    }

    func testOnlySealedCredentialsAreLoadedAndHistoryKeyPersists() throws {
        // A generic-password keychain source is deliberately absent from the store's interface.
        XCTAssertNil(try store().read("account"))
        XCTAssertNil(try store().read("connection-notion"))
        XCTAssertNil(try store().read("openrouter-api-key"))
        XCTAssertNil(try store().historyKey(create: false))
        let made = try XCTUnwrap(store().historyKey(create: true))
        let again = try XCTUnwrap(store().historyKey(create: false))
        XCTAssertEqual(made.withUnsafeBytes { Data($0) }, again.withUnsafeBytes { Data($0) })
    }

    func testTheHelperIsUsedAndADevelopmentBuildFallsBackToTheKeychain() throws {
        let fallbackKey = SymmetricKey(size: .bits256)
        var fallbacks = 0
        let fallback: MasterKeySource = { fallbacks += 1; return fallbackKey }
        func helper(_ body: String) throws -> URL {
            let url = directory.appendingPathComponent("helper-\(UUID())")
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url
        }
        // A key printed on the helper's output, as the helper before the handover did, is refused and not a reason
        // to ask the keychain directly; the handover itself is tested with signed helpers in KeychainHelperTests.
        XCTAssertThrowsError(try MasterKey.chained(helper: helper("printf '0123456789abcdef0123456789abcdef'"), fallback: fallback)())
        XCTAssertEqual(fallbacks, 0)
        // Refused as a caller (3) or as unprotected (6): a development build reads the keychain itself.
        for status in [3, 6] {
            let key = try MasterKey.chained(helper: helper("echo 'Only Sayzen can use this helper.' >&2; exit \(status)"), fallback: fallback)()
            XCTAssertEqual(key.withUnsafeBytes { Data($0) }, fallbackKey.withUnsafeBytes { Data($0) })
        }
        XCTAssertEqual(fallbacks, 2)
        // A keychain failure, or no key, is not a reason to ask macOS a second time.
        XCTAssertThrowsError(try MasterKey.chained(helper: helper("exit 4"), fallback: fallback)())
        XCTAssertThrowsError(try MasterKey.chained(helper: helper("printf short"), fallback: fallback)())
        XCTAssertEqual(fallbacks, 2)
        _ = try MasterKey.chained(helper: nil, fallback: fallback)()
        XCTAssertEqual(fallbacks, 3)
    }

    func testTheHelperGetsNothingFromSayzensEnvironment() throws {
        let url = directory.appendingPathComponent("env-helper")
        // Fails with two of Sayzen's variables as its message, which Sayzen passes on, so the test can read them.
        try Data("#!/bin/sh\necho \"${SAYZEN_TEST_MARKER:-none} ${HOME:-none}\" >&2\nexit 1\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        setenv("SAYZEN_TEST_MARKER", "leaked", 1)
        defer { unsetenv("SAYZEN_TEST_MARKER") }
        XCTAssertThrowsError(try MasterKey.fromHelper(url)) { error in
            guard case MasterKey.Failure.unavailable(let message) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(message, "none none")
        }
    }

    func testTheAppKeepsProviderKeysInTheInjectedStore() throws {
        let credentials = CredentialStore.ephemeral()
        try credentials.write(Data("sk-saved".utf8), account: CredentialStore.apiKeyAccount(.openAI))
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false, credentials: credentials)
        defer { model.shutdown() }
        XCTAssertTrue(model.providerHasKey(.openAI)); XCTAssertFalse(model.providerHasKey(.anthropic))
        try model.saveProviderKey(.anthropic, key: " sk-ant-new ")
        XCTAssertEqual(try credentials.read("anthropic-api-key"), Data("sk-ant-new".utf8))
        XCTAssertTrue(model.providerHasKey(.anthropic))
        try model.removeProviderKey(.anthropic)
        XCTAssertNil(try credentials.read("anthropic-api-key"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "an ephemeral store writes no file")
    }
}
