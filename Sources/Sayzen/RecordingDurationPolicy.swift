import Foundation

/// capture startup. PCM's600s cap is a fallback, not the primary stop clock.
@MainActor final class RecordingDurationPolicy {
    nonisolated static let warningMilliseconds = 540_000
    nonisolated static let autoStopMilliseconds = 595_000
    nonisolated static let limitMilliseconds = 600_000
    nonisolated static let captureMaximumDuration: TimeInterval = 600

    typealias Sleeper = @MainActor (Duration) async throws -> Void
    /// `pasted`: the words went into a text box (Sayzen's own included) rather than to the clipboard.
    enum Result { case success(pasted: Bool), failure(audioSaved: Bool, noSpeech: Bool = false) }

    private let sleep: Sleeper
    private var owner: UUID?
    private var generation = UUID()
    private var capturing = false
    private var limitReached = false
    private var warningTask: Task<Void, Never>?
    private var autoStopTask: Task<Void, Never>?
    private var autoStop: ((UUID) -> Void)?

    init(sleep: @escaping Sleeper = { try await Task.sleep(for: $0) }) { self.sleep = sleep }

    func begin(turnID: UUID, onWarning: @escaping (RecordingSessionEvent) -> Void, onAutoStop: @escaping (UUID) -> Void) {
        cancel()
        owner = turnID; capturing = true; autoStop = onAutoStop
        let lease = generation, sleep = self.sleep
        warningTask = Task { @MainActor [weak self] in
            do { try Task.checkCancellation(); try await sleep(.milliseconds(Self.warningMilliseconds)); try Task.checkCancellation() }
            catch { return }
            guard let self, self.generation == lease, self.owner == turnID, self.capturing else { return }
            self.warningTask = nil
            onWarning(.init(name: "recording-duration-warning", payload: ["token": turnID.uuidString,
                "limit_ms": Self.limitMilliseconds, "elapsed_ms": Self.warningMilliseconds, "auto_stop_ms": Self.autoStopMilliseconds]))
        }
        autoStopTask = Task { @MainActor [weak self] in
            do { try Task.checkCancellation(); try await sleep(.milliseconds(Self.autoStopMilliseconds)); try Task.checkCancellation() }
            catch { return }
            guard let self, self.generation == lease else { return }
            self.reachedLimit(turnID: turnID)
        }
    }

    /// The frame guard uses the same owner/result path if primary scheduling is late.
    func reachedLimit(turnID: UUID) {
        guard owner == turnID, capturing else { return }
        capturing = false; limitReached = true
        cancelTimers()
        autoStop?(turnID)
    }

    func stopped(turnID: UUID) {
        guard owner == turnID else { return }
        capturing = false
        cancelTimers()
    }

    func didReachLimit(turnID: UUID) -> Bool { owner == turnID && limitReached }

    /// Called after the actual transcription/history result. Ordinary manual
    /// stops never generate a duration-limit notification. No path invents audio.
    func finish(turnID: UUID, result: Result, sessionID: String? = nil) -> RecordingSessionEvent? {
        guard owner == turnID else { return nil }
        let shouldNotify = limitReached
        cancel()
        guard shouldNotify else { return nil }
        let outcome: String, pasted: Bool
        switch result {
        case .success(let didPaste): outcome = "success"; pasted = didPaste
        case .failure(let saved, let noSpeech): outcome = noSpeech ? "no_speech" : saved ? "failed_audio_saved" : "failed_no_history"; pasted = false
        }
        var payload: [String: Any] = ["token": turnID.uuidString, "limit_ms": Self.limitMilliseconds,
            "auto_stop_ms": Self.autoStopMilliseconds, "outcome": outcome, "pasted": pasted]
        if let sessionID, !sessionID.isEmpty { payload["session_id"] = sessionID }
        return .init(name: "recording-duration-limit-reached", payload: payload)
    }

    func cancel() {
        cancelTimers(); generation = UUID(); owner = nil; capturing = false; limitReached = false; autoStop = nil
    }
    private func cancelTimers() {
        warningTask?.cancel(); warningTask = nil
        autoStopTask?.cancel(); autoStopTask = nil
    }
}
