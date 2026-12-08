import Foundation
import XCTest
@testable import Sayzen

/// The real AppModel with an injected capture seam and watchdog sleeper: a microphone that never starts times out once.
@MainActor final class AppModelCaptureStartupTests: XCTestCase {
    func testPendingStartupTimesOutOnceAndLateGraphSuccessCannotReviveIt() async throws {
        let fixture = try StartupModelFixture(); defer { fixture.close() }
        let model = fixture.model!
        model.toggleRecording(mode: .dictation)
        await settle { fixture.requests.count == 1 && fixture.sleeps.pendingCount == 1 }
        let request = try XCTUnwrap(fixture.requests.first)
        await expire(fixture.sleeps)
        await settle { model.phase == .error }
        XCTAssertFalse(model.voiceSession.active)
        XCTAssertEqual(fixture.transcriptionCalls, 0)
        request.rawInput(); request.firstPCM(); request.succeed()
        await drain()
        XCTAssertEqual(model.phase, .error, "A cancelled startup completion cannot commit listening")
        XCTAssertFalse(model.voiceSession.firstPCM)
        XCTAssertEqual(fixture.errorCodes, [CaptureStartupWatchdog.errorCode])
    }

    func testCancelledStartupCallbacksAndDeadlineCannotMutateTheReplacement() async throws {
        let fixture = try StartupModelFixture(); defer { fixture.close() }
        let model = fixture.model!
        model.toggleRecording(mode: .dictation)
        await settle { fixture.requests.count == 1 && fixture.sleeps.pendingCount == 1 }
        let old = try XCTUnwrap(fixture.requests.first), oldSleeps = fixture.sleeps.takeAll()
        model.cancelRecording()
        fixture.now = fixture.now.advanced(by: .milliseconds(100))
        model.toggleRecording(mode: .dictation)
        await settle { fixture.requests.count == 2 && fixture.sleeps.pendingCount == 1 }
        let current = model.currentTurnID
        old.rawInput(); old.firstPCM(); old.succeed()
        oldSleeps.forEach { $0.resume() }
        await drain()
        XCTAssertEqual(model.currentTurnID, current)
        XCTAssertEqual(model.phase, .preparing, "The old successful startup cannot complete the new one")
        XCTAssertTrue(fixture.errorCodes.isEmpty)
        await expire(fixture.sleeps)
        await settle { model.phase == .error }
        XCTAssertEqual(fixture.errorCodes, [CaptureStartupWatchdog.errorCode], "the replacement's own deadline still fires once")
    }

    func testGraphFailureAfterArmingRetiresTheDeadlineWithoutASecondError() async throws {
        let fixture = try StartupModelFixture(); defer { fixture.close() }
        let model = fixture.model!
        model.toggleRecording(mode: .dictation)
        await settle { fixture.requests.count == 1 && fixture.sleeps.pendingCount == 1 }
        let request = try XCTUnwrap(fixture.requests.first)
        request.fail(CaptureError.cannotRecord)
        await settle { model.phase == .error }
        fixture.sleeps.resumeAll(); await drain()
        request.rawInput(); request.firstPCM(); await drain()
        XCTAssertEqual(fixture.errorCodes, ["capture_start_failed"])
        XCTAssertFalse(model.voiceSession.active)
    }

    private func expire(_ clock: StartupModelSleep) async {
        for _ in 0..<3 { await settle { clock.pendingCount == 1 }; clock.resumeFirst(); await drain() }
    }
    private func settle(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 { if predicate() { return }; await Task.yield() }
        XCTFail("Injected startup did not settle", file: file, line: line)
    }
    private func drain() async { for _ in 0..<40 { await Task.yield() } }
}

@MainActor private final class StartupModelFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-watchdog-model-\(UUID())")
    let sleeps = StartupModelSleep()
    var now: ContinuousClock.Instant = .now
    var requests: [StartupModelRequest] = []
    var transcriptionCalls = 0
    var errorCodes: [String] = []
    private(set) var model: AppModel!

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var services = VoicePipelineServices(start: { _ in XCTFail("The raw capture seam must own startup") },
            stop: { throw CaptureError.emptyRecording }, cleanup: {},
            transcribe: { [unowned self] _, _, _ in transcriptionCalls += 1; return "Unexpected transcription" })
        services.startCapture = { [unowned self] pending, input, first in
            try await withCheckedThrowingContinuation { continuation in
                requests.append(StartupModelRequest(rawInput: input, firstPCM: first, continuation: continuation))
                pending()
            }
        }
        services.captureStartupSleep = sleeps.sleep
        services.now = { [unowned self] in now }
        model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: services)
        model.modelReady = true
        model.preferences.cleanUpText = false; model.preferences.autoPaste = false
        model.preferences.copyToClipboard = false; model.preferences.keepHistory = false
        model.onRecordingEvent = { [unowned self] event in
            if event.name == "transcription-error", let code = (event.payload as? [String: String])?["code"] { errorCodes.append(code) }
        }
    }
    func close() {
        model.shutdown()
        requests.forEach { $0.fail(CancellationError()) }
        sleeps.resumeAll()
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor private final class StartupModelRequest {
    let rawInput: () -> Void, firstPCM: () -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    init(rawInput: @escaping () -> Void, firstPCM: @escaping () -> Void, continuation: CheckedContinuation<Void, Error>) {
        self.rawInput = rawInput; self.firstPCM = firstPCM; self.continuation = continuation
    }
    func succeed() { continuation?.resume(); continuation = nil }
    func fail(_ error: Error) { continuation?.resume(throwing: error); continuation = nil }
}

@MainActor private final class StartupModelSleep {
    private var pending: [CheckedContinuation<Void, Error>] = []
    var pendingCount: Int { pending.count }
    func sleep(_ duration: Duration) async throws { try await withCheckedThrowingContinuation { pending.append($0) } }
    func resumeFirst() { guard !pending.isEmpty else { return XCTFail("No injected watchdog sleep") }; pending.removeFirst().resume() }
    func takeAll() -> [CheckedContinuation<Void, Error>] { defer { pending.removeAll() }; return pending }
    func resumeAll() { takeAll().forEach { $0.resume() } }
}
