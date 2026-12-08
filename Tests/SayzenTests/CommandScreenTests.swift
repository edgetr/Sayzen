import AVFoundation
import Foundation
import XCTest
@testable import Sayzen

/// Spoken commands see the screen: the picture goes with the first request, never through a tool or an approval.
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
    let question = "Does this work in your opinion?", response = "It works."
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

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-screen-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: services)
        model.usesWebInterface = true; model.modelReady = true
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
