import AVFoundation
import Foundation
import XCTest
@testable import Sayzen

/// One recording from shortcut to text, with the real AppModel and injected capture, transcription and completion.
@MainActor final class RecordingLifecycleTests: XCTestCase {
    func testPasswordFallbackIsConcealedAndSkippedByClipboardHistory() throws {
        let (model, directory) = try model(VoiceFixture())
        defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
        let history = ClipboardHistory(board: model.clipboard)
        model.placeDictationInstead("test secret", concealed: true)
        XCTAssertEqual(model.clipboard.string(forType: .string), "test secret")
        XCTAssertTrue(ClipboardHistory.isPrivate(model.clipboard.types ?? []))
        XCTAssertTrue(model.clipboard.types?.contains(.init("org.nspasteboard.TransientType")) == true)
        history.observe()
        XCTAssertTrue(history.entries.isEmpty)
        XCTAssertTrue(TextInputDetection.isSecure(.init(role: "AXTextField", subrole: "AXSecureTextField")))
        XCTAssertFalse(TextInputDetection.isSecure(.init(role: "AXTextField")))
    }

    func testFirstPCMAndTerminalEventsAreOnceAndStaleTurnsCannotReviveSession() {
        var state = RecordingSessionLifecycle()
        let first = UUID(), next = UUID()
        XCTAssertEqual(state.begin(turnID: first, mode: .dictation).filter { $0.name == "recording-state" }.count, 1)
        XCTAssertTrue(state.begin(turnID: first, mode: .dictation).isEmpty)
        XCTAssertTrue(state.receiveFirstPCM(turnID: next).isEmpty)
        XCTAssertEqual(state.receiveFirstPCM(turnID: first).count, 1)
        XCTAssertTrue(state.receiveFirstPCM(turnID: first).isEmpty)
        _ = state.stop(turnID: first)
        XCTAssertEqual(state.finish(turnID: first, outcome: .completed("Actual transcript")).first?.payload as? String, "Actual transcript")
        XCTAssertTrue(state.finish(turnID: first, outcome: .cancelled).isEmpty)
        _ = state.begin(turnID: next, mode: .assistant)
        XCTAssertTrue(state.finish(turnID: first, outcome: .error(code: "late", message: "must not escape")).isEmpty)
        // Each failure ends the session with one terminal event of its own.
        for outcome in [RecordingSessionLifecycle.Outcome.noSpeech, .tooShort, .error(code: "capture_start_failed", message: "device failed"), .discarded] {
            var failed = RecordingSessionLifecycle(); let turn = UUID()
            _ = failed.begin(turnID: turn, mode: .assistant)
            let events = failed.finish(turnID: turn, outcome: outcome)
            XCTAssertFalse(failed.active)
            XCTAssertEqual(events.filter { ["transcription-error", "transcription-no-speech", "command-hotkey-cancel"].contains($0.name) }.count, 1)
        }
    }

    /// A microphone still waking up (a Bluetooth headset changing profile) can deliver exact digital silence. That is
    /// recorded, but first audio waits for the first sample with any sound, however quiet.
    func testDigitalSilenceIsRecordedButFirstAudioWaitsForTheFirstSound() throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        func buffer(_ value: (Int) -> Float) throws -> AVAudioPCMBuffer {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800)); buffer.frameLength = 800
            for index in 0..<800 { buffer.floatChannelData![0][index] = value(index) }
            return buffer
        }
        let calls = PCMMarkerCounter()
        let sink = try PCMRecordingSink(sourceFormat: format, fileURL: directory.appendingPathComponent("silence.wav"), onFrame: { _ in },
                                        onLimit: {}, onFirstPCM: { calls.increment() })
        sink.append(try buffer { _ in 0 }); sink.append(try buffer { _ in 0 })
        XCTAssertEqual(calls.value, 0)
        let quiet = try buffer { $0.isMultiple(of: 2) ? 0.0002 : -0.0002 }
        sink.append(quiet); sink.append(quiet)
        XCTAssertEqual(try sink.finish(), 0.2, accuracy: 0.001, "the silence is written")
        XCTAssertEqual(calls.value, 1)
    }

    func testModelSetupNeverEntersTheVoiceLifecycleOrTakesTheGlobalKeys() async throws {
        let fixture = VoiceFixture(); fixture.prepareWaits = true
        let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
        var events: [RecordingSessionEvent] = []; model.onRecordingEvent = { events.append($0) }
        model.modelReady = false
        model.toggleRecording(mode: .dictation)
        XCTAssertTrue(model.isModelPreparationOperation)
        XCTAssertFalse(model.voiceSession.active)
        XCTAssertFalse(model.interceptsSessionKeys)
        model.finishShortcut(); model.cancelShortcutRecording(); model.replaceShortcutRecording(mode: .assistant)
        XCTAssertEqual(model.phase, .preparing, "Releasing, cancelling or replacing a capture cannot cancel model setup")
        XCTAssertTrue(events.isEmpty)
        model.cancel()
    }

    func testSpeakingWhileTheModelLoadsKeepsTheWordsAndTranscribesThemWhenReady() async throws {
        let fixture = VoiceFixture(); fixture.prepareHolds = true
        let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
        model.modelReady = false
        model.loadWhisperInBackground()
        try await wait { fixture.finishPreparation != nil }
        model.toggleRecording(mode: .dictation)
        XCTAssertFalse(model.isModelPreparationOperation, "the shortcut starts a real recording")
        try await wait { model.phase == .listening }
        model.finishShortcut()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(fixture.transcriptionCalls, 0, "nothing is transcribed before the model is ready")
        fixture.finishPreparation?()
        try await wait { model.phase == .idle }
        XCTAssertEqual(fixture.transcriptionCalls, 1)
    }

    func testCommandsCorrectAMisheardAgentNameBeforeTheRequest() async throws {
        let fixture = VoiceFixture(); fixture.transcription = "Ask codecs to fix the failing tests."
        let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
        try await record(model, .assistant) { !fixture.prompts.isEmpty }
        XCTAssertEqual(model.transcript, "Ask Codex to fix the failing tests.")
        XCTAssertFalse(fixture.prompts[0].contains("codecs"))
    }

    func testNoSpeechAndTooShortSettleIdleWithoutFailedHistory() async throws {
        for tooShort in [false, true] {
            let fixture = VoiceFixture(); fixture.tooShort = tooShort; fixture.noSpeech = !tooShort
            let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
            model.preferences.keepHistory = true
            try await record(model, .dictation) { model.phase == .idle }
            XCTAssertTrue(model.history.isEmpty)
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(model.voiceSession.terminal?["kind"] as? String, tooShort ? "too_short" : "no_speech")
        }
    }

    /// Formatting keeps the recording "processing" until the final completion, and a new recording meanwhile is
    /// refused without touching the one in flight.
    func testDictationFormattingStaysBusyAndBlocksANewRecordingUntilItsCompletion() async throws {
        let fixture = VoiceFixture(); fixture.completionWaits = true
        let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
        model.preferences.cleanUpText = true
        var events: [RecordingSessionEvent] = []; model.onRecordingEvent = { events.append($0) }
        try await record(model, .dictation) { model.phase == .thinking }
        XCTAssertEqual(model.recordingVisualPhase, "processing")
        let current = model.currentTurnID
        model.toggleRecording(mode: .dictation)
        XCTAssertEqual((events.last { $0.name == "recording-start-blocked" }?.payload as? [String: Any])?["reason"] as? String, "processing_in_progress")
        XCTAssertEqual(model.currentTurnID, current)
        XCTAssertFalse(events.contains { $0.name == "transcription-final" })
        fixture.finishCompletion?()
        try await wait { model.phase == .idle }
        XCTAssertEqual(events.filter { $0.name == "transcription-final" }.count, 1)
    }

    func testDictationWithNoTextBoxIsCopiedButIntoSayzensOwnWindowGoesToThePage() async throws {
        let fixture = VoiceFixture()
        let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
        model.preferences.autoPaste = true; model.preferences.cleanUpText = false
        XCTAssertNotEqual(model.clipboard.name, NSPasteboard.general.name, "Tests must not touch the user's clipboard")
        var events: [RecordingSessionEvent] = []; model.onRecordingEvent = { events.append($0) }
        try await record(model, .dictation) { model.phase == .idle }
        XCTAssertEqual(model.clipboard.string(forType: .string), model.transcript)
        XCTAssertEqual((events.first { $0.name == "text-copied" }?.payload as? [String: Any])?["reason"] as? String, "no_text_box")

        let pageFixture = VoiceFixture()
        let (page, other) = try self.model(pageFixture); defer { page.shutdown(); try? FileManager.default.removeItem(at: other) }
        page.preferences.autoPaste = true; page.preferences.cleanUpText = false
        var delivered: [String] = []; page.deliverDictationInApp = { delivered.append($0); return true }
        try await record(page, .dictation) { page.phase == .idle }
        XCTAssertEqual(delivered, [page.transcript])
        XCTAssertNil(page.clipboard.string(forType: .string))
        page.placeDictationInstead(page.transcript) // the page found no focused field and handed it back
        XCTAssertEqual(page.clipboard.string(forType: .string), page.transcript)
    }

    func testAssistantPasteWithNoTextBoxCopiesTheAnswerAndClosesTheIsland() async throws {
        let fixture = VoiceFixture()
        let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
        try await record(model, .assistant) { model.phase == .answer }
        let answer = model.answer
        model.pasteAnswer()
        XCTAssertEqual(model.clipboard.string(forType: .string), answer)
        XCTAssertEqual(model.phase, .idle)
    }

    /// A follow-up that is cancelled mid-transcription, or hears nothing, puts the previous answer back; the cancelled
    /// Whisper task's late result cannot replace it.
    func testAFollowUpCancelOrNoSpeechRestoresThePreviousAnswerAndFencesALateResult() async throws {
        for noSpeech in [false, true] {
            let fixture = VoiceFixture()
            let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
            try await record(model, .assistant) { model.phase == .answer }
            let previousTurn = model.currentTurnID, previousAnswer = model.answer
            XCTAssertTrue(model.offersCommandPaste)
            fixture.clock = fixture.clock.advanced(by: .milliseconds(100))
            fixture.noSpeech = noSpeech; fixture.transcriptionWaits = !noSpeech
            if noSpeech {
                try await record(model, .assistant, followUp: true) { model.phase == .answer }
            } else {
                try await record(model, .assistant, followUp: true) { fixture.finishTranscription != nil }
                model.cancelRecording()
                fixture.finishTranscription?("Late result from cancelled Whisper task")
                for _ in 0..<10 { await Task.yield() }
            }
            XCTAssertEqual(model.answer, previousAnswer)
            XCTAssertEqual(model.phase, .answer)
            XCTAssertNotEqual(model.currentTurnID, previousTurn, "restored content keeps a fresh operation generation")
            XCTAssertFalse(model.offersCommandPaste)
            XCTAssertFalse(model.voiceSession.active)
        }
    }

    func testAShortPressIsDiscardedByAgeAndFourHundredMillisecondsIsTranscribed() async throws {
        for (age, transcribed) in [(Duration.milliseconds(399), false), (.milliseconds(400), true)] {
            let fixture = VoiceFixture(); fixture.captureAge = age
            let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
            var events: [RecordingSessionEvent] = []; model.onRecordingEvent = { events.append($0) }
            try await record(model, .dictation) { model.phase == .idle }
            XCTAssertEqual(fixture.transcriptionCalls, transcribed ? 1 : 0)
            XCTAssertEqual(model.voiceSession.terminal?["kind"] as? String, transcribed ? "completed" : "too_short")
            XCTAssertEqual(events.filter { $0.shortPressSound != nil }.count, transcribed ? 0 : 1)
        }
    }

    func testASharedShortTapCancelsAndACrossModeDoubleTapAllocatesNoNewConversation() async throws {
        for persistent in ["persistent", "persistent_command"] {
            let fixture = VoiceFixture()
            let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
            var reducer = NativeHotkeyReducer()
            reducer.configure(["push_to_talk": ["primary_keycode": 63, "primary_is_modifier": true, "required_flags": 0],
                               persistent: ["primary_keycode": 63, "primary_is_modifier": true, "required_flags": 0, "activation": "double_tap_toggle"]])
            dispatch(reducer.handle(.init(kind: .flagsChanged, keycode: 63, flags: 0x800000, time: 0)).actions, model: model)
            try await wait { model.phase == .listening }
            let conversation = model.currentConversationID
            reducer.setSession(active: true, recording: model.voiceSession.capturing, enterToPaste: false, canStartHold: false)
            _ = reducer.handle(.init(kind: .flagsChanged, keycode: 63, flags: 0, time: 0.1))
            if persistent == "persistent" {
                // Same mode: the short tap is cancelled once the grace for a second tap runs out.
                let expired = reducer.handle(.init(kind: .tick, keycode: 0, flags: 0, time: 0.551)).actions
                XCTAssertEqual(expired, [.cancelRecording])
                dispatch(expired, model: model)
                XCTAssertEqual(model.voiceSession.terminal?["kind"] as? String, "cancelled")
            } else {
                let replaced = reducer.handle(.init(kind: .flagsChanged, keycode: 63, flags: 0x800000, time: 0.2)).actions
                XCTAssertEqual(replaced, [.replaceWithPersistent(.assistant)])
                dispatch(replaced, model: model)
                XCTAssertEqual(model.currentConversationID, conversation, "a rejected start cannot allocate the replacement conversation")
            }
            XCTAssertEqual(model.phase, .idle)
            XCTAssertEqual(fixture.stopCalls, 0); XCTAssertEqual(fixture.transcriptionCalls, 0)
        }
    }

    // MARK: Spoken "enter"

    func testSpokenEnterFinishesDictationOnceAndIsNotTyped() async throws {
        let fixture = VoiceFixture(); fixture.transcription = "Send the report to Ayşe, enter."
        let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
        model.preferences.cleanUpText = false
        model.toggleRecording(mode: .dictation); try await wait { model.phase == .listening }
        // A word that only contains it, or the word while the speaker is still talking, keeps recording.
        model.hear("Send the entertainment", speakerPaused: true)
        model.hear("Send the report to Ayşe, enter", speakerPaused: false)
        XCTAssertEqual(fixture.stopCalls, 0)
        XCTAssertEqual(model.liveTranscript, "Send the", "words show once two passes agree on them")
        model.hear("Send the report to Ayşe, enter.", speakerPaused: false)
        XCTAssertEqual(fixture.stopCalls, 1, "a second pass agrees: it finishes like letting go of the key")
        model.hear("Send the report to Ayşe, enter.", speakerPaused: true)
        model.finishShortcut() // the held key's later release
        try await wait { model.phase == .idle }
        XCTAssertEqual(fixture.stopCalls, 1, "Only one stop per recording")
        XCTAssertEqual(model.transcript, "Send the report to Ayşe.")
    }

    func testALookalikeOfEnterIsDroppedOnlyWhenItFinishedTheRecording() async throws {
        for (byVoice, written) in [(true, "Send the report to Ayşe."), (false, "Send the report to Ayşe. In there.")] {
            let fixture = VoiceFixture(); fixture.transcription = "Send the report to Ayşe. In there."
            let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
            model.preferences.cleanUpText = false
            model.toggleRecording(mode: .dictation); try await wait { model.phase == .listening }
            if byVoice {
                model.hear("Send the report to Ayşe. In there.", speakerPaused: true)
                XCTAssertEqual(fixture.stopCalls, 0, "a lookalike needs a second pass")
                model.hear("Send the report to Ayşe. In there.", speakerPaused: true)
            } else {
                model.finishShortcut()
            }
            try await wait { model.phase == .idle }
            XCTAssertEqual(model.transcript, written)
        }
    }

    func testSpokenEnterSendsTheCommandWithoutTheWord() async throws {
        let fixture = VoiceFixture(); fixture.transcription = "What time is it in Tokyo? Enter."
        let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
        model.toggleRecording(mode: .assistant); try await wait { model.phase == .listening }
        model.hear("What time is it in Tokyo? Enter.", speakerPaused: true)
        try await wait { model.phase == .answer }
        XCTAssertEqual(model.transcript, "What time is it in Tokyo?")
        XCTAssertFalse(fixture.prompts.contains { $0.localizedCaseInsensitiveContains("enter") })
    }

    func testSpokenEnterIsStrippedWhenThePreviewMissedItAndAloneIsNoSpeech() async throws {
        for (heard, written) in [("Fix the build enter", "Fix the build"), ("Enter.", nil)] as [(String, String?)] {
            let fixture = VoiceFixture(); fixture.transcription = heard
            let (model, directory) = try model(fixture); defer { model.shutdown(); try? FileManager.default.removeItem(at: directory) }
            model.preferences.cleanUpText = false; model.preferences.keepHistory = true
            try await record(model, .dictation) { model.phase == .idle }
            if let written { XCTAssertEqual(model.history.first?.text, written) }
            else { XCTAssertEqual(model.voiceSession.terminal?["kind"] as? String, "no_speech"); XCTAssertTrue(model.history.isEmpty) }
        }
    }

    private func model(_ fixture: VoiceFixture) throws -> (AppModel, URL) {
        let directory = try directory()
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: fixture.services)
        model.modelReady = true; model.preferences.autoPaste = false; model.preferences.copyToClipboard = false; model.preferences.keepHistory = false
        return (model, directory)
    }
    /// Presses the shortcut, waits for listening, lets go, and waits for `done`.
    private func record(_ model: AppModel, _ mode: VoiceMode, followUp: Bool = false, until done: () -> Bool) async throws {
        model.toggleRecording(mode: mode, followUp: followUp)
        try await wait { model.phase == .listening }
        model.finishShortcut()
        try await wait(done)
    }
    private func dispatch(_ actions: [NativeHotkeyAction], model: AppModel) {
        for action in actions {
            switch action {
            case .start(let mode, _): model.toggleRecording(mode: mode)
            case .cancelRecording: model.cancelShortcutRecording()
            case .replaceWithPersistent(let mode): model.replaceShortcutRecording(mode: mode)
            default: break
            }
        }
    }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-lifecycle-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Lifecycle did not settle")
    }
}

// MARK: The policies a start and a stop pass through

/// Too short to keep: a press under 400 ms from when the session was created, on the monotonic clock.
final class RecordingStopPolicyTests: XCTestCase {
    func testAPressUnderFourHundredMillisecondsIsDiscardedAndItsCueWaitsForTheNewerAnchor() {
        let origin = ContinuousClock.now
        XCTAssertTrue(RecordingStopPolicy.decision(sessionCreatedAt: origin, now: origin.advanced(by: .nanoseconds(399_999_999))).discardShortPress)
        XCTAssertFalse(RecordingStopPolicy.decision(sessionCreatedAt: origin, now: origin.advanced(by: .milliseconds(400))).discardShortPress)
        XCTAssertFalse(RecordingStopPolicy.decision(sessionCreatedAt: origin, now: origin, request: .matchingToken).discardShortPress, "a matching token has no threshold")
        XCTAssertEqual(RecordingStopPolicy.decision(sessionCreatedAt: origin.advanced(by: .milliseconds(20)), now: origin), .init(durationMilliseconds: 0, discardShortPress: true), "a clock that ran backwards counts as zero")
        XCTAssertEqual(RecordingStopPolicy.wholeMilliseconds(.seconds(Int64.max)), UInt64.max)
        let now = origin.advanced(by: .milliseconds(350))
        XCTAssertEqual(RecordingStopPolicy.shortDiscardDelayMilliseconds(recordingStartedAt: origin, surfaceShownAt: origin.advanced(by: .milliseconds(300)), now: now), 350)
        XCTAssertEqual(RecordingStopPolicy.shortDiscardDelayMilliseconds(recordingStartedAt: origin, surfaceShownAt: nil, now: now), 50)
        XCTAssertEqual(RecordingStopPolicy.shortDiscardDelayMilliseconds(recordingStartedAt: origin, surfaceShownAt: nil, now: origin.advanced(by: .seconds(2))), 0)
    }
}

/// Whether a new recording may start: visual, processing, teardown, then the completion debounce, in that order.
final class RecordingStartAdmissionTests: XCTestCase {
    func testRejectionsComeInPriorityOrder() {
        let now = ContinuousClock.Instant.now
        XCTAssertNil(RecordingStartAdmission.rejection(mode: .dictation, snapshot: .init(), now: now))
        var state = RecordingStartAdmission.Snapshot(speakingShownAt: now, phase: 5, tokenPresent: true, completedAt: now)
        XCTAssertEqual(RecordingStartAdmission.rejection(mode: .assistant, snapshot: state, now: now)?.reason, .visual)
        state.speakingShownAt = nil
        XCTAssertEqual(RecordingStartAdmission.rejection(mode: .assistant, snapshot: state, now: now)?.reason, .processing)
        XCTAssertEqual(RecordingStartAdmission.rejection(mode: .assistant, snapshot: state, now: now, interruptedPendingApproval: true)?.reason, .processing)
        state.phase = 0
        XCTAssertEqual(RecordingStartAdmission.rejection(mode: .assistant, snapshot: state, now: now)?.reason, .teardown)
        state.tokenPresent = false
        let debounce = RecordingStartAdmission.rejection(mode: .assistant, snapshot: state, now: now)
        XCTAssertEqual(debounce?.reason, .debounce)
        XCTAssertEqual(debounce?.remainingMilliseconds, 100)
        XCTAssertNil(RecordingStartAdmission.rejection(mode: .assistant, snapshot: state, now: now, interruptedPendingApproval: true), "interrupting an approval skips only the debounce")
        XCTAssertNil(RecordingStartAdmission.rejection(mode: .dictation, snapshot: state, now: now.advanced(by: .milliseconds(100))))
    }

    func testTheVisualClockIsFourHundredMillisecondsAndAnIncomingCommandSkipsOnlyItsOwnSurface() {
        let now = ContinuousClock.Instant.now
        let started = RecordingStartAdmission.Snapshot(recordingStartedAt: now)
        XCTAssertEqual(RecordingStartAdmission.rejection(mode: .assistant, snapshot: started, now: now.advanced(by: .milliseconds(399)))?.reason, .visual)
        XCTAssertNil(RecordingStartAdmission.rejection(mode: .assistant, snapshot: started, now: now.advanced(by: .milliseconds(400))))
        let shown = RecordingStartAdmission.Snapshot(recordingStartedAt: now.advanced(by: .seconds(-1)), commandShownAt: now)
        XCTAssertNil(RecordingStartAdmission.rejection(mode: .assistant, snapshot: shown, now: now))
        XCTAssertEqual(RecordingStartAdmission.rejection(mode: .dictation, snapshot: shown, now: now)?.reason, .visual)
        var sounds = InteractionSoundPolicy()
        let tokenBusy = RecordingStartAdmission.rejection(mode: .dictation, snapshot: .init(speakingShownAt: now, phase: 2, tokenPresent: true), now: now)!.event
        XCTAssertNil(sounds.cue(for: tokenBusy, enabled: true), "a rejection while a token is recording plays no blocked cue")
    }
}

@MainActor private final class VoiceFixture {
    var clock: ContinuousClock.Instant = .now
    var captureAge: Duration = .milliseconds(500)
    var noSpeech = false, tooShort = false, completionWaits = false, prepareWaits = false, prepareHolds = false, transcriptionWaits = false
    var finishCompletion: (() -> Void)?, finishPreparation: (() -> Void)?, finishTranscription: ((String) -> Void)?
    var stopCalls = 0, transcriptionCalls = 0
    var transcription = "A synthetic fixture question."
    var prompts: [String] = []
    private var file: URL?
    var services: VoicePipelineServices {
        .init(start: { [self] _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-generated-\(UUID()).wav")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000)!
            buffer.frameLength = 8000; buffer.floatChannelData![0].initialize(repeating: 0, count: 8000)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            file = url; clock = clock.advanced(by: captureAge)
        }, stop: { [self] in
            stopCalls += 1
            guard !tooShort, let file else { throw CaptureError.emptyRecording }
            self.file = nil; return (file, 0.5)
        }, cleanup: { [self] in
            if let file { try? FileManager.default.removeItem(at: file) }; file = nil
        }, transcribe: { [self] _, _, _ in
            transcriptionCalls += 1
            if noSpeech { throw ProviderError.emptyTranscription }
            if transcriptionWaits { return await withCheckedContinuation { continuation in finishTranscription = { text in continuation.resume(returning: text); self.finishTranscription = nil } } }
            return transcription
        }, apiKey: { _ in "fixture-only-key" }, complete: { [self] _, _, _, _, prompt in
            prompts.append(prompt)
            if completionWaits { await withCheckedContinuation { continuation in finishCompletion = { continuation.resume(); self.finishCompletion = nil } } }
            return "A synthetic fixture answer."
        }, prepare: { [self] _ in
            if prepareWaits { try await Task.sleep(for: .seconds(3600)) }
            if prepareHolds { await withCheckedContinuation { continuation in finishPreparation = { continuation.resume(); self.finishPreparation = nil } } }
        }, now: { [self] in clock })
    }
}

private final class PCMMarkerCounter: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private extension AppModel {
    /// A live pass that heard `text` from the start of the recording, one word every 0.4 s.
    func hear(_ text: String, speakerPaused: Bool) {
        let end = 0.4 * Double(text.split(whereSeparator: \.isWhitespace).count)
        receiveLivePreview(LivePreview(text: text, words: LiveWords.estimate(text, from: 0, to: end)), until: end, speakerPaused: speakerPaused)
    }
}
