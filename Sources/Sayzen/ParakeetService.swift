import Combine
import Foundation
@preconcurrency import FluidAudio

/// Where Parakeet's files live under Sayzen's models folder, and whether they are all there. FluidAudio downloads
/// `FluidInference/parakeet-tdt-0.6b-v2-coreml` into `<parent>/parakeet-tdt-0.6b-v2` (`Repo.parakeetV2.folderName`),
/// streaming each file through `<file>.partial` until it is complete. Sayzen's parent is `<models>/parakeet`.
enum ParakeetModelFiles {
    /// The Core ML models Parakeet TDT v2 needs (`ModelNames.ASR.requiredModels`), each a compiled `.mlmodelc` folder.
    static let compiledModels = ["Preprocessor", "Encoder", "Decoder", "JointDecision"]
    /// Token ids to text, kept beside the models.
    static let vocabulary = ModelNames.ASR.vocabularyFile

    /// The folder FluidAudio is told to download into: the repository's folder goes inside it.
    static func parent(in modelsDirectory: URL) -> URL {
        modelsDirectory.appendingPathComponent("parakeet", isDirectory: true)
    }
    /// The model's own folder, the only one deleting it removes.
    static func folder(in modelsDirectory: URL) -> URL {
        parent(in: modelsDirectory).appendingPathComponent(Repo.parakeetV2.folderName, isDirectory: true)
    }

    /// Whether the folder holds every file Parakeet needs to load: the vocabulary and, for each Core ML model, its
    /// compiled description, program and non-empty weights, with no download still under way inside it.
    static func isComplete(_ folder: URL, fileManager: FileManager = .default) -> Bool {
        guard WhisperModelFiles.nonEmptyFile(folder.appendingPathComponent(vocabulary), fileManager) else { return false }
        let complete = compiledModels.allSatisfy { name in
            let compiled = folder.appendingPathComponent("\(name).mlmodelc", isDirectory: true)
            return WhisperModelFiles.compiledModelFiles.allSatisfy { WhisperModelFiles.nonEmptyFile(compiled.appendingPathComponent($0), fileManager) }
        }
        return complete && !hasPartialFiles(folder, fileManager: fileManager)
    }

    /// Whether an interrupted download left `*.partial` files in the folder.
    static func hasPartialFiles(_ folder: URL, fileManager: FileManager = .default) -> Bool {
        guard let files = fileManager.enumerator(at: folder, includingPropertiesForKeys: nil) else { return false }
        for case let file as URL in files where file.pathExtension == "partial" { return true }
        return false
    }
}

/// One stretch of what Parakeet heard: a SentencePiece token with when it was said, in seconds from the first sample.
/// A token that begins a word starts with a space (FluidAudio turns SentencePiece's "▁" into one).
struct ParakeetToken: Equatable, Sendable {
    var text: String
    var start: Double
    var end: Double
}

/// What one Parakeet pass heard.
struct ParakeetTranscript: Equatable, Sendable {
    var text: String
    var tokens: [ParakeetToken]

    /// The tokens joined into words, each timed from its first token's start to its last token's end. A token that
    /// does not begin a word ("ing", ",", "'s") belongs to the word before it.
    static func words(_ tokens: [ParakeetToken]) -> [LiveWords.Word] {
        var words: [LiveWords.Word] = [], startsWord = true
        for token in tokens {
            let piece = token.text.replacingOccurrences(of: "\u{2581}", with: " ")
            if piece.first?.isWhitespace == true { startsWord = true }
            let text = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text != "<unk>" else { continue }
            if startsWord || words.isEmpty {
                words.append(LiveWords.Word(text: text, start: token.start, end: max(token.end, token.start)))
            } else {
                words[words.count - 1].text += text
                words[words.count - 1].end = max(words[words.count - 1].end, token.end)
            }
            startsWord = false
        }
        return words
    }
}

/// A loaded Parakeet, ready to transcribe 16 kHz mono audio.
protocol ParakeetEngine: AnyObject, Sendable {
    func transcribe(samples: [Float]) async throws -> ParakeetTranscript
    func transcribe(file: URL) async throws -> ParakeetTranscript
    /// Frees the Core ML models.
    func unload() async
}

/// Downloads Parakeet into a parent folder and returns the model's folder. Progress is 0…1.
typealias ParakeetModelDownloader = @MainActor (_ parent: URL, _ progress: @escaping @Sendable (Double) -> Void) async throws -> URL
/// Loads the model in a complete folder.
typealias ParakeetEngineLoader = @MainActor (_ folder: URL) async throws -> any ParakeetEngine

/// FluidAudio's `AsrManager` with the v2 (English) models loaded from Sayzen's own folder.
final class FluidParakeetEngine: ParakeetEngine, @unchecked Sendable {
    private let manager: AsrManager

    private init(manager: AsrManager) { self.manager = manager }

    /// Loads the four compiled models and the vocabulary from exactly this folder, never from the network.
    static func load(_ folder: URL) async throws -> any ParakeetEngine {
        let models = try await Task.detached(priority: .userInitiated) { try AsrModels.loadLocal(from: folder, version: .v2) }.value
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        return FluidParakeetEngine(manager: manager)
    }

    /// Downloads only Parakeet's files: the four models and the vocabulary at the repository's root. FluidAudio's
    /// repository download reports its transfer over 0…0.5 (`ProgressReporter(downloadPhaseWeight: 0.5)` in
    /// `ModelHub.download`, FluidAudio 0.18.0), leaving the rest to the Core ML compile it does not run here.
    static func download(into parent: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try await ModelHub.download(.parakeetV2, to: parent, progressHandler: { update in
            if case .downloading = update.phase { progress(min(1, max(0, update.fractionCompleted / 0.5))) }
        })
        return parent.appendingPathComponent(Repo.parakeetV2.folderName, isDirectory: true)
    }

    func transcribe(samples: [Float]) async throws -> ParakeetTranscript {
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        return Self.transcript(try await manager.transcribe(samples, decoderState: &state))
    }

    func transcribe(file: URL) async throws -> ParakeetTranscript {
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        return Self.transcript(try await manager.transcribe(file, decoderState: &state))
    }

    func unload() async { await manager.cleanup() }

    private static func transcript(_ result: ASRResult) -> ParakeetTranscript {
        ParakeetTranscript(text: result.text, tokens: (result.tokenTimings ?? []).map {
            ParakeetToken(text: $0.token, start: $0.startTime, end: $0.endTime)
        })
    }
}

/// NVIDIA's Parakeet TDT 0.6B v2: English only, on this Mac through Core ML. It takes no prompt, so Dictionary words
/// are put right after it by the same pass that follows Whisper (`TextRules`).
@MainActor
final class ParakeetService: ObservableObject {
    @Published private(set) var isReady = false
    @Published private(set) var status = "Parakeet is not loaded"
    @Published private(set) var stage = WhisperStage.idle
    /// The download's completed fraction (0…1) while files download, otherwise nil.
    @Published private(set) var downloadProgress: Double?

    private var engine: (any ParakeetEngine)?
    private var loadedModel: String?
    private var generation = UUID()
    private var preparation: Task<Void, Error>?
    /// A preparation that was cancelled and may still be cleaning up its download.
    private var draining: Task<Void, Error>?
    private var isDownloading = false
    private let modelsDirectory: URL
    private let download: ParakeetModelDownloader
    private let loadEngine: ParakeetEngineLoader

    /// The model whose engine is loaded, if any.
    var loadedModelName: String? { engine == nil ? nil : loadedModel }
    /// Where the model's files are kept.
    var folder: URL { ParakeetModelFiles.folder(in: modelsDirectory) }

    init(modelsDirectory: URL, download: ParakeetModelDownloader? = nil, load: ParakeetEngineLoader? = nil) {
        self.modelsDirectory = modelsDirectory
        self.download = download ?? { parent, progress in try await FluidParakeetEngine.download(into: parent, progress: progress) }
        self.loadEngine = load ?? { folder in try await FluidParakeetEngine.load(folder) }
    }

    /// Loads Parakeet, downloading it first when its files are not here, then warms it up. A second call while it is
    /// being prepared waits for that preparation.
    func prepare(model: String) async throws {
        guard model == SpeechModelCatalog.parakeet else { throw ProviderError.missingModel }
        // A cancelled preparation may still be unwinding: its download removes what it left only once it has stopped,
        // and that must never land on the files of the preparation that replaces it.
        while let draining {
            _ = await draining.result
            if self.draining == draining { self.draining = nil }
        }
        if engine != nil, isReady { return }
        if let preparation {
            try await Self.join(preparation)
            return
        }
        let operation = UUID()
        generation = operation
        isReady = false; engine = nil; loadedModel = nil; isDownloading = false
        stage = .loading; downloadProgress = nil
        status = "Preparing Parakeet…"
        let parent = ParakeetModelFiles.parent(in: modelsDirectory)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let task = Task<Void, Error> { [self] in
            do {
                var folder = self.folder
                if !ParakeetModelFiles.isComplete(folder) {
                    self.isDownloading = true
                    self.stage = .downloading; self.downloadProgress = 0
                    self.status = "Downloading Parakeet…"
                    do {
                        folder = try await self.download(parent) { [weak self] fraction in
                            Task { @MainActor [weak self] in
                                guard let self, self.generation == operation, self.isDownloading else { return }
                                self.downloadProgress = min(1, max(0, fraction))
                                self.status = "Downloading Parakeet… \(Int(fraction * 100))%"
                            }
                        }
                        try Task.checkCancellation()
                    } catch {
                        // A cancelled download leaves nothing behind, so the model reads as not downloaded again.
                        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                            self.removePartialDownload()
                            throw CancellationError()
                        }
                        throw error
                    }
                    guard ParakeetModelFiles.isComplete(folder) else { throw ProviderError.incompleteModelDownload }
                }
                try Task.checkCancellation()
                guard self.generation == operation else { throw CancellationError() }
                self.isDownloading = false
                self.stage = .loading; self.downloadProgress = nil
                self.status = "Loading Parakeet on this Mac…"
                let loaded = try await self.loadEngine(folder)
                try Task.checkCancellation()
                guard self.generation == operation else { await loaded.unload(); throw CancellationError() }
                // The first pass pays Core ML's one-time costs; it is paid here, never on the person's first sentence.
                _ = try? await loaded.transcribe(samples: [Float](repeating: 0, count: 24_000))
                try Task.checkCancellation()
                guard self.generation == operation else { await loaded.unload(); throw CancellationError() }
                self.engine = loaded
                self.loadedModel = SpeechModelCatalog.parakeet
                self.isReady = true
                self.stage = .ready; self.downloadProgress = nil
                self.status = "Parakeet · runs locally"
                self.preparation = nil
            } catch {
                if self.generation == operation {
                    self.isReady = false; self.isDownloading = false
                    self.engine = nil; self.loadedModel = nil
                    self.stage = error is CancellationError ? .idle : .failed; self.downloadProgress = nil
                    self.status = error is CancellationError ? "Parakeet preparation cancelled" : "Parakeet could not load. Try preparing the model again."
                    self.preparation = nil
                }
                throw error
            }
        }
        preparation = task
        try await Self.join(task)
        guard generation == operation else { throw CancellationError() }
    }

    /// Waits for a preparation; cancelling the waiter cancels the preparation, as with Whisper.
    private static func join(_ task: Task<Void, Error>) async throws {
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
    }

    func isPreparing(_ model: String) -> Bool { preparation != nil && model == SpeechModelCatalog.parakeet }

    /// Whether every file Parakeet needs is on this Mac.
    func hasCachedModel(_ model: String) -> Bool {
        model == SpeechModelCatalog.parakeet && ParakeetModelFiles.isComplete(folder)
    }

    /// Whether the model's folder is here but misses files. A download under way is not counted.
    func hasIncompleteModel(_ model: String) -> Bool {
        guard model == SpeechModelCatalog.parakeet, !isPreparing(model), !hasCachedModel(model) else { return false }
        return FileManager.default.fileExists(atPath: folder.path)
    }

    /// Removes what an unfinished download left. A complete model is never touched.
    func removePartialDownload() {
        guard !ParakeetModelFiles.isComplete(folder), WhisperModelFiles.isInside(folder, modelsDirectory),
              FileManager.default.fileExists(atPath: folder.path) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Removes the model's folder, and only that; a loaded copy is unloaded first.
    func deleteModel(_ model: String) throws {
        guard model == SpeechModelCatalog.parakeet else { return }
        if loadedModel == model || preparation != nil { unload() }
        if WhisperModelFiles.isInside(folder, modelsDirectory), FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }

    /// The words in a recording. Parakeet hears English whatever `language` says, and takes no prompt.
    func transcribe(audioPath: String) async throws -> String {
        guard let engine, isReady else { throw ProviderError.modelNotReady }
        let operation = generation
        try Task.checkCancellation()
        let result: ParakeetTranscript
        do { result = try await engine.transcribe(file: URL(fileURLWithPath: audioPath)) }
        catch ASRError.invalidAudioData { throw ProviderError.emptyTranscription }
        try Task.checkCancellation()
        guard generation == operation else { throw CancellationError() }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ProviderError.emptyTranscription }
        return text
    }

    /// The words in audio already in memory (16 kHz mono), as `transcribe(audioPath:)` hears a file; nothing is written.
    func transcribe(samples: [Float]) async throws -> String {
        guard let engine, isReady else { throw ProviderError.modelNotReady }
        let operation = generation
        try Task.checkCancellation()
        // FluidAudio refuses audio under 0.3 s; a short piece is padded with silence, as the live pass does.
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)
        let padded = samples.count >= minimum ? samples : samples + [Float](repeating: 0, count: minimum - samples.count)
        let result: ParakeetTranscript
        do { result = try await engine.transcribe(samples: padded) }
        catch ASRError.invalidAudioData { throw ProviderError.emptyTranscription }
        try Task.checkCancellation()
        guard generation == operation else { throw CancellationError() }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ProviderError.emptyTranscription }
        return text
    }

    /// A quick transcript of in-memory audio while the person is still speaking, each word timed from the first
    /// sample (`LiveWords`). Parakeet's token timings come with every pass at no extra cost.
    func preview(samples: [Float]) async throws -> LivePreview {
        guard let engine, isReady else { throw ProviderError.modelNotReady }
        let operation = generation
        // FluidAudio refuses audio under 0.3 s; a short check for "enter" is padded with silence instead.
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)
        let padded = samples.count >= minimum ? samples : samples + [Float](repeating: 0, count: minimum - samples.count)
        let result = try await engine.transcribe(samples: padded)
        try Task.checkCancellation()
        guard generation == operation else { throw CancellationError() }
        return LivePreview(text: result.text.trimmingCharacters(in: .whitespacesAndNewlines), words: ParakeetTranscript.words(result.tokens))
    }

    func unload() {
        generation = UUID()
        if let preparation { preparation.cancel(); draining = preparation }
        preparation = nil
        isDownloading = false
        if let engine { Task { await engine.unload() } }
        engine = nil; loadedModel = nil
        isReady = false
        stage = .idle; downloadProgress = nil
        status = "Parakeet is not loaded"
    }
}
