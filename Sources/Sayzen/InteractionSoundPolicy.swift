import Foundation

/// Follows the actual capture lifecycle, independently of text/model phases.
/// Both a normal stop and a discarded capture play the stop cue; closing the island does not.
struct InteractionSoundPolicy {
    private var recording = false

    func delayMilliseconds(for event: RecordingSessionEvent, surfaceShownAt: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> UInt64 {
        guard event.name == "recording-state", let timing = event.shortPressSound else { return 0 }
        return RecordingStopPolicy.shortDiscardDelayMilliseconds(recordingStartedAt: timing.recordingStartedAt,
                                                                 surfaceShownAt: surfaceShownAt, now: now)
    }

    mutating func cue(for event: RecordingSessionEvent, enabled: Bool) -> InteractionSoundPlayer.Cue? {
        if event.name == "recording-start-blocked", let payload = event.payload as? [String: Any] {
            let eligible = event.blockedStartSoundEligible ?? (payload["reason"] as? String == "processing_in_progress")
            return enabled && eligible && !recording ? .recordingBlocked : nil
        }
        guard event.name == "recording-state", let payload = event.payload as? [String: Any],
              let next = payload["recording"] as? Bool, next != recording else { return nil }
        recording = next
        guard enabled else { return nil }
        return next ? .recordingStart : .recordingStop
    }
}
