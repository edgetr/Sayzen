import Foundation

struct RecordingSessionEvent {
    let name: String
    let payload: Any
    var shortPressSound: RecordingShortPressSoundTiming? = nil
    var blockedStartSoundEligible: Bool? = nil
}

/// Native-only timing metadata. The main window's event payload is unchanged.
struct RecordingShortPressSoundTiming {
    let recordingStartedAt: ContinuousClock.Instant?
    let mode: VoiceMode
    let turnID: UUID
}

/// The live app uses AudioCapture/WhisperService. Injection lets the composed
/// AppModel pipeline exercise timing/errors with generated files and no device.
@MainActor struct VoicePipelineServices {
    var start: (@escaping () -> Void) async throws -> Void
    var stop: () throws -> (url: URL, duration: TimeInterval)
    /// Whether the stopped recording had speech in it; fixtures' generated audio counts as speech.
    var heardSpeech: () -> Bool = { true }
    var cleanup: () -> Void
    var transcribe: (String, String?, [VocabularyEntry]) async throws -> String
    /// In-memory audio (a meeting's pieces); fixtures without it can't transcribe meetings.
    var transcribeSamples: (([Float], String?, [VocabularyEntry]) async throws -> String)? = nil
    var apiKey: (LLMProvider) throws -> String = { _ in "" }
    var complete: (LLMProvider, String, String, String, String) async throws -> String = { _, _, _, _, _ in throw CancellationError() }
    var completeMessages: ((LLMProvider, String, String, String, [[String: Any]]) async throws -> String)? = nil
    var completeMessagesWithContext: ((LLMProvider, String, String, String, [[String: Any]], @escaping @Sendable (CommandToolContext) async -> Void) async throws -> String)? = nil
    /// Optional raw-callback seam: activation pending, raw input, then first PCM.
    /// Ordinary legacy timing fixtures keep their original `start` callback.
    var startCapture: ((@escaping () -> Void, @escaping () -> Void, @escaping () -> Void) async throws -> Void)? = nil
    var captureStartupSleep: CaptureStartupWatchdog.Sleeper? = nil
    var prepare: (String) async throws -> Void = { _ in throw CancellationError() }
    var now: () -> ContinuousClock.Instant = { .now }
    /// The microphone problems `MicrophoneWatch` looks for: whether the stopped recording had any sound, the opened
    /// input, the time since its last buffer, the lid, and the watch's clock.
    var heardSound: () -> Bool = { true }
    var microphone: () -> OpenedMicrophone? = { nil }
    var secondsSinceLastBuffer: () -> TimeInterval? = { nil }
    var lidClosed: () -> Bool = { false }
    var microphoneWatchSleep: MicrophoneWatch.Sleeper? = nil
}

/// The ownership of one voice attempt. Model setup and typed requests never
/// enter this state. Outcomes are emitted once, and stale PCM cannot revive it.
struct RecordingSessionLifecycle {
    enum Outcome {
        case completed(String), noSpeech, tooShort, shortPress(recordingStartedAt: ContinuousClock.Instant?), error(code: String, message: String), cancelled, discarded, interrupted
    }
    private(set) var turnID: UUID?
    private(set) var mode: VoiceMode = .dictation
    private(set) var active = false
    private(set) var capturing = false
    private(set) var firstPCM = false
    private(set) var terminal: [String: Any]?

    static func processingBlockedEvent() -> RecordingSessionEvent {
        .init(name: "recording-start-blocked", payload: ["reason": "processing_in_progress", "remaining_ms": 0], blockedStartSoundEligible: true)
    }

    mutating func begin(turnID: UUID, mode: VoiceMode) -> [RecordingSessionEvent] {
        guard self.turnID != turnID else { return [] }
        self.turnID = turnID; self.mode = mode; active = true; capturing = true; firstPCM = false; terminal = nil
        return [event(mode == .assistant ? "command-hotkey-press" : "hotkey-press"),
                event("session-transition", ["type": "began", "token": turnID.uuidString]),
                event("overlay-visual-transition", ["mode": mode == .assistant ? "command" : "dictation", "phase": "recording"]),
                event("recording-state", ["recording": true]),
                event("session-transition", ["type": "warmup_marked"])]
    }
    mutating func receiveFirstPCM(turnID: UUID) -> [RecordingSessionEvent] {
        guard self.turnID == turnID, active, capturing, !firstPCM else { return [] }
        firstPCM = true
        return [event("session-transition", ["type": "first_audio_marked"])]
    }
    mutating func stop(turnID: UUID, shortPressSound: RecordingShortPressSoundTiming? = nil) -> [RecordingSessionEvent] {
        guard self.turnID == turnID, active, capturing else { return [] }
        capturing = false
        return [.init(name: "recording-state", payload: ["recording": false], shortPressSound: shortPressSound), event("overlay-visual-transition", ["mode": mode == .assistant ? "command" : "dictation", "phase": "processing"])]
    }
    /// `noSpeechReason` says why a no-speech outcome heard nothing when it was the microphone (`MicrophoneWatch`).
    mutating func finish(turnID: UUID, outcome: Outcome, noSpeechReason: String? = nil) -> [RecordingSessionEvent] {
        guard self.turnID == turnID, active else { return [] }
        if case .interrupted = outcome {
            // An interruption while processing has no recording-stop, cancel,
            // final or visual-idle event.
            guard mode == .assistant, !capturing else { return [] }
            active = false
            terminal = ["id": turnID.uuidString + ":interrupted", "turnId": turnID.uuidString,
                        "kind": "interrupted", "payload": [:] as [String: Any]]
            return [event("command-response-discarded")]
        }
        let shortPressSound: RecordingShortPressSoundTiming?
        if case .shortPress(let startedAt) = outcome { shortPressSound = .init(recordingStartedAt: startedAt, mode: mode, turnID: turnID) }
        else { shortPressSound = nil }
        var events = stop(turnID: turnID, shortPressSound: shortPressSound)
        active = false
        let kind: String, payload: Any
        switch outcome {
        case .completed(let text):
            kind = "completed"; payload = mode == .assistant ? ["text": text] : text
            events.append(event(mode == .assistant ? "command-response-final" : "transcription-final", payload))
        case .noSpeech:
            kind = "no_speech"; payload = ["reason": noSpeechReason ?? "backend_empty_final", "audio_saved": false, "session_id": turnID.uuidString]
            events.append(event("transcription-no-speech", payload))
        case .tooShort, .shortPress:
            kind = "too_short"; payload = ["code": "too_short", "message": "The recording was too short.", "session_id": turnID.uuidString]
            events.append(event("transcription-error", payload))
        case .error(let code, let message):
            kind = "error"; payload = ["code": code, "message": message, "session_id": turnID.uuidString]
            events.append(event("transcription-error", payload))
        case .cancelled, .discarded:
            kind = { if case .discarded = outcome { return "discarded" }; return "cancelled" }()
            payload = [:] as [String: Any]
            events.append(event(mode == .assistant ? "command-hotkey-cancel" : "hotkey-cancel"))
        case .interrupted: preconditionFailure("Processing interruption is handled before capture stop")
        }
        events.append(event("overlay-visual-transition", ["mode": mode == .assistant ? "command" : "dictation", "phase": "idle"]))
        terminal = ["id": turnID.uuidString + ":" + kind, "turnId": turnID.uuidString, "kind": kind, "payload": payload]
        return events
    }
    var snapshot: [String: Any] {
        ["turnId": turnID?.uuidString ?? "", "active": active, "capturing": capturing, "firstPCM": firstPCM, "terminal": terminal as Any? ?? NSNull()]
    }
    private func event(_ name: String, _ payload: Any = NSNull()) -> RecordingSessionEvent { .init(name: name, payload: payload) }
}
