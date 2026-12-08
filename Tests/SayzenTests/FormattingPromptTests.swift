import AVFoundation
import Foundation
import XCTest
@testable import Sayzen

/// The cleanup prompt's layout per kind of place (FormattingPrompt), and that a laid-out reply reaches the text box
/// and History with its line breaks.
@MainActor final class FormattingPromptTests: XCTestCase {
    private func prompt(_ category: FormattingCategory?, style: String = "formal", markdown: Bool = false, custom: String = "") -> String {
        FormattingRules.prompt(for: .init(mode: "ai", style: style, customPrompt: custom, category: category, markdown: markdown))
    }

    func testEveryKindGetsItsLayoutAndTheStyleSetsOnlyTheTone() {
        for category in [nil] + FormattingCategory.allCases.map(Optional.some) {
            let layout = FormattingPrompt.layout(category, markdown: false)
            for style in ["formal", "casual", "lowercase"] {
                let text = prompt(category, style: style)
                XCTAssertTrue(text.contains(layout) && text.contains(FormattingPrompt.styleInstruction(style)), "\(String(describing: category)) \(style)")
            }
            XCTAssertEqual(layout.components(separatedBy: "<said>").count, layout.components(separatedBy: "</written>").count, "examples are complete pairs")
        }
        XCTAssertEqual(prompt(.code, style: "casual").replacingOccurrences(of: FormattingPrompt.styleInstruction("casual"), with: ""),
                       prompt(.code, style: "formal").replacingOccurrences(of: FormattingPrompt.styleInstruction("formal"), with: ""))
        XCTAssertTrue(prompt(.email, custom: "Sign as Ege.").hasSuffix("\nSign as Ege."))
        // Code and notes list parallel instructions; email, messages and everywhere list only clear enumerations.
        XCTAssertTrue(prompt(.code).contains(FormattingPrompt.listWhenever) && prompt(.notes).contains(FormattingPrompt.listWhenever))
        for category: FormattingCategory? in [.email, .messages, nil] { XCTAssertFalse(prompt(category).contains(FormattingPrompt.listWhenever)) }
    }

    /// Which notes app takes Markdown is a fact about the app, read from the catalog, websites included.
    func testNotesUseMarkdownOnlyWhereTheAppTakesIt() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-formatting-prompt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false))
        XCTAssertTrue(backend.resolvedFormatting(appBundleID: "md.obsidian").prompt.contains("- [ ] "))
        XCTAssertTrue(backend.resolvedFormatting(appBundleID: "com.apple.Safari", websiteHost: "www.notion.so", websitePath: "/page").prompt.contains("- [ ] "))
        let notes = backend.resolvedFormatting(appBundleID: "com.apple.Notes").prompt
        XCTAssertTrue(notes.contains(FormattingCategory.notes.instruction))
        XCTAssertFalse(notes.contains("- [ ]"))
    }

    func testMarkersAndDictionaryPassesKeepAListsLines() {
        let vocabulary = [VocabularyEntry(spoken: "wall plane", written: "Volplane")]
        let prepared = TextRules.prepare("first send the report to my email second book the room", vocabulary: [],
                                         snippets: [SnippetEntry(trigger: "my email", content: "ada.yilmaz@example.com")])
        let system = DictationVocabulary.cleanupSystem(prompt(.code), vocabulary: vocabulary, snippets: prepared.offered)
        XCTAssertTrue(system.hasPrefix(prompt(.code) + "\n\n"), "the layout is sent first, the Dictionary and snippets after it")
        XCTAssertEqual(TextRules.finish("1. Send the report to ⟦1⟧.\n2. Book the room.", prepared: prepared, vocabulary: []),
                       "1. Send the report to ada.yilmaz@example.com.\n2. Book the room.")
        // Spelled letters and Dictionary words run around the reply; they must not join or reflow its lines.
        let reply = "Update the settings screen:\n- It should save on blur.\n- Use the letter V for the icon.\n\nAfter that, run the tests."
        XCTAssertEqual(TextRules.finish(reply, prepared: TextRules.prepare("update the settings screen", vocabulary: vocabulary, snippets: []), vocabulary: vocabulary), reply)
        XCTAssertEqual(DictationCleanupPolicy.resolve(preferences: Preferences(), formatting: (true, prompt(.code)), style: "lowercase", required: true)
            .postprocess("Steps:\n- One\n- Two"), "steps:\n- one\n- two")
    }

    // MARK: End to end, with a fixture model

    func testAListReplyIsInsertedAndKeptInHistoryWithItsNewlines() async throws {
        let reply = "Update the settings screen:\n- It should save when the field loses focus.\n- It should send errors to ⟦1⟧.\n\nAfter that, run the tests."
        let fixture = Fixture(transcription: "update the settings screen it should save when the field loses focus it should send errors to my email after that run the tests", reply: reply)
        let (delivered, history) = try await dictate(fixture, formatting: (true, prompt(.code)), snippets: [SnippetEntry(trigger: "my email", content: "ada.yilmaz@example.com")])
        let expected = "Update the settings screen:\n- It should save when the field loses focus.\n- It should send errors to ada.yilmaz@example.com.\n\nAfter that, run the tests."
        XCTAssertEqual(delivered, [expected])
        XCTAssertEqual(history, expected)
        XCTAssertEqual(fixture.systems.count, 1)
        XCTAssertTrue(fixture.systems[0].hasPrefix(prompt(.code) + "\n\n"), "the kind's layout is what the cleanup is sent")
        XCTAssertTrue(fixture.prompts[0].contains("⟦1:my email⟧"))
    }

    func testAsSpokenNeverCallsTheModel() async throws {
        let fixture = Fixture(transcription: "first fix the login second run the tests", reply: "1. Fix the login.\n2. Run the tests.")
        let (_, history) = try await dictate(fixture, formatting: (false, ""))
        XCTAssertTrue(fixture.systems.isEmpty)
        XCTAssertEqual(history, "first fix the login second run the tests")
    }

    /// Dictates the fixture's transcription with the given rule and returns what reached the text box and History.
    private func dictate(_ fixture: Fixture, formatting: (useAI: Bool, prompt: String), snippets: [SnippetEntry] = []) async throws -> ([String], String?) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-formatting-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: fixture.services)
        defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
        model.modelReady = true; model.requiresDictationCleanup = true; model.snippets = snippets
        model.preferences.autoPaste = true; model.preferences.copyToClipboard = false; model.preferences.keepHistory = true
        model.resolveFormatting = { _ in formatting }
        model.resolveFormattingStyle = { _ in "formal" }
        var delivered: [String] = []; model.deliverDictationInApp = { delivered.append($0); return true }
        model.toggleRecording(mode: .dictation); try await wait { model.phase == .listening }
        model.finishShortcut(); try await wait { model.phase == .idle && !delivered.isEmpty && !model.history.isEmpty }
        return (delivered, model.history.first?.text)
    }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<400 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Dictation did not settle")
    }
}

@MainActor private final class Fixture {
    let transcription: String, reply: String
    var systems: [String] = [], prompts: [String] = []
    private var file: URL?
    private var clock: ContinuousClock.Instant = .now
    init(transcription: String, reply: String) { self.transcription = transcription; self.reply = reply }
    var services: VoicePipelineServices {
        .init(start: { [self] _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-formatting-\(UUID()).wav")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000)!
            buffer.frameLength = 8000; buffer.floatChannelData![0].initialize(repeating: 0, count: 8000)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            file = url; clock = clock.advanced(by: .milliseconds(500)) // half a second: not a short press
        }, stop: { [self] in
            guard let file else { throw CaptureError.emptyRecording }
            self.file = nil; return (file, 0.5)
        }, cleanup: { [self] in
            if let file { try? FileManager.default.removeItem(at: file) }; file = nil
        }, transcribe: { [self] _, _, _ in transcription }, apiKey: { _ in "fixture-only-key" },
        complete: { [self] _, _, _, system, prompt in systems.append(system); prompts.append(prompt); return reply },
        prepare: { _ in }, now: { [self] in clock })
    }
}
