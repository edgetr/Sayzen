import AVFoundation
import Foundation
import XCTest
@testable import Sayzen

/// Which overlay shows during a voice turn when old settings had both switched off. Injected capture, transcription
/// and completion; no window, microphone, provider or Keychain.
@MainActor final class RecordingSurfaceVisibilityTests: XCTestCase {
    func testWebVoiceKeepsItsSurfacesWithStoredFalseFlagsAndLeavesTheSettingsAlone() async throws {
        let fixture = try SurfaceVisibilityFixture(); defer { fixture.close() }
        let model = fixture.model!
        let originalSettings = try Data(contentsOf: fixture.settingsURL)
        model.toggleRecording(mode: .assistant)
        try await wait { model.phase == .listening }
        XCTAssertTrue(fixture.showsSpeaking); XCTAssertFalse(fixture.showsCommand)
        model.finishShortcut()
        try await wait { fixture.transcription != nil }
        XCTAssertFalse(fixture.showsSpeaking); XCTAssertTrue(fixture.showsCommand)
        fixture.finishTranscription("Owned generated request")
        try await wait { fixture.completion != nil }
        fixture.finishCompletion("Owned generated answer")
        try await wait { model.phase == .answer }
        XCTAssertTrue(fixture.showsCommand)
        XCTAssertEqual(try Data(contentsOf: fixture.settingsURL), originalSettings, "A voice turn must not rewrite legacy settings")
        // A follow-up records in the island itself.
        fixture.advance()
        model.toggleRecording(mode: .assistant, followUp: true)
        try await wait { model.phase == .listening }
        XCTAssertTrue(fixture.showsCommand); XCTAssertFalse(fixture.showsSpeaking)
        model.cancel()
        XCTAssertFalse(fixture.showsCommand); XCTAssertFalse(fixture.showsSpeaking)
    }

    func testRequiredDictationCleanupUsesTheSelectedModelEvenWithTheLegacySwitchOff() async throws {
        let fixture = try SurfaceVisibilityFixture(); defer { fixture.close() }
        let model = fixture.model!
        model.requiresDictationCleanup = true
        model.preferences.cleanUpText = false
        model.preferences.llmProvider = LLMProvider.openRouter.rawValue
        model.preferences.openRouterModel = "owned-cleanup-model"
        model.resolveFormatting = { _ in (true, "Owned cleanup rule") }
        model.toggleRecording(mode: .dictation)
        try await wait { model.phase == .listening }
        model.finishShortcut()
        try await wait { fixture.transcription != nil }
        fixture.finishTranscription("um generated unpunctuated speech")
        try await wait { fixture.completion != nil }
        XCTAssertTrue(fixture.showsSpeaking, "dictation keeps the pill while it is cleaned up")
        XCTAssertEqual(fixture.lastProvider, .openRouter)
        XCTAssertEqual(fixture.lastModel, "owned-cleanup-model")
        fixture.finishCompletion("Generated, punctuated speech.")
        try await wait { model.phase == .idle }
        XCTAssertEqual(model.transcript, "Generated, punctuated speech.")
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 { if condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Owned visibility lifecycle did not settle")
    }
}

@MainActor private final class SurfaceVisibilityFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-surface-visibility-\(UUID())", isDirectory: true)
    var settingsURL: URL { directory.appendingPathComponent("settings.json") }
    private(set) var model: AppModel!
    private(set) var transcription: CheckedContinuation<String, Error>?
    private(set) var completion: CheckedContinuation<String, Error>?
    private var audio: URL?
    private var clock: ContinuousClock.Instant = .now
    var lastProvider: LLMProvider?
    var lastModel = ""
    private var visibility: RecordingSurfaceVisibility { RecordingSurfaceVisibility(webInterface: model.usesWebInterface, nativePreferences: model.preferences) }
    var showsCommand: Bool {
        visibility.showsCommandResponse(mode: model.mode, phase: model.phase, modelPreparation: model.isModelPreparationOperation, recordingInIsland: model.recordingUsesCommandIsland)
    }
    var showsSpeaking: Bool { visibility.showsSpeaking(visualPhase: model.recordingVisualPhase, mode: model.mode, recordingInIsland: model.recordingUsesCommandIsland) }
    func advance() { clock = clock.advanced(by: .seconds(1)) }

    init() throws {
        var state = SavedState()
        state.preferences.showRecordingOverlay = false; state.preferences.showNotch = false
        state.preferences.autoPaste = false; state.preferences.copyToClipboard = false; state.preferences.keepHistory = false
        try LocalStore(directory: directory, credentials: .ephemeral()).saveState(state)
        model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: services)
        model.usesWebInterface = true
        model.modelReady = true
    }
    func finishTranscription(_ text: String) { let pending = transcription; transcription = nil; pending?.resume(returning: text) }
    func finishCompletion(_ text: String) { let pending = completion; completion = nil; pending?.resume(returning: text) }
    func close() {
        model?.shutdown()
        let pending = (transcription, completion); transcription = nil; completion = nil
        pending.0?.resume(throwing: CancellationError()); pending.1?.resume(throwing: CancellationError())
        try? FileManager.default.removeItem(at: directory)
    }

    private var services: VoicePipelineServices {
        .init(start: { [unowned self] firstPCM in
            let url = directory.appendingPathComponent("generated.wav")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000)!
            buffer.frameLength = 8000; buffer.floatChannelData![0].initialize(repeating: 0, count: 8000)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            audio = url; clock = clock.advanced(by: .milliseconds(500)); firstPCM()
        }, stop: { [unowned self] in
            guard let audio else { throw CaptureError.emptyRecording }
            return (audio, 0.5)
        }, cleanup: { [unowned self] in
            if let audio { try? FileManager.default.removeItem(at: audio) }; audio = nil
        }, transcribe: { [unowned self] _, _, _ in
            try await withCheckedThrowingContinuation { transcription = $0 }
        }, apiKey: { _ in "fixture-only-key" }, complete: { [unowned self] provider, _, model, _, _ in
            lastProvider = provider; lastModel = model
            return try await withCheckedThrowingContinuation { completion = $0 }
        }, now: { [unowned self] in clock })
    }
}
