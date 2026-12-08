import AVFoundation
import XCTest
@testable import Sayzen

/// Speaking again while a tool approval waits: the old request is cancelled and the conversation carries on.
final class PendingApprovalRefinementContextTests: XCTestCase {
    func testThePendingRequestOrTheAudioBecomesTheCancelledTurn() {
        let fallback = PendingApprovalRefinementContext.decision(pendingRequest: " \u{a0}", audioFallback: "  audio fallback\n", latestUserContent: nil)
        XCTAssertEqual(fallback.request, "audio fallback"); XCTAssertTrue(fallback.appendCancellationPair)
        // Already the latest user turn, byte for byte: nothing is appended.
        let equal = PendingApprovalRefinementContext.decision(pendingRequest: " request\n", audioFallback: "", latestUserContent: "request")
        XCTAssertFalse(equal.appendCancellationPair); XCTAssertFalse(equal.clearPendingFields)
        XCTAssertTrue(PendingApprovalRefinementContext.decision(pendingRequest: "é", audioFallback: "", latestUserContent: "e\u{301}").appendCancellationPair)
        let inherited = (0..<3).map { (question: "question\($0)", answer: "answer\($0)") }
        let decision = PendingApprovalRefinementContext.decision(pendingRequest: "pending", audioFallback: "", latestUserContent: inherited.last?.question)
        let result = PendingApprovalRefinementContext.appendingCancellation(decision, to: inherited)
        XCTAssertEqual(result.map(\.question), inherited.map(\.question) + ["pending"])
        XCTAssertEqual(result.last?.answer, PendingApprovalRefinementContext.explanation)
        // In the lifecycle an interruption retires a processing session exactly once, never a live capture.
        var lifecycle = RecordingSessionLifecycle(); let owner = UUID()
        _ = lifecycle.begin(turnID: owner, mode: .assistant)
        XCTAssertTrue(lifecycle.finish(turnID: owner, outcome: .interrupted).isEmpty, "a live capture is not a processing approval")
        _ = lifecycle.stop(turnID: owner)
        XCTAssertEqual(lifecycle.finish(turnID: owner, outcome: .interrupted).map(\.name), ["command-response-discarded"])
        XCTAssertTrue(lifecycle.finish(turnID: owner, outcome: .completed("late")).isEmpty)
    }
}

@MainActor final class PendingApprovalRefinementTests: XCTestCase {
    func testAHeldCommandKeepsReleaseOwnershipThroughTheRefinement() async throws {
        let fixture = try RefinementFixture(); defer { fixture.close() }
        let model = fixture.model!
        await fixture.startProcessing()
        fixture.pendingOwner = UUID(uuidString: model.currentTurnID)
        var keys = NativeHotkeyReducer()
        keys.configure(["command": ["primary_keycode": 63, "primary_is_modifier": true, "activation": "press"]])
        func sync() { keys.setSession(active: model.interceptsSessionKeys, recording: model.voiceSession.capturing, enterToPaste: false,
                                      canStartHold: !model.phase.isBusy || model.canRefineCommandApproval) }
        sync()
        XCTAssertEqual(keys.handle(.init(kind: .flagsChanged, keycode: 63, flags: 0x800000, time: 0)).actions, [.start(.assistant, false)],
                       "Blocked feedback would lose hold release ownership")
        model.toggleRecording(mode: .assistant)
        await fixture.wait { model.phase == .listening }
        sync()
        XCTAssertEqual(keys.handle(.init(kind: .flagsChanged, keycode: 63, flags: 0, time: 0.5)).actions, [.stop])
        model.finishShortcut()
        await fixture.wait { fixture.inputs.count == 2 }
        XCTAssertEqual(fixture.interruptedOwners.count, 1)
    }

    func testTheInterruptionStartsAFreshOwnerInTheSameConversationAndFencesTheLateResult() async throws {
        let fixture = try RefinementFixture(); defer { fixture.close() }
        let model = fixture.model!
        await fixture.startProcessing()
        let previous = model.currentTurnID, conversation = model.currentConversationID
        fixture.pendingOwner = UUID(uuidString: previous)
        model.toggleRecording(mode: .assistant)
        await fixture.wait { model.phase == .listening }
        XCTAssertEqual(fixture.interruptedOwners.map(\.uuidString), [previous])
        XCTAssertEqual(model.currentConversationID, conversation)
        XCTAssertNotEqual(model.currentTurnID, previous)
        fixture.release(0, text: "stale answer must not escape")
        await Task.yield(); await Task.yield()
        XCTAssertEqual(model.phase, .listening); XCTAssertTrue(model.answer.isEmpty)
        model.finishShortcut()
        await fixture.wait { fixture.inputs.count == 2 }
        XCTAssertTrue(fixture.inputs[1].contains("User: synthetic request\nAssistant: " + PendingApprovalRefinementContext.explanation))
        fixture.release(1, text: "new answer")
        await fixture.wait { model.phase == .answer }
        XCTAssertEqual(model.answer, "new answer")
    }

    func testOnlyTheOwnersAssistantVoiceCanInterrupt() async throws {
        let fixture = try RefinementFixture(); defer { fixture.close() }
        let model = fixture.model!
        await fixture.startProcessing()
        let previous = model.currentTurnID
        fixture.pendingOwner = UUID()
        XCTAssertFalse(model.canRefineCommandApproval)
        model.toggleRecording(mode: .assistant, followUp: true)
        fixture.pendingOwner = UUID(uuidString: previous)
        model.toggleRecording(mode: .dictation, followUp: true)
        XCTAssertTrue(fixture.interruptedOwners.isEmpty)
        XCTAssertEqual(model.currentTurnID, previous)
        XCTAssertEqual(model.phase, .thinking)
    }
}

@MainActor private final class RefinementFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-refinement-\(UUID())", isDirectory: true)
    var model: AppModel!
    var now = ContinuousClock.Instant.now
    var inputs: [String] = []
    var pendingOwner: UUID?
    var interruptedOwners: [UUID] = []
    private var replies: [Int: CheckedContinuation<String, Never>] = [:]
    private var file: URL?

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let services = VoicePipelineServices(start: { [unowned self] first in
            let url = directory.appendingPathComponent(UUID().uuidString + ".wav")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000)!
            buffer.frameLength = 8_000; buffer.floatChannelData![0].initialize(repeating: 0, count: 8_000)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            file = url; now = now.advanced(by: .milliseconds(500)); first()
        }, stop: { [unowned self] in
            guard let file else { throw CaptureError.emptyRecording }
            self.file = nil; return (file, 0.5)
        }, cleanup: { [unowned self] in
            if let file { try? FileManager.default.removeItem(at: file) }; file = nil
        }, transcribe: { _, _, _ in "synthetic request" }, apiKey: { _ in "fixture-not-a-real-key" },
        complete: { [unowned self] _, _, _, _, input in
            let index = inputs.count; inputs.append(input)
            return await withCheckedContinuation { replies[index] = $0 }
        }, now: { [unowned self] in now })
        model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: services)
        model.modelReady = true; model.preferences.keepHistory = false; model.preferences.autoPaste = false; model.preferences.copyToClipboard = false
        model.pendingApprovalCanRefine = { [unowned self] in pendingOwner == $0 }
        model.interruptPendingApproval = { [unowned self] owner in
            interruptedOwners.append(owner)
            if pendingOwner == owner { pendingOwner = nil }
        }
    }
    func startProcessing() async {
        model.toggleRecording(mode: .assistant)
        await wait { self.model.phase == .listening }
        model.finishShortcut()
        await wait { !self.inputs.isEmpty }
        XCTAssertEqual(model.phase, .thinking)
    }
    func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<1_000 { if condition() { return }; await Task.yield() }
        XCTAssertTrue(condition(), "Fixture condition did not settle", file: file, line: line)
    }
    func release(_ index: Int, text: String) { replies.removeValue(forKey: index)?.resume(returning: text) }
    func close() {
        model.shutdown()
        let pending = replies; replies.removeAll()
        for reply in pending.values { reply.resume(returning: "fixture closed") }
        try? FileManager.default.removeItem(at: directory)
    }
}
