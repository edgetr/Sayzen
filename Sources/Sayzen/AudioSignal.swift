import Accelerate
import Foundation

/// A frame measured from PCM samples. Bars represent consecutive time slices,
/// not a synthetic animation or frequency spectrum.
struct AudioSignalFrame: Equatable, Sendable {
    let bars: [Float]
    let rms: Float
    let peak: Float

    static func silence(barCount: Int = 10) -> Self {
        Self(bars: Array(repeating: 0, count: max(1, barCount)), rms: 0, peak: 0)
    }
}

/// Whether a recording has any speech in it. Whisper writes words for near-silence ("Thank you."), and Commands would
/// answer them, so a recording that never rose above the room is dropped before it is transcribed. Speech is some
/// 20 ms blocks with sound above the level a pause sits under (`SpeechPause.quietLevel`): more than a key's click.
struct SpeechPresence: Sendable {
    static let blockLength = 320
    /// How much sound counts as speech, in seconds.
    static let speechSeconds = 0.12
    private var peak: Float = 0
    private var count = 0
    private var voicedBlocks = 0

    var heard: Bool { Double(voicedBlocks * Self.blockLength) / 16_000 >= Self.speechSeconds }

    mutating func add(_ samples: UnsafeBufferPointer<Float>) {
        guard !heard else { return }
        for sample in samples {
            peak = max(peak, abs(sample)); count += 1
            if count == Self.blockLength {
                if peak > SpeechPause.quietLevel { voicedBlocks += 1 }
                peak = 0; count = 0
            }
        }
    }

    /// Only for subsecond Whisper input, after the volume check. Look for at least 80 ms of
    /// voicing. Noise rarely repeats at a pitch period, while a steady tone repeats almost exactly.
    static func hasVoicing(_ samples: [Float]) -> Bool {
        let periods = 32...320 // 2–20 ms at 16 kHz (50–500 Hz)
        var voiced = 0
        let lastStart = samples.count - blockLength - periods.upperBound
        for start in stride(from: 0, through: lastStart, by: blockLength) {
            let frame = samples[start..<(start + blockLength)]
            guard vDSP.maximumMagnitude(frame) > SpeechPause.quietLevel else { continue }
            let energy = vDSP.sumOfSquares(frame)
            var best: Float = 0
            for lag in periods {
                let delayed = samples[(start + lag)..<(start + lag + blockLength)]
                let norm = sqrt(energy * vDSP.sumOfSquares(delayed))
                if norm > 0 { best = max(best, vDSP.dot(frame, delayed) / norm) }
            }
            if (0.6...0.995).contains(best) {
                voiced += 1
                if voiced == 4 { return true }
            }
        }
        return false
    }
}

struct AudioSignalMeter: Sendable {
    let barCount: Int
    let floorDecibels: Float

    init(barCount: Int = 10, floorDecibels: Float = -60) {
        self.barCount = max(1, barCount)
        self.floorDecibels = min(-1, floorDecibels.isFinite ? floorDecibels : -60)
    }

    func measure(samples: [Float]) -> AudioSignalFrame {
        samples.withUnsafeBufferPointer { measure(samples: $0) }
    }

    func measure(samples: UnsafeBufferPointer<Float>) -> AudioSignalFrame {
        guard !samples.isEmpty else { return .silence(barCount: barCount) }
        var bars = [Float](repeating: 0, count: barCount)
        var totalSquare: Double = 0
        var peak: Float = 0
        for index in 0..<barCount {
            let start = index * samples.count / barCount
            let end = (index + 1) * samples.count / barCount
            guard end > start else { continue }
            var binSquare: Double = 0
            for sampleIndex in start..<end {
                let raw = samples[sampleIndex]
                let sample = raw.isFinite ? min(1, max(-1, raw)) : 0
                binSquare += Double(sample) * Double(sample)
                peak = max(peak, abs(sample))
            }
            totalSquare += binSquare
            let rms = Float(sqrt(binSquare / Double(end - start)))
            bars[index] = normalized(rms)
        }
        return AudioSignalFrame(bars: bars, rms: Float(sqrt(totalSquare / Double(samples.count))), peak: peak)
    }

    private func normalized(_ magnitude: Float) -> Float {
        guard magnitude > 0 else { return 0 }
        let decibels = 20 * log10(magnitude)
        return max(0, min(1, (decibels - floorDecibels) / -floorDecibels))
    }
}
