import AVFoundation
import Foundation
import os

/// The one serial queue for every Core Audio call that opens or closes a microphone (recording and the Settings level
/// monitor), off the main thread. Sharing it means closing one input always finishes before the next one opens.
enum AudioGraphQueue {
    static let shared = DispatchQueue(label: "Sayzen.audio-graph", qos: .userInitiated)
}

/// Microphone capture owns one input and one file per session. No run-loop timer
/// drives the signal: it comes from captured PCM frames. The frame duration
/// guard is a fallback for the independently scheduled session duration policy.
///
/// Every call into Core Audio (opening the device, reading its format, starting
/// and stopping) runs on `graphQueue`, never on the main thread. CoreAudio can
/// take many seconds to answer when a device is reconfiguring; the app stays
/// responsive and the startup watchdog reports the failure instead.
@MainActor final class AudioCapture {
    private static let log = Logger(subsystem: "com.sayzen.mac", category: "microphone")
    private var input: CaptureInput?
    private var sink: PCMRecordingSink?
    private var generation = UUID()
    private let graphQueue = AudioGraphQueue.shared
    private let openInput: CaptureInputOpener
    private(set) var fileURL: URL?
    private(set) var startedAt: Date?
    /// Whether the last stopped recording had speech in it.
    private(set) var heardSpeech = true
    /// Whether the last stopped recording had any sound at all, not only digital silence.
    private(set) var heardSound = true
    /// The open recording's input callbacks and device, for `MicrophoneWatch`.
    private var inputSignal: CaptureInputCallbackSignal?
    private var inputDevice: AudioDeviceID?
    var onLevel: ((Float) -> Void)?
    var onWaveform: (([Float]) -> Void)?
    var onActivationPending: (() -> Void)?
    var onInputCallback: (() -> Void)?
    var onFirstPCM: (() -> Void)?
    var onLimit: (() -> Void)?
    var onFailure: (() -> Void)?
    /// Read when a recording opens. The system input is looked up then, so a change in System Settings applies to the next recording.
    var selection: MicrophoneSelection = .system
    /// The last recording's startup: how long after `open()` its input was running, delivered a buffer and delivered sound.
    private(set) var lastStartup = CaptureStartupTiming()

    init(openInput: @escaping CaptureInputOpener = MicrophoneInputUnit.open) { self.openInput = openInput }

    func start() async throws { try await open().value }

    /// Opens the microphone at once and returns the task that finishes setting it up. When access is already allowed,
    /// the input starts on `graphQueue` before this returns, so the first words are recorded even while the main
    /// thread is still busy (capturing the focused app, showing the pill). Stopping or cleaning up before the input is
    /// ready closes it whether or not anyone awaits the task.
    @discardableResult func open() -> Task<Void, Error> {
        cleanup()
        let current = generation
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-\(UUID().uuidString).wav")
        let clock = CaptureStartupClock()
        // Callbacks belong to this session only; stop() and cleanup() move `generation` on.
        let onMain = { [weak self] (action: @escaping @MainActor (AudioCapture) -> Void) -> Void in
            Task { @MainActor [weak self] in
                guard let self, self.generation == current else { return }
                action(self)
            }
        }
        let callbacks = PCMRecordingSink.Callbacks(
            onFrame: { frame in onMain { $0.onLevel?(frame.bars.max() ?? 0); $0.onWaveform?(frame.bars) } },
            onLimit: { onMain { $0.onLimit?() } },
            onFirstPCM: {
                clock.mark(\.sound)
                onMain { capture in
                    capture.lastStartup = clock.timing
                    Self.log.info("microphone startup: running \(clock.timing.opened ?? -1, privacy: .public) ms, first buffer \(clock.timing.buffer ?? -1, privacy: .public) ms, first sound \(clock.timing.sound ?? -1, privacy: .public) ms")
                    capture.onFirstPCM?()
                }
            },
            onFailure: { onMain { $0.onFailure?() } })
        let inputCallback = CaptureInputCallbackSignal {
            clock.mark(\.buffer)
            onMain { $0.lastStartup = clock.timing; $0.onInputCallback?() }
        }
        inputSignal = inputCallback
        let selection = selection, queue = graphQueue, openInput = openInput
        let launch = { [weak self] () -> Task<StartedInput, Error> in
            // Arm the startup watchdog before CoreAudio gets a chance to block.
            self?.onActivationPending?()
            return Task.detached(priority: .userInitiated) {
                try await withCheckedThrowingContinuation { continuation in
                    queue.async {
                        do {
                            let started = try Self.startInput(selection: selection, open: openInput, file: file,
                                                              callbacks: callbacks, inputCallback: inputCallback)
                            clock.mark(\.opened)
                            continuation.resume(returning: started)
                        } catch {
                            try? FileManager.default.removeItem(at: file)
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        }
        // Asking for access waits for the person; when it was already given there is nothing to wait for.
        let started = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? launch() : nil
        return Task { @MainActor [weak self] in
            let pending: Task<StartedInput, Error>
            if let started { pending = started } else {
                let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                guard allowed else { throw CaptureError.microphoneDenied }
                guard let self, self.generation == current else { throw CancellationError() }
                pending = launch()
            }
            let result = try await pending.value
            guard let self, self.generation == current else {
                // Stopped or cancelled while the input was starting.
                result.sink.abort()
                queue.async { result.input.stop(); try? FileManager.default.removeItem(at: file) }
                throw CancellationError()
            }
            self.input = result.input; self.sink = result.sink; self.fileURL = file; self.startedAt = Date()
            self.inputDevice = (result.input as? MicrophoneInputUnit)?.device
            self.lastStartup = clock.timing
        }
    }

    struct StartedInput: @unchecked Sendable {
        let input: CaptureInput
        let sink: PCMRecordingSink
    }

    /// Runs on `graphQueue`. The sink exists before the input starts, so the first buffer the device delivers is kept.
    nonisolated static func startInput(selection: MicrophoneSelection, open: CaptureInputOpener, file: URL,
                                       callbacks: PCMRecordingSink.Callbacks, inputCallback: CaptureInputCallbackSignal) throws -> StartedInput {
        let input = try open(selection)
        let recording: PCMRecordingSink
        do {
            recording = try PCMRecordingSink(sourceFormat: input.format, fileURL: file, onFrame: callbacks.onFrame, onLimit: callbacks.onLimit,
                                             onFirstPCM: callbacks.onFirstPCM, onFailure: callbacks.onFailure)
        } catch { input.stop(); throw error }
        do {
            try input.start { buffer in
                inputCallback.receive()
                recording.append(buffer)
            }
        } catch {
            input.stop(); recording.abort()
            throw CaptureError.cannotRecord
        }
        return StartedInput(input: input, sink: recording)
    }

    func stop() throws -> (url: URL, duration: TimeInterval) {
        generation = UUID()
        guard let microphone = input, let recording = sink, let fileURL else {
            cleanup(); throw CaptureError.emptyRecording
        }
        recording.stopAccepting()
        graphQueue.async { microphone.stop() }
        input = nil; sink = nil; startedAt = nil; inputSignal = nil
        resetSignal()
        do {
            let duration = try recording.finish()
            heardSpeech = recording.heardSpeech
            heardSound = recording.heardSound
            guard duration > 0.2 else { cleanup(); throw CaptureError.emptyRecording }
            return (fileURL, duration)
        } catch {
            cleanup()
            throw error
        }
    }

    /// Seconds since the open recording's input last delivered a buffer, or nil before its first (or with none open).
    func secondsSinceLastBuffer() -> TimeInterval? { inputSignal?.secondsSinceLast }
    /// The open recording's microphone: its name, connection and current rate, read off the main thread.
    func describeMicrophone() async -> OpenedMicrophone? {
        guard let device = inputDevice else { return nil }
        return await withCheckedContinuation { continuation in
            graphQueue.async { continuation.resume(returning: MicrophoneDevices.describe(device)) }
        }
    }

    /// The most recent converted 16 kHz mono samples, for the live transcript while recording.
    func recentSamples(seconds: Double) -> [Float] { sink?.recentSamples(seconds: seconds) ?? [] }
    /// The same, with where they end in the recording, for lining the live words up by time.
    func recentAudio(seconds: Double) -> RecentAudio { sink?.recentAudio(seconds: seconds) ?? RecentAudio(samples: [], end: 0) }

    func cleanup() {
        generation = UUID()
        sink?.stopAccepting()
        if let microphone = input { graphQueue.async { microphone.stop() } }
        input = nil; inputSignal = nil; inputDevice = nil
        sink?.abort(); sink = nil
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        fileURL = nil; startedAt = nil
        resetSignal()
    }

    private func resetSignal() {
        onLevel?(0)
        onWaveform?(AudioSignalFrame.silence().bars)
    }
}

/// How long a recording's microphone took to start, in milliseconds after `open()` (the key press): until the input
/// was running, until its first buffer, and until its first buffer with sound in it. Nil until it happens.
struct CaptureStartupTiming: Equatable, Sendable {
    var opened: Double?
    var buffer: Double?
    var sound: Double?
}

/// Records `CaptureStartupTiming` from any thread; each mark is kept once.
final class CaptureStartupClock: @unchecked Sendable {
    private let lock = NSLock()
    private let began = ContinuousClock.now
    private var value = CaptureStartupTiming()
    var timing: CaptureStartupTiming { lock.lock(); defer { lock.unlock() }; return value }
    func mark(_ field: WritableKeyPath<CaptureStartupTiming, Double?>) {
        let elapsed = began.duration(to: .now)
        let milliseconds = Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
        lock.lock(); defer { lock.unlock() }
        if value[keyPath: field] == nil { value[keyPath: field] = milliseconds }
    }
}

/// The latest 16 kHz mono samples of a recording, and when the last of them was recorded, in seconds since it began.
struct RecentAudio: Equatable {
    var samples: [Float]
    var end: Double
    var start: Double { end - Double(samples.count) / 16_000 }
}

/// The tap hands copied buffers to one serial conversion/write queue. The sink
/// can also receive generated PCM in tests without opening a microphone.
final class PCMRecordingSink: @unchecked Sendable {
    struct Callbacks: Sendable {
        let onFrame: @Sendable (AudioSignalFrame) -> Void
        let onLimit: @Sendable () -> Void
        let onFirstPCM: @Sendable () -> Void
        let onFailure: @Sendable () -> Void
    }
    private let queue = DispatchQueue(label: "Sayzen.audio-conversion", qos: .userInitiated)
    private let admission = NSLock()
    private var accepting = true
    private var pendingBuffers = 0
    private var converter: AVAudioConverter
    private let outputFormat: AVAudioFormat
    private var writer: AVAudioFile?
    private var frameCount: AVAudioFramePosition = 0
    private var failure: Error?
    private var ended = false
    private var notifiedLimit = false
    private var notifiedFirstPCM = false
    private var meterSamples: [Float] = []
    private var liveSamples: [Float] = []
    private var speech = SpeechPresence()
    private static let liveCapacity = 12 * 16_000
    private let maximumFrames: AVAudioFramePosition
    private let onFrame: @Sendable (AudioSignalFrame) -> Void
    private let onLimit: @Sendable () -> Void
    private let onFirstPCM: @Sendable () -> Void
    private let onFailure: @Sendable () -> Void
    private let bufferCopier: @Sendable (AVAudioPCMBuffer) -> AVAudioPCMBuffer?
    private let meter = AudioSignalMeter()

    init(
        sourceFormat: AVAudioFormat,
        fileURL: URL,
        maximumDuration: TimeInterval = RecordingDurationPolicy.captureMaximumDuration,
        onFrame: @escaping @Sendable (AudioSignalFrame) -> Void,
        onLimit: @escaping @Sendable () -> Void,
        onFirstPCM: @escaping @Sendable () -> Void = { },
        onFailure: @escaping @Sendable () -> Void = { },
        bufferCopier: (@Sendable (AVAudioPCMBuffer) -> AVAudioPCMBuffer?)? = nil
    ) throws {
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: sourceFormat, to: target) else { throw CaptureError.cannotRecord }
        outputFormat = target
        self.converter = converter
        self.onFrame = onFrame; self.onLimit = onLimit; self.onFirstPCM = onFirstPCM; self.onFailure = onFailure
        self.bufferCopier = bufferCopier ?? { @Sendable buffer in Self.copy(buffer) }
        maximumFrames = AVAudioFramePosition(max(0, maximumDuration) * 16_000)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM,
                                      AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                                      AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                                      AVLinearPCMIsBigEndianKey: false]
        writer = try AVAudioFile(forWriting: fileURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        admission.lock()
        guard accepting else { admission.unlock(); return }
        pendingBuffers += 1
        let overloaded = pendingBuffers > 64
        if overloaded { accepting = false }
        // Finish/abort must not overtake a buffer that has already been
        // admitted but is still being copied from the real-time tap.
        let copied = overloaded ? nil : bufferCopier(buffer)
        queue.async { [self] in
            defer {
                admission.lock(); pendingBuffers -= 1; admission.unlock()
            }
            guard !ended, failure == nil else { return }
            guard let copied else { fail(); return }
            do { try convert(copied) } catch { fail() }
        }
        admission.unlock()
    }

    func stopAccepting() {
        admission.lock(); accepting = false; admission.unlock()
    }

    /// Up to the last twelve seconds of written audio. Runs on the write queue, so it never sees a partial buffer.
    func recentSamples(seconds: Double) -> [Float] {
        queue.sync { Array(liveSamples.suffix(max(0, Int(seconds * 16_000)))) }
    }

    /// The same, with the time they end at: how much has been recorded.
    func recentAudio(seconds: Double) -> RecentAudio {
        queue.sync { RecentAudio(samples: Array(liveSamples.suffix(max(0, Int(seconds * 16_000)))), end: Double(frameCount) / 16_000) }
    }

    /// Whether anything louder than the room was recorded (`SpeechPresence`).
    var heardSpeech: Bool { queue.sync { speech.heard } }
    /// Whether any sample was recorded that isn't exact digital silence: a muted or switched-off input sends only zeros.
    var heardSound: Bool { queue.sync { notifiedFirstPCM } }

    func finish() throws -> TimeInterval {
        stopAccepting()
        return try queue.sync {
            defer { ended = true; writer = nil; meterSamples.removeAll(); liveSamples.removeAll() }
            if !ended, failure == nil { try flush() }
            if let failure { throw failure }
            return Double(frameCount) / 16_000
        }
    }

    func abort() {
        stopAccepting()
        queue.sync { ended = true; writer = nil; meterSamples.removeAll(); liveSamples.removeAll() }
    }

    private func convert(_ input: AVAudioPCMBuffer) throws {
        // The device reopened in another format (see MicrophoneInputUnit): finish the old conversion, then go on.
        if input.format != converter.inputFormat {
            try flush()
            guard let next = AVAudioConverter(from: input.format, to: outputFormat) else { throw CaptureError.cannotRecord }
            converter = next
        }
        let ratio = outputFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio) + 64)
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { throw CaptureError.cannotRecord }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return input
        }
        guard status != .error, error == nil else { throw CaptureError.cannotRecord }
        try write(output)
    }

    private func flush() throws {
        while frameCount < maximumFrames {
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 4096) else { throw CaptureError.cannotRecord }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                state.pointee = .endOfStream; return nil
            }
            guard status != .error, error == nil else { throw CaptureError.cannotRecord }
            try write(output)
            if status == .endOfStream || output.frameLength == 0 { break }
        }
    }

    private func write(_ output: AVAudioPCMBuffer) throws {
        guard let writer, output.frameLength > 0, frameCount < maximumFrames else { return }
        output.frameLength = AVAudioFrameCount(min(AVAudioFramePosition(output.frameLength), maximumFrames - frameCount))
        try writer.write(from: output)
        frameCount += AVAudioFramePosition(output.frameLength)
        if let samples = output.floatChannelData?[0] {
            // First audio is the first sound, not the first buffer: a microphone that is still waking up (a Bluetooth
            // headset changing profile) can deliver exact digital silence first. Those samples are still recorded.
            if !notifiedFirstPCM, UnsafeBufferPointer(start: samples, count: Int(output.frameLength)).contains(where: { $0 != 0 }) {
                notifiedFirstPCM = true; onFirstPCM()
            }
            speech.add(UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
            liveSamples.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
            if liveSamples.count > 2 * Self.liveCapacity { liveSamples.removeFirst(liveSamples.count - Self.liveCapacity) }
            meterSamples.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
            while meterSamples.count >= 800 {
                let frame = meterSamples.withUnsafeBufferPointer { pointer in
                    meter.measure(samples: UnsafeBufferPointer(start: pointer.baseAddress, count: 800))
                }
                meterSamples.removeFirst(800)
                onFrame(frame)
            }
        }
        if frameCount >= maximumFrames, !notifiedLimit {
            notifiedLimit = true; stopAccepting(); onLimit()
        }
    }

    private func fail() {
        failure = CaptureError.cannotRecord; stopAccepting()
        onFailure()
    }

    private static func copy(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let result = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: input.frameLength) else { return nil }
        result.frameLength = input.frameLength
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input.audioBufferList))
        let destination = UnsafeMutableAudioBufferListPointer(result.mutableAudioBufferList)
        guard source.count == destination.count else { return nil }
        for index in 0..<source.count {
            guard source[index].mDataByteSize <= destination[index].mDataByteSize,
                  let sourceData = source[index].mData, let destinationData = destination[index].mData else { return nil }
            memcpy(destinationData, sourceData, Int(source[index].mDataByteSize))
        }
        return result
    }
}
