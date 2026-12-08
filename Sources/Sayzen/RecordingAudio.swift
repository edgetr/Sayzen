import AVFoundation
import Foundation

/// Recordings kept in History: AAC in an MP4 box (about a tenth of the 16-bit WAV that was recorded), sealed like
/// everything else. Older recordings are WAV; readers tell them apart by the first bytes.
enum RecordingAudio {
    static func isMP4(_ data: Data) -> Bool { data.count > 8 && data[data.startIndex + 4..<data.startIndex + 8].elementsEqual("ftyp".utf8) }
    static func fileExtension(_ data: Data) -> String { isMP4(data) ? "m4a" : "wav" }

    /// The recording as AAC, or nil when it can't be converted (it is then kept as it was).
    static func compressed(_ source: URL) -> Data? {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-aac-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: output) }
        do {
            try encode(source, to: output)
            let data = try Data(contentsOf: output)
            return isMP4(data) && !data.isEmpty ? data : nil
        } catch { return nil }
    }

    private static func encode(_ source: URL, to output: URL) throws {
        let input = try AVAudioFile(forReading: source)
        let format = input.processingFormat
        guard format.channelCount == 1, input.length > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 24_000]
        // The writer is closed (and its file finished) when this scope ends.
        let writer = try AVAudioFile(forWriting: output, settings: settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384) else { throw CocoaError(.fileWriteUnknown) }
        while input.framePosition < input.length {
            try input.read(into: buffer)
            if buffer.frameLength == 0 { break }
            try writer.write(from: buffer)
        }
    }
}

/// A recording made small for History while it is being transcribed, off the main thread. Converting it after the
/// words had been pasted held the main thread, and the key listener on it, for as long as the conversion took (about
/// a tenth of a second for three minutes of speech). By the time History wants it, it is ready; if it isn't, or it
/// couldn't be converted, the caller converts it itself as before.
final class PreparedRecording: @unchecked Sendable {
    private let lock = NSLock()
    private var audio: Data?

    init(_ recording: URL) {
        DispatchQueue.global(qos: .utility).async { [self] in
            let converted = RecordingAudio.compressed(recording)
            lock.withLock { audio = converted }
        }
    }

    /// The converted recording, if it is ready now.
    func ready() -> Data? { lock.withLock { audio } }
}
