import AVFoundation
import Foundation
import XCTest
@testable import Sayzen

/// Speaking to a background agent's task: the real model with generated WAVs and an inert agent callback.
/// No microphone, provider, CLI, UI or Keychain is involved; asking for a provider key fails the test.
@MainActor final class AgentIntegrationLifecycleTests: XCTestCase {
    private func speak(_ model: AppModel) async throws {
        model.toggleRecording(mode: .assistant, followUp: true)
        try await wait { model.phase == .listening }
        model.finishShortcut()
    }

    func testANoticeContinuationRepliesToTheSameTaskWithoutAProviderKeyOrPasteOffer() async throws {
        for agent in ["claude", "codex"] {
            let fixture = try AgentVoiceLifecycleFixture(); defer { fixture.close() }
            let model = fixture.model!, session = UUID(), task = "owned-\(agent)-task"
            model.prepareAgentContinuation(fixture.notice(agent: agent, task: task, session: session))
            try await speak(model)
            try await wait { fixture.pendingAgent != nil }
            let call = try XCTUnwrap(fixture.calls.first)
            XCTAssertEqual(call.session, session.uuidString)
            XCTAssertEqual(call.arguments["op"] as? String, "reply")
            XCTAssertEqual(call.arguments["task_id"] as? String, task)
            XCTAssertEqual(call.arguments["task"] as? String, fixture.transcription)
            fixture.finishAgent(fixture.reply(agent: agent, task: task))
            try await wait { model.phase == .answer }
            XCTAssertEqual(model.currentConversationID, session.uuidString)
            XCTAssertEqual(model.answer, fixture.brief)
            XCTAssertFalse(model.offersCommandPaste)
        }
    }

    func testACancelledAgentReplyCannotReplaceANewNoticeCapture() async throws {
        let fixture = try AgentVoiceLifecycleFixture(); defer { fixture.close() }
        let model = fixture.model!, freshSession = UUID()
        model.prepareAgentContinuation(fixture.notice(agent: "claude", task: "old-task", session: UUID()))
        try await speak(model); try await wait { fixture.pendingAgent != nil }
        let oldCompletion = try XCTUnwrap(fixture.takeAgent())
        model.cancel()
        model.prepareAgentContinuation(fixture.notice(agent: "codex", task: "fresh-task", session: freshSession))
        fixture.advance(.milliseconds(100))
        model.toggleRecording(mode: .assistant, followUp: true)
        try await wait { model.phase == .listening }
        let current = model.currentTurnID
        oldCompletion.resume(returning: fixture.reply(agent: "claude", task: "old-task"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.currentTurnID, current)
        XCTAssertEqual(model.currentConversationID, freshSession.uuidString)
        XCTAssertEqual(model.phase, .listening)
        XCTAssertNil(model.agentHandoff)
    }

    func testShortAndNoSpeechFollowUpsRestoreThePriorHandoffWithoutReplying() async throws {
        for noSpeech in [false, true] {
            let fixture = try AgentVoiceLifecycleFixture(); defer { fixture.close() }
            let model = fixture.model!, session = try XCTUnwrap(UUID(uuidString: fixture.model.currentConversationID))
            model.mode = .assistant; model.phase = .answer; model.answer = "Earlier handoff answer"
            try model.recordAgentHandoff(fixture.reply(agent: "claude", task: "prior-task"))
            fixture.captureAge = .milliseconds(noSpeech ? 500 : 100); fixture.noSpeech = noSpeech
            model.prepareAgentContinuation(fixture.notice(agent: "claude", task: "prior-task", session: session))
            try await speak(model)
            try await wait { model.phase == .answer }
            XCTAssertEqual(model.answer, "Earlier handoff answer")
            XCTAssertEqual(model.agentHandoff?["taskId"] as? String, "prior-task")
            XCTAssertFalse(model.offersCommandPaste)
            XCTAssertTrue(fixture.calls.isEmpty)
        }
    }

    func testAShortFollowUpAfterAnIdleNoticeKeepsTheCardAndTheNextOneStillReplies() async throws {
        let fixture = try AgentVoiceLifecycleFixture(); defer { fixture.close() }
        let model = fixture.model!, session = UUID()
        fixture.captureAge = .milliseconds(100)
        model.prepareAgentContinuation(fixture.notice(agent: "codex", task: "notice-owned-task", session: session))
        try await speak(model)
        try await wait { !model.phase.isBusy }
        XCTAssertEqual(model.phase, .answer, "an idle phase would close the transferred card")
        fixture.captureAge = .milliseconds(500); fixture.advance(.milliseconds(400))
        try await speak(model); try await wait { fixture.pendingAgent != nil }
        XCTAssertEqual(fixture.calls.map(\.session), [session.uuidString])
        XCTAssertEqual(fixture.calls.last?.arguments["task_id"] as? String, "notice-owned-task")
    }

    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Agent lifecycle fixture did not settle")
        throw CancellationError()
    }
}

@MainActor private final class AgentVoiceLifecycleFixture {
    struct Call { let arguments: [String: Any]; let session: String }
    let directory: URL
    let transcription = "Continue the owned task with this generated fixture request."
    let brief = "Sent the generated follow-up to the same owned task."
    private(set) var model: AppModel!
    private(set) var calls: [Call] = []
    private(set) var pendingAgent: CheckedContinuation<[String: Any], Error>?
    var noSpeech = false
    var captureAge: Duration = .milliseconds(500)
    private var clock: ContinuousClock.Instant = .now
    private var activeFile: URL?
    func advance(_ duration: Duration) { clock = clock.advanced(by: duration) }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-agent-lifecycle-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: services)
        model.modelReady = true; model.preferences.autoPaste = true; model.preferences.copyToClipboard = false; model.preferences.keepHistory = false
        model.continueAgentTask = { [weak self] arguments, session in
            guard let self else { throw CancellationError() }
            self.calls.append(.init(arguments: arguments, session: session))
            return try await withCheckedThrowingContinuation { self.pendingAgent = $0 }
        }
    }
    func notice(agent: String, task: String, session: UUID) -> [String: Any] {
        ["agent": agent, "taskId": task, "taskTitle": "Owned fixture title", "sessionId": session.uuidString]
    }
    func reply(agent: String, task: String) -> [String: Any] { ["agent": agent, "taskId": task, "title": "Owned fixture title", "brief": brief, "op": "reply"] }
    func takeAgent() -> CheckedContinuation<[String: Any], Error>? { defer { pendingAgent = nil }; return pendingAgent }
    func finishAgent(_ value: [String: Any]) { takeAgent()?.resume(returning: value) }
    func close() { model.shutdown(); model = nil; takeAgent()?.resume(throwing: CancellationError()); try? FileManager.default.removeItem(at: directory) }

    private var services: VoicePipelineServices {
        .init(start: { [self] firstPCM in
            let file = directory.appendingPathComponent("generated-\(UUID()).wav")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000)!
            pcm.frameLength = 8000; pcm.floatChannelData![0].initialize(repeating: 0, count: 8000)
            try AVAudioFile(forWriting: file, settings: format.settings).write(from: pcm)
            activeFile = file; clock = clock.advanced(by: captureAge); firstPCM()
        }, stop: { [self] in
            guard let file = activeFile else { throw CaptureError.emptyRecording }
            activeFile = nil; return (file, 0.5)
        }, cleanup: { [self] in
            if let activeFile { try? FileManager.default.removeItem(at: activeFile) }; activeFile = nil
        }, transcribe: { [self] _, _, _ in
            if noSpeech { throw ProviderError.emptyTranscription }
            return transcription
        }, apiKey: { _ in XCTFail("An agent continuation must not ask for an LLM provider key"); return "" },
        complete: { _, _, _, _, _ in XCTFail("An agent continuation must not call the LLM provider"); throw CancellationError() },
        completeMessages: { _, _, _, _, _ in XCTFail("Unexpected provider fallback"); throw CancellationError() },
        now: { [self] in clock })
    }
}
