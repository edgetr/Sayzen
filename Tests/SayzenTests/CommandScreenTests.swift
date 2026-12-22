import AVFoundation
import Foundation
import XCTest
@testable import Sayzen

/// With automatic display pictures enabled, a spoken Command sends one with the first request.
/// Every capture here is a fixture; nothing touches the real screen.
@MainActor final class CommandScreenTests: XCTestCase {
    func testSpokenCommandSendsTheScreenWithTheFirstRequestForEveryProvider() async throws {
        for provider in LLMProvider.allCases {
            let fixture = try ScreenFixture(); defer { fixture.close() }
            fixture.model.preferences.llmProvider = provider.rawValue
            fixture.model.preferences.keepHistory = true
            var accepted: [[String: Any]] = []
            fixture.model.onImageAccepted = { accepted.append($0) }
            try await fixture.ask()
            XCTAssertEqual(fixture.captures.value, 1, provider.rawValue)
            XCTAssertEqual(fixture.requests.count, 1, "No tool round trip: one request answers the question")
            let content = try XCTUnwrap(fixture.requests.first?.last?["content"] as? [[String: Any]])
            XCTAssertEqual((content[0]["source"] as? [String: Any])?["data"] as? String, fixture.screen.image.data.base64EncodedString())
            let text = try XCTUnwrap(content[1]["text"] as? String)
            XCTAssertTrue(text.hasPrefix(fixture.question))
            XCTAssertTrue(text.contains("Fixture Editor") && text.contains("Draft.swift"), "the frontmost app and window travel with it")
            XCTAssertEqual((accepted.first?["source"] as? [String: String])?["name"], "Screen")
            XCTAssertEqual(fixture.model.history.first?.imageThumbnail, fixture.screen.image.thumbnail, "only the thumbnail reaches History")
        }
    }

    func testFollowUpsGetAFreshScreenAndEarlierTurnsCarryOnlyText() async throws {
        let fixture = try ScreenFixture(); defer { fixture.close() }
        try await fixture.ask()
        fixture.advance()
        fixture.model.toggleRecording(mode: .assistant, followUp: true)
        try await fixture.wait { fixture.model.phase == .listening }
        fixture.model.finishShortcut()
        try await fixture.wait { fixture.model.phase == .answer && fixture.requests.count == 2 }
        XCTAssertEqual(fixture.captures.value, 2)
        let second = try XCTUnwrap(fixture.requests.last)
        XCTAssertEqual(second.first?["content"] as? String, fixture.question, "The earlier turn is replayed as words only")
        XCTAssertTrue(ScreenFixture.hasImage(second))
    }

    func testAPictureRejectedByTheModelIsAskedOnceMoreWithoutItAndOtherFailuresAreNot() async throws {
        let fixture = try ScreenFixture(); defer { fixture.close() }
        fixture.model.preferences.llmProvider = LLMProvider.openRouter.rawValue
        fixture.model.preferences.keepHistory = true
        fixture.failure = { messages -> Error? in ScreenFixture.hasImage(messages) ? ChatCompletionError.httpStatus(404) : nil }
        var accepted = 0; fixture.model.onImageAccepted = { _ in accepted += 1 }
        try await fixture.ask()
        XCTAssertEqual(fixture.requests.count, 2)
        XCTAssertFalse(ScreenFixture.hasImage(fixture.requests[1]))
        let retried = try XCTUnwrap((fixture.requests[1].last?["content"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertFalse(retried.contains("screen"), "Without the picture the model is not told about one")
        XCTAssertEqual(fixture.model.answer, fixture.response)
        XCTAssertEqual(accepted, 0); XCTAssertNil(fixture.model.history.first?.imageThumbnail)

        let other = try ScreenFixture(); defer { other.close() }
        other.failure = { _ in ProviderError.httpStatus(429) }
        other.model.toggleRecording(mode: .assistant)
        try await other.wait { other.model.phase == .listening }
        other.model.finishShortcut()
        try await other.wait { other.model.phase == .error }
        XCTAssertEqual(other.requests.count, 1)
        XCTAssertTrue(ScreenContext.rejectsPicture(ProviderError.httpStatus(400)))
        XCTAssertFalse(ScreenContext.rejectsPicture(ChatCompletionError.httpStatus(401)))
        XCTAssertFalse(ScreenContext.rejectsPicture(CancellationError()))
    }

    func testToggleOffOrNoPermissionSendsNoScreenAndTakesNone() async throws {
        for setup in ["toggle-off", "no-permission", "no-capturer"] {
            let fixture = try ScreenFixture(); defer { fixture.close() }
            switch setup {
            case "toggle-off": fixture.model.commandsSeeScreen = false
            case "no-permission": fixture.allowed.value = false
            default: fixture.model.screenCapture = nil
            }
            try await fixture.ask()
            XCTAssertEqual(fixture.captures.value, 0, setup)
            let text = try XCTUnwrap((fixture.requests.first?.last?["content"] as? [[String: Any]])?.first?["text"] as? String)
            XCTAssertEqual(text, fixture.question, setup)
        }
    }

    func testComputerOptInSuppressesAutomaticScreenAndDoesNotChangeDictation() async throws {
        let fixture = try ScreenFixture()
        let runtime = MCPRuntime(directory: fixture.directory)
        let session = ComputerSession(runtime: runtime)
        session.enabled = true
        session.observeInput = false
        fixture.model.computer = session
        defer { runtime.shutdown(); fixture.close() }
        fixture.model.commandsSeeScreen = true
        try await fixture.ask()
        XCTAssertEqual(fixture.captures.value, 0)
        XCTAssertFalse(ScreenFixture.hasImage(try XCTUnwrap(fixture.requests.first)))
        fixture.model.cancel()
        fixture.model.preferences.cleanUpText = false
        fixture.model.preferences.autoPaste = true
        var dictated = ""
        fixture.model.deliverDictationInApp = { text in dictated = text; return true }
        fixture.advance()
        fixture.model.toggleRecording(mode: .dictation)
        try await fixture.wait { fixture.model.phase == .listening }
        fixture.model.finishShortcut()
        try await fixture.wait { fixture.model.phase == .idle || fixture.model.phase == .answer }
        XCTAssertEqual(fixture.captures.value, 0)
        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertNil(session.snapshot)
        XCTAssertFalse(dictated.isEmpty)
    }

    func testTheCaptureNeverHoldsUpTheMicrophoneOrTheAnswer() async throws {
        let fixture = try ScreenFixture(); defer { fixture.close() }
        fixture.model.preferences.keepHistory = true
        fixture.model.screenCapture?.waitLimit = .milliseconds(50)
        let gate = fixture.gate
        gate.arm()
        fixture.model.toggleRecording(mode: .assistant)
        try await fixture.wait { fixture.model.phase == .listening }
        // The microphone is open while the capture is still under way.
        try await fixture.wait { gate.waiting }
        XCTAssertEqual(fixture.offMain.value, 1, "The capture runs off the main thread")
        fixture.model.finishShortcut()
        try await fixture.wait { fixture.model.phase == .answer }
        XCTAssertFalse(ScreenFixture.hasImage(try XCTUnwrap(fixture.requests.first)), "A late capture is not waited for")
        gate.release(fixture.screen)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertNil(fixture.model.history.first?.imageThumbnail, "A picture that didn't travel isn't recorded")
    }

    func testAgentHandoffAttachesTheScreenUnlessTheRequestIsAboutSomethingCopied() async throws {
        let fixture = try ScreenFixture(); defer { fixture.close() }
        var preview: [String: Any]?
        fixture.during = { model in
            preview = try model.agentTaskApprovalContext(arguments: ["op": "start", "attach_image": true], preview: ["agent": "claude"], requiresApproval: true) { _, _ in [:] }.preview
        }
        try await fixture.ask()
        XCTAssertEqual(preview?["thumbnailDataUri"] as? String, fixture.screen.image.thumbnail, "The approval shows the picture that travels")
        XCTAssertTrue(ScreenContext.mentionsCopied("What does the picture I copied say?"))
        XCTAssertFalse(ScreenContext.mentionsCopied("Show me the panorama"))
    }

    func testTheOldDefaultPromptThatDeniedSeeingTheScreenIsReplaced() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-screen-prompt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        first.preferences.systemPrompt = Preferences.previousSystemPrompt; first.save(); first.shutdown()
        let reopened = AppModel(storageDirectory: directory, enableSystemIntegration: false); defer { reopened.shutdown() }
        XCTAssertEqual(reopened.preferences.systemPrompt, Preferences().systemPrompt)
    }
}

/// A Commands pipeline with generated silent audio, a fixture provider and a fixture screen.
@MainActor private final class ScreenFixture {
    let directory: URL
    var model: AppModel!
    weak var conversation: AssistantConversation?
    var question = "Does this work in your opinion?"
    let response = "It works."
    let screen = ScreenCapture(image: ScreenFixture.picture(), appName: "Fixture Editor", windowTitle: "Draft.swift")
    var requests: [[[String: Any]]] = []
    var failure: (([[String: Any]]) -> Error?)?
    var during: ((AppModel) throws -> Void)?
    let captures = Locked(0), offMain = Locked(0), allowed = Locked(true), gate = CaptureGate()
    private var audio: URL?
    private var clock: ContinuousClock.Instant = .now

    static func picture() -> CommandImageContext {
        let bytes = Data("synthetic screen picture".utf8)
        return CommandImageContext(data: bytes, mediaType: "image/jpeg", thumbnail: "data:image/jpeg;base64," + bytes.base64EncodedString(), identity: UUID().uuidString, source: .screen)
    }
    static func hasImage(_ messages: [[String: Any]]) -> Bool {
        (messages.last?["content"] as? [[String: Any]])?.contains { $0["type"] as? String == "image" } == true
    }

    init(session: URLSession? = nil) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-screen-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var pipeline = services
        pipeline.providerSession = session
        model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: pipeline)
        model.usesWebInterface = true; model.modelReady = true
        model.commandsSeeScreen = true
        model.preferences.keepHistory = false; model.preferences.autoPaste = false; model.preferences.copyToClipboard = false
        let screen = screen, captures = captures, offMain = offMain, allowed = allowed, gate = gate
        model.screenCapture = ScreenCaptureServices(isAllowed: { allowed.value }, capture: { _ in
            captures.value += 1
            if pthread_main_np() == 0 { offMain.value += 1 }
            if gate.armed { return await gate.wait() }
            return screen
        })
    }
    func ask() async throws {
        model.toggleRecording(mode: .assistant)
        try await wait { self.model.phase == .listening }
        model.finishShortcut()
        try await wait { self.model.phase == .answer }
    }
    func advance() { clock = clock.advanced(by: .seconds(1)) }
    func close() { model.shutdown(); if let audio { try? FileManager.default.removeItem(at: audio) }; try? FileManager.default.removeItem(at: directory) }
    func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<400 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Command did not settle")
    }
    private var services: VoicePipelineServices {
        .init(start: { [unowned self] first in
            let url = directory.appendingPathComponent("generated-\(UUID()).wav")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000)!
            buffer.frameLength = 8_000; buffer.floatChannelData![0].initialize(repeating: 0, count: 8_000)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            audio = url; clock = clock.advanced(by: .milliseconds(500)); first()
        }, stop: { [unowned self] in
            let url = try XCTUnwrap(audio); audio = nil
            return (url, 0.5)
        }, cleanup: { [unowned self] in
            if let audio { try? FileManager.default.removeItem(at: audio) }; audio = nil
        }, transcribe: { [unowned self] _, _, _ in question }, apiKey: { _ in "fixture-only-key" },
        complete: { _, _, _, _, _ in throw CancellationError() },
        completeMessages: { [unowned self] _, _, _, _, messages in
            requests.append(messages)
            if let error = failure?(messages) { throw error }
            try during?(model)
            return response
        }, now: { [unowned self] in clock })
    }
}

extension ScreenFixture: ConversationHost {
    func conversationTranscribe(_ url: URL) async throws -> String { question }
    func conversationTranscribe(samples: [Float]) async throws -> String { question }
    func conversationTools() async -> [[String: Any]] { [["name": AssistantTasks.name, "input_schema": AssistantTasks.schema]] }
    func conversationContext(conversation: UUID) -> String { "" }
    func conversationRespond(system: String, systemContext: String, messages: [[String: Any]], tools: [[String: Any]],
                             onText: @escaping @MainActor (String) -> Void, onTool: @escaping @MainActor ([String: Any]) -> Void,
                             execute: @escaping @MainActor (String, [String: Any]) async -> String) async throws -> String {
        try await model.conversationReply(system: system, systemContext: systemContext, messages: messages, tools: tools,
            onText: onText, onTool: onTool, execute: execute, voiceTurn: XCTUnwrap(conversation?.voiceTurn))
    }
    func conversationExecute(name: String, arguments: [String: Any], conversation: UUID, turn: UUID) async -> String {
        XCTFail("A private turn reached another tool")
        return ""
    }
    func conversationChanged() {
        // The coordinator cancels an active computer turn as soon as listening stops.
        if let active = model.computer?.active, active.operation == conversation?.currentTurn, conversation?.isListening != true {
            active.interrupt()
        }
    }
    func conversationRecord(conversation: UUID, said: String, reply: String, error: String?, audio: [Float], tools: [[String: Any]]) {}
    func conversationEnded() {}
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock(); private var current: Value
    init(_ value: Value) { current = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
}
/// Once armed, holds a capture until the test lets it finish.
private final class CaptureGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ScreenCapture?, Never>?
    private var isArmed = false
    func arm() { lock.lock(); isArmed = true; lock.unlock() }
    var armed: Bool { lock.lock(); defer { lock.unlock() }; return isArmed }
    var waiting: Bool { lock.lock(); defer { lock.unlock() }; return continuation != nil }
    func wait() async -> ScreenCapture? { await withCheckedContinuation { value in lock.lock(); continuation = value; lock.unlock() } }
    func release(_ capture: ScreenCapture?) {
        lock.lock(); let value = continuation; continuation = nil; lock.unlock()
        value?.resume(returning: capture)
    }
}

/// A held Command including microphone lifecycle, the selected provider's actual serializer and
/// stream parser, two window approvals for the image, a change, readback and a new spoken turn.
/// Only generated audio, a URLProtocol responder and the fixture window are involved.
@MainActor final class ComputerVoicePipelineTests: XCTestCase {
    func testSpokenDrawingAndNumberedFollowUpAcrossProviderTransports() async throws {
        typealias Wire = RetainedToolProviderTests
        for provider in LLMProvider.allCases {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RetainedProviderProtocol.self]
            let session = URLSession(configuration: configuration)
            let pipeline = try ScreenFixture(session: session)
            let fixture = SampleComputerSession()
            let conversation = AssistantConversation(host: pipeline, timing: .init(settle: .zero), listens: false)
            defer {
                conversation.dismiss()
                pipeline.close()
                fixture.close()
                session.invalidateAndCancel()
                RetainedProviderProtocol.handler = nil
            }
            pipeline.conversation = conversation
            pipeline.model.preferences.assistantOrchestratorProvider = provider.rawValue
            pipeline.model.computer = fixture.session
            conversation.computerFocus = { fixture.session.focus(fixture.app.pid) }
            var shown = [ScreenDrawing]()
            fixture.session.presentDrawing = { drawing, _, _ in shown.append(drawing) }
            var round = 0
            RetainedProviderProtocol.handler = { request in
                let body = try Wire.body(request)
                let definitions = CommandToolContext.json(body["tools"] ?? [])
                XCTAssertTrue(definitions.contains("marks"))
                let args: String
                round += 1
                switch round {
                case 1: args = #"{"action":"observe"}"#
                case 2: args = #"{"action":"draw","marks":[{"kind":"circle","id":"c1","label":"private-first"},{"kind":"arrow","id":"c2","label":"private-second"}]}"#
                case 3: return try Wire.response(provider, text: "Marked both.")
                case 4:
                    XCTAssertFalse(CommandToolContext.json(body["messages"] ?? []).contains("private-"))
                    args = #"{"action":"explain","value":"2"}"#
                case 5:
                    XCTAssertTrue(CommandToolContext.json(body["messages"] ?? []).contains("c2 AXButton"))
                    args = #"{"action":"draw","marks":[{"kind":"box","id":"c2","label":"private-detail"}]}"#
                case 6: return try Wire.response(provider, text: "Expanded.")
                default: throw URLError(.badServerResponse)
                }
                return try Wire.response(provider, tools: [("draw-\(round)", ComputerTool.name, args)])
            }
            for (index, question) in ["Explain this window.", "Explain two, please."].enumerated() {
                pipeline.question = question
                conversation.speechStarted()
                conversation.receive(.init(samples: [0.1], start: 0, end: 1))
                try await pipeline.wait { conversation.turns.count == index + 1 }
                XCTAssertEqual(conversation.turns.last?.reply, ComputerTool.privateReply)
            }
            XCTAssertEqual(round, 6)
            XCTAssertEqual(fixture.cards.count, 2)
            XCTAssertEqual(shown.map { $0.items.compactMap(\.number) }, [[1, 2], [2]])
            XCTAssertEqual(shown.last?.items.first?.label, "private-detail")
            XCTAssertEqual(fixture.captures, 0)
        }
    }

    func testEndConversationAfterVerifiedEditStopsListeningAndClosesAccessBeforeWrapUp() async throws {
        typealias Wire = RetainedToolProviderTests
        let cases = LLMProvider.allCases.map { ($0, false) } + [(.anthropic, true)]
        for (provider, extraCalls) in cases {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RetainedProviderProtocol.self]
            let session = URLSession(configuration: configuration)
            let pipeline = try ScreenFixture(session: session)
            let fixture = SampleComputerSession()
            let conversation = AssistantConversation(host: pipeline, timing: .init(settle: .zero), listens: false)
            defer {
                conversation.dismiss()
                pipeline.close()
                fixture.close()
                session.invalidateAndCancel()
                RetainedProviderProtocol.handler = nil
            }
            pipeline.conversation = conversation
            pipeline.model.preferences.assistantOrchestratorProvider = provider.rawValue
            pipeline.model.computer = fixture.session
            conversation.computerFocus = { fixture.session.focus(fixture.app.pid) }
            pipeline.question = "Make it 20 points, that's all."
            var round = 0
            RetainedProviderProtocol.handler = { _ in
                round += 1
                switch round {
                case 1: return try Wire.response(provider, tools: [("read", ComputerTool.name, #"{"action":"observe"}"#)])
                case 2: return try Wire.response(provider, tools: [("size", ComputerTool.name, #"{"action":"format_all","id":"c1","value":"20"}"#)])
                case 3:
                    var calls = [("end", "end_conversation", "{}")]
                    if extraCalls {
                        calls.append(("late", AssistantTasks.name, #"{"op":"start","instruction":"private-data"}"#))
                        calls.append(("again", ComputerTool.name, #"{"action":"observe"}"#))
                    }
                    return try Wire.response(provider, tools: calls)
                case 4: return try Wire.response(provider, text: "Wrong size.")
                default: throw URLError(.badServerResponse)
                }
            }
            conversation.speechStarted()
            conversation.receive(.init(samples: [0.1], start: 0, end: 1))
            try await pipeline.wait { conversation.phase == .ended }
            XCTAssertEqual(round, extraCalls ? 3 : 4)
            XCTAssertEqual(conversation.reply, MenuStrings(language: "en")["computer.verified_size", values: ["size": "20"]])
            XCTAssertEqual(conversation.turns.last?.reply, ComputerTool.privateReply)
            XCTAssertEqual(conversation.turns.last?.actions, ["stopped listening"])
            XCTAssertEqual(fixture.cards.count, 2)
            let edits = await fixture.driver.edits, reads = await fixture.driver.reads
            XCTAssertEqual(edits, 1)
            XCTAssertEqual(reads, 1)
            XCTAssertNil(fixture.session.active)
        }
    }

    func testFinalEnterAndSeparateThatsAllRequireFreshSpeechWithoutSuggestingSetup() async throws {
        typealias Wire = RetainedToolProviderTests
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RetainedProviderProtocol.self]
        let session = URLSession(configuration: configuration)
        let pipeline = try ScreenFixture(session: session)
        let fixture = SampleComputerSession()
        defer {
            pipeline.close()
            fixture.close()
            session.invalidateAndCancel()
            RetainedProviderProtocol.handler = nil
        }
        pipeline.model.preferences.assistantOrchestratorProvider = "anthropic"
        pipeline.model.computer = fixture.session
        for (enabled, enter) in [(true, true), (true, false), (false, true)] {
            fixture.session.enabled = enabled
            let conversation = AssistantConversation(host: pipeline, timing: .init(settle: .seconds(10)), listens: false)
            defer { conversation.dismiss() }
            pipeline.conversation = conversation
            conversation.computerFocus = { fixture.session.focus(fixture.app.pid) }
            pipeline.question = enter ? "Make it 20 points, enter." : "Make it 20 points."
            RetainedProviderProtocol.handler = { request in
                let body = try Wire.body(request)
                XCTAssertFalse(CommandToolContext.json(body["tools"] ?? []).contains(ComputerTool.name))
                let system = CommandToolContext.json(body["system"] ?? "")
                XCTAssertEqual(system.contains("Computer use is on"), enabled)
                XCTAssertEqual(system.contains("Computer use in Settings"), !enabled)
                return try Wire.response(.anthropic, text: "Understood.")
            }
            conversation.speechStarted()
            conversation.receive(.init(samples: [0.1], start: 0, end: 1))
            if !enter {
                try await pipeline.wait { conversation.heard.first?.pending == false }
                conversation.receive(text: "That's all.")
            }
            try await pipeline.wait { conversation.phase == .ended }
            XCTAssertEqual(conversation.reply, "Understood.")
            XCTAssertTrue(fixture.cards.isEmpty)
        }
    }

    func testHeldStopStaysLocalWhileDictatedStopIsStillText() async throws {
        let pipeline = try ScreenFixture()
        let fixture = SampleComputerSession()
        defer { pipeline.close(); fixture.close() }
        let model = try XCTUnwrap(pipeline.model)
        model.computer = fixture.session
        var stops = 0
        model.onComputerStop = { stops += 1 }
        pipeline.question = "Stop!"
        model.toggleRecording(mode: .assistant)
        try await pipeline.wait { model.phase == .listening }
        model.finishShortcut()
        try await pipeline.wait { model.phase == .idle }
        XCTAssertEqual(stops, 1)
        XCTAssertTrue(pipeline.requests.isEmpty)
        XCTAssertTrue(fixture.cards.isEmpty)
        XCTAssertEqual(pipeline.captures.value, 0)
        var delivered = ""
        model.preferences.autoPaste = true
        model.preferences.cleanUpText = false
        model.deliverDictationInApp = { delivered = $0; return true }
        pipeline.advance()
        model.toggleRecording(mode: .dictation)
        try await pipeline.wait { model.phase == .listening }
        model.finishShortcut()
        try await pipeline.wait { model.phase == .idle }
        XCTAssertEqual(stops, 1)
        XCTAssertTrue(delivered.lowercased().contains("stop"))
        XCTAssertFalse(StopPhrase.cancelsRequest("Stop the video."))
        XCTAssertTrue(StopPhrase.cancelsRequest("Please, stop."))
    }

    func testHandsFreeControlRequiresLiveFocusAndCannotHandWindowTextToAnotherTask() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RetainedProviderProtocol.self]
        let session = URLSession(configuration: configuration)
        let pipeline = try ScreenFixture(session: session)
        let fixture = SampleComputerSession()
        defer {
            pipeline.close()
            fixture.close()
            session.invalidateAndCancel()
            RetainedProviderProtocol.handler = nil
        }
        let model = try XCTUnwrap(pipeline.model)
        model.preferences.assistantOrchestratorProvider = "anthropic"
        model.preferences.assistantSharedModel = true
        model.computer = fixture.session
        let conversation = UUID()
        var displayed = [[String: Any]]()
        func ask(_ words: String, voice: Bool = true, worker: Bool = false, focus: Bool = true) async throws -> String {
            let context = voice ? (UUID(), conversation, focus ? fixture.session.focus(fixture.app.pid) : nil) : nil
            let privateRequest = voice && !worker && focus
            return try await model.conversationReply(system: AssistantConversation.system + AssistantTasks.instructions,
                systemContext: "", messages: [["role": "user", "content": words]],
                tools: [["name": AssistantTasks.name, "input_schema": AssistantTasks.schema]],
                onText: { _ in if privateRequest { XCTFail("Interim narration after a window read") } }, onTool: { displayed.append($0) },
                execute: { _, _ in XCTFail("An app request reached an independent worker"); return "" },
                taskModel: worker, voiceTurn: context)
        }
        typealias Wire = RetainedToolProviderTests
        var round = 0
        RetainedProviderProtocol.handler = { request in
            let body = try Wire.body(request)
            let definitions = CommandToolContext.json(body["tools"] ?? [])
            round += 1
            XCTAssertEqual(definitions.contains(ComputerTool.name), round >= 4)
            switch round {
            case 1...3: return try Wire.response(.anthropic, text: "Ready.")
            case 4, 7, 9:
                if round == 7 {
                    XCTAssertTrue(CommandToolContext.json(body["system"] ?? "").contains("covered the whole document"))
                }
                return try Wire.response(.anthropic, tools: [("read", ComputerTool.name, #"{"action":"observe"}"#)])
            case 5:
                return try Wire.response(.anthropic, tools: [("size", ComputerTool.name, #"{"action":"format_all","id":"c1","value":"20"}"#)], text: "Trying.")
            case 6: return try Wire.response(.anthropic, text: "Wrong size.")
            case 8:
                return try Wire.response(.anthropic, tools: [("private-id", AssistantTasks.name, #"{"op":"start","instruction":"private-data"}"#)])
            default: throw URLError(.badServerResponse)
            }
        }
        _ = try await ask("Typed", voice: false)
        _ = try await ask("Scheduled", worker: true)
        _ = try await ask("Wake word and request", focus: false)
        XCTAssertTrue(fixture.cards.isEmpty)
        let size = try await ask("Make the document 20 points.")
        XCTAssertEqual(size, MenuStrings(language: "en")["computer.verified_size", values: ["size": "20"]])
        let mixed = try await ask("Actually, check it again.")
        XCTAssertEqual(mixed, ComputerError.mixed.localizedDescription)
        XCTAssertFalse(CommandToolContext.json(displayed).contains("private-"))
        await fixture.driver.rename("Another window")
        let moved = try await ask("Actually, 16.")
        XCTAssertEqual(moved, ComputerError.changed.localizedDescription)
        XCTAssertEqual(round, 9)
        XCTAssertEqual(fixture.cards.count, 3)
        XCTAssertNil(fixture.session.active)
    }

    func testPrivateVisionAndBackgroundEditThroughEveryProviderThenFollowUp() async throws {
        for provider in LLMProvider.allCases {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RetainedProviderProtocol.self]
            let session = URLSession(configuration: config)
            let pipeline = try ScreenFixture(session: session)
            let fixture = SampleComputerSession()
            defer {
                pipeline.close()
                fixture.close()
                session.invalidateAndCancel()
                RetainedProviderProtocol.handler = nil
            }
            let model = try XCTUnwrap(pipeline.model)
            model.preferences.llmProvider = provider.rawValue
            model.preferences.assistantOrchestratorProvider = provider.rawValue
            model.preferences.keepHistory = true
            model.recordingRetentionDays = -1
            model.computer = fixture.session
            model.commandsSeeScreen = true
            fixture.app = .init(pid: 33, name: "Editor", bundle: "example.editor", background: true)
            model.availableTools = { catalog in
                XCTAssertEqual(catalog, .coordinator)
                return []
            }
            model.executeTool = { _, _ in XCTFail("An unscoped tool ran"); return "" }
            var displayed = [[String: Any]]()
            model.onToolEvent = { displayed.append($0) }
            pipeline.question = "In Editor in the background, check where Zoom is and replace the word."
            let image = fixture.picture.data.base64EncodedString()
            var round = 0
            typealias Wire = RetainedToolProviderTests
            RetainedProviderProtocol.handler = { request in
                let body = try Wire.body(request)
                let tools = CommandToolContext.json(body["tools"] ?? [])
                let messages = CommandToolContext.json(body["messages"] ?? [])
                round += 1
                // The full image only appears in a dedicated tool-free request. It is much
                // larger than the MCP text limit and never gets embedded in an observation.
                if round == 3 {
                    XCTAssertFalse(tools.contains(ComputerTool.name))
                    XCTAssertTrue(messages.contains(image))
                    XCTAssertTrue(messages.contains("Where is Zoom?"))
                    XCTAssertFalse(messages.contains("private-data"))
                    return try Wire.response(provider, text: "private-visual")
                }
                XCTAssertTrue(tools.contains(ComputerTool.name))
                XCTAssertFalse(messages.contains(image))
                let arguments: String
                switch round {
                case 1:
                    XCTAssertFalse(messages.contains("private-data"))
                    arguments = #"{"action":"observe","app":"Editor","background":true}"#
                case 2:
                    XCTAssertTrue(messages.contains("private-data"))
                    arguments = #"{"action":"vision","query":"Where is Zoom?"}"#
                case 4:
                    XCTAssertTrue(messages.contains("private-visual"))
                    arguments = #"{"action":"replace","id":"c1","query":"private-query","value":"private-change"}"#
                case 5:
                    XCTAssertTrue(messages.contains("Read back change"))
                    return try Wire.response(provider, text: "private-answer")
                case 6:
                    XCTAssertFalse(messages.contains("private-"))
                    return try Wire.response(provider, text: "Next request.")
                default:
                    XCTFail("Unexpected provider request")
                    return try Wire.response(provider, text: "Unexpected.")
                }
                return try Wire.response(provider, tools: [("private-id-\(round)", ComputerTool.name, arguments)])
            }
            try await pipeline.ask()
            XCTAssertEqual(round, 5)
            XCTAssertEqual(fixture.cards.count, 4, "read, capture, send, edit")
            XCTAssertEqual(fixture.captures, 1)
            XCTAssertEqual(fixture.sends, 0, "the AppModel image path was used, not the fixture's own vision closure")
            let edits = await fixture.driver.edits
            XCTAssertEqual(edits, 1)
            XCTAssertEqual(pipeline.captures.value, 0)
            XCTAssertFalse(model.offersCommandPaste)
            XCTAssertEqual(model.answer, "private-answer")
            XCTAssertEqual(model.history.first?.answer, ComputerTool.privateReply)
            XCTAssertNil(model.history.first?.imageThumbnail)
            XCTAssertNil(model.history.first?.selectedTextContext)
            let stored = try JSONEncoder().encode(model.history)
            XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("private-"))
            XCTAssertFalse(CommandToolContext.json(displayed).contains("private-"))
            XCTAssertNil(fixture.session.snapshot)
            pipeline.advance()
            pipeline.question = "Thanks. What time is it?"
            model.toggleRecording(mode: .assistant, followUp: true)
            try await pipeline.wait { model.phase == .listening }
            model.finishShortcut()
            try await pipeline.wait { model.phase == .answer }
            XCTAssertEqual(round, 6)
            XCTAssertEqual(model.answer, "Next request.")
        }
    }

    func testScriptOutputIsLiveButAbsentFromHistoryAndFollowUps() async throws {
        typealias Wire = RetainedToolProviderTests
        for provider in LLMProvider.allCases {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RetainedProviderProtocol.self]
            let session = URLSession(configuration: config)
            let pipeline = try ScreenFixture(session: session)
            defer { pipeline.close(); session.invalidateAndCancel(); RetainedProviderProtocol.handler = nil }
            let model = try XCTUnwrap(pipeline.model)
            model.preferences.llmProvider = provider.rawValue
            model.preferences.assistantOrchestratorProvider = provider.rawValue
            model.preferences.keepHistory = true
            model.recordingRetentionDays = -1
            model.availableTools = { _ in
                [["name": MacControl.script, "description": "Sample", "input_schema": ["type": "object"]]]
            }
            model.executeTool = { _, _ in "private-output" }
            pipeline.question = "Read the draft title."
            var round = 0
            RetainedProviderProtocol.handler = { request in
                round += 1
                let messages = CommandToolContext.json(try Wire.body(request)["messages"] ?? [])
                switch round {
                case 1: return try Wire.response(provider, tools: [("a", MacControl.script, #"{"script":"private-input"}"#)])
                case 2:
                    XCTAssertTrue(messages.contains("private-output"))
                    return try Wire.response(provider, text: "private-reply")
                default:
                    XCTAssertFalse(messages.contains("private-"))
                    return try Wire.response(provider, text: "Done.")
                }
            }
            try await pipeline.ask()
            XCTAssertEqual(model.answer, "private-reply")
            let history = try JSONEncoder().encode(model.history)
            XCTAssertFalse(String(decoding: history, as: UTF8.self).contains("private-"))
            XCTAssertEqual(model.history.first?.toolEntries?.first?.name, MacControl.script)
            pipeline.advance()
            pipeline.question = "Thanks."
            model.toggleRecording(mode: .assistant, followUp: true)
            try await pipeline.wait { model.phase == .listening }
            model.finishShortcut()
            try await pipeline.wait { model.phase == .answer }
            XCTAssertEqual(round, 3)
        }
    }

    /// A held Command that spans two apps, through each provider's real request and response shapes: the ordinary tool
    /// opens the app, window control continues there, and a second app opens on the turn's own card.
    func testOneSpokenRequestOpensAppsWorksInThemAndChecksEachStep() async throws {
        typealias Wire = RetainedToolProviderTests
        for provider in LLMProvider.allCases {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RetainedProviderProtocol.self]
            let session = URLSession(configuration: configuration)
            let pipeline = try ScreenFixture(session: session)
            let fixture = SampleComputerSession()
            defer {
                pipeline.close(); fixture.close(); session.invalidateAndCancel()
                RetainedProviderProtocol.handler = nil
            }
            let model = try XCTUnwrap(pipeline.model)
            model.preferences.llmProvider = provider.rawValue
            model.preferences.assistantOrchestratorProvider = provider.rawValue
            model.computer = fixture.session
            let desk = MacAppsTests.Desk(["Sheets", "Letters"])
            fixture.session.apps = desk.apps
            fixture.mcp.registerBuiltin(server: "system", name: "utilities", title: "Apps, math and dates", description: "", inputSchema: [:]) { _ in "" }
            fixture.session.resolve = { _, foreground in
                guard foreground == 77, let front = desk.front else { throw ComputerError.target }
                return .init(pid: 77, name: front.bundle, bundle: front.bundle, background: false)
            }
            let schema: [String: Any] = ["type": "object", "properties": [String: Any]()]
            model.availableTools = { _ in
                ([AssistantTasks.name, "mcp__web__web_search"] + MacControl.tools.sorted()).map { ["name": $0, "description": "", "input_schema": schema] }
            }
            var ordinary: [String] = []
            model.executeTool = { name, arguments in
                ordinary.append(name)
                let opened = try await desk.apps.open(desk.apps.find(arguments["name"] as? String ?? ""))
                return #"{"opened":"\#(opened.name)","bundle_id":"\#(opened.bundle)","in_front":\#(opened.inFront)}"#
            }
            pipeline.question = "Write tea in Sheets, then look at Letters."
            var round = 0
            RetainedProviderProtocol.handler = { request in
                let body = try Wire.body(request)
                round += 1
                if round == 1 {
                    let tools = CommandToolContext.json(body["tools"] ?? [])
                    for name in MacControl.tools { XCTAssertTrue(tools.contains(name), name) }
                    XCTAssertFalse(tools.contains("mcp__web__web_search"), "longer work stays with the task router")
                    let prompt = CommandToolContext.json(body)
                    XCTAssertTrue(prompt.contains("do it now with your tools"))
                }
                switch round {
                case 1: return try Wire.response(provider, tools: [("a", MacControl.utilities, #"{"action":"open_app","name":"sheets"}"#)])
                case 2: return try Wire.response(provider, tools: [("b", ComputerTool.name, #"{"action":"observe"}"#)])
                case 3: return try Wire.response(provider, tools: [("c", ComputerTool.name, #"{"action":"type","id":"c1","value":"tea"}"#)])
                case 4: return try Wire.response(provider, tools: [("d", MacControl.utilities, #"{"action":"open_app","name":"letters"}"#)])
                case 5: return try Wire.response(provider, tools: [("e", ComputerTool.name, #"{"action":"observe"}"#)])
                case 6: return try Wire.response(provider, text: "Wrote tea in Sheets. Letters is open.")
                default: throw URLError(.badServerResponse)
                }
            }
            try await pipeline.ask()
            XCTAssertEqual(round, 6, provider.rawValue)
            XCTAssertEqual(ordinary, [MacControl.utilities], "only the opening before any window was read")
            XCTAssertEqual(desk.opened, ["/Applications/Sheets.app", "/Applications/Letters.app"])
            XCTAssertEqual(fixture.cards.count, 4, "read, change, open, read")
            XCTAssertEqual(model.answer, "Wrote tea in Sheets. Letters is open.")
            let edits = await fixture.driver.edits
            XCTAssertEqual(edits, 1)
        }
    }
}
