/// The short-press decision for a stopped recording.
/// The caller owns token/generation checks and admission of a stoppable capture.
/// A local empty-PCM failure is a separate outcome, not this short-press decision.
enum RecordingStopPolicy {
    static let shortPressThresholdMilliseconds: UInt64 = 400

    enum Request: Equatable, Sendable {
        /// Stop the current capture, applying the 400 ms short-press cutoff.
        case currentSession
        /// Stop an already validated matching token, bypassing short discard.
        case matchingToken
    }

    struct Decision: Equatable, Sendable {
        let durationMilliseconds: UInt64
        let discardShortPress: Bool
    }

    /// Call only for an admitted live capture. A stop with no session, or one already
    /// stopping or processing, makes no fresh short-press decision.
    /// The anchor is session creation, before first PCM or microphone readiness.
    static func decision(sessionCreatedAt: ContinuousClock.Instant?, now: ContinuousClock.Instant,
                         request: Request = .currentSession) -> Decision {
        let elapsed = sessionCreatedAt.map { wholeMilliseconds($0.duration(to: now)) } ?? 0
        let threshold: UInt64 = request == .currentSession ? shortPressThresholdMilliseconds : 0
        return Decision(durationMilliseconds: elapsed, discardShortPress: elapsed < threshold)
    }

    /// Apply only after a genuine short-press discard, to its stop cue.
    /// Both missing anchors mean no delay. A future monotonic anchor yields the
    /// original full 400 ms, without consulting or adjusting wall-clock time.
    static func shortDiscardDelayMilliseconds(recordingStartedAt: ContinuousClock.Instant?,
                                               surfaceShownAt: ContinuousClock.Instant?,
                                               now: ContinuousClock.Instant) -> UInt64 {
        let anchor: ContinuousClock.Instant?
        switch (recordingStartedAt, surfaceShownAt) {
        case let (start?, shown?): anchor = max(start, shown)
        case let (start?, nil): anchor = start
        case let (nil, shown?): anchor = shown
        case (nil, nil): anchor = nil
        }
        guard let anchor else { return 0 }
        let elapsed = wholeMilliseconds(anchor.duration(to: now))
        return elapsed >= shortPressThresholdMilliseconds ? 0 : shortPressThresholdMilliseconds - elapsed
    }

    /// Floors a positive monotonic interval to whole milliseconds. A negative
    /// interval is zero. Saturation only guards against an impossibly long
    /// session overflowing the result.
    static func wholeMilliseconds(_ duration: Duration) -> UInt64 {
        guard duration > .zero else { return 0 }
        let components = duration.components
        let seconds = UInt64(components.seconds)
        let fraction = UInt64(components.attoseconds / 1_000_000_000_000_000)
        let (whole, secondsOverflow) = seconds.multipliedReportingOverflow(by: 1_000)
        let (result, sumOverflow) = whole.addingReportingOverflow(fraction)
        return secondsOverflow || sumOverflow ? .max : result
    }
}
