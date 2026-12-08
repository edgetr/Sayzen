import AVFoundation
import XCTest
@testable import Sayzen

/// The start, stop and blocked cues: the shipped files, when each plays, and the scheduler that delays them.
final class InteractionSoundTests: XCTestCase {
    @MainActor func testShippedCuesDecodeAndMissingAssetsFailQuietly() throws {
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources")
        let player = InteractionSoundPlayer(resourceRoot: resources)
        for cue: InteractionSoundPlayer.Cue in [.recordingStart, .recordingStop, .recordingBlocked] {
            let file = try AVAudioFile(forReading: try XCTUnwrap(player.assetURL(for: cue)))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let signal = Array(UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData)[0], count: Int(buffer.frameLength)))
            XCTAssertTrue(signal.allSatisfy { $0.isFinite && abs($0) <= 1 })
            XCTAssertGreaterThan(signal.map(abs).max() ?? 0, 0)
        }
        player.stopAll()
        let missing = InteractionSoundPlayer(resourceRoot: nil)
        XCTAssertNil(missing.assetURL(for: .recordingStart))
        XCTAssertFalse(missing.play(.recordingStart))
    }

    /// One start and one stop per recording whatever the outcome; the blocked cue only for a processing rejection.
    func testEachRecordingPlaysOneStartAndOneStopAndOnlyAProcessingRejectionIsBlocked() {
        for outcome: RecordingSessionLifecycle.Outcome in [.completed("text"), .cancelled, .tooShort, .noSpeech, .error(code: "capture_start_failed", message: "fixture")] {
            var lifecycle = RecordingSessionLifecycle(), sounds = InteractionSoundPolicy()
            let turn = UUID()
            var events = lifecycle.begin(turnID: turn, mode: .dictation) + lifecycle.receiveFirstPCM(turnID: turn)
            if case .completed = outcome { events += lifecycle.stop(turnID: turn) }
            events += lifecycle.finish(turnID: turn, outcome: outcome) + lifecycle.finish(turnID: turn, outcome: outcome) // a stale duplicate
            XCTAssertEqual(events.compactMap { sounds.cue(for: $0, enabled: true) }, [.recordingStart, .recordingStop])
        }
        var policy = InteractionSoundPolicy()
        XCTAssertNil(policy.cue(for: .init(name: "command-response-final", payload: [:]), enabled: true))
        let blocked = RecordingSessionEvent(name: "recording-start-blocked", payload: ["reason": "processing_in_progress"])
        XCTAssertEqual(policy.cue(for: blocked, enabled: true), .recordingBlocked)
        XCTAssertNil(policy.cue(for: blocked, enabled: false))
        XCTAssertNil(policy.cue(for: .init(name: "recording-start-blocked", payload: ["reason": "debounce"]), enabled: true))
        XCTAssertEqual(policy.cue(for: .init(name: "recording-state", payload: ["recording": true]), enabled: true), .recordingStart)
        XCTAssertNil(policy.cue(for: blocked, enabled: true), "an active capture suppresses the blocked cue")
    }

    @MainActor func testCancelAllFencesAnAlreadyResumedSleeper() async {
        let clock = SoundClock(), scheduler = InteractionSoundScheduler(sleep: { try await clock.sleep($0) })
        var played: [String] = []
        scheduler.schedule(delayMilliseconds: 100) { played.append("cancelled") }
        await waitForSleep(clock, count: 1)
        // The sleeper ignores cancellation: resume it, then cancel before the task can play.
        await clock.take(duration: .milliseconds(100))?.resume()
        scheduler.cancelAll()
        scheduler.schedule(delayMilliseconds: 25) { played.append("current") }
        await waitForSleep(clock, count: 2); await drain()
        XCTAssertTrue(played.isEmpty)
        await clock.resume(duration: .milliseconds(25)); await drain()
        XCTAssertEqual(played, ["current"])
    }

    @MainActor private func waitForSleep(_ clock: SoundClock, count: Int) async {
        for _ in 0..<200 { if await clock.count >= count { return }; await Task.yield() }
        XCTFail("The injected cue sleeper did not register")
    }
    @MainActor private func drain() async { for _ in 0..<40 { await Task.yield() } }
}

private actor SoundClock {
    private var durations: [Duration] = []
    private var waits: [CheckedContinuation<Void, Error>?] = []
    var count: Int { durations.count }
    func sleep(_ duration: Duration) async throws {
        durations.append(duration)
        try await withCheckedThrowingContinuation { waits.append($0) }
    }
    func take(duration: Duration) -> CheckedContinuation<Void, Error>? {
        guard let index = durations.indices.first(where: { durations[$0] == duration && waits[$0] != nil }) else { return nil }
        let value = waits[index]; waits[index] = nil; return value
    }
    func resume(duration: Duration) { take(duration: duration)?.resume() }
}
