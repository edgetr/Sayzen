import AVFoundation
import Foundation
import os

/// Cuts a continuous 16 kHz stream into utterances: speech that starts after quiet and ends at a pause. Pure, so a
/// conversation can be replayed in tests. Speech is judged in 20 ms blocks against a quiet level that follows the
/// room (a fan or a café raises it), never below `SpeechPause.quietLevel`.
struct UtteranceSegmenter: Sendable {
    struct Utterance: Equatable, Sendable {
        var samples: [Float]
        /// Seconds since the stream began.
        var start: Double
        var end: Double
        var duration: Double { end - start }
    }
    enum Event: Equatable, Sendable { case speechStarted(Double), utterance(Utterance), discarded }

    static let rate = 16_000
    static let block = 320
    /// Voiced blocks in a row that start speech (60 ms), so a click or a cough's tail doesn't.
    var onsetBlocks = 3
    /// Quiet that ends an utterance: a pause between thoughts, not between words.
    var pauseSeconds = 0.9
    /// Kept before the first voiced block, so a soft first syllable isn't cut.
    var leadSeconds = 0.3
    /// Kept after the last voiced block.
    var tailSeconds = 0.2
    /// Shorter speech is noise (a door, a cough): dropped.
    var minimumSpeechSeconds = 0.25
    /// A monologue is cut here at the next quiet block, or hard at `maximumSeconds + pauseSeconds`.
    var maximumSeconds = 120.0

    private(set) var speaking = false
    private(set) var position = 0
    /// When the last voiced block ended, in seconds since the stream began.
    private(set) var lastVoiceAt: Double?
    private var history: [Float] = []
    private var current: [Float] = []
    private var currentStart = 0
    private var voicedRun = 0
    private var quietRun = 0
    private var voicedTotal = 0
    private var pending: [Float] = []
    /// The loudest sample of each of the last three seconds' blocks. The quietest of them is the room: speech has
    /// gaps between words, so even a long sentence leaves it low, while a fan or a café holds it up.
    private var recentPeaks: [Float] = []
    private var recentIndex = 0
    static let roomWindowBlocks = 150

    init() {}

    var quietLevel: Float { max(SpeechPause.quietLevel, min(recentPeaks.min() ?? 0, 0.08) * 2.5) }

    mutating func append(_ samples: [Float]) -> [Event] {
        pending.append(contentsOf: samples)
        var events: [Event] = []
        var offset = 0
        while pending.count - offset >= Self.block {
            let block = Array(pending[offset..<(offset + Self.block)])
            offset += Self.block
            if let event = process(block) { events.append(event) }
        }
        pending.removeFirst(offset)
        return events
    }

    /// Ends the stream: speech still going becomes an utterance if it is long enough.
    mutating func finish() -> Utterance? {
        guard speaking else { return nil }
        speaking = false
        return voicedSeconds >= minimumSpeechSeconds ? utterance(trimmingQuiet: quietRun) : nil
    }

    private var voicedSeconds: Double { Double(voicedTotal * Self.block) / Double(Self.rate) }

    private mutating func process(_ block: [Float]) -> Event? {
        let peak = block.reduce(Float(0)) { max($0, abs($1)) }
        if recentPeaks.count < Self.roomWindowBlocks { recentPeaks.append(peak) } else { recentPeaks[recentIndex] = peak }
        recentIndex = (recentIndex + 1) % Self.roomWindowBlocks
        let voiced = peak > quietLevel
        position += Self.block
        let now = Double(position) / Double(Self.rate)
        if voiced { lastVoiceAt = now }
        if !speaking {
            history.append(contentsOf: block)
            let keep = Int(leadSeconds * Double(Self.rate)) + Self.block * onsetBlocks
            if history.count > keep { history.removeFirst(history.count - keep) }
            voicedRun = voiced ? voicedRun + 1 : 0
            guard voicedRun >= onsetBlocks else { return nil }
            speaking = true
            current = history
            currentStart = position - history.count
            history.removeAll(keepingCapacity: true)
            voicedTotal = voicedRun; quietRun = 0; voicedRun = 0
            return .speechStarted(Double(currentStart) / Double(Self.rate))
        }
        current.append(contentsOf: block)
        if voiced { voicedTotal += 1; quietRun = 0 } else { quietRun += 1 }
        let pauseBlocks = Int(pauseSeconds * Double(Self.rate)) / Self.block
        let length = Double(position - currentStart) / Double(Self.rate)
        let paused = quietRun >= pauseBlocks
        let tooLong = length >= maximumSeconds && (!voiced || length >= maximumSeconds + pauseSeconds)
        guard paused || tooLong else { return nil }
        speaking = false
        defer { current.removeAll(keepingCapacity: true) }
        guard voicedSeconds >= minimumSpeechSeconds else { quietRun = 0; return .discarded }
        let result = utterance(trimmingQuiet: quietRun)
        quietRun = 0
        return .utterance(result)
    }

    private func utterance(trimmingQuiet quiet: Int) -> Utterance {
        let tail = Int(tailSeconds * Double(Self.rate))
        let drop = max(0, quiet * Self.block - tail)
        let samples = Array(current.dropLast(min(drop, current.count)))
        let start = Double(currentStart) / Double(Self.rate)
        return Utterance(samples: samples, start: start, end: start + Double(samples.count) / Double(Self.rate))
    }
}

/// 16-bit PCM WAV at 16 kHz mono, for handing one utterance to Whisper as a file.
enum WAVFile {
    static func data(_ samples: [Float], rate: Int = 16_000) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = samples.count * 2
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + bytes)); data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(rate)); append(UInt32(rate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(bytes))
        for sample in samples { append(Int16(max(-1, min(1, sample)) * Float(Int16.max))) }
        return data
    }

    static func write(_ samples: [Float], to url: URL) throws { try data(samples).write(to: url, options: .atomic) }
}

/// The microphone, open for a whole conversation: each buffer is converted to 16 kHz mono and cut into utterances.
/// Nothing is written to disk here; each finished utterance is handed over as samples.
@MainActor final class ConversationCapture {
    private static let log = Logger(subsystem: "com.sayzen.mac", category: "conversation")
    var onLevels: (([Float]) -> Void)?
    var onSpeechStarted: (() -> Void)?
    /// Speech that began but was too short to be speech (a cough, a click).
    var onDiscarded: (() -> Void)?
    var onUtterance: ((UtteranceSegmenter.Utterance) -> Void)?
    var onFailure: (() -> Void)?
    private var input: CaptureInput?
    private var pipeline: ConversationPipeline?
    private var generation = UUID()
    private let openInput: CaptureInputOpener
    var selection: MicrophoneSelection = .system
    private(set) var isOpen = false

    init(openInput: @escaping CaptureInputOpener = MicrophoneInputUnit.open) { self.openInput = openInput }

    func open() async throws {
        close()
        let current = generation
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw CaptureError.microphoneDenied }
        }
        let pipeline = ConversationPipeline { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.generation == current else { return }
                switch event {
                case .levels(let bars): self.onLevels?(bars)
                case .speechStarted: self.onSpeechStarted?()
                case .discarded: self.onDiscarded?()
                case .utterance(let utterance): self.onUtterance?(utterance)
                case .failure: self.onFailure?()
                }
            }
        }
        let selection = selection, opener = openInput
        let started: CaptureInput
        do {
            started = try await withCheckedThrowingContinuation { continuation in
                AudioGraphQueue.shared.async {
                    do {
                        let input = try opener(selection)
                        try input.start { buffer in pipeline.append(buffer) }
                        continuation.resume(returning: input)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } catch {
            // Superseded meanwhile (the microphone reopened elsewhere): its failure is no one's to report.
            guard generation == current else { throw CancellationError() }
            throw error
        }
        guard generation == current else { AudioGraphQueue.shared.async { started.stop() }; throw CancellationError() }
        input = started; self.pipeline = pipeline; isOpen = true
        Self.log.info("conversation microphone open")
    }

    func close() {
        generation = UUID()
        isOpen = false
        if let input { AudioGraphQueue.shared.async { input.stop() } }
        input = nil; pipeline = nil
    }

    /// Stops the microphone but keeps what was being said: utterances already cut still arrive, and speech still
    /// going comes back as the last one. Nil after a `close()` meanwhile.
    func drain() async -> UtteranceSegmenter.Utterance? {
        guard let input, let pipeline else { close(); return nil }
        let current = generation
        isOpen = false; self.input = nil; self.pipeline = nil
        // Stopped first, so no more audio arrives; then the pipeline finishes what it holds, in order.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in AudioGraphQueue.shared.async { input.stop(); done.resume() } }
        let last = await pipeline.finish()
        guard generation == current else { return nil }
        generation = UUID()
        return last
    }
}

/// Converts and segments on its own queue, off Core Audio's thread.
private final class ConversationPipeline: @unchecked Sendable {
    enum Event: Sendable { case levels([Float]), speechStarted, discarded, utterance(UtteranceSegmenter.Utterance), failure }
    private let queue = DispatchQueue(label: "Sayzen.conversation", qos: .userInitiated)
    private let emit: @Sendable (Event) -> Void
    private var converter: AVAudioConverter?
    private let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var segmenter = UtteranceSegmenter()
    private var meterSamples: [Float] = []
    private let meter = AudioSignalMeter()
    private var failed = false
    private var queued = 0
    private let admission = NSLock()

    init(emit: @escaping @Sendable (Event) -> Void) { self.emit = emit }

    func append(_ buffer: AVAudioPCMBuffer) {
        admission.lock(); let overloaded = queued > 64; if !overloaded { queued += 1 }; admission.unlock()
        guard !overloaded else { return }
        // A buffer that can't be copied gives its place back, or the queue would read as full for good.
        guard let copy = Self.copy(buffer) else { admission.lock(); queued -= 1; admission.unlock(); return }
        queue.async { [self] in
            defer { admission.lock(); queued -= 1; admission.unlock() }
            guard !failed else { return }
            do {
                let samples = try convert(copy)
                meterSamples.append(contentsOf: samples)
                while meterSamples.count >= 800 {
                    emit(.levels(meter.measure(samples: Array(meterSamples.prefix(800))).bars))
                    meterSamples.removeFirst(800)
                }
                for event in segmenter.append(samples) {
                    switch event {
                    case .speechStarted: emit(.speechStarted)
                    case .utterance(let utterance): emit(.utterance(utterance))
                    case .discarded: emit(.discarded)
                    }
                }
            } catch { failed = true; emit(.failure) }
        }
    }

    /// Runs after every buffer already queued: speech still going, as an utterance if it is long enough.
    func finish() async -> UtteranceSegmenter.Utterance? {
        await withCheckedContinuation { (done: CheckedContinuation<UtteranceSegmenter.Utterance?, Never>) in
            queue.async { [self] in done.resume(returning: failed ? nil : segmenter.finish()) }
        }
    }

    private func convert(_ input: AVAudioPCMBuffer) throws -> [Float] {
        if converter?.inputFormat != input.format { converter = AVAudioConverter(from: input.format, to: output) }
        guard let converter else { throw CaptureError.cannotRecord }
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * output.sampleRate / input.format.sampleRate) + 64)
        guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { throw CaptureError.cannotRecord }
        var supplied = false, error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return input
        }
        guard status != .error, error == nil, let data = converted.floatChannelData?[0] else { throw CaptureError.cannotRecord }
        return Array(UnsafeBufferPointer(start: data, count: Int(converted.frameLength)))
    }

    private static func copy(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let result = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: input.frameLength) else { return nil }
        result.frameLength = input.frameLength
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input.audioBufferList))
        let destination = UnsafeMutableAudioBufferListPointer(result.mutableAudioBufferList)
        guard source.count == destination.count else { return nil }
        for index in 0..<source.count {
            guard source[index].mDataByteSize <= destination[index].mDataByteSize, let from = source[index].mData, let to = destination[index].mData else { return nil }
            memcpy(to, from, Int(source[index].mDataByteSize))
        }
        return result
    }
}
