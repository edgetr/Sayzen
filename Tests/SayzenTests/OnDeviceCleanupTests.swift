import AVFoundation
import XCTest
@testable import Sayzen

/// Dictation cleanup with Apple's on-device model: the pieces a long dictation goes in, the checks every reply passes,
/// and which engine a dictation uses with and without a key. The real model runs in OnDeviceCleanupEvalTests.
final class OnDeviceCleanupTests: XCTestCase {
    // MARK: Checks

    func testACleanedReplyPasses() {
        let heard = "so um I was thinking we could move the meeting to Thursday because Sarah is out on Wednesday"
        XCTAssertNil(OnDeviceCleanup.check(input: heard, output: "So, I was thinking we could move the meeting to Thursday because Sarah is out on Wednesday."))
        XCTAssertNil(OnDeviceCleanup.check(input: "there are three things first the pricing page second the emails and third the dashboard",
                                           output: "There are three things:\n1. The pricing page\n2. The emails\n3. The dashboard"))
        XCTAssertNil(OnDeviceCleanup.check(input: "update auth dot ts so it returns a four oh one", output: "Update `auth.ts` so it returns a 401."))
    }

    func testAnAnswerATranslationOrAnAddedSummaryFails() {
        XCTAssertEqual(OnDeviceCleanup.check(input: "what's the capital of Australia", output: "The capital of Australia is Canberra, a planned city."), "added")
        XCTAssertNotNil(OnDeviceCleanup.check(input: "translate this into Spanish I'll see you tomorrow at the station", output: "Te veo mañana en la estación."))
        let heard = "The other thing is the backups. We run backups on both clusters, which costs double what we budgeted."
        let summarized = "The other thing is the backups. We run backups on both clusters, which costs double what we budgeted.\n\n- Backups cost double the budget.\n- Turn off the old cluster."
        XCTAssertEqual(OnDeviceCleanup.check(input: heard, output: summarized), "added")
    }

    func testADroppedSentenceOrNameFails() {
        XCTAssertEqual(OnDeviceCleanup.check(input: "translate this into Spanish I'll see you tomorrow at the station",
                                             output: "I'll see you tomorrow at the station."), "shortened")
        XCTAssertEqual(OnDeviceCleanup.check(input: "hi Sarah thanks for the notes", output: "Hi,\n\nThanks for the notes."), "shortened")
    }

    func testChangedNumbersFailAndEquivalentFormsPass() {
        XCTAssertEqual(OnDeviceCleanup.check(input: "send fifteen dollars to the account ending in one two three four",
                                             output: "Send 50 dollars to the account ending in 9999."), "numbers")
        XCTAssertNil(OnDeviceCleanup.check(input: "send fifteen dollars to the account ending in one two three four",
                                           output: "Send 15 dollars to the account ending in 1234."))
        XCTAssertNil(OnDeviceCleanup.check(input: "the call is at three thirty and costs two hundred and five dollars",
                                           output: "The call is at 3:30 and costs $205."))
        XCTAssertEqual(OnDeviceCleanup.check(input: "we need twenty five chairs", output: "We need 52 chairs."), "numbers")
        XCTAssertNil(OnDeviceCleanup.check(input: "three things one the logo two the footer three the pricing table",
                                           output: "Three things:\n1. The logo\n2. The footer\n3. The pricing table"), "a list's numbering stands for the counting words")
    }

    func testALostOrAddedNoFails() {
        XCTAssertEqual(OnDeviceCleanup.check(input: "I do not approve the payment", output: "I do approve the payment."), "negation")
        XCTAssertEqual(OnDeviceCleanup.check(input: "I can't make it on Friday", output: "I can make it on Friday."), "negation")
        XCTAssertNil(OnDeviceCleanup.check(input: "I do not approve the payment", output: "I don't approve the payment."))
        XCTAssertNil(OnDeviceCleanup.check(input: "we cannot ship this week", output: "We can't ship this week."))
    }

    func testMarkersKeepTheirOrderAndCountAndStayBare() {
        XCTAssertEqual(OnDeviceCleanup.check(input: "send ⟦1⟧ to ⟦2⟧", output: "Send ⟦2⟧ to ⟦1⟧ ⟦1⟧."), "markers")
        XCTAssertEqual(OnDeviceCleanup.check(input: "send ⟦1⟧ to ⟦2⟧", output: "Send ⟦2⟧ to ⟦1⟧."), "markers")
        XCTAssertEqual(OnDeviceCleanup.check(input: "send ⟦1⟧ to ⟦2⟧", output: "Send ⟦1 keep: my email⟧ to ⟦2⟧."), "markers")
        XCTAssertNil(OnDeviceCleanup.check(input: "send ⟦1⟧ to ⟦2⟧", output: "Send ⟦1⟧ to ⟦2⟧."))
    }

    func testMarkersMustAllComeBackAndNoneBeInvented() {
        XCTAssertNil(OnDeviceCleanup.check(input: "send it to ⟦1⟧ by Friday", output: "Send it to ⟦1⟧ by Friday."))
        XCTAssertEqual(OnDeviceCleanup.check(input: "send it to ⟦1⟧ by Friday", output: "Send it to my email by Friday."), "markers")
        XCTAssertEqual(OnDeviceCleanup.check(input: "send it by Friday", output: "Send it to ⟦2⟧ by Friday."), "markers")
        XCTAssertEqual(OnDeviceCleanup.bareMarkers("use ⟦1:my email⟧ or ⟦2 keep: my phone⟧"), "use ⟦1⟧ or ⟦2⟧")
    }

    func testDictionaryWordsTheModelPutRightAreTheSpeakers() {
        XCTAssertNil(OnDeviceCleanup.check(input: "the wall plane build is green again", output: "The Volplane build is green again.", dictionary: ["Volplane"]))
    }

    // MARK: Tidying the reply

    func testAStatementLosesTheQuestionMarkTheModelGaveIt() {
        let heard = "I'll be there in ten minutes so start without me"
        XCTAssertEqual(OnDeviceCleanup.settleQuestionMarks("I'll be there in ten minutes, so start without me?", heard: heard),
                       "I'll be there in ten minutes, so start without me.")
        XCTAssertEqual(OnDeviceCleanup.settleQuestionMarks("Hey, are we still on? I can pick you up at seven?", heard: "hey are we still on I can pick you up at seven"),
                       "Hey, are we still on? I can pick you up at seven.")
        XCTAssertEqual(OnDeviceCleanup.settleQuestionMarks("First, can we move it? Sarah, can you come?", heard: "first can we move it Sarah can you come"),
                       "First, can we move it? Sarah, can you come?")
        XCTAssertEqual(OnDeviceCleanup.settleQuestionMarks("You're coming tonight?", heard: "You're coming tonight?"), "You're coming tonight?",
                       "a question mark the speech already had stays")
    }

    func testListsAreTidied() {
        XCTAssertEqual(OnDeviceCleanup.tidyLists("To do:\n- [ ] Call the bank.\n\n- Pick up the cleaning."), "To do:\n- [ ] Call the bank.\n- [ ] Pick up the cleaning.")
        XCTAssertEqual(OnDeviceCleanup.tidyLists("We met.\n\n- If anyone has questions, ask me."), "We met.\n\nIf anyone has questions, ask me.")
        XCTAssertEqual(OnDeviceCleanup.tidyLists("Two options:\n1. Ship"), "Two options:\n1. Ship")
    }

    func testTheReplyLosesWhatTheModelPutAroundIt() {
        XCTAssertEqual(OnDeviceCleanup.unwrap("<transcript>\nHello there.\n</transcript>"), "Hello there.")
        XCTAssertEqual(OnDeviceCleanup.unwrap("Here is the cleaned text:\nHello there."), "Hello there.")
        XCTAssertEqual(OnDeviceCleanup.unwrap("\"Hello there.\""), "Hello there.")
        XCTAssertEqual(OnDeviceCleanup.unwrap("- One  \n- Two  "), "- One\n- Two")
        XCTAssertEqual(OnDeviceCleanup.droppingLastBlock("A.\n\nB.\n\n- C\n- D"), "A.\n\nB.")
        XCTAssertNil(OnDeviceCleanup.droppingLastBlock("A."))
    }

    // MARK: Pieces

    func testLongSpeechIsCutBetweenSentencesAndMarkersStayWhole() {
        let text = "One two three. Four five six. Seven eight nine."
        let pieces = OnDeviceCleanup.split(text, maximumTokens: 7) { $0.split(separator: " ").count }
        XCTAssertEqual(pieces, ["One two three. Four five six.", "Seven eight nine."])
        let run = "send ⟦1⟧ and ⟦2⟧ to the team and then tell everyone about it today"
        let words = OnDeviceCleanup.split(run, maximumTokens: 4) { $0.split(separator: " ").count }
        XCTAssertEqual(words.joined(separator: " "), run)
        XCTAssertTrue(words.allSatisfy { $0.split(separator: " ").count <= 4 })
        XCTAssertEqual(OnDeviceCleanup.join(["We met.", "Then we left."]), "We met. Then we left.")
        XCTAssertEqual(OnDeviceCleanup.join(["Three things:\n1. A\n2. B", "Then we left."]), "Three things:\n1. A\n2. B\n\nThen we left.")
    }

    func testEachPieceGetsItsOwnRequestAndAFailedOneStaysAsHeard() async throws {
        let calls = Calls()
        let model = OnDeviceModel(availability: { .ready }, contextSize: { 4096 }, respond: { instructions, prompt, _ in
            await calls.add(prompt)
            if prompt.contains("capital") { return "The capital of Australia is Canberra, a city built for the purpose." }
            if prompt.contains("broken") { throw OnDeviceCleanup.TimeoutError() }
            return prompt.replacingOccurrences(of: "<transcript>\n", with: "").replacingOccurrences(of: "\n</transcript>", with: "").capitalized
        })
        let sentence = String(repeating: "we talked about the plan for the launch and the budget ", count: 12)
        let input = "\(sentence). what's the capital of Australia. \(sentence)."
        let outcome = try await OnDeviceCleanup.clean(input, instructions: "Clean.", model: model)
        let prompts = await calls.prompts
        XCTAssertGreaterThan(outcome.pieces, 1)
        XCTAssertGreaterThanOrEqual(prompts.count, outcome.pieces, "every piece is its own request")
        XCTAssertFalse(outcome.text.contains("Canberra"))
        XCTAssertTrue(outcome.text.contains("what's the capital of Australia"), "the piece the model answered stays as heard")
        XCTAssertEqual(outcome.fallbacks, 1)

        let failing = try await OnDeviceCleanup.clean("this one is broken", instructions: "Clean.", model: model)
        XCTAssertEqual(failing.text, "this one is broken")
        XCTAssertEqual(failing.reasons, ["error:timeout"])
    }

    func testABlockAddedAtTheEndIsDropped() async throws {
        let model = OnDeviceModel(availability: { .ready }, respond: { _, _, _ in
            "We run backups on both clusters, which costs double.\n\n- Backups cost double the budget."
        })
        let outcome = try await OnDeviceCleanup.clean("we run backups on both clusters which costs double", instructions: "Clean.", model: model)
        XCTAssertEqual(outcome.text, "We run backups on both clusters, which costs double.")
        XCTAssertEqual(outcome.fallbacks, 0)
    }

    func testInstructionsCarryTheLookTheDictionaryAndTheMarkers() {
        let text = OnDeviceCleanupPrompt.instructions(look: CleanupLook(style: "casual", category: .code, custom: "No emoji."),
                                                      vocabulary: [VocabularyEntry(spoken: "say zen", written: "Sayzen")],
                                                      snippets: [.init(trigger: "my email", content: "ege@example.com")])
        XCTAssertTrue(text.contains("<transcript>"))
        XCTAssertTrue(text.contains("coding tool"))
        XCTAssertTrue(text.contains("No emoji."))
        XCTAssertTrue(text.contains("Sayzen (heard as say zen)"))
        XCTAssertTrue(text.contains("⟦1⟧ stands for \"my email\""))
        XCTAssertFalse(text.contains("ege@example.com"), "the saved text never goes to the model")
        XCTAssertTrue(OnDeviceCleanupPrompt.instructions(look: CleanupLook(category: .notes, markdown: true)).contains("- [ ] "))
    }

    // MARK: Which engine a dictation uses

    @MainActor func testOnDeviceCleanupNeedsNoKey() async throws {
        let fixture = CleanupFixture(transcription: "hey are we still on for tonight", key: "")
        let (delivered, systems, requests) = try await dictate(fixture, onDevice: .ready, reply: "Hey, are we still on for tonight?")
        XCTAssertEqual(delivered, ["Hey, are we still on for tonight?"])
        XCTAssertTrue(systems.isEmpty, "the provider is never asked")
        XCTAssertEqual(requests.count, 1)
    }

    @MainActor func testWithoutTheMacsModelTheProviderOrTheLocalRulesClean() async throws {
        let keyed = CleanupFixture(transcription: "hey are we still on for tonight", key: "fixture-only-key")
        let (provider, systems, requests) = try await dictate(keyed, onDevice: .unavailable("not_enabled"), reply: "unused")
        XCTAssertEqual(provider, ["Provider reply."])
        XCTAssertEqual(systems.count, 1); XCTAssertTrue(requests.isEmpty)

        let keyless = CleanupFixture(transcription: "hey are we still on for tonight", key: "")
        let (local, none, _) = try await dictate(keyless, onDevice: .unavailable("not_enabled"), reply: "unused")
        XCTAssertEqual(local, ["hey are we still on for tonight"], "no key and no model: Whisper's words, no error")
        XCTAssertTrue(none.isEmpty)
    }

    @MainActor func testChoosingTheProviderKeepsTodaysBehaviour() async throws {
        let fixture = CleanupFixture(transcription: "hey are we still on for tonight", key: "fixture-only-key")
        let (delivered, systems, requests) = try await dictate(fixture, onDevice: .ready, reply: "unused", engine: "provider")
        XCTAssertEqual(delivered, ["Provider reply."])
        XCTAssertEqual(systems.count, 1); XCTAssertTrue(requests.isEmpty)
    }

    @MainActor func testSettingsReportAndSaveTheEngine() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-cleanup-engine-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        defer { model.shutdown() }
        model.onDeviceModel = .unavailable("not_enabled")
        let backend = AppBackend(model: model)
        let current = try await backend.invoke("sayzen_get_provider_settings", [:])
        let settings = try XCTUnwrap(current as? [String: Any])
        XCTAssertEqual(settings["cleanup_engine"] as? String, "on_device")
        let onDevice = try XCTUnwrap(settings["on_device"] as? [String: Any])
        XCTAssertEqual(onDevice["available"] as? Bool, false)
        XCTAssertEqual(onDevice["reason"] as? String, "not_enabled")

        let reply = try await backend.invoke("sayzen_save_provider_settings", ["settings": ["cleanup_engine": "provider"]])
        let saved = try XCTUnwrap(reply as? [String: Any])
        XCTAssertEqual(saved["cleanup_engine"] as? String, "provider")
        XCTAssertEqual(model.preferences.cleanupEngine, "provider")
        do {
            _ = try await backend.invoke("sayzen_save_provider_settings", ["settings": ["cleanup_engine": "cloud"]])
            XCTFail("an unknown engine is refused")
        } catch let error as LocalCommandError { XCTAssertEqual(error.code, "invalid_cleanup_engine") }
        XCTAssertEqual(model.preferences.cleanupEngine, "provider")
    }

    /// Dictates the fixture's words and returns what reached the text box, the provider's system prompts, and the
    /// on-device requests.
    @MainActor private func dictate(_ fixture: CleanupFixture, onDevice: OnDeviceAvailability, reply: String, engine: String? = nil) async throws -> ([String], [String], [String]) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-on-device-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: fixture.services)
        defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
        let calls = Calls()
        model.onDeviceModel = OnDeviceModel(availability: { onDevice }, respond: { _, prompt, _ in await calls.add(prompt); return reply })
        model.modelReady = true; model.requiresDictationCleanup = true
        model.preferences.autoPaste = true; model.preferences.keepHistory = true; model.preferences.cleanupEngine = engine
        model.resolveFormatting = { _ in (true, "Clean up.") }
        model.resolveFormattingStyle = { _ in "formal" }
        var delivered: [String] = []; model.deliverDictationInApp = { delivered.append($0); return true }
        model.toggleRecording(mode: .dictation); try await wait { model.phase == .listening }
        model.finishShortcut(); try await wait { model.phase == .idle && !delivered.isEmpty }
        XCTAssertNil(model.errorMessage)
        return (delivered, fixture.systems, await calls.prompts)
    }

    @MainActor private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<400 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Dictation did not settle")
    }
}

private actor Calls {
    var prompts: [String] = []
    func add(_ prompt: String) { prompts.append(prompt) }
}

@MainActor private final class CleanupFixture {
    let transcription: String, key: String
    var systems: [String] = []
    private var file: URL?
    private var clock: ContinuousClock.Instant = .now
    init(transcription: String, key: String) { self.transcription = transcription; self.key = key }
    var services: VoicePipelineServices {
        .init(start: { [self] _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-on-device-\(UUID()).wav")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000)!
            buffer.frameLength = 8000; buffer.floatChannelData![0].initialize(repeating: 0, count: 8000)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            file = url; clock = clock.advanced(by: .milliseconds(500))
        }, stop: { [self] in
            guard let file else { throw CaptureError.emptyRecording }
            self.file = nil; return (file, 0.5)
        }, cleanup: { [self] in
            if let file { try? FileManager.default.removeItem(at: file) }; file = nil
        }, transcribe: { [self] _, _, _ in transcription }, apiKey: { [self] _ in key },
        complete: { [self] _, _, _, system, _ in systems.append(system); return "Provider reply." },
        prepare: { _ in }, now: { [self] in clock })
    }
}
