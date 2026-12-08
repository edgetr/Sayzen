import AVFoundation
import Foundation

/// Settings-only input levels. No recording file, transcription, provider,
/// permission prompt, or recording-duration limit is involved.
@MainActor final class MicrophoneMonitor {
    var onLevel: ((Float) -> Void)?
    var selection: MicrophoneSelection = .system
    private let openInput: CaptureInputOpener
    private var input: CaptureInput?
    private var meter: MicrophoneLevelMeter?
    private var timer: DispatchSourceTimer?
    private var generation = UUID()

    init(openInput: @escaping CaptureInputOpener = MicrophoneInputUnit.open) { self.openInput = openInput }

    func start() async throws {
        cleanup()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw CaptureError.microphoneDenied }
        try Task.checkCancellation()
        let current = generation, selection = selection, openInput = openInput
        // Opening runs on the shared audio queue; CoreAudio can block for seconds.
        let (microphone, levelMeter): (CaptureInput, MicrophoneLevelMeter) = try await withCheckedThrowingContinuation { continuation in
            AudioGraphQueue.shared.async {
                do { continuation.resume(returning: try Self.startInput(selection: selection, open: openInput)) }
                catch { continuation.resume(throwing: error) }
            }
        }
        guard !Task.isCancelled, generation == current else {
            levelMeter.stop()
            AudioGraphQueue.shared.async { microphone.stop() }
            throw CancellationError()
        }
        input = microphone; meter = levelMeter
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == current, self.input != nil else { return }
            self.onLevel?(levelMeter.level())
        }
        self.timer = timer; timer.resume()
    }
    /// Runs on `AudioGraphQueue.shared`.
    nonisolated private static func startInput(selection: MicrophoneSelection, open: CaptureInputOpener) throws -> (CaptureInput, MicrophoneLevelMeter) {
        let microphone = try open(selection)
        let levelMeter = MicrophoneLevelMeter(sampleRate: microphone.format.sampleRate)
        do { try microphone.start { buffer in levelMeter.append(buffer) } } catch {
            microphone.stop(); levelMeter.stop()
            throw error
        }
        return (microphone, levelMeter)
    }
    func cleanup() {
        generation = UUID()
        timer?.cancel(); timer = nil
        meter?.stop(); meter = nil
        if let microphone = input { AudioGraphQueue.shared.async { microphone.stop() } }
        input = nil
        onLevel?(0)
    }
}


/// Consume the input's buffers synchronously while their pointers are valid.
/// Only one 50 ms PCM window and its measured scalar remain in memory. A main
/// queue timer coalesces delivery to 20 Hz instead of enqueueing audio callbacks.
private final class MicrophoneLevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let windowFrames: Int
    private let signal = AudioSignalMeter(barCount: 1)
    private var samples: [Float] = []
    private var latest: Float = 0
    private var lastSamplesAt: TimeInterval = 0
    private var accepting = true
    init(sampleRate: Double) {
        windowFrames = max(1, Int(sampleRate / 20))
        samples.reserveCapacity(windowFrames)
    }
    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { return }
        lock.lock(); defer { lock.unlock() }
        guard accepting else { return }
        let channelCount = Int(buffer.format.channelCount)
        guard channelCount > 0 else { return }
        let interleaved = buffer.format.isInterleaved
        for frame in 0..<Int(buffer.frameLength) {
            var square: Double = 0
            for channel in 0..<channelCount {
                let raw = interleaved ? channels[0][frame * channelCount + channel] : channels[channel][frame]
                let sample = raw.isFinite ? max(-1, min(1, raw)) : 0
                square += Double(sample) * Double(sample)
            }
            // Channel RMS preserves actual input energy even when two channels
            // have opposite polarity; the Settings meter does not mix a recording.
            samples.append(Float(sqrt(square / Double(channelCount))))
            if samples.count == windowFrames {
                latest = signal.measure(samples: samples).bars[0]
                samples.removeAll(keepingCapacity: true)
                lastSamplesAt = ProcessInfo.processInfo.systemUptime
            }
        }
    }
    func level() -> Float {
        lock.lock(); defer { lock.unlock() }
        guard accepting, ProcessInfo.processInfo.systemUptime - lastSamplesAt < 0.2 else { return 0 }
        return latest
    }
    func stop() {
        lock.lock(); defer { lock.unlock() }
        accepting = false; samples.removeAll(keepingCapacity: false); latest = 0; lastSamplesAt = 0
    }
}
