import Foundation
import WhisperKit
import XCTest
@testable import Sayzen

/// SAYZEN_SPEECH_REAL=1 swift test --filter ComputerSpeechTests
/// Local Whisper and file-only speech synthesis. No microphone, playback, provider or UI.
@MainActor final class ComputerSpeechTests: XCTestCase {
    func testOnlyShortSpeechBypassesWhispersTrailingWindow() throws {
        let options = WhisperVocabularyPrompt.decodingOptions(language: "en", promptTokens: [42])
        for count in [14_720, 16_000, 16_001] {
            let samples = [Float](repeating: 0.2, count: count)
            let final = try WhisperService.finalOptions(options, samples: samples)
            XCTAssertEqual(final.windowClipTime, count <= 16_000 ? 0 : options.windowClipTime)
            XCTAssertEqual(final.promptTokens, options.promptTokens)
            XCTAssertEqual(final.language, options.language)
        }
        for samples in [[], [Float](repeating: 0, count: 16_000), [Float](repeating: 0.5, count: 320)] {
            XCTAssertThrowsError(try WhisperService.finalOptions(options, samples: samples)) {
                XCTAssertEqual($0 as? ProviderError, .emptyTranscription)
            }
        }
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
