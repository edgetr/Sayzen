import AVFoundation
import XCTest
@testable import Sayzen

/// Earlier turns reach the next request whole and in order; only whitespace-only answers are left out.
final class CommandConversationContextTests: XCTestCase {
    func testMessagesRetainEveryTurnInOrderWithTheirExactBytes() throws {
        let question = "first e\u{301}👩🏽‍💻 question", answer = "answer é"
        let prior = (0..<6).map { (question: $0 == 0 ? question : "question \($0)", answer: $0 == 0 ? answer : "answer \($0)") }
        let messages = CommandConversationContext.messages(prior: prior, currentContent: [["type": "text", "text": "current request"]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, (0..<13).map { $0.isMultiple(of: 2) ? "user" : "assistant" })
        XCTAssertEqual(Data(try XCTUnwrap(messages[0]["content"] as? String).utf8), Data(question.utf8))
        XCTAssertEqual(Data(try XCTUnwrap(messages[1]["content"] as? String).utf8), Data(answer.utf8))
        XCTAssertEqual((messages.last?["content"] as? [[String: String]])?.first?["text"], "current request")
        XCTAssertTrue(CommandConversationContext.compatibilityPrompt(prior: prior, current: "current").contains(question))
    }

    func testOnlyWhitespaceOnlyAssistantMessagesAreOmitted() throws {
        let whitespace = " \t\n\u{a0}\u{2028}\u{3000}"
        let messages = CommandConversationContext.messages(prior: [
            (question: whitespace, answer: whitespace),
            (question: "keep", answer: "\u{feff}\u{200b}"),
            (question: "also keep", answer: whitespace + "answer")
        ], currentContent: [["type": "text", "text": "next"]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["user", "user", "assistant", "user", "assistant", "user"])
        XCTAssertEqual(messages[0]["content"] as? String, whitespace, "the question is kept as said")
        XCTAssertEqual(messages[2]["content"] as? String, "\u{feff}\u{200b}", "zero-width characters are not whitespace")
    }
}

@MainActor final class CommandConversationLifecycleTests: XCTestCase {
    func testTypedSelectionReachesTheActualCapturedProviderMessages() async throws {
        let fixture = try ConversationLifecycleFixture(); defer { fixture.close() }
        let model = fixture.model!
        model.commandHighlightedText = "Selected café e\u{301} bytes"
        model.commandInput = "Rewrite this"
        fixture.response = "Owned rewrite"
        model.askTyped()
        try await wait { model.phase == .answer || model.errorMessage != nil }
        let request = try XCTUnwrap((fixture.requests.last?.last?["content"] as? [[String: String]])?.first?["text"])
        XCTAssertTrue(request.contains("<selection>\nSelected café e\u{301} bytes\n</selection>"))
        XCTAssertTrue(request.hasSuffix("Request: Rewrite this"))
        XCTAssertTrue(model.commandHighlightedText.isEmpty)
        XCTAssertEqual(fixture.stopCalls, 0, "a typed request opens no microphone")
    }

    func testSixCompletedVoiceTurnsReachTheNextProviderRequestWithoutALocalWindowCap() async throws {
        let fixture = try ConversationLifecycleFixture(); defer { fixture.close() }
        let model = fixture.model!
        for index in 0..<7 {
            fixture.question = "Question \(index)"; fixture.response = "Answer \(index)"
            fixture.advance()
            model.toggleRecording(mode: .assistant, followUp: index > 0)
            try await wait { model.phase == .listening }
            model.finishShortcut()
            try await wait { model.phase == .answer || model.errorMessage != nil }
            XCTAssertNil(model.errorMessage)
        }
        let messages = try XCTUnwrap(fixture.requests.last)
        XCTAssertEqual(messages.dropLast().compactMap { $0["content"] as? String }, (0..<6).flatMap { ["Question \($0)", "Answer \($0)"] })
        XCTAssertEqual((messages.last?["content"] as? [[String: String]])?.first?["text"], "Question 6")
        XCTAssertEqual(Set(fixture.conversations).count, 1, "one conversation throughout")
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 { if condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Owned conversation fixture did not settle")
        throw CancellationError()
    }
}

@MainActor private final class ConversationLifecycleFixture {
    let directory: URL
    var model: AppModel!
    var question = "", response = ""
    var requests: [[[String: Any]]] = []
    var conversations: [String] = []
    var stopCalls = 0
    private var audio: URL?
    private var clock: ContinuousClock.Instant = .now

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-conversation-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: services)
        model.usesWebInterface = true; model.modelReady = true
        model.preferences.keepHistory = false; model.preferences.autoPaste = false; model.preferences.copyToClipboard = false
    }
    func advance() { clock = clock.advanced(by: .seconds(1)) }
    func close() { model.shutdown(); if let audio { try? FileManager.default.removeItem(at: audio) }; try? FileManager.default.removeItem(at: directory) }
    private var services: VoicePipelineServices {
        .init(start: { [unowned self] first in
            let url = directory.appendingPathComponent("generated.wav")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000)!
            buffer.frameLength = 8_000; buffer.floatChannelData![0].initialize(repeating: 0, count: 8_000)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            audio = url; clock = clock.advanced(by: .milliseconds(500)); first()
        }, stop: { [unowned self] in
            stopCalls += 1
            return (try XCTUnwrap(audio), 0.5)
        }, cleanup: { [unowned self] in
            if let audio { try? FileManager.default.removeItem(at: audio) }; audio = nil
        }, transcribe: { [unowned self] _, _, _ in question }, apiKey: { _ in "fixture-only-key" },
        completeMessages: { [unowned self] _, _, _, _, messages in
            requests.append(messages); conversations.append(model.currentConversationID); return response
        }, now: { [unowned self] in clock })
    }
}
