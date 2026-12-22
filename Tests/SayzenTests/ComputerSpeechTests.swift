import Foundation
import WhisperKit
import XCTest
@testable import Sayzen

/// SAYZEN_SPEECH_REAL=1 swift test --filter ComputerSpeechTests
/// Local Whisper and file-only speech synthesis. No microphone, playback, provider or UI.
@MainActor final class ComputerSpeechTests: XCTestCase {
    func testOnlyShortSpeechBypassesWhispersTrailingWindow() throws {
        let options = WhisperVocabularyPrompt.decodingOptions(language: "en", promptTokens: [42])
        // A voiced vowel with some room noise. Longer clips keep Whisper's usual trailing cutoff.
        let vowel = clip(duration: 0.6, signal: .voiced)
        for count in [14_720, 16_000, 16_001] {
            let samples = vowel + [Float](repeating: 0, count: count - vowel.count)
            let final = try WhisperService.finalOptions(options, samples: samples)
            XCTAssertEqual(final.windowClipTime, count <= 16_000 ? 0 : options.windowClipTime)
            XCTAssertEqual(final.promptTokens, options.promptTokens)
            XCTAssertEqual(final.language, options.language)
        }
        for samples in [[], [Float](repeating: 0, count: 16_000), [Float](repeating: 0.5, count: 320),
                        [Float](repeating: 0.2, count: 16_000)] {
            XCTAssertThrowsError(try WhisperService.finalOptions(options, samples: samples)) {
                XCTAssertEqual($0 as? ProviderError, .emptyTranscription)
            }
        }
    }

    func testBriefNoiseAndTonesCannotBecomeDictation() throws {
        let options = WhisperVocabularyPrompt.decodingOptions(language: "en", promptTokens: nil)
        for (index, signal) in [Signal.noise, .filtered, .tone].enumerated() {
            for (length, duration) in [0.19, 0.34, 0.6].enumerated() {
                let samples = clip(duration: duration, signal: signal, seed: UInt32(100 + index * 3 + length))
                var presence = SpeechPresence()
                samples.withUnsafeBufferPointer { presence.add($0) }
                XCTAssertTrue(presence.heard, "This fixture should pass the ordinary volume check")
                XCTAssertThrowsError(try WhisperService.finalOptions(options, samples: samples), "\(signal) \(duration)") {
                    XCTAssertEqual($0 as? ProviderError, .emptyTranscription)
                }
                XCTAssertEqual(try WhisperService.finalOptions(options, samples: samples + samples).windowClipTime,
                               options.windowClipTime)
            }
        }
    }

    private enum Signal { case noise, filtered, tone, voiced }

    private func clip(duration: Double, signal: Signal, seed: UInt32 = 100) -> [Float] {
        var state = seed, samples = [Float](repeating: 0, count: 14_720)
        var filtered: Float = 0
        for i in 0..<Int(16_000 * duration) {
            let t = Double(i) / 16_000
            state = state &* 1_664_525 &+ 1_013_904_223
            let noise = Float(state) / Float(UInt32.max) - 0.5
            filtered = 0.65 * filtered + 0.35 * noise
            let value: Float = switch signal {
            case .noise: noise
            case .filtered: filtered
            case .tone: Float(sin(2 * .pi * 370 * t))
            case .voiced: Float(sin(2 * .pi * 180 * t) + 0.5 * sin(2 * .pi * 360 * t)) + 0.4 * noise
            }
            samples[2_000 + i] = 0.19 * Float(sin(.pi * t / duration)) * value
        }
        return samples
    }

    func testDictationCorrectionAndSpokenStop() async throws {
        guard ProcessInfo.processInfo.environment["SAYZEN_SPEECH_REAL"] == "1" else {
            throw XCTSkip("Set SAYZEN_SPEECH_REAL=1 to exercise the installed Whisper model.")
        }
        let suite = "com.sayzen.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let whisper = WhisperService(defaults: defaults, download: { _, _, _ in throw ProviderError.modelNotReady })
        let model = "large-v3-v20240930_626MB"
        let tokenizer = whisper.directory.appendingPathComponent("models/openai/whisper-large-v3")
        guard whisper.hasCachedModel(model), ["config.json", "tokenizer.json", "tokenizer_config.json"].allSatisfy({
            FileManager.default.isReadableFile(atPath: tokenizer.appendingPathComponent($0).path)
        }) else { throw XCTSkip("Whisper \(model) and its tokenizer must already be installed.") }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sentence = "Meet me at the library on Friday morning."
        let file = try synthesize(sentence, in: folder)
        let correctionFile = try synthesize("Actually, sixteen points.", in: folder)
        let stopFile = try synthesize("Stop.", in: folder)
        let start = ContinuousClock.now
        try await whisper.prepare(model: model)
        print("Whisper \(model) load and warmup \(start.duration(to: .now))")

        let began = ContinuousClock.now
        let raw = try await whisper.transcribe(audioPath: file.path, language: "en")
        let text = TextRules.apply(SpokenEnter.stripping(raw), vocabulary: [], snippets: [])
        print("Dictation and local rules \(began.duration(to: .now)) — \(text)")
        XCTAssertEqual(words(text), words(sentence))

        for request in ["Open Calculator.", "Annotate my screen.", "Paste my last dictation."] {
            let sample = try synthesize(request, in: folder)
            let spoken = try await whisper.transcribe(audioPath: sample.path, language: "en")
            XCTAssertEqual(words(spoken), words(request))
        }

        var segmenter = UtteranceSegmenter()
        func hear(_ url: URL) async throws -> (text: String, samples: [Float]) {
            let speech = try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path)
            let quiet = [Float](repeating: 0, count: UtteranceSegmenter.rate)
            // Let Sayzen choose the actual clip length, including for a single short word.
            let clips = segmenter.append(quiet + speech + quiet).compactMap { event -> [Float]? in
                guard case let .utterance(utterance) = event else { return nil }
                return utterance.samples
            }
            XCTAssertEqual(clips.count, 1)
            let clip = try XCTUnwrap(clips.first)
            print("Assistant clip \(Double(clip.count) / Double(UtteranceSegmenter.rate)) s")
            let began = ContinuousClock.now
            let heard = AgentNameCorrection.correct(try await whisper.transcribe(samples: clip, language: "en"))
            print("Assistant transcription \(began.duration(to: .now)) — \(heard)")
            return (heard, clip)
        }

        let correction = try await hear(correctionFile).text
        XCTAssertTrue(["actually 16 points", "actually sixteen points"].contains(words(correction)))
        XCTAssertFalse(StopPhrase.cancelsRequest(correction))
        let stop = try await hear(stopFile)
        XCTAssertTrue(StopPhrase.cancelsRequest(stop.text), stop.text)

        // Held-key Commands transcribe a WAV. Replay the same short clip through that path.
        let wav = folder.appendingPathComponent("stop.wav")
        try WAVFile.write(stop.samples, to: wav)
        let commandBegan = ContinuousClock.now
        let command = try await whisper.transcribe(audioPath: wav.path, language: "en")
        print("Command transcription \(commandBegan.duration(to: .now)) — \(command)")
        XCTAssertTrue(StopPhrase.cancelsRequest(AgentNameCorrection.correct(SpokenEnter.stripping(command))), command)

        // The same words that Whisper invents on noise must still pass when actually spoken.
        let thanks = try synthesize("Thank you.", in: folder)
        let samples = try AudioProcessor.loadAudioAsFloatArray(fromPath: thanks.path)
        XCTAssertLessThanOrEqual(samples.count, WhisperKit.sampleRate)
        let fromMemory = try await whisper.transcribe(samples: samples, language: "en")
        let fromFile = try await whisper.transcribe(audioPath: thanks.path, language: "en")
        XCTAssertEqual(words(fromMemory), "thank you")
        XCTAssertEqual(words(fromFile), "thank you")
    }

    private func words(_ text: String) -> String {
        text.lowercased().split { $0.isWhitespace || $0.isPunctuation }.joined(separator: " ")
    }

    private func synthesize(_ text: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(UUID().uuidString + ".aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.environment = [:]
        say.arguments = ["-v", "Samantha", "-o", url.path, text]
        let finished = DispatchSemaphore(value: 0)
        say.terminationHandler = { _ in finished.signal() }
        try say.run()
        guard finished.wait(timeout: .now() + 10) == .success else {
            if say.isRunning { say.terminate() }
            throw XCTSkip("The local Samantha voice timed out while writing the fixture.")
        }
        guard say.terminationStatus == 0 else { throw CaptureError.cannotRecord }
        return url
    }
}
