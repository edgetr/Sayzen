import CryptoKit
import Foundation
import XCTest
@testable import Sayzen

@MainActor final class HistoryDeletionTests: XCTestCase {
    func testAwaitedSessionDeletionFailurePreservesRowsAudioAndRestartData() async throws {
        try await exercise(command: "delete_history_session", clearAll: false)
    }

    func testAwaitedClearFailurePreservesRowsAudioAndRestartDataThenRemovesOrphansOnSuccess() async throws {
        try await exercise(command: "delete_all_history", clearAll: true)
    }

    func testEntryDeletionWrapperReportsFailureAndDoesNotRemoveOwnedAudio() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        fixture.model.historyDeletionWriter = { _ in throw CocoaError(.fileWriteNoPermission) }
        fixture.model.deleteEntry(fixture.entries[0].id)
        XCTAssertEqual(fixture.model.history.map(\.id), fixture.entries.map(\.id))
        XCTAssertNotNil(fixture.model.errorMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio(fixture.entries[0].audioPath!).path))
        XCTAssertEqual(try fixture.reopen().map(\.id), fixture.entries.map(\.id))
    }

    func testSharedAudioSurvivesDeletionOfOneOwningEntry() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        var other = fixture.entries[2]; other.audioPath = fixture.entries[0].audioPath
        fixture.model.history = [fixture.entries[0], other]
        fixture.model.historyDeletionWriter = { try fixture.persist($0) }
        fixture.model.deleteEntry(fixture.entries[0].id)
        XCTAssertEqual(fixture.model.history.map(\.id), [other.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio(other.audioPath!).path))
    }

    private func exercise(command: String, clearAll: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let backend = AppBackend(model: fixture.model)
        var historyEvents = 0, rejectWrite = true, writes = 0
        backend.onEvent = { event, _ in if event == "history-updated" { historyEvents += 1 } }
        fixture.model.historyDeletionWriter = { candidate in
            writes += 1
            XCTAssertEqual(fixture.model.history.map(\.id), fixture.entries.map(\.id), "Persistence precedes the visible deletion")
            for entry in fixture.entries {
                XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio(entry.audioPath!).path), "Persistence precedes audio cleanup")
            }
            if rejectWrite { throw CocoaError(.fileWriteNoPermission) }
            try fixture.persist(candidate)
        }
        let arguments: [String: Any] = command == "delete_all_history" ? [:] : ["sessionId": fixture.session.uuidString]
        do {
            _ = try await backend.invoke(command, arguments)
            XCTFail("The awaited command must reject failed persistence")
        } catch let error as LocalCommandError {
            XCTAssertEqual(error.kind, "storage")
            XCTAssertEqual(error.code, "history_write")
            XCTAssertFalse(error.retryable)
        }
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(historyEvents, 0, "The interface must not refresh as though deletion succeeded")
        XCTAssertEqual(fixture.model.history.map(\.id), fixture.entries.map(\.id))
        XCTAssertEqual(try Data(contentsOf: fixture.historyURL), fixture.originalData)
        XCTAssertEqual(try fixture.reopen().map(\.id), fixture.entries.map(\.id), "Restart sees the complete original encrypted history")
        for entry in fixture.entries { XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio(entry.audioPath!).path)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.orphan.path))

        rejectWrite = false
        _ = try await backend.invoke(command, arguments)
        let expected = clearAll ? [] : [fixture.entries[2].id]
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(historyEvents, 1)
        XCTAssertEqual(fixture.model.history.map(\.id), expected)
        XCTAssertEqual(try fixture.reopen().map(\.id), expected)
        for (index, entry) in fixture.entries.enumerated() {
            XCTAssertEqual(FileManager.default.fileExists(atPath: fixture.audio(entry.audioPath!).path), !clearAll && index == 2)
        }
        XCTAssertEqual(FileManager.default.fileExists(atPath: fixture.orphan.path), !clearAll)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.unrelated.path), "Only owned recording files are cleaned")
    }

    @MainActor private final class Fixture {
        let directory: URL
        let model: AppModel
        let session = UUID()
        let key = SymmetricKey(size: .bits256)
        let historyURL: URL
        let orphan: URL
        let unrelated: URL
        var entries: [HistoryEntry]
        var originalData = Data()
        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-history-deletion-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
            historyURL = directory.appendingPathComponent("history.enc")
            let folder = directory.appendingPathComponent("Recordings", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            orphan = folder.appendingPathComponent(UUID().uuidString + ".enc")
            unrelated = folder.appendingPathComponent("keep-me.txt")
            entries = (0..<3).map { index in
                var entry = HistoryEntry(mode: .assistant, text: "Fixture question \(index)", answer: "Fixture answer", duration: 1)
                entry.audioPath = entry.id.uuidString + ".enc"
                return entry
            }
            entries[0].sessionID = session; entries[1].sessionID = session
            model.history = entries
            for entry in entries { try Data("owned encrypted audio fixture".utf8).write(to: folder.appendingPathComponent(entry.audioPath!)) }
            try Data("orphan".utf8).write(to: orphan); try Data("unrelated".utf8).write(to: unrelated)
            try persist(entries)
            originalData = try Data(contentsOf: historyURL)
        }
        func audio(_ path: String) -> URL { directory.appendingPathComponent("Recordings").appendingPathComponent(path) }
        func persist(_ entries: [HistoryEntry]) throws { try HistoryCipher.seal(entries, key: key).write(to: historyURL, options: .atomic) }
        func reopen() throws -> [HistoryEntry] { try HistoryCipher.open(Data(contentsOf: historyURL), key: key) }
        func cleanup() { model.historyDeletionWriter = nil; model.shutdown(); try? FileManager.default.removeItem(at: directory) }
    }
}
