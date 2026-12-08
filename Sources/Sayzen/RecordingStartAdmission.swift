/// Same-mode promotion is not a start. Call after any old-session cancellation
/// has actually completed, with retained visual clocks and current ownership.
enum RecordingStartAdmission {
    enum Reason: String, Equatable { case visual = "visual_in_progress", processing = "processing_in_progress", teardown = "teardown_in_progress", debounce }

    struct Snapshot {
        var recordingStartedAt: ContinuousClock.Instant? = nil
        var speakingShownAt: ContinuousClock.Instant? = nil
        var commandShownAt: ContinuousClock.Instant? = nil
        var phase: UInt8 = 0
        var tokenPresent = false
        var completedAt: ContinuousClock.Instant? = nil
    }

    struct Rejection: Equatable {
        let reason: Reason
        let remainingMilliseconds: UInt64
        let soundEligible: Bool
        var event: RecordingSessionEvent {
            .init(name: "recording-start-blocked", payload: ["reason": reason.rawValue, "remaining_ms": Int(remainingMilliseconds)],
                  blockedStartSoundEligible: soundEligible)
        }
    }

    static func rejection(mode: VoiceMode, snapshot: Snapshot, now: ContinuousClock.Instant,
                          interruptedPendingApproval: Bool = false) -> Rejection? {
        let soundEligible = !(snapshot.tokenPresent && (1...3).contains(snapshot.phase))
        var visual = RecordingStopPolicy.shortDiscardDelayMilliseconds(recordingStartedAt: snapshot.recordingStartedAt,
            surfaceShownAt: snapshot.speakingShownAt, now: now)
        if mode == .dictation {
            visual = max(visual, RecordingStopPolicy.shortDiscardDelayMilliseconds(recordingStartedAt: snapshot.recordingStartedAt,
                surfaceShownAt: snapshot.commandShownAt, now: now))
        }
        if visual > 0 { return .init(reason: .visual, remainingMilliseconds: 0, soundEligible: soundEligible) }
        if snapshot.phase == 5 { return .init(reason: .processing, remainingMilliseconds: 0, soundEligible: soundEligible) }
        if snapshot.phase != 0 || snapshot.tokenPresent { return .init(reason: .teardown, remainingMilliseconds: 0, soundEligible: soundEligible) }
        // This exemption is only for a recording that interrupts a pending
        // approval. A generic follow-up or visible answer does not establish it.
        if !interruptedPendingApproval, let completed = snapshot.completedAt {
            let elapsed = RecordingStopPolicy.wholeMilliseconds(completed.duration(to: now))
            if elapsed < 100 { return .init(reason: .debounce, remainingMilliseconds: 100 - elapsed, soundEligible: false) }
        }
        return nil
    }
}
