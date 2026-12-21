import AVFoundation
import Foundation
import XCTest
@testable import Sayzen

/// Composes the real AppModel conversation lifecycle with generated WAV files
/// and injected completion callbacks. No microphone, provider or Keychain access.
@MainActor final class CommandRetainedContextLifecycleTests: XCTestCase {
    func testCompletedContextCrossesProviderSwitchesWithoutDroppingOrdinaryTurns() async throws {
        let fixture = try RetainedContextLifecycleFixture(); defer { fixture.close() }
        let model = try XCTUnwrap(fixture.model)
        let providers: [LLMProvider] = [.anthropic, .openAI, .openRouter]
        let expectedIDs = [[], ["alpha"], ["alpha", "beta"]]
        let originalArguments = " { \"query\" : \"Café\" } "
        for index in providers.indices {
            fixture.question = "Question \(index)"; fixture.response = "Answer \(index)"
            fixture.outputContext = index < 2 ? context(id: index == 0 ? "alpha" : "beta", arguments: index == 0 ? originalArguments : "{}") : CommandToolContext()
            model.preferences.llmProvider = providers[index].rawValue
            try await record(fixture, followUp: index > 0)
            try await wait { model.phase == .answer || model.errorMessage != nil }
            XCTAssertNil(model.errorMessage)
            let request = try XCTUnwrap(fixture.requests.last)
            XCTAssertEqual(request.provider, providers[index])
            XCTAssertEqual(toolIDs(request.messages), expectedIDs[index])
            let ordinary = request.messages.filter { $0["tool_calls"] == nil && $0["role"] as? String != "tool" && $0["content"] is String }
            XCTAssertEqual(ordinary.compactMap { $0["content"] as? String }, (0..<index).flatMap { ["Question \($0)", "Answer \($0)"] })
            if index == 1 {
                let call = try XCTUnwrap(request.messages.compactMap { $0["tool_calls"] as? [[String: Any]] }.first?.first)
                XCTAssertEqual((call["function"] as? [String: Any])?["arguments"] as? String, originalArguments, "the original argument bytes are replayed")
            }
        }
        XCTAssertEqual(Set(fixture.requests.map(\.conversationID)).count, 1)
    }

    func testCancelledCompletionLateCallbackCannotPolluteReplacementConversationOrOverwriteAnswer() async throws {
        let fixture = try RetainedContextLifecycleFixture(); defer { fixture.close() }
        let model = try XCTUnwrap(fixture.model)
        fixture.question = "Cancelled old question"; fixture.holdNextCompletion = true
        try await record(fixture, followUp: false)
        try await wait { fixture.heldIndices.contains(0) }
        model.cancel()

        fixture.question = "Replacement question"; fixture.holdNextCompletion = true
        try await record(fixture, followUp: false)
        try await wait { fixture.heldIndices.contains(1) }
        let replacement = fixture.requests[1]
        XCTAssertNotEqual(replacement.conversationID, fixture.requests[0].conversationID)
        // Invoke the old callback from this still-live test task, so admission
        // cannot pass merely because the old provider task was cancelled.
        await fixture.deliver(context(id: "stale-old-tool"), to: 0)
        fixture.finish(0, with: "Late cancelled answer")
        try await wait { fixture.returnedIndices.contains(0) }
        await Task.yield()
        XCTAssertEqual(model.phase, .thinking)
        XCTAssertEqual(model.answer, "")
        await fixture.deliver(context(id: "fresh-tool"), to: 1)
        fixture.finish(1, with: "Replacement answer")
        try await wait { model.phase == .answer || model.errorMessage != nil }
        XCTAssertEqual(model.answer, "Replacement answer")

        fixture.question = "Replacement follow up"; fixture.response = "Current final answer"
        fixture.outputContext = CommandToolContext()
        try await record(fixture, followUp: true)
        try await wait { model.phase == .answer || model.errorMessage != nil }
        let followUp = try XCTUnwrap(fixture.requests.last)
        XCTAssertEqual(followUp.conversationID, replacement.conversationID)
        XCTAssertEqual(toolIDs(followUp.messages), ["fresh-tool"])
        let retainedText = followUp.messages.compactMap { $0["content"] as? String }
        XCTAssertTrue(retainedText.contains("Replacement answer"))
        XCTAssertFalse(retainedText.contains("Cancelled old question") || retainedText.contains("Late cancelled answer"))
    }

    func testHeldCommandAndHandsFreeHandoffKeepOnlyTheCurrentDrawing() async throws {
        let fixture = try RetainedContextLifecycleFixture(), controls = SampleComputerSession()
        defer { fixture.close(); controls.close() }
        let model = try XCTUnwrap(fixture.model)
        model.computer = controls.session
        controls.session.presentDrawing = { _, _, _ in }
        fixture.question = "Explain this window"
        fixture.response = "Two controls"
        try await record(fixture, followUp: false)
        try await wait { model.phase == .answer }
        let id = try XCTUnwrap(UUID(uuidString: model.currentConversationID))
        let turn = controls.turn(id)
        _ = await turn.route(ComputerTool.name, ["action": "observe"])
        _ = await turn.route(ComputerTool.name, ["action": "draw", "marks": [
            ["kind": "circle", "id": "c1"], ["kind": "arrow", "id": "c2"]
        ]])
        turn.finish(keepGuide: true)
        fixture.question = "Explain 2"
        try await record(fixture, followUp: true)
        try await wait { model.phase == .answer }
        XCTAssertEqual(controls.session.drawing(id)?.targets.count, 2)
        let next = controls.turn(id)
        _ = await next.route(ComputerTool.name, ["action": "explain", "value": "2"])
        XCTAssertNil(next.interruption)
        XCTAssertEqual(controls.cards.count, 2, "The follow-up must still ask for a fresh read")
        next.finish()

        let sketch = controls.turn(id)
        _ = await sketch.route(ComputerTool.name, ["action": "sketch", "marks": [
            ["kind": "box", "x": 50, "y": 50, "w": 400, "h": 300]
        ]])
        sketch.finish(keepGuide: true)
        // The first tap starts a follow-up. The second discards that
        // recording before the coordinator creates a hands-free session.
        fixture.advance()
        model.toggleRecording(mode: .assistant, followUp: true)
        try await wait { model.phase == .listening }
        model.cancelShortcutRecording()
        XCTAssertEqual(model.phase, .answer)
        XCTAssertNotNil(controls.session.currentSketch(id))
        model.cancel(continuingDrawing: id)
        let voice = UUID()
        controls.session.continueFrom(id, in: voice)
        XCTAssertNotNil(controls.session.currentSketch(voice))
        XCTAssertNil(controls.session.currentSketch(id))
        model.cancel()
        XCTAssertNil(controls.session.currentSketch(voice))
    }

    func testOneEscapeStopsRecordingOverADrawing() async throws {
        let fixture = try RetainedContextLifecycleFixture(), controls = SampleComputerSession()
        defer { fixture.close(); controls.close() }
        let model = try XCTUnwrap(fixture.model)
        model.computer = controls.session
        fixture.question = "Draw a box"
        fixture.response = "Here it is"
        try await record(fixture, followUp: false)
        try await wait { model.phase == .answer }
        let id = try XCTUnwrap(UUID(uuidString: model.currentConversationID))
        let marks = try ScreenDrawing.parse([["kind": "box", "x": 50, "y": 50, "w": 400, "h": 300]], source: .sketch)
        controls.session.rememberSketch(marks, for: id)
        model.escapeWithDrawing()
        XCTAssertEqual(model.phase, .answer)
        XCTAssertNil(controls.session.currentSketch(id))

        controls.session.rememberSketch(marks, for: id)
        fixture.advance()
        model.toggleRecording(mode: .assistant, followUp: true)
        try await wait { model.phase == .listening }
        XCTAssertNotNil(controls.session.currentSketch(id))
        model.escapeWithDrawing()
        XCTAssertEqual(model.phase, .idle)
        XCTAssertFalse(model.voiceSession.capturing)
        XCTAssertNil(controls.session.currentSketch(id))
    }

    private func record(_ fixture: RetainedContextLifecycleFixture, followUp: Bool) async throws {
        let model = try XCTUnwrap(fixture.model)
        fixture.advance()
        model.toggleRecording(mode: .assistant, followUp: followUp)
        try await wait { model.phase == .listening || model.errorMessage != nil }
        model.finishShortcut()
    }
    private func context(id: String, arguments: String = "{}") -> CommandToolContext {
        var value = CommandToolContext()
        value.append(round: [.init(id: id, name: "mcp__fixture__lookup", argumentsJSON: arguments, resultJSON: #"{"fact":"owned evidence"}"#)])
        return value
    }
    private func toolIDs(_ messages: [[String: Any]]) -> [String] { messages.compactMap { $0["tool_call_id"] as? String } }
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 { if condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Owned retained-context lifecycle did not settle"); throw CancellationError()
    }
}

@MainActor private final class RetainedContextLifecycleFixture {
    struct Request { let provider: LLMProvider; let messages: [[String: Any]]; let conversationID: String }
    let directory: URL
    private(set) var model: AppModel?
    var question = "", response = ""
    var outputContext = CommandToolContext()
    var holdNextCompletion = false
    private(set) var requests: [Request] = []
    private(set) var returnedIndices = Set<Int>()
    private var held: [Int: CheckedContinuation<String, Error>] = [:]
    private var callbacks: [Int: @Sendable (CommandToolContext) async -> Void] = [:]
    private var currentAudio: URL?
    private var clock: ContinuousClock.Instant = .now
    var heldIndices: Set<Int> { Set(held.keys) }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-retained-lifecycle-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: services)
        model?.usesWebInterface = true; model?.modelReady = true
        model?.preferences.keepHistory = false; model?.preferences.autoPaste = false; model?.preferences.copyToClipboard = false
    }
    func advance() { clock = clock.advanced(by: .seconds(1)) }
    func deliver(_ context: CommandToolContext, to index: Int) async { await callbacks[index]?(context) }
    func finish(_ index: Int, with answer: String) { held.removeValue(forKey: index)?.resume(returning: answer) }
    func close() {
        model?.shutdown()
        let pending = held; held.removeAll(); callbacks.removeAll()
        for continuation in pending.values { continuation.resume(throwing: CancellationError()) }
        try? FileManager.default.removeItem(at: directory)
    }

    private var services: VoicePipelineServices {
        .init(start: { [weak self] firstPCM in
            guard let self else { throw CancellationError() }
            let url = directory.appendingPathComponent("generated-\(UUID()).wav")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000)!
            buffer.frameLength = 8_000; buffer.floatChannelData![0].initialize(repeating: 0, count: 8_000)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            currentAudio = url; clock = clock.advanced(by: .milliseconds(500)); firstPCM()
        }, stop: { [weak self] in
            guard let self, let currentAudio else { throw CaptureError.emptyRecording }
            return (currentAudio, 0.5)
        }, cleanup: { [weak self] in
            guard let self else { return }
            if let currentAudio { try? FileManager.default.removeItem(at: currentAudio) }; currentAudio = nil
        }, transcribe: { [weak self] _, _, _ in
            guard let self else { throw CancellationError() }; return question
        }, apiKey: { _ in "owned-fixture-key" },
        completeMessagesWithContext: { [weak self] provider, _, _, _, messages, onContext in
            guard let self, let model else { throw CancellationError() }
            let index = requests.count
            requests.append(.init(provider: provider, messages: messages, conversationID: model.currentConversationID))
            callbacks[index] = onContext
            defer { returnedIndices.insert(index) }
            if holdNextCompletion {
                holdNextCompletion = false
                return try await withCheckedThrowingContinuation { self.held[index] = $0 }
            }
            let context = outputContext, answer = response
            await onContext(context)
            return answer
        }, now: { [weak self] in self?.clock ?? .now })
    }
}
