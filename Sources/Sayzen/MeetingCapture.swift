import AVFoundation
import CoreAudio
import CryptoKit
import Foundation
import os

// Meetings, part two: recording a call as two tracks (docs/NOTES.md, "Meetings"). "You" is the microphone, opened
// like dictation's (MicrophoneInputUnit); "Them" is the call app's own sound, read through a Core Audio process tap
// (macOS 14.2) in a private aggregate device. The first tap asks for System Audio Recording; until it is allowed the
// tap hears silence. Each track is cut at pauses into pieces that are transcribed during the call.

/// The call app's sound: a process tap on its processes, read through a private aggregate device made only for it.
@available(macOS 14.2, *)
final class ProcessTapInput: CaptureInput, @unchecked Sendable {
    private static let log = Logger(subsystem: "com.sayzen.mac", category: "meeting")
    let format: AVAudioFormat
    private let description: CATapDescription
    private let tap: AudioObjectID
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "Sayzen.meeting.tap", qos: .userInitiated)
    private let lock = NSLock()
    private var stopped = false

    /// `muted` keeps the processes' sound from the speakers while the tap hears it (only tests use it).
    init(processes: [AudioObjectID], muted: Bool = false) throws {
        description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.uuid = UUID()
        description.name = "Sayzen meeting"
        description.isPrivate = true
        description.muteBehavior = muted ? .muted : .unmuted
        var tapID = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(description, &tapID) == noErr, tapID != kAudioObjectUnknown else { throw CaptureError.cannotRecord }
        tap = tapID
        do {
            var stream = AudioStreamBasicDescription()
            try Self.read(tap, kAudioTapPropertyFormat, &stream)
            guard let format = AVAudioFormat(streamDescription: &stream) else { throw CaptureError.cannotRecord }
            self.format = format
            var uid = "" as CFString
            try Self.read(tap, kAudioTapPropertyUID, &uid)
            // The system output is the aggregate's clock; the tap is its only input.
            var output = AudioObjectID(kAudioObjectUnknown)
            try Self.read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, &output)
            var outputUID = "" as CFString
            try Self.read(output, kAudioDevicePropertyDeviceUID, &outputUID)
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Sayzen meeting", kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: outputUID as String, kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID as String]],
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: uid as String]],
            ]
            guard AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate) == noErr else { throw CaptureError.cannotRecord }
        } catch {
            if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
            AudioHardwareDestroyProcessTap(tap)
            throw error
        }
    }

    deinit { stop() }

    func start(_ receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        let format = format
        var created: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&created, aggregate, queue) { _, input, _, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) else { return }
            receive(buffer)
        }
        guard status == noErr, let created else { throw CaptureError.cannotRecord }
        procID = created
        guard AudioDeviceStart(aggregate, created) == noErr else { throw CaptureError.cannotRecord }
        Self.log.info("meeting tap started")
    }

    /// The call's processes changed (a helper started): the tap follows them.
    func follow(_ processes: [AudioObjectID]) {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, Set(description.processes) != Set(processes), !processes.isEmpty else { return }
        description.processes = processes
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyDescription, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = description
        _ = withUnsafeMutablePointer(to: &value) { AudioObjectSetPropertyData(tap, &address, 0, nil, UInt32(MemoryLayout<CATapDescription>.stride), $0) }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        if let procID { AudioDeviceStop(aggregate, procID); AudioDeviceDestroyIOProcID(aggregate, procID) }
        procID = nil
        AudioHardwareDestroyAggregateDevice(aggregate)
        AudioHardwareDestroyProcessTap(tap)
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) throws {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
        guard status == noErr else { throw CaptureError.cannotRecord }
    }
}

/// The Core Audio process objects a tap on the call should hear: the call app's own processes and helpers, and for
/// Safari WebKit's shared ones, where its pages play sound.
enum MeetingTapTargets {
    static func objects(for sighting: MeetingSighting, clients: [AudioClient], owner: (pid_t) -> String?) -> [AudioObjectID] {
        let service = MeetingCatalog.service(sighting.service)
        let own = ProcessInfo.processInfo.processIdentifier
        return clients.filter { client in
            guard client.pid != own, client.object != 0 else { return false }
            if sighting.pids.contains(client.pid) { return true }
            if !sighting.isSite, let service, service.bundles.contains(where: { MeetingCatalog.matches(client.bundleID, $0) }) { return true }
            if MeetingCatalog.matches(client.bundleID, sighting.appBundleID) || owner(client.pid) == sighting.appBundleID { return true }
            return sighting.appBundleID == "com.apple.Safari" && client.bundleID.hasPrefix("com.apple.WebKit.")
        }.map(\.object)
    }
}

/// A piece of one track: speech between pauses, at 16 kHz.
struct MeetingSegment: Sendable {
    var speaker: String
    var samples: [Float]
    /// Seconds from the meeting's start.
    var start: Double
    var end: Double
    /// 1 once it failed and is being tried again.
    var attempt = 0
    /// Times its transcription was cancelled under it (the speech model reloading) and it went back in line.
    var interruptions = 0
}

/// One track: converts what its input delivers to 16 kHz mono, cuts it at pauses, and (when audio is kept) adds it to
/// a sealed file (`SealedPCMFile`). Runs on its own queue, off Core Audio's thread.
final class MeetingTrack: @unchecked Sendable {
    let speaker: String
    private let queue: DispatchQueue
    private let emit: @Sendable (MeetingSegment) -> Void
    private let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var segmenter = UtteranceSegmenter()
    /// Seconds between the meeting's start and this track's first sound.
    private var offset: Double?
    private let began: Date
    /// The track's audio while Keep the audio is on; nil otherwise, when it lives only in the pieces in memory.
    private let kept: SealedPCMFile?
    /// Anything louder than digital silence arrived: the track was really heard.
    private(set) var heardSound = false
    private var failed = false
    /// Sayzen is quitting: nothing more is taken.
    private var ended = false
    private var queued = 0
    private let admission = NSLock()

    init(speaker: String, began: Date, keepsAudio: Bool, emit: @escaping @Sendable (MeetingSegment) -> Void) {
        self.speaker = speaker; self.began = began; self.emit = emit
        queue = DispatchQueue(label: "Sayzen.meeting.\(speaker)", qos: .utility)
        // Longer pieces than a conversation's: a model hears a sentence better with the ones around it.
        segmenter.pauseSeconds = 0.7
        segmenter.maximumSeconds = 28
        segmenter.minimumSpeechSeconds = 0.3
        kept = keepsAudio ? SealedPCMFile(name: "sayzen-meeting-\(speaker)") : nil
    }

    /// Seconds from the meeting's start to where this track's audio begins.
    var startOffset: Double { offset ?? 0 }
    /// Samples kept for the recording (0 when audio isn't kept).
    var written: Int { kept?.samples ?? 0 }
    /// The kept audio, for `MeetingAudioStore.save`, once `finish()` has closed it.
    var keptAudio: MeetingAudioTrack? { kept.map { MeetingAudioTrack(file: $0, offset: startOffset) } }

    func append(_ buffer: AVAudioPCMBuffer) {
        admission.lock(); let overloaded = queued > 256; if !overloaded { queued += 1 }; admission.unlock()
        guard !overloaded else { return }
        // A buffer that can't be copied gives its place back, or the queue would read as full for good.
        guard let copy = Self.copy(buffer) else { admission.lock(); queued -= 1; admission.unlock(); return }
        let arrived = Date()
        queue.async { [self] in
            defer { admission.lock(); queued -= 1; admission.unlock() }
            guard !failed, !ended else { return }
            if offset == nil { offset = max(0, arrived.timeIntervalSince(began) - Double(copy.frameLength) / copy.format.sampleRate) }
            guard let samples = try? convert(copy) else { failed = true; return }
            receive(samples)
        }
    }

    /// Samples already at 16 kHz mono (tests, and a file fed in after the tap).
    func append(samples: [Float]) {
        queue.async { [self] in
            guard !ended else { return }
            if offset == nil { offset = 0 }
            receive(samples)
        }
    }

    private func receive(_ samples: [Float]) {
        if !heardSound, samples.contains(where: { abs($0) > 0.000_1 }) { heardSound = true }
        kept?.append(samples)
        for event in segmenter.append(samples) {
            if case .utterance(let piece) = event { emit(segment(piece)) }
        }
    }

    private func segment(_ piece: UtteranceSegmenter.Utterance) -> MeetingSegment {
        MeetingSegment(speaker: speaker, samples: piece.samples, start: piece.start + startOffset, end: piece.end + startOffset)
    }

    /// After every buffer already queued: speech still going becomes the last piece, and the kept audio is closed.
    func finish() async -> MeetingSegment? {
        await withCheckedContinuation { (done: CheckedContinuation<MeetingSegment?, Never>) in
            queue.async { [self] in
                kept?.close()
                done.resume(returning: failed ? nil : segmenter.finish().map(segment))
            }
        }
    }

    func discardFile() { kept?.discard() }

    /// Sayzen is quitting. Waits for the buffers already queued (a moment's work, and nothing on this queue waits for
    /// the main thread), then takes no more and removes the kept file. Says whether the track was heard.
    @discardableResult func end() -> Bool {
        queue.sync {
            ended = true
            kept?.discard()
            return heardSound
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
        guard input.frameLength > 0, let result = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: input.frameLength) else { return nil }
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

/// Transcribes the tracks' pieces one at a time, during the call, whenever dictation isn't using the speech model.
/// What the person said to Sayzen while it listened (dictation, Commands, a conversation) is cut out of "you": the
/// rest of that piece is still transcribed. A piece with no words is silence; one whose transcription throws failed,
/// and is tried once more from memory when the call ends.
@MainActor final class MeetingTranscriber {
    typealias Transcribe = @MainActor ([Float]) async throws -> String
    /// Failed pieces kept in memory for that second try (at most about nine minutes of speech); never written anywhere.
    static let retryLimit = 20
    private let transcribe: Transcribe
    private let busy: @MainActor () -> Bool
    private var pending: [MeetingSegment] = []
    private var retries: [MeetingSegment] = []
    private var worker: Task<Void, Never>?
    private(set) var turns: [MeetingTurn] = []
    /// Each turn's loudness every 10 ms (`MeetingEcho.envelope`), beside `turns`: the microphone's echo of the call is
    /// told from a reply by it.
    private(set) var envelopes: [[Float]] = []
    /// Pieces heard (with words or without) and pieces that failed for good, with the last failure's words.
    private(set) var transcribed = 0
    private(set) var failures = 0
    private(set) var lastFailure: String?
    /// Stretches (seconds from the meeting's start) when Sayzen itself listened to the microphone.
    private(set) var ownListening: [ClosedRange<Double>] = []
    private var listeningSince: Double?
    var onChange: (() -> Void)?

    init(transcribe: @escaping Transcribe, busy: @escaping @MainActor () -> Bool) {
        self.transcribe = transcribe; self.busy = busy
    }

    var waiting: Int { pending.count + retries.count }

    func add(_ segment: MeetingSegment) {
        pending.append(segment)
        run()
    }

    /// Sayzen's own listening began or ended, `at` seconds from the meeting's start.
    func markOwnListening(_ listening: Bool, at: Double) {
        if listening, listeningSince == nil { listeningSince = at }
        else if !listening, let since = listeningSince { ownListening.append(since...max(since, at)); listeningSince = nil }
    }

    /// A piece of "you" without what was said to Sayzen: each stretch Sayzen listened, a little wider (the key goes
    /// down a moment after the first word and comes up a moment after the last), is cut out, and what is left either
    /// side becomes a piece of its own. A leftover too short to hold a word goes.
    static func mask(_ segment: MeetingSegment, _ ranges: [ClosedRange<Double>], open: Double?, before: Double = 0.5, after: Double = 0.3,
                     shortest: Double = 0.5, rate: Double = 16_000) -> [MeetingSegment] {
        var cuts = ranges.map { ($0.lowerBound - before, $0.upperBound + after) }
        if let open { cuts.append((open - before, .infinity)) }
        cuts = cuts.filter { $0.1 > segment.start && $0.0 < segment.end }.sorted { $0.0 < $1.0 }
        guard !cuts.isEmpty else { return [segment] }
        var kept: [(Double, Double)] = [], cursor = segment.start
        for (from, to) in cuts {
            if from > cursor { kept.append((cursor, min(from, segment.end))) }
            cursor = max(cursor, to)
        }
        if cursor < segment.end { kept.append((cursor, segment.end)) }
        return kept.compactMap { from, to in
            let first = max(0, min(segment.samples.count, Int(((from - segment.start) * rate).rounded())))
            let last = max(first, min(segment.samples.count, Int(((to - segment.start) * rate).rounded())))
            guard Double(last - first) >= shortest * rate else { return nil }
            var piece = segment
            piece.samples = Array(segment.samples[first..<last]); piece.start = from; piece.end = to
            return piece
        }
    }

    private func run() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            work: while let self, !Task.isCancelled {
                guard !self.pending.isEmpty else { break }
                // Dictation and Commands go first: their words are wanted now; these can wait.
                if self.busy() { try? await Task.sleep(for: .milliseconds(400)); continue }
                let segment = self.pending.removeFirst()
                let pieces = segment.speaker == "you" && segment.attempt == 0 ? Self.mask(segment, self.ownListening, open: self.listeningSince) : [segment]
                for (index, piece) in pieces.enumerated() {
                    do {
                        let text = try await self.transcribe(piece.samples).trimmingCharacters(in: .whitespacesAndNewlines)
                        self.transcribed += 1
                        if !text.isEmpty {
                            self.turns.append(MeetingTurn(speaker: piece.speaker, start: piece.start, end: piece.end, text: text))
                            self.envelopes.append(MeetingEcho.envelope(piece.samples))
                            self.onChange?()
                        }
                    } catch let error as CancellationError {
                        if Task.isCancelled { break work }
                        // The speech model was reloaded under it (the person changed models): not this piece's
                        // failure, so it and the rest of its segment go back first, a few times at most.
                        if piece.interruptions < Self.interruptionLimit {
                            // Only the piece that was cut counts it: the rest of the segment wasn't tried yet.
                            var again = piece; again.interruptions += 1
                            self.pending.insert(contentsOf: [again] + pieces[(index + 1)...], at: 0)
                            try? await Task.sleep(for: .milliseconds(400))
                            continue work
                        }
                        self.failed(piece, error)
                    } catch { self.failed(piece, error) }
                }
            }
            self?.worker = nil
            if let self, !self.pending.isEmpty, !Task.isCancelled { self.run() }
        }
    }
    /// Pieces whose transcription was cancelled under them go back in line this many times before counting as failed.
    static let interruptionLimit = 3
    /// A piece whose transcription failed is kept for one more try when the call ends, or counted as failed.
    private func failed(_ piece: MeetingSegment, _ error: Error) {
        if piece.attempt == 0, retries.count < Self.retryLimit { var again = piece; again.attempt = 1; retries.append(again) }
        else { failures += 1; lastFailure = error.localizedDescription }
    }

    /// Waits until every piece handed over has been transcribed, then tries the failed ones once more.
    func drain() async {
        await settle()
        guard !retries.isEmpty else { return }
        pending.append(contentsOf: retries); retries.removeAll()
        await settle()
    }

    /// Waits for the worker itself, not for a clock: the note is written the moment the last piece is transcribed.
    private func settle() async {
        while worker != nil || !pending.isEmpty {
            if worker == nil { run() }
            await worker?.value
        }
    }

    func cancel() { worker?.cancel(); worker = nil; pending.removeAll(); retries.removeAll() }
}

/// One track's audio while Keep the audio is on: 16-bit samples in chunks of about a second, each sealed (AES-GCM)
/// with a key made for this file that lives only in memory. What reaches the disk is never readable: a crash leaves
/// ciphertext whose key died with the process. Written on the track's queue; read once it is closed.
final class SealedPCMFile: @unchecked Sendable {
    let url: URL
    private let key = SymmetricKey(size: .bits256)
    private var handle: FileHandle?
    private var buffered = Data()
    private(set) var samples = 0
    private static let chunkBytes = 32_000

    init?(name: String) {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString).sealed")
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let handle = try? FileHandle(forWritingTo: url) else { return nil }
        self.handle = handle
    }

    func append(_ values: [Float]) {
        guard handle != nil else { return }
        buffered.reserveCapacity(buffered.count + values.count * 2)
        for value in values { withUnsafeBytes(of: Int16(max(-1, min(1, value)) * Float(Int16.max)).littleEndian) { buffered.append(contentsOf: $0) } }
        samples += values.count
        if buffered.count >= Self.chunkBytes { flush() }
    }

    func close() { flush(); try? handle?.close(); handle = nil }

    func discard() { close(); try? FileManager.default.removeItem(at: url) }

    private func flush() {
        guard let handle, !buffered.isEmpty, let sealed = try? AES.GCM.seal(buffered, using: key).combined else { buffered.removeAll(); return }
        var frame = Data(); withUnsafeBytes(of: UInt32(sealed.count).littleEndian) { frame.append(contentsOf: $0) }
        // A write that fails (a full disk, the temporary file gone) ends the keeping, not Sayzen: the older
        // `write(_:)` raises an exception nothing here could catch.
        do { try handle.write(contentsOf: frame + sealed) } catch { try? handle.close(); self.handle = nil }
        buffered.removeAll(keepingCapacity: true)
    }

    /// Reads the samples back in order, a chunk at a time.
    func reader() throws -> Reader { Reader(handle: try FileHandle(forReadingFrom: url), key: key) }

    final class Reader {
        private let handle: FileHandle
        private let key: SymmetricKey
        private var current: [Int16] = []
        private var position = 0
        init(handle: FileHandle, key: SymmetricKey) { self.handle = handle; self.key = key }
        deinit { try? handle.close() }

        /// The next `count` samples (fewer at the end).
        func read(_ count: Int) throws -> [Int16] {
            var result: [Int16] = []; result.reserveCapacity(count)
            while result.count < count {
                if position >= current.count {
                    guard let size = try handle.read(upToCount: 4), size.count == 4 else { break }
                    let length = Int(size.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
                    guard let sealed = try handle.read(upToCount: length), sealed.count == length else { throw StorageError.corruptHistory }
                    let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key)
                    current = plain.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { Int16(littleEndian: $0) } }
                    position = 0
                }
                let take = min(count - result.count, current.count - position)
                result.append(contentsOf: current[position..<(position + take)]); position += take
            }
            return result
        }
    }
}

/// A track's kept audio and where in the meeting it begins.
struct MeetingAudioTrack: Sendable {
    let file: SealedPCMFile
    /// Seconds from the meeting's start.
    let offset: Double
    var samples: Int { file.samples }
}

/// A meeting's recording kept on request: both tracks mixed into one, AAC, sealed with the History key in
/// `Meetings/<id>.enc` in Sayzen's data folder. Mixing and encoding happen in memory, so the sealed file is the only
/// one written. Deleting the note deletes it.
struct MeetingAudioStore {
    let directory: URL
    let key: () throws -> SymmetricKey?

    var folder: URL { directory.appendingPathComponent("Meetings", isDirectory: true) }

    static func valid(_ name: String) -> Bool {
        name == URL(fileURLWithPath: name).lastPathComponent && name.hasSuffix(".enc") && UUID(uuidString: String(name.dropLast(4))) != nil
    }

    /// Mixes the tracks, encodes the mix as AAC (a 16-bit WAV if the encoder fails) and seals it.
    func save(tracks: [MeetingAudioTrack]) throws -> String { try write(try sealed(tracks: tracks)) }

    /// The slow half of `save`, all of it in memory: the mix, encoded and sealed. Safe away from the main thread.
    func sealed(tracks: [MeetingAudioTrack]) throws -> Data {
        guard let sealing = try key() else { throw StorageError.invalidKey }
        let audio = try Self.encoded(tracks)
        guard let data = try AES.GCM.seal(audio, using: sealing).combined else { throw StorageError.corruptHistory }
        return data
    }

    /// The other half: the sealed recording written as a file of its own; returns its name.
    func write(_ sealed: Data) throws -> String {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = UUID().uuidString + ".enc"
        try sealed.write(to: folder.appendingPathComponent(name), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.appendingPathComponent(name).path)
        return name
    }

    /// A kept recording, opened: the AAC stream (or WAV) `save` sealed. Only in memory.
    func open(_ name: String) throws -> Data {
        guard Self.valid(name) else { throw StorageError.corruptHistory }
        guard let sealing = try key() else { throw StorageError.invalidKey }
        let sealed = try Data(contentsOf: folder.appendingPathComponent(name))
        return try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: sealing)
    }

    func remove(_ name: String) {
        guard Self.valid(name) else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
    }

    /// The mix as AAC in an ADTS stream, or as a WAV when AAC can't be made.
    static func encoded(_ tracks: [MeetingAudioTrack]) throws -> Data {
        if let encoder = ADTSEncoder() {
            var output = Data()
            do {
                try mix(tracks) { try encoder.encode($0, into: &output) }
                try encoder.finish(into: &output)
                if !output.isEmpty { return output }
            } catch {}
        }
        var pcm = Data()
        try mix(tracks) { chunk in for value in chunk { withUnsafeBytes(of: value.littleEndian) { pcm.append(contentsOf: $0) } } }
        return WAVFile.header(samples: pcm.count / 2, rate: 16_000) + pcm
    }

    /// Sums the tracks (each starting `offset` seconds into the meeting) a few seconds at a time, handing each mixed
    /// stretch on, so an hour's meeting is never in memory at once.
    static func mix(_ tracks: [MeetingAudioTrack], rate: Int = 16_000, _ emit: ([Int16]) throws -> Void) throws {
        let starts = tracks.map { Int(($0.offset * Double(rate)).rounded()) }
        let lengths = tracks.map(\.samples)
        let total = zip(lengths, starts).map { $0 + $1 }.max() ?? 0
        let readers = try tracks.map { try $0.file.reader() }
        let chunk = rate * 4
        var position = 0
        while position < total {
            let count = min(chunk, total - position)
            var mixed = [Int32](repeating: 0, count: count)
            for (index, reader) in readers.enumerated() {
                let from = max(position, starts[index]), to = min(position + count, starts[index] + lengths[index])
                guard to > from else { continue }
                for (offset, value) in try reader.read(to - from).enumerated() { mixed[from - position + offset] += Int32(value) }
            }
            try emit(mixed.map { Int16(clamping: $0) })
            position += count
        }
    }
}

/// 16 kHz mono 16-bit samples to AAC-LC at 24 kbit/s, framed as ADTS so the stream plays on its own, in memory.
final class ADTSEncoder {
    private let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let output: AVAudioFormat
    private let converter: AVAudioConverter
    private var queued: [AVAudioPCMBuffer] = []
    private var ended = false

    init?() {
        var description = AudioStreamBasicDescription(mSampleRate: 16_000, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
                                                      mBytesPerPacket: 0, mFramesPerPacket: 1_024, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let output = AVAudioFormat(streamDescription: &description), let converter = AVAudioConverter(from: input, to: output) else { return nil }
        converter.bitRate = 24_000
        self.output = output; self.converter = converter
    }

    func encode(_ samples: [Int16], into data: inout Data) throws {
        guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let channel = buffer.floatChannelData![0]
        for (index, value) in samples.enumerated() { channel[index] = Float(value) / Float(Int16.max) }
        queued.append(buffer)
        try drain(into: &data)
    }

    func finish(into data: inout Data) throws {
        ended = true
        try drain(into: &data)
    }

    private func drain(into data: inout Data) throws {
        while true {
            let packet = AVAudioCompressedBuffer(format: output, packetCapacity: 64, maximumPacketSize: max(converter.maximumOutputPacketSize, 1_536))
            var failure: NSError?
            let status = converter.convert(to: packet, error: &failure) { [self] _, state in
                if !queued.isEmpty { state.pointee = .haveData; return queued.removeFirst() }
                state.pointee = ended ? .endOfStream : .noDataNow
                return nil
            }
            if status == .error { throw failure ?? CaptureError.cannotRecord }
            append(packet, to: &data)
            if status == .inputRanDry || status == .endOfStream || packet.packetCount == 0 { return }
        }
    }

    private func append(_ packet: AVAudioCompressedBuffer, to data: inout Data) {
        guard let descriptions = packet.packetDescriptions else { return }
        let bytes = packet.data.assumingMemoryBound(to: UInt8.self)
        for index in 0..<Int(packet.packetCount) {
            let description = descriptions[index]
            let size = Int(description.mDataByteSize), length = size + 7
            // ADTS: sync word, MPEG-4, no CRC; AAC LC (profile 1), 16 kHz (index 8), one channel; the frame's length.
            data.append(contentsOf: [0xFF, 0xF1, UInt8((1 << 6) | (8 << 2) | 0), UInt8((1 << 6) | ((length >> 11) & 0x03)),
                                     UInt8((length >> 3) & 0xFF), UInt8(((length & 0x07) << 5) | 0x1F), 0xFC])
            data.append(bytes + Int(description.mStartOffset), count: size)
        }
    }
}

/// A kept recording as a file the person can open anywhere. It is stored as a bare AAC stream (ADTS); what leaves
/// Sayzen is the same AAC frames, untouched, in an MPEG-4 container (.m4a), which every player opens and can seek in.
enum MeetingAudioExport {
    /// The file's bytes and its extension: "m4a" for a recording kept as AAC, "wav" for one kept as WAV (the
    /// encoder failed that day), and the stream as it is ("aac") if its frames can't be read.
    static func file(_ stored: Data) -> (data: Data, fileExtension: String) {
        if stored.starts(with: Array("RIFF".utf8)) { return (stored, "wav") }
        guard let stream = ADTSStream(stored), let container = M4AContainer.file(stream) else { return (stored, "aac") }
        return (container, "m4a")
    }

    /// A file name from a note's title: no path separators, never empty, not too long.
    static func fileName(title: String, fileExtension: String) -> String {
        let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/:\\\n\r\0")).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))
        return (cleaned.isEmpty ? "Meeting" : String(cleaned.prefix(80))) + "." + fileExtension
    }
}

/// The AAC frames of an ADTS stream: where each one's data is, and the stream's sample rate and channels.
struct ADTSStream {
    static let rates = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350]
    let data: Data
    /// Each frame's bytes, without its ADTS header.
    let frames: [Range<Int>]
    let objectType: Int
    let rateIndex: Int
    let channels: Int
    var sampleRate: Int { Self.rates[rateIndex] }

    /// nil unless the whole of `data` is ADTS frames of one kind, one AAC block each.
    init?(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 7 else { return nil }
        var position = 0, kind: (Int, Int, Int)?, frames: [Range<Int>] = []
        while position < bytes.count {
            guard position + 7 <= bytes.count, bytes[position] == 0xFF, bytes[position + 1] & 0xF6 == 0xF0 else { return nil }
            let header = bytes[position + 1] & 0x01 == 1 ? 7 : 9
            let object = Int(bytes[position + 2] >> 6) + 1, rate = Int((bytes[position + 2] >> 2) & 0x0F)
            let channels = Int((bytes[position + 2] & 0x01) << 2) | Int(bytes[position + 3] >> 6)
            let length = (Int(bytes[position + 3] & 0x03) << 11) | (Int(bytes[position + 4]) << 3) | Int(bytes[position + 5] >> 5)
            guard rate < Self.rates.count, channels > 0, bytes[position + 6] & 0x03 == 0, length > header, position + length <= bytes.count else { return nil }
            if let kind { guard kind == (object, rate, channels) else { return nil } } else { kind = (object, rate, channels) }
            frames.append((position + header)..<(position + length))
            position += length
        }
        guard let kind, !frames.isEmpty else { return nil }
        self.data = data; self.frames = frames; objectType = kind.0; rateIndex = kind.1; channels = kind.2
    }
}

/// The smallest MPEG-4 audio file (ISO 14496-12 and -14): `ftyp`, a `moov` describing one AAC track whose frames
/// are 1,024 samples each, then the frames in `mdat`. Made in memory; nothing is decoded or encoded again.
enum M4AContainer {
    static func file(_ stream: ADTSStream) -> Data? {
        let sizes = stream.frames.map(\.count), payload = sizes.reduce(0, +)
        // 32-bit sizes and offsets: far beyond any meeting at 24 kbit/s.
        guard payload < 0x7000_0000, let count = UInt32(exactly: sizes.count) else { return nil }
        let rate = UInt32(stream.sampleRate), duration = count * 1_024
        func number<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        func box(_ type: String, _ contents: Data...) -> Data {
            let body = contents.reduce(Data(), +)
            return number(UInt32(body.count + 8)) + Data(type.utf8) + body
        }
        /// A box with a version and flags.
        func full(_ type: String, flags: UInt32 = 0, _ contents: Data...) -> Data { box(type, number(flags), contents.reduce(Data(), +)) }
        func descriptor(_ tag: UInt8, _ contents: Data) -> Data { Data([tag, 0x80, 0x80, 0x80, UInt8(contents.count)]) + contents }
        let zeros = { (count: Int) in Data(count: count) }
        let matrix = number(UInt32(0x0001_0000)) + zeros(12) + number(UInt32(0x0001_0000)) + zeros(12) + number(UInt32(0x4000_0000))

        // What the decoder needs: the object type, the rate and the channels (AudioSpecificConfig, 2 bytes).
        let config = Data([UInt8((stream.objectType << 3) | (stream.rateIndex >> 1)), UInt8(((stream.rateIndex & 1) << 7) | (stream.channels << 3))])
        let average = UInt32(duration > 0 ? Double(payload) * 8 * Double(rate) / Double(duration) : 0)
        let highest = UInt32(Double(sizes.max() ?? 0) * 8 * Double(rate) / 1_024)
        let decoder = descriptor(0x04, Data([0x40, 0x15]) + zeros(3) + number(highest) + number(average) + descriptor(0x05, config))
        let esds = full("esds", descriptor(0x03, number(UInt16(1)) + Data([0]) + decoder + descriptor(0x06, Data([0x02]))))
        let mp4a = box("mp4a", zeros(6), number(UInt16(1)), zeros(8), number(UInt16(stream.channels)), number(UInt16(16)), zeros(4), number(rate << 16), esds)
        let stbl = { (chunkOffset: UInt32) in
            box("stbl",
                full("stsd", number(UInt32(1)), mp4a),
                full("stts", number(UInt32(1)), number(count), number(UInt32(1_024))),
                full("stsc", number(UInt32(1)), number(UInt32(1)), number(count), number(UInt32(1))),
                full("stsz", number(UInt32(0)), number(count), sizes.reduce(into: Data(capacity: sizes.count * 4)) { $0.append(number(UInt32($1))) }),
                full("stco", number(UInt32(1)), number(chunkOffset)))
        }
        let moov = { (chunkOffset: UInt32) in
            box("moov",
                full("mvhd", zeros(8), number(rate), number(duration), number(UInt32(0x0001_0000)), number(UInt16(0x0100)), zeros(10), matrix, zeros(24), number(UInt32(2))),
                box("trak",
                    full("tkhd", flags: 7, zeros(8), number(UInt32(1)), zeros(4), number(duration), zeros(8), number(UInt16(0)), number(UInt16(0)),
                         number(UInt16(0x0100)), zeros(2), matrix, zeros(8)),
                    box("mdia",
                        full("mdhd", zeros(8), number(rate), number(duration), number(UInt16(0x55C4)), zeros(2)),
                        full("hdlr", zeros(4), Data("soun".utf8), zeros(12), Data("Sayzen\0".utf8)),
                        box("minf",
                            full("smhd", zeros(4)),
                            box("dinf", full("dref", number(UInt32(1)), full("url ", flags: 1))),
                            stbl(chunkOffset)))))
        }
        let ftyp = box("ftyp", Data("M4A ".utf8), number(UInt32(0)), Data("M4A mp42isom".utf8))
        // The frames follow `moov`, so where they start depends on its size, which doesn't depend on where they start.
        let offset = UInt32(ftyp.count + moov(0).count + 8)
        var file = ftyp + moov(offset) + number(UInt32(payload + 8)) + Data("mdat".utf8)
        file.reserveCapacity(file.count + payload)
        for frame in stream.frames { file.append(stream.data[(stream.data.startIndex + frame.lowerBound)..<(stream.data.startIndex + frame.upperBound)]) }
        return file
    }
}

/// The temporary files a meeting's tracks wait in while Keep the audio is on (`SealedPCMFile`). Their key lives only
/// in memory, so the ones a crash leaves can never be opened: they go at the next launch. The kept recordings in
/// `Meetings/` are another thing, and nothing here touches them.
enum MeetingTrackFiles {
    static func isOne(_ name: String) -> Bool { name.hasPrefix("sayzen-meeting-") && name.hasSuffix(".sealed") }

    /// Removes the leftovers in `directory` (files only), leaving anything written in the last minute: it may be in use.
    @discardableResult static func removeLeftovers(in directory: URL, now: Date = Date()) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter(isOne).reduce(0) { count, name in
            let file = directory.appendingPathComponent(name)
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true, now.timeIntervalSince(values?.contentModificationDate ?? .distantPast) > 60 else { return count }
            return (try? FileManager.default.removeItem(at: file)) != nil ? count + 1 : count
        }
    }
}

extension WAVFile {
    /// The 44-byte header of a 16-bit mono WAV holding `samples` samples.
    static func header(samples: Int, rate: Int) -> Data {
        var data = Data(capacity: 44)
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = samples * 2
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + bytes)); data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(rate)); append(UInt32(rate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(bytes))
        return data
    }
}
