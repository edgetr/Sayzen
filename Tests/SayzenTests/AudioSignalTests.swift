import AVFoundation
import XCTest
@testable import Sayzen

/// The level meter and the recording sink that writes 16 kHz mono PCM.
final class AudioSignalTests: XCTestCase {
    func testTheMeterMeasuresPCMAndSilenceHasNoBars() {
        let meter = AudioSignalMeter()
        _ = meter.measure(samples: [Float](repeating: 1, count: 1000))
        XCTAssertEqual(meter.measure(samples: [Float](repeating: 0, count: 1000)), .silence(), "no residual bars")
        XCTAssertEqual(AudioSignalMeter().measure(samples: [Float](repeating: 0.00001, count: 1000)).bars, [Float](repeating: 0, count: 10), "noise below the floor is silent")
        // A pulse lights its own time bin, the same way every time.
        var samples = [Float](repeating: 0, count: 1000)
        for index in 300..<400 { samples[index] = 0.5 }
        let pulseMeter = AudioSignalMeter(), pulse = pulseMeter.measure(samples: samples)
        XCTAssertGreaterThan(pulse.bars[3], 0.8)
        XCTAssertEqual(pulse.bars.enumerated().filter { $0.offset != 3 }.map(\.element), [Float](repeating: 0, count: 9))
        XCTAssertEqual(pulse.rms, Float(sqrt(0.025)), accuracy: 0.00001)
        XCTAssertEqual(pulseMeter.measure(samples: samples), pulse)
        let invalid = AudioSignalMeter().measure(samples: [.nan, .infinity, -.infinity, 5, -5, 0])
        XCTAssertEqual(invalid.peak, 1)
        XCTAssertTrue(invalid.rms.isFinite && invalid.bars.allSatisfy { $0.isFinite && (0...1).contains($0) })
    }

    func testTheSinkResamplesToSixteenKilohertzMonoAndMeasuresTheVoice() throws {
        let url = temporary("resample"); defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let frames = AudioFrameCollector()
        let sink = try PCMRecordingSink(sourceFormat: format, fileURL: url, onFrame: { frames.append($0) }, onLimit: {})
        sink.append(try makeBuffer(format: format, frames: 48_000) { sample in Float(sin(Double(sample) * 2 * .pi * 220 / 48_000)) * 0.25 })
        XCTAssertEqual(try sink.finish(), 1, accuracy: 0.01)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertGreaterThanOrEqual(frames.snapshot().count, 19)
        XCTAssertTrue(frames.snapshot().allSatisfy { $0.peak > 0.2 && $0.bars.allSatisfy { $0 > 0 } })
    }

    /// Whisper writes "Thank you." for silence, so a recording without speech is never transcribed. A click is not speech.
    func testSpeechPresenceIgnoresSilenceAndClicks() throws {
        func heard(_ samples: [Float]) -> Bool {
            var presence = SpeechPresence()
            samples.withUnsafeBufferPointer { presence.add($0) }
            return presence.heard
        }
        let room = (0..<32_000).map { Float(($0 % 7) - 3) / 1_000 }
        XCTAssertFalse(heard(room))
        var click = room, voice = room
        for index in 8_000..<8_400 { click[index] = 0.4 }
        for index in 10_000..<14_000 { voice[index] = 0.08 * sin(Float(index) / 6) }
        XCTAssertFalse(heard(click))
        XCTAssertTrue(heard(voice))
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        for (level, expected) in [(Float(0.004), false), (Float(0.1), true)] {
            let url = temporary("speech"); defer { try? FileManager.default.removeItem(at: url) }
            let sink = try PCMRecordingSink(sourceFormat: format, fileURL: url, onFrame: { _ in }, onLimit: {})
            sink.append(try makeBuffer(format: format, frames: 16_000) { frame in level * sin(Float(frame) / 5) })
            _ = try sink.finish()
            XCTAssertEqual(sink.heardSpeech, expected)
        }
    }

    /// The live words line passes up by time, so the latest samples come with where they end in the recording.
    func testRecentAudioSaysWhereItEndsInTheRecording() throws {
        let url = temporary("recent"); defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let sink = try PCMRecordingSink(sourceFormat: format, fileURL: url, onFrame: { _ in }, onLimit: {})
        for second in 0..<30 { sink.append(try makeBuffer(format: format, frames: 16_000) { _ in Float(second) / 100 }) }
        let recent = sink.recentAudio(seconds: 12)
        XCTAssertEqual(recent.end, 30, accuracy: 0.001)
        XCTAssertEqual(recent.start, 18, accuracy: 0.001)
        XCTAssertEqual(recent.samples.first ?? 0, 0.18, accuracy: 0.0001)
        sink.abort()
    }

    func testFinishCannotOvertakeAnAlreadyAdmittedBuffer() throws {
        let url = temporary("admission"); defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let audio = try makeBuffer(format: format, frames: 16_000) { _ in 0.25 }
        let copyStarted = DispatchSemaphore(value: 0), continueCopy = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        let duration = AudioFinishCollector()
        let sink = try PCMRecordingSink(sourceFormat: format, fileURL: url, onFrame: { _ in }, onLimit: {}, bufferCopier: { buffer in
            copyStarted.signal(); continueCopy.wait()
            return buffer // the fixture owns the immutable generated buffer for the whole test
        })
        DispatchQueue.global().async { sink.append(audio) }
        XCTAssertEqual(copyStarted.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().async { duration.set(Result { try sink.finish() }); finished.signal() }
        XCTAssertEqual(finished.wait(timeout: .now() + 0.05), .timedOut, "Finish must wait for the admitted copy and its queued write")
        continueCopy.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(try XCTUnwrap(duration.snapshot()).get(), 1, accuracy: 0.001)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 16_000)
    }

    private func temporary(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-\(name)-test-\(UUID()).wav")
    }
    private func makeBuffer(format: AVAudioFormat, frames: AVAudioFrameCount, value: (Int) -> Float) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(format.channelCount) { for sample in 0..<Int(frames) { channels[channel][sample] = value(sample) } }
        return buffer
    }
}

private final class AudioFrameCollector: @unchecked Sendable {
    private let lock = NSLock(); private var frames: [AudioSignalFrame] = []
    func append(_ frame: AudioSignalFrame) { lock.lock(); frames.append(frame); lock.unlock() }
    func snapshot() -> [AudioSignalFrame] { lock.lock(); defer { lock.unlock() }; return frames }
}

private final class AudioFinishCollector: @unchecked Sendable {
    private let lock = NSLock(); private var value: Result<TimeInterval, Error>?
    func set(_ value: Result<TimeInterval, Error>) { lock.lock(); self.value = value; lock.unlock() }
    func snapshot() -> Result<TimeInterval, Error>? { lock.lock(); defer { lock.unlock() }; return value }
}
