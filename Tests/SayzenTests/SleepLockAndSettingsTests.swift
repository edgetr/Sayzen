import Foundation
import XCTest
@testable import Sayzen

/// The screen locking (or the Mac going to sleep) stops what is being said, never a speech model's download; and the
/// one-time move away from the old Sonnet default.
@MainActor final class SleepLockAndSettingsTests: XCTestCase {
    private var directory: URL!
    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-sleep-lock-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func services(prepare: @escaping (String) async throws -> Void) -> VoicePipelineServices {
        VoicePipelineServices(start: { _ in }, stop: { throw CaptureError.emptyRecording }, cleanup: {},
                              transcribe: { _, _, _ in "" }, prepare: prepare)
    }

    func testLockingTheScreenLetsAModelDownloadGoOn() async throws {
        var preparing: CheckedContinuation<Void, Error>?
        var cancelled = false
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: services { _ in
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { preparing = $0 }
            } onCancel: { cancelled = true }
        })
        defer { model.shutdown() }
        model.prepareWhisper()
        for _ in 0..<100 where preparing == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(preparing)
        XCTAssertEqual(model.phase, .preparing)
        model.cancelForSleepOrLock()
        XCTAssertEqual(model.phase, .preparing, "the download goes on")
        XCTAssertTrue(model.isModelPreparationOperation)
        XCTAssertFalse(cancelled)
        preparing?.resume()
        for _ in 0..<100 where model.phase != .idle { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.phase, .idle)
        XCTAssertTrue(model.modelReady)
    }

    func testChoosingSonnet46AfterTheMoveSticks() throws {
        var state = SavedState()
        state.preferences.anthropicModel = "claude-sonnet-4-6"
        try LocalStore(directory: directory, credentials: .ephemeral()).saveState(state)
        let first = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        XCTAssertEqual(first.preferences.anthropicModel, Preferences().anthropicModel, "the old default moves once")
        first.preferences.anthropicModel = "claude-sonnet-4-6"
        first.save()
        first.shutdown()
        let again = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        defer { again.shutdown() }
        XCTAssertEqual(again.preferences.anthropicModel, "claude-sonnet-4-6", "chosen afterwards, it stays")
    }
}

/// A Codex session's output adds up over a long task: it is bounded line by line, not in total.
final class AgentPipeReaderTests: XCTestCase {
    func testALongStreamOfLinesIsNotCutOffByItsTotal() {
        let reader = AgentPipeReader(format: .jsonLines)
        let done = expectation(description: "finished")
        let counter = Counter()
        reader.onMessages = { counter.add($0.count) }
        reader.onFailure = { _ in counter.fail() }
        reader.onFinished = { _ in done.fulfill() }
        let line = Data(("{\"text\":\"" + String(repeating: "x", count: 1024 * 1024) + "\"}\n").utf8)
        for _ in 0..<70 { reader.consume(line) }
        reader.consume(Data())
        reader.parentExited(0)
        wait(for: [done], timeout: 30)
        XCTAssertEqual(counter.count, 70)
        XCTAssertFalse(counter.failed)
    }

    func testASingleDocumentIsStillBounded() {
        let reader = AgentPipeReader(format: .jsonDocument)
        let failed = expectation(description: "refused")
        reader.onFailure = { _ in failed.fulfill() }
        let chunk = Data(repeating: 32, count: 1024 * 1024)
        for _ in 0..<5 { reader.consume(chunk) }
        wait(for: [failed], timeout: 10)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var total = 0, failure = false
        func add(_ value: Int) { lock.lock(); total += value; lock.unlock() }
        func fail() { lock.lock(); failure = true; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return total }
        var failed: Bool { lock.lock(); defer { lock.unlock() }; return failure }
    }
}
