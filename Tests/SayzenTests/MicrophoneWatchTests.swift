import AVFoundation
import Foundation
import XCTest
@testable import Sayzen

/// Microphone problems a recording can't show by itself, and the 10-minute limit's notices: what `MicrophoneWatch`
/// decides, what the real AppModel does with an injected capture, and which notification each event becomes.
@MainActor final class MicrophoneWatchTests: XCTestCase {
    private let builtIn = OpenedMicrophone(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", transport: .builtIn, sampleRate: 48_000)
    private let headset = OpenedMicrophone(uid: "AA-BB-CC:input", name: "Fixture Headset", transport: .bluetooth, sampleRate: 16_000)

    // MARK: The watch

    func testTheLidAndACallQualityHeadsetAreToldOnceEach() throws {
        var closed = true
        let suite = "com.sayzen.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        let watch = MicrophoneWatch(lidClosed: { closed }, defaults: defaults)
        XCTAssertEqual(watch.opened(builtIn).map(\.name), ["microphone-lid-closed"])
        closed = false
        XCTAssertTrue(watch.opened(builtIn).isEmpty, "an open lid says nothing")
        XCTAssertTrue(watch.opened(nil).isEmpty)

        let first = watch.opened(headset)
        XCTAssertEqual(first.map(\.name), ["microphone-bluetooth-quality"])
        XCTAssertEqual((first.first?.payload as? [String: Any])?["name"] as? String, "Fixture Headset")
        XCTAssertTrue(watch.opened(headset).isEmpty, "the same headset is told about once")
        XCTAssertTrue(MicrophoneWatch(lidClosed: { false }, defaults: defaults).opened(headset).isEmpty, "and not again after a relaunch")
        var other = headset; other.uid = "DD-EE-FF:input"
        XCTAssertEqual(watch.opened(other).count, 1, "another headset is")
        var wideband = headset; wideband.uid = "11-22:input"; wideband.sampleRate = 48_000
        XCTAssertTrue(watch.opened(wideband).isEmpty, "a headset recording above call quality is fine")
    }

    func testSilenceIsTheMicrophoneOnlyWhenNothingButZerosCameForASecond() {
        var closed = false
        let watch = MicrophoneWatch(lidClosed: { closed }, defaults: nil)
        _ = watch.opened(builtIn)
        XCTAssertNil(watch.silenceReason(heardSound: true, duration: 5), "quiet sound is an ordinary no-speech")
        XCTAssertNil(watch.silenceReason(heardSound: false, duration: 0.6), "a short silent start may be the input waking up")
        XCTAssertEqual(watch.silenceReason(heardSound: false, duration: 2), "silent_input")
        closed = true
        XCTAssertEqual(watch.silenceReason(heardSound: false, duration: 2), "lid_closed")
        _ = watch.opened(headset)
        XCTAssertEqual(watch.silenceReason(heardSound: false, duration: 2), "silent_input", "the lid matters only for the built-in microphone")
    }

    func testAStalledInputIsReportedOnceAndAnEndedRecordingStopsTheWatch() async {
        let sleeps = ControlledSleep()
        let watch = MicrophoneWatch(lidClosed: { false }, sleep: sleeps.sleep, defaults: nil)
        var gap: TimeInterval? = 0.02, lost = 0
        watch.watchForStalls(gap: { gap }, lost: { lost += 1 })
        await sleeps.resumeNext(); await sleeps.resumeNext()
        XCTAssertEqual(lost, 0)
        gap = MicrophoneWatch.stallSeconds + 0.1
        await sleeps.resumeNext()
        XCTAssertEqual(lost, 1)
        await drain()
        XCTAssertEqual(sleeps.pendingCount, 0, "it stops after reporting")

        watch.watchForStalls(gap: { gap }, lost: { lost += 1 })
        await settle { sleeps.pendingCount == 1 }
        watch.recordingEnded()
        await drain()
        XCTAssertEqual(lost, 1, "an ended recording is never reported")
    }

    func testTheLastBufferIsTimedFromEachCallback() {
        let clock = LockedTime(); clock.value = 100
        let signal = CaptureInputCallbackSignal(now: { clock.value }, notify: {})
        XCTAssertNil(signal.secondsSinceLast)
        signal.receive()
        clock.value = 100.5
        XCTAssertEqual(signal.secondsSinceLast ?? -1, 0.5, accuracy: 0.0001)
        signal.receive()
        XCTAssertEqual(signal.secondsSinceLast ?? -1, 0, accuracy: 0.0001)
    }

    // MARK: The real model with an injected capture

    func testAMicrophoneThatStopsPartwayEndsTheRecordingAndKeepsWhatWasHeard() async throws {
        let fixture = try WatchModelFixture(); defer { fixture.close() }
        fixture.transcription = "Words before the drop."
        let model = fixture.model!
        model.toggleRecording(mode: .dictation)
        await settle { model.phase == .listening && fixture.watchSleeps.pendingCount == 1 }
        fixture.now = fixture.now.advanced(by: .seconds(3))
        await fixture.watchSleeps.resumeNext()
        XCTAssertFalse(fixture.events.contains("microphone-disconnected"), "a live input is left alone")
        fixture.gap = 2
        await fixture.watchSleeps.resumeNext()
        await settle { fixture.events.contains("transcription-final") }
        XCTAssertEqual(fixture.events.filter { $0 == "microphone-disconnected" }.count, 1)
        XCTAssertLessThan(try XCTUnwrap(fixture.events.firstIndex(of: "microphone-disconnected")), try XCTUnwrap(fixture.events.firstIndex(of: "transcription-final")))
        XCTAssertEqual(fixture.transcriptionCalls, 1, "what was heard before the drop is transcribed")
        XCTAssertEqual(model.lastDictation, "Words before the drop.")
    }

    func testASilentRecordingSaysWhyAndTheLidIsToldAtOnce() async throws {
        for (lid, sound, expected) in [(true, false, "lid_closed"), (false, false, "silent_input"), (false, true, "backend_empty_final")] {
            let fixture = try WatchModelFixture(); defer { fixture.close() }
            fixture.lidClosed = lid; fixture.heardSound = sound; fixture.heardSpeech = false
            let model = fixture.model!
            model.toggleRecording(mode: .dictation)
            await settle { model.phase == .listening }
            await drain()
            XCTAssertEqual(fixture.events.contains("microphone-lid-closed"), lid)
            fixture.now = fixture.now.advanced(by: .seconds(3))
            model.finishShortcut()
            await settle { fixture.reasons.count == 1 }
            XCTAssertEqual(fixture.reasons, [expected])
            XCTAssertEqual(fixture.transcriptionCalls, 0, "silence isn't transcribed")
            let notice = ToastNotice.recording(event: "transcription-no-speech", payload: ["reason": expected], mode: .dictation)
            XCTAssertEqual(notice?.kind, ["lid_closed": "microphone_lid_closed", "silent_input": "microphone_silent", "backend_empty_final": "no_speech"][expected])
        }
    }

    /// Core Audio can call back before the capture has stored its device: the microphone is described once startup
    /// has finished, so the lid (or a headset) is still told.
    func testTheMicrophoneIsDescribedAfterStartupEvenWhenTheFirstCallbackCameEarlier() async throws {
        let fixture = try WatchModelFixture(); defer { fixture.close() }
        fixture.lidClosed = true; fixture.startupYields = 40
        let model = fixture.model!
        model.toggleRecording(mode: .dictation)
        await settle { model.phase == .listening }
        await drain()
        XCTAssertEqual(fixture.describedWhileStarting, 0, "nothing was described before startup finished")
        XCTAssertEqual(fixture.events.filter { $0 == "microphone-lid-closed" }.count, 1)
    }

    // MARK: Notifications

    func testMicrophoneProblemsAreToldForDictationAndCommands() {
        for mode in [VoiceMode.dictation, .assistant] {
            XCTAssertEqual(ToastNotice.recording(event: "microphone-disconnected", payload: ["mode": "dictation"], mode: mode)?.kind, "microphone_disconnected")
            XCTAssertEqual(ToastNotice.recording(event: "microphone-lid-closed", payload: [:], mode: mode)?.kind, "microphone_lid_closed")
            XCTAssertEqual(ToastNotice.recording(event: "transcription-no-speech", payload: ["reason": "silent_input"], mode: mode)?.kind, "microphone_silent")
            let headset = ToastNotice.recording(event: "microphone-bluetooth-quality", payload: ["name": "Fixture Headset", "sample_rate": 16_000], mode: mode)
            XCTAssertEqual(headset?.kind, "microphone_bluetooth")
            XCTAssertEqual(headset?.data["name"] as? String, "Fixture Headset")
            XCTAssertEqual(headset?.actions, ["open_settings", "dismiss"])
        }
        XCTAssertNil(ToastNotice.recording(event: "transcription-no-speech", payload: ["reason": "backend_empty_final"], mode: .assistant),
                     "an ordinary no-speech in Commands stays in the island")
    }

    func testTheLimitIsAnnouncedAheadAndItsOutcomeReplacesTheOrdinaryNotice() throws {
        let warning = try XCTUnwrap(ToastNotice.recording(event: "recording-duration-warning",
            payload: ["token": "t", "limit_ms": 600_000, "elapsed_ms": 540_000, "auto_stop_ms": 595_000], mode: .dictation))
        XCTAssertEqual(warning.kind, "recording_limit_soon")
        XCTAssertEqual(warning.data["minutes"] as? String, "10")
        XCTAssertEqual(ToastNotice.recording(event: "recording-duration-warning", payload: ["limit_ms": 600_000], mode: .assistant)?.kind, "recording_limit_soon")

        func reached(_ outcome: String, pasted: Bool = false, mode: VoiceMode = .dictation) -> ToastNotice? {
            ToastNotice.recording(event: "recording-duration-limit-reached", payload: ["limit_ms": 600_000, "outcome": outcome, "pasted": pasted], mode: mode)
        }
        XCTAssertEqual(reached("success", pasted: true)?.kind, "recording_limit_typed")
        XCTAssertEqual(reached("success")?.kind, "recording_limit_copied")
        XCTAssertEqual(reached("success")?.id, "copied", "it replaces the Copied notice")
        let saved = try XCTUnwrap(reached("failed_audio_saved"))
        XCTAssertEqual(saved.kind, "recording_limit_saved")
        XCTAssertEqual(saved.actions, ["open_history", "dismiss"])
        XCTAssertEqual(reached("failed_no_history")?.kind, "recording_limit_failed")
        XCTAssertEqual(reached("no_speech")?.kind, "recording_limit_no_speech")
        for outcome in ["failed_audio_saved", "failed_no_history", "no_speech"] { XCTAssertEqual(reached(outcome)?.id, ToastNotice.outcomeID) }
        XCTAssertEqual(ToastNotice.recording(event: "transcription-no-speech", payload: [:], mode: .dictation)?.id, ToastNotice.outcomeID)
        XCTAssertEqual(ToastNotice.recording(event: "transcription-error", payload: ["code": "sayzen_error", "message": "x"], mode: .dictation)?.id, ToastNotice.outcomeID)
        XCTAssertNil(reached("success", mode: .assistant), "Commands show their answer in the island")
        XCTAssertNil(reached("unknown"))
    }

    func testEveryNoticeKindAndActionHasWords() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let strings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("i18n/en/overlay.json"))) as? [String: Any])
        let toast = try XCTUnwrap(strings["toast"] as? [String: String])
        for kind in ["microphone_disconnected", "microphone_lid_closed", "microphone_silent", "microphone_bluetooth", "recording_limit_soon",
                     "recording_limit_typed", "recording_limit_copied", "recording_limit_saved", "recording_limit_failed", "recording_limit_no_speech"] {
            XCTAssertNotNil(toast["\(kind)_title"], kind); XCTAssertNotNil(toast["\(kind)_body"], kind)
        }
        XCTAssertNotNil(toast["open_history"])
    }

    func testTheLimitSaysWhenTheRecordingHadNoSpeech() {
        let policy = RecordingDurationPolicy(sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let turn = UUID()
        policy.begin(turnID: turn, onWarning: { _ in }, onAutoStop: { _ in })
        policy.reachedLimit(turnID: turn)
        let event = policy.finish(turnID: turn, result: .failure(audioSaved: false, noSpeech: true))
        XCTAssertEqual((event?.payload as? [String: Any])?["outcome"] as? String, "no_speech")
    }

    private func settle(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<2_000 { if predicate() { return }; await Task.yield() }
        XCTFail("Did not settle", file: file, line: line)
    }
    private func drain() async { for _ in 0..<60 { await Task.yield() } }
}

/// The real AppModel with a capture that starts at once, from generated audio, and a microphone the test describes.
@MainActor private final class WatchModelFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-microphone-watch-\(UUID())")
    let watchSleeps = ControlledSleep()
    let startupSleeps = ControlledSleep()
    var now: ContinuousClock.Instant = .now
    var gap: TimeInterval? = 0.02
    var lidClosed = false, heardSound = true, heardSpeech = true
    var microphone = OpenedMicrophone(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", transport: .builtIn, sampleRate: 48_000)
    var transcription = "A synthetic fixture dictation."
    var transcriptionCalls = 0
    /// Startup keeps going this many turns after its first callback, as Core Audio's can; the device is unknown until it ends.
    var startupYields = 0
    private var starting = false
    var describedWhileStarting = 0
    var events: [String] = []
    var reasons: [String] = []
    private var file: URL?
    private(set) var model: AppModel!

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var services = VoicePipelineServices(start: { _ in XCTFail("The raw capture seam owns startup") },
            stop: { [unowned self] in
                guard let file else { throw CaptureError.emptyRecording }
                self.file = nil; return (file, 2)
            }, cleanup: { [unowned self] in if let file { try? FileManager.default.removeItem(at: file) }; file = nil },
            transcribe: { [unowned self] _, _, _ in transcriptionCalls += 1; return transcription })
        services.startCapture = { [unowned self] pending, input, first in
            let url = directory.appendingPathComponent("generated-\(UUID()).wav")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000)!
            buffer.frameLength = 8000; buffer.floatChannelData![0].initialize(repeating: 0, count: 8000)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            file = url
            starting = true
            pending(); input(); first()
            for _ in 0..<startupYields { await Task.yield() }
            starting = false
        }
        services.heardSpeech = { [unowned self] in heardSpeech }
        services.heardSound = { [unowned self] in heardSound }
        services.microphone = { [unowned self] in
            if starting { describedWhileStarting += 1; return nil }
            return microphone
        }
        services.secondsSinceLastBuffer = { [unowned self] in gap }
        services.lidClosed = { [unowned self] in lidClosed }
        services.microphoneWatchSleep = watchSleeps.sleep
        services.captureStartupSleep = startupSleeps.sleep
        services.now = { [unowned self] in now }
        model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: services)
        model.modelReady = true
        model.preferences.cleanUpText = false; model.preferences.autoPaste = false
        model.preferences.copyToClipboard = false; model.preferences.keepHistory = false
        model.onRecordingEvent = { [unowned self] event in
            events.append(event.name)
            if event.name == "transcription-no-speech", let reason = (event.payload as? [String: Any])?["reason"] as? String { reasons.append(reason) }
        }
    }
    func close() {
        model.shutdown()
        watchSleeps.resumeAll(); startupSleeps.resumeAll()
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor private final class ControlledSleep {
    private var pending: [CheckedContinuation<Void, Error>] = []
    var pendingCount: Int { pending.count }
    func sleep(_ duration: Duration) async throws { try await withCheckedThrowingContinuation { pending.append($0) } }
    /// Resumes the oldest sleep and lets what it woke up run.
    func resumeNext() async {
        for _ in 0..<500 where pending.isEmpty { await Task.yield() }
        guard !pending.isEmpty else { return XCTFail("No injected sleep") }
        pending.removeFirst().resume()
        for _ in 0..<60 { await Task.yield() }
    }
    func resumeAll() { let all = pending; pending.removeAll(); all.forEach { $0.resume() } }
}

private final class LockedTime: @unchecked Sendable {
    private let lock = NSLock(); private var stored: TimeInterval = 0
    var value: TimeInterval {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
