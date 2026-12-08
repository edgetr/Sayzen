import Foundation
import AVFoundation
import XCTest
@testable import Sayzen

/// The ten-minute recording limit: a warning, an automatic stop, and one result that waits for the transcription.
@MainActor final class RecordingDurationPolicyTests: XCTestCase {
    func testWarningThenAutoStopThenOneFinalResult() async throws {
        let clock = DurationFixtureClock(), policy = RecordingDurationPolicy(sleep: clock.sleep)
        let turn = UUID(); var warnings: [RecordingSessionEvent] = [], stops: [UUID] = []
        policy.begin(turnID: turn, onWarning: { warnings.append($0) }, onAutoStop: { stops.append($0) })
        await clock.waitForCount(2)
        XCTAssertEqual(Set(clock.waits.map(\.duration)), [.milliseconds(540_000), .milliseconds(595_000)])
        clock.resume(.milliseconds(540_000)); await drain()
        XCTAssertEqual(warnings.map(\.name), ["recording-duration-warning"])
        XCTAssertTrue(stops.isEmpty)
        clock.resume(.milliseconds(595_000)); await drain()
        policy.reachedLimit(turnID: turn)
        XCTAssertEqual(stops, [turn], "the limit stops once")
        XCTAssertEqual((policy.finish(turnID: turn, result: .success(pasted: true))?.payload as? [String: Any])?["outcome"] as? String, "success")
        XCTAssertNil(policy.finish(turnID: turn, result: .success(pasted: true)))
    }

    func testStopCancelAndAReplacedOwnerFenceLateSleeps() async throws {
        for cancellation in [false, true] {
            let clock = DurationFixtureClock(), policy = RecordingDurationPolicy(sleep: clock.sleep)
            let turn = UUID(); var events = 0
            policy.begin(turnID: turn, onWarning: { _ in events += 1 }, onAutoStop: { _ in events += 1 })
            await clock.waitForCount(2)
            if cancellation { policy.cancel() } else { policy.stopped(turnID: turn) }
            clock.resumeAll(); await drain()
            XCTAssertEqual(events, 0)
            XCTAssertNil(policy.finish(turnID: turn, result: .failure(audioSaved: false)))
        }
        let clock = DurationFixtureClock(), policy = RecordingDurationPolicy(sleep: clock.sleep)
        let old = UUID(), fresh = UUID(); var stops: [UUID] = []
        policy.begin(turnID: old, onWarning: { _ in XCTFail("Stale warning") }, onAutoStop: { stops.append($0) })
        await clock.waitForCount(2)
        let stale = clock.takeAll()
        policy.begin(turnID: fresh, onWarning: { _ in }, onAutoStop: { stops.append($0) })
        stale.forEach { $0.resume() }; await drain()
        policy.reachedLimit(turnID: old); policy.stopped(turnID: old)
        XCTAssertNil(policy.finish(turnID: old, result: .failure(audioSaved: true)))
        policy.reachedLimit(turnID: fresh)
        XCTAssertEqual(stops, [fresh])
        XCTAssertEqual((policy.finish(turnID: fresh, result: .failure(audioSaved: false))?.payload as? [String: Any])?["outcome"] as? String, "failed_no_history")
    }

    func testAnAdmittedVoiceAutoStopsAndPublishesItsResultOnlyAfterInference() async throws {
        let clock = DurationFixtureClock(), voice = DurationVoiceFixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-duration-\(UUID())")
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: voice.services, recordingDurationSleep: clock.sleep)
        defer { model.shutdown(); clock.resumeAll(); try? FileManager.default.removeItem(at: directory) }
        model.modelReady = true; model.preferences.cleanUpText = false; model.preferences.keepHistory = false
        model.preferences.autoPaste = false; model.preferences.copyToClipboard = false
        var events: [RecordingSessionEvent] = []; model.onRecordingEvent = { events.append($0) }
        model.toggleRecording(mode: .dictation)
        await clock.waitForCount(2); try await wait { model.phase == .listening }
        clock.resume(.milliseconds(540_000)); try await wait { events.contains { $0.name == "recording-duration-warning" } }
        XCTAssertEqual(voice.stopCalls, 0)
        clock.resume(.milliseconds(595_000)); try await wait { voice.transcription != nil }
        XCTAssertEqual(voice.stopCalls, 1)
        XCTAssertFalse(events.contains { $0.name == "recording-duration-limit-reached" }, "No final result before inference finishes")
        voice.transcription?.resume(returning: "Generated local fixture text."); voice.transcription = nil
        try await wait { model.phase == .idle }
        XCTAssertEqual(events.filter { $0.name == "recording-duration-limit-reached" }.count, 1)
    }

    /// The sink's own guard stops at 600 s of samples, not at the obsolete 300 s, with no real-time wait.
    func testThePCMGuardKeepsBeyondFiveMinutesAndStopsAtTen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-duration-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(RecordingDurationPolicy.captureMaximumDuration, 600)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000; buffer.floatChannelData![0].initialize(repeating: 0, count: 16_000)
        let marker = DurationPCMMarker(), semaphore = DispatchSemaphore(value: 0)
        let sink = try PCMRecordingSink(sourceFormat: format, fileURL: url, onFrame: { _ in semaphore.signal() }, onLimit: { marker.limit() })
        for second in 1...600 {
            sink.append(buffer)
            for _ in 0..<20 where semaphore.wait(timeout: .now() + 3) != .success { XCTFail("No meter frame at second \(second)"); sink.abort(); return }
            if second == 301 { XCTAssertEqual(marker.count, 0) }
        }
        sink.append(buffer)
        XCTAssertEqual(try sink.finish(), 600, accuracy: 0.001)
        XCTAssertEqual(marker.count, 1)
    }

    private func drain() async { for _ in 0..<12 { await Task.yield() } }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<2_000 { if predicate() { return }; await Task.yield() }
        XCTFail("Duration fixture did not settle")
    }
}

@MainActor private final class DurationFixtureClock {
    struct Wait { let duration: Duration; let continuation: CheckedContinuation<Void, Error> }
    private(set) var waits: [Wait] = []
    func sleep(_ duration: Duration) async throws {
        // Ignores cancellation until resumed: ownership checks must reject late continuations themselves.
        try await withCheckedThrowingContinuation { waits.append(.init(duration: duration, continuation: $0)) }
    }
    func waitForCount(_ count: Int) async { for _ in 0..<100 where waits.count < count { await Task.yield() }; XCTAssertEqual(waits.count, count) }
    func resume(_ duration: Duration) {
        guard let index = waits.firstIndex(where: { $0.duration == duration }) else { return XCTFail("Missing fixture clock") }
        waits.remove(at: index).continuation.resume()
    }
    func takeAll() -> [CheckedContinuation<Void, Error>] { defer { waits.removeAll() }; return waits.map(\.continuation) }
    func resumeAll() { takeAll().forEach { $0.resume() } }
}

@MainActor private final class DurationVoiceFixture {
    var transcription: CheckedContinuation<String, Error>?
    var stopCalls = 0
    private var file: URL?
    var services: VoicePipelineServices {
        .init(start: { [self] first in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-duration-generated-\(UUID()).wav")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000)!
            buffer.frameLength = 8000; buffer.floatChannelData![0].initialize(repeating: 0, count: 8000)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            file = url; first()
        }, stop: { [self] in
            stopCalls += 1
            guard let file else { throw CaptureError.emptyRecording }
            self.file = nil; return (file, 0.5)
        }, cleanup: { [self] in
            if let file { try? FileManager.default.removeItem(at: file) }; file = nil
        }, transcribe: { [self] _, _, _ in try await withCheckedThrowingContinuation { transcription = $0 } })
    }
}

private final class DurationPCMMarker: @unchecked Sendable {
    private let lock = NSLock(); private var value = 0
    func limit() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}
