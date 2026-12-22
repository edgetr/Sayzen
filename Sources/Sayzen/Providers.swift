import Combine
import Foundation
import WhisperKit

enum ProviderError: LocalizedError, Equatable {
    case missingAPIKey
    case missingModel
    case invalidResponse
    case httpStatus(Int)
    case streamError
    case interruptedStream
    case emptyResponse
    case emptyTranscription
    case modelNotReady
    case incompleteModelDownload
    case invalidToolInput
    case toolLimitReached
    /// The answer ended for another reason than finishing (it ran out of room).
    case incompleteAnswer
    /// The model declined the request. Asking the same again normally ends the same way.
    case refused
    /// The model needs 30-day data retention at Anthropic and the key's organization or workspace has none.
    case dataRetentionRequired

    /// The stop reasons of an answer that finished; any other (max_tokens, refusal, pause_turn…) left it unfinished.
    private static let finishedStopReasons: Set<String> = ["end_turn", "stop_sequence", "tool_use"]

    /// Why an answer with this stop reason can't be used, or nil for one that finished.
    static func unfinished(_ stopReason: String?) -> ProviderError? {
        guard let stopReason, !finishedStopReasons.contains(stopReason) else { return nil }
        return stopReason == "refusal" ? .refused : .incompleteAnswer
    }

    /// The error for a refused Messages request. The body is only looked at here, to tell the one cause that has its
    /// own message, and never kept, shown or logged: it can repeat parts of the request. Anthropic documents no error
    /// code for this cause, so its message is searched; if the wording changes, the plain status is shown again.
    static func http(_ status: Int, body: Data) -> ProviderError {
        guard status == 400, let value = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = value["error"] as? [String: Any], error["type"] as? String == "invalid_request_error",
              let message = error["message"] as? String,
              message.range(of: "data retention", options: .caseInsensitive) != nil else { return .httpStatus(status) }
        return .dataRetentionRequired
    }

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "Add the selected provider's API key in Settings."
        case .missingModel: return "Choose a model in Settings."
        case .invalidResponse: return "The provider returned an unexpected response."
        case .httpStatus(401): return "Anthropic rejected this API key. Check it in Settings."
        case .httpStatus(403): return "This API key does not have permission to use the selected model."
        case .httpStatus(404): return "The selected Anthropic model is unavailable. Refresh models in Settings."
        case .httpStatus(429): return "Anthropic's usage or rate limit was reached. Try again shortly."
        case .httpStatus(let code): return "Anthropic could not complete the request (HTTP \(code))."
        case .streamError: return "Anthropic interrupted the answer. Please try again."
        case .interruptedStream: return "The connection ended before the answer completed. Please try again."
        case .emptyResponse: return "Anthropic returned no answer. Please try again."
        case .emptyTranscription: return "No speech was recognized. Please try speaking again."
        case .modelNotReady: return "Prepare a speech model in Settings first."
        case .incompleteModelDownload: return "The model download did not finish. Try downloading it again."
        case .invalidToolInput: return "Anthropic returned an incomplete or invalid tool request. Please try again."
        case .toolLimitReached: return "This request reached the tool limit. Ask a follow-up to continue."
        case .incompleteAnswer: return "Anthropic stopped before the answer was complete. Please try again."
        case .refused: return "Claude declined this request. Rephrase it, or choose another model in Settings."
        case .dataRetentionRequired: return "This model needs 30-day data retention, which is off for your Anthropic organization or workspace. Choose Sonnet 5.6 in Settings."
        }
    }
}

/// Where preparing a local speech model (Whisper or Parakeet) stands, for pages that show its progress.
enum WhisperStage: String { case idle, downloading, loading, ready, failed }

/// Downloads one Whisper variant into a models folder and returns the variant's folder. Progress is 0…1.
typealias WhisperModelDownloader = @MainActor (_ variant: String, _ base: URL, _ progress: @escaping @Sendable (Double) -> Void) async throws -> URL

/// The Core ML model and its downloaded weights remain on this Mac.
@MainActor
final class WhisperService: ObservableObject {
    /// The models Sayzen offers, smallest first.
    nonisolated static let offeredModels = ["tiny", "base", "small", "large-v3-v20240930_626MB"]
    @Published var isReady = false
    @Published var status = "Local Whisper is not loaded"
    @Published private(set) var stage = WhisperStage.idle
    /// The download's completed fraction (0…1) while weights download, otherwise nil.
    @Published private(set) var downloadProgress: Double?

    private var pipeline: WhisperKit?
    private var loadedModel: String?
    private var generation = UUID()
    private var preparation: Task<Void, Error>?
    private var preparingModel: String?
    private var isDownloading = false
    /// The decoding prompt for the last vocabulary, so the tokenizer is not run for every pass (66 ms for 100 entries).
    private var promptCache: (vocabulary: [String], tokens: [Int]?)?
    private let defaults: UserDefaults
    private let modelsDirectory: URL
    private let download: WhisperModelDownloader

    /// The model whose pipeline is loaded, if any; `isReady` says whether it can transcribe.
    var loadedModelName: String? { pipeline == nil ? nil : loadedModel }

    init(defaults: UserDefaults = .standard, modelsDirectory: URL? = nil, download: WhisperModelDownloader? = nil) {
        self.defaults = defaults
        self.modelsDirectory = modelsDirectory ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appendingPathComponent("Sayzen/Models", isDirectory: true)
        self.download = download ?? { variant, base, progress in
            try await WhisperKit.download(variant: variant, downloadBase: base, progressCallback: { progress($0.fractionCompleted) })
        }
    }

    /// Loads `model`, downloading it first when its files are not here, then warms it up. A second call for the model
    /// that is already being prepared waits for that preparation instead of starting over.
    func prepare(model: String) async throws {
        let selected = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selected.isEmpty else { throw ProviderError.missingModel }
        if loadedModel == selected, pipeline != nil, isReady { return }
        if let preparation, preparingModel == selected {
            try await Self.join(preparation)
            return
        }
        preparation?.cancel()
        let operation = UUID()
        generation = operation
        isReady = false
        pipeline = nil
        loadedModel = nil
        isDownloading = false
        stage = .loading; downloadProgress = nil
        status = "Preparing local Whisper…"
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        let cacheKey = "whisper.model-folder.\(selected)"
        let modelBase = modelsDirectory
        let existing = modelFolder(for: selected)
        let task = Task<Void, Error> { [self] in
            do {
                let folder: URL
                if let existing {
                    folder = existing
                } else {
                    self.isDownloading = true
                    self.stage = .downloading; self.downloadProgress = 0
                    self.status = "Downloading Whisper \(selected)…"
                    do {
                        folder = try await self.download(selected, modelBase) { [weak self] fraction in
                            Task { @MainActor [weak self] in
                                guard let self, self.generation == operation, self.isDownloading else { return }
                                self.downloadProgress = min(1, max(0, fraction))
                                self.status = "Downloading Whisper… \(Int(fraction * 100))%"
                            }
                        }
                        try Task.checkCancellation()
                    } catch {
                        // A cancelled download leaves nothing behind, so the model reads as not downloaded again.
                        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                            self.removePartialDownload(selected)
                            throw CancellationError()
                        }
                        throw error
                    }
                    guard WhisperModelFiles.isComplete(folder) else { throw ProviderError.incompleteModelDownload }
                }
                try Task.checkCancellation()
                guard self.generation == operation else { throw CancellationError() }
                self.isDownloading = false
                self.stage = .loading; self.downloadProgress = nil
                self.status = "Loading Whisper on this Mac…"
                let pipe = try await WhisperKit(WhisperKitConfig(
                    modelFolder: folder.path,
                    tokenizerFolder: modelBase,
                    computeOptions: WhisperComputePolicy.options(),
                    verbose: false,
                    prewarm: true,
                    load: true,
                    download: false
                ))
                try Task.checkCancellation()
                guard self.generation == operation else { throw CancellationError() }
                // The first inference pays Core ML's one-time costs (on the GPU about 0.8 s against 0.55 s after it).
                // It is paid here, before the model counts as ready, and never on the person's first sentence.
                await Self.warmUp(pipe)
                try Task.checkCancellation()
                guard self.generation == operation else { throw CancellationError() }
                self.defaults.set(folder.path, forKey: cacheKey)
                self.pipeline = pipe
                self.loadedModel = selected
                self.isReady = true
                self.stage = .ready; self.downloadProgress = nil
                self.status = "Whisper \(selected) · runs locally"
                self.preparation = nil; self.preparingModel = nil
            } catch {
                if self.generation == operation {
                    self.isReady = false
                    self.isDownloading = false
                    self.pipeline = nil
                    self.loadedModel = nil
                    self.stage = error is CancellationError ? .idle : .failed; self.downloadProgress = nil
                    self.status = error is CancellationError ? "Whisper preparation cancelled" : "Whisper could not load. Try preparing the model again."
                    self.preparation = nil; self.preparingModel = nil
                }
                throw error
            }
        }
        preparation = task; preparingModel = selected
        try await Self.join(task)
        guard generation == operation else { throw CancellationError() }
    }

    /// Waits for a preparation; cancelling the waiter cancels the preparation, as it always has.
    private static func join(_ task: Task<Void, Error>) async throws {
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
    }

    /// Whether `model` is being downloaded or loaded right now.
    func isPreparing(_ model: String) -> Bool { preparation != nil && preparingModel == model }

    /// One short transcription of silence. WhisperKit skips audio shorter than its one-second clip window, so the
    /// silence is 1.5 s; it decodes at most a few tokens and its text is thrown away.
    static func warmUp(_ pipeline: WhisperKit) async {
        var options = DecodingOptions(verbose: false, task: .transcribe, language: "en", usePrefillPrompt: true, detectLanguage: false,
                                      skipSpecialTokens: true, withoutTimestamps: true)
        options.temperatureFallbackCount = 0
        options.sampleLength = 4
        _ = try? await pipeline.transcribe(audioArray: [Float](repeating: 0, count: 24_000), decodeOptions: options)
    }

    /// The folder of a model whose files are all on this Mac: the one recorded after it last loaded, or where
    /// WhisperKit downloads it. A folder that exists but misses files does not count.
    func modelFolder(for model: String) -> URL? {
        if let path = defaults.string(forKey: "whisper.model-folder.\(model)") {
            let recorded = URL(fileURLWithPath: path, isDirectory: true)
            if WhisperModelFiles.isComplete(recorded) { return recorded }
        }
        let standard = WhisperModelFiles.folder(for: model, in: modelsDirectory)
        return WhisperModelFiles.isComplete(standard) ? standard : nil
    }

    /// Whether every file the model needs is on this Mac.
    func hasCachedModel(_ model: String) -> Bool { modelFolder(for: model) != nil }

    /// Whether the model's folder is here but misses files (emptied or partly removed outside Sayzen). A download
    /// under way is not counted: its folder fills as it goes.
    func hasIncompleteModel(_ model: String) -> Bool {
        guard !isPreparing(model), !hasCachedModel(model) else { return false }
        var folders = [WhisperModelFiles.folder(for: model, in: modelsDirectory)]
        if let path = defaults.string(forKey: "whisper.model-folder.\(model)") { folders.append(URL(fileURLWithPath: path, isDirectory: true)) }
        return folders.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Where downloaded models are kept.
    var directory: URL { modelsDirectory }

    /// Removes what an unfinished download of `model` left: its incomplete folder and WhisperKit's partial files.
    /// A complete model is never touched.
    func removePartialDownload(_ model: String) {
        let folder = WhisperModelFiles.folder(for: model, in: modelsDirectory)
        guard !WhisperModelFiles.isComplete(folder) else { return }
        for url in [folder, WhisperModelFiles.downloadCache(for: model, in: modelsDirectory)]
        where WhisperModelFiles.isInside(url, modelsDirectory) && FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Removes a downloaded model. Only folders inside the models directory are deleted; a loaded copy is unloaded first.
    func deleteModel(_ model: String) throws {
        let key = "whisper.model-folder.\(model)"
        if loadedModel == model { unload() }
        var folders = [WhisperModelFiles.folder(for: model, in: modelsDirectory), WhisperModelFiles.downloadCache(for: model, in: modelsDirectory)]
        if let path = defaults.string(forKey: key) { folders.insert(URL(fileURLWithPath: path, isDirectory: true), at: 0) }
        for folder in folders where WhisperModelFiles.isInside(folder, modelsDirectory) && FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        defaults.removeObject(forKey: key)
    }

    func transcribe(audioPath: String, language: String?, vocabulary: [VocabularyEntry] = []) async throws -> String {
        try await transcribe(language: language, vocabulary: vocabulary) {
            // Use WhisperKit's own file conversion off the main actor so both paths know the clip length.
            try AudioProcessor.loadAudioAsFloatArray(fromPath: audioPath)
        }
    }

    /// The same final transcription over audio already in memory (16 kHz mono), for a meeting's pieces: nothing is
    /// written to disk. WhisperKit reads a file into exactly such samples and transcribes those, so the options, the
    /// Dictionary prompt and the checks are the same; the samples are limited to -1...1 as a 16-bit file would be.
    func transcribe(samples: [Float], language: String?, vocabulary: [VocabularyEntry] = []) async throws -> String {
        try await transcribe(language: language, vocabulary: vocabulary) {
            samples.map { max(-1, min(1, $0)) }
        }
    }

    /// WhisperKit skips the last second to avoid hallucinations at the end of long recordings. A whole
    /// utterance such as "Stop" can fit there. Only waive the cutoff for a short clip containing speech.
    nonisolated static func finalOptions(_ options: DecodingOptions, samples: [Float]) throws -> DecodingOptions {
        guard samples.count <= Int(options.windowClipTime * Float(WhisperKit.sampleRate)) else { return options }
        var presence = SpeechPresence()
        samples.withUnsafeBufferPointer { presence.add($0) }
        guard presence.heard, SpeechPresence.hasVoicing(samples) else { throw ProviderError.emptyTranscription }
        var short = options
        short.windowClipTime = 0
        return short
    }

    private func transcribe(language: String?, vocabulary: [VocabularyEntry],
                            _ load: @Sendable () async throws -> [Float]) async throws -> String {
        guard let pipeline, isReady else { throw ProviderError.modelNotReady }
        let operation = generation
        try Task.checkCancellation()
        let samples = try await load()
        try Task.checkCancellation()
        guard generation == operation else { throw CancellationError() }
        let options = try Self.finalOptions(decodingOptions(language: language, vocabulary: vocabulary, pipeline: pipeline), samples: samples)
        let results = try await pipeline.transcribe(audioArray: samples, decodeOptions: options)
        try Task.checkCancellation()
        guard generation == operation else { throw CancellationError() }
        let text = results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !WhisperVocabularyPrompt.isEcho(text, vocabulary: vocabulary) else { throw ProviderError.emptyTranscription }
        return text
    }

    /// The same loaded pipeline serves every transcription; only the prompt depends on the vocabulary, and it is
    /// tokenized once per vocabulary rather than on every pass of the live preview.
    private func decodingOptions(language: String?, vocabulary: [VocabularyEntry], pipeline: WhisperKit) -> DecodingOptions {
        let key = vocabulary.map { $0.spoken + "\u{1F}" + $0.written }
        if let promptCache, promptCache.vocabulary == key {
            return WhisperVocabularyPrompt.decodingOptions(language: language, promptTokens: promptCache.tokens)
        }
        let options = WhisperVocabularyPrompt.decodingOptions(language: language, vocabulary: vocabulary, tokenizer: pipeline.tokenizer)
        promptCache = (key, options.promptTokens)
        return options
    }

    /// A quick transcript of in-memory audio while the person is still speaking, each word with when it was said
    /// in seconds from the first sample, so the live words can be lined up by time (`LiveWords`). It stops decoding
    /// as soon as its task is cancelled. `language` is the one to hear in, or nil to let Whisper detect it.
    ///
    /// It differs from a final transcription on purpose, each measured on Large v3 Turbo with long recordings:
    /// - No Dictionary prompt. WhisperKit 1.1.1 reads word timings as if the decoder began at the transcript, so with
    ///   a prompt every timing came out seconds early; the prompt also made passes end early or come back empty
    ///   (a spoken "enter" was missed outright), and it is fed one decoder step per token on every pass. The final
    ///   transcription keeps it.
    /// - No first-word confidence cut-off and no temperature fallbacks. A window starts mid-sentence, so the first
    ///   word is often uncertain; with WhisperKit's default cut-off over half the passes on accented English came back
    ///   empty and the words stood still for up to 12 s.
    func preview(samples: [Float], language: String?) async throws -> LivePreview {
        guard let pipeline, isReady else { throw ProviderError.modelNotReady }
        let operation = generation
        var options = WhisperVocabularyPrompt.decodingOptions(language: language, promptTokens: nil)
        options.temperatureFallbackCount = 0
        options.firstTokenLogProbThreshold = nil
        // Word timings come from the decoder's attention, at no extra decoding; a model without it gets estimates.
        options.wordTimestamps = true
        let results = try await pipeline.transcribe(audioArray: samples, decodeOptions: options, callback: { _ in Task.isCancelled ? false : nil })
        try Task.checkCancellation()
        guard generation == operation else { throw CancellationError() }
        let text = results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let words = results.flatMap(\.segments).flatMap { segment -> [LiveWords.Word] in
            let timed = (segment.words ?? []).compactMap { word -> LiveWords.Word? in
                let text = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : LiveWords.Word(text: text, start: Double(word.start), end: Double(max(word.end, word.start)))
            }
            return timed.isEmpty ? LiveWords.estimate(segment.text, from: Double(segment.start), to: Double(segment.end)) : timed
        }
        return LivePreview(text: text, words: words)
    }

    func unload() {
        generation = UUID()
        preparation?.cancel()
        preparation = nil; preparingModel = nil
        isDownloading = false
        downloadProgress = nil
        pipeline = nil; promptCache = nil
        loadedModel = nil
        isReady = false
        stage = .idle; downloadProgress = nil
        status = "Local Whisper is not loaded"
    }
}

struct ServerSentEvent: Equatable {
    var name: String
    var data: String
}

/// Accepts arbitrary byte fragments, including a split UTF-8 character or CRLF.
struct ServerSentEventDecoder {
    private var buffer = Data()
    private var eventName = "message"
    private var dataLines: [String] = []
    private var eventDataBytes = 0

    mutating func feed(_ bytes: Data) throws -> [ServerSentEvent] {
        buffer.append(bytes)
        guard buffer.count <= 4 * 1024 * 1024 else { throw ProviderError.invalidResponse }
        var events: [ServerSentEvent] = []
        while let newline = buffer.firstIndex(of: 10) {
            let lineBytes = buffer[..<newline]
            guard var line = String(data: lineBytes, encoding: .utf8) else { throw ProviderError.invalidResponse }
            if line.hasSuffix("\r") { line.removeLast() }
            buffer.removeSubrange(...newline)
            if let event = try consume(line) { events.append(event) }
        }
        return events
    }

    mutating func finish() throws -> [ServerSentEvent] {
        var events: [ServerSentEvent] = []
        if !buffer.isEmpty {
            guard var line = String(data: buffer, encoding: .utf8) else { throw ProviderError.invalidResponse }
            if line.hasSuffix("\r") { line.removeLast() }
            buffer.removeAll(keepingCapacity: false)
            if let event = try consume(line) { events.append(event) }
        }
        if let event = try consume("") { events.append(event) }
        return events
    }

    private mutating func consume(_ line: String) throws -> ServerSentEvent? {
        if line.isEmpty {
            defer { eventName = "message"; dataLines.removeAll(keepingCapacity: true); eventDataBytes = 0 }
            guard !dataLines.isEmpty else { return nil }
            return ServerSentEvent(name: eventName, data: dataLines.joined(separator: "\n"))
        }
        if line.hasPrefix(":") { return nil }
        let pieces = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let field = String(pieces[0])
        var value = pieces.count > 1 ? String(pieces[1]) : ""
        if value.hasPrefix(" ") { value.removeFirst() }
        switch field {
        case "event": eventName = value
        case "data":
            eventDataBytes += value.utf8.count
            guard eventDataBytes <= 4 * 1024 * 1024 else { throw ProviderError.invalidResponse }
            dataLines.append(value)
        default: break
        }
        return nil
    }
}

/// What one request used, from the stream's message_start and message_delta. Cache writes and reads are counted
/// apart: input_tokens is only what was neither.
struct AnthropicUsage: Equatable, Sendable {
    var inputTokens = 0, cacheCreationInputTokens = 0, cacheReadInputTokens = 0, outputTokens = 0

    mutating func merge(_ event: [String: Any]) {
        guard let usage = (event["message"] as? [String: Any])?["usage"] as? [String: Any] ?? event["usage"] as? [String: Any] else { return }
        if let value = usage["input_tokens"] as? Int { inputTokens = value }
        if let value = usage["cache_creation_input_tokens"] as? Int { cacheCreationInputTokens = value }
        if let value = usage["cache_read_input_tokens"] as? Int { cacheReadInputTokens = value }
        if let value = usage["output_tokens"] as? Int { outputTokens = value }
    }
}

struct AnthropicStreamState {
    private(set) var text = ""
    private(set) var completed = false
    private(set) var stopReason: String?
    private(set) var usage = AnthropicUsage()

    mutating func consume(_ event: ServerSentEvent) throws -> String? {
        guard let bytes = event.data.data(using: .utf8),
              let value = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let type = value["type"] as? String else { throw ProviderError.invalidResponse }
        guard !completed else { throw ProviderError.invalidResponse }
        if type == "error" || event.name == "error" { throw ProviderError.streamError }
        if type == "message_start" || type == "message_delta" { usage.merge(value) }
        if type == "message_delta", let reason = (value["delta"] as? [String: Any])?["stop_reason"] as? String { stopReason = reason }
        if type == "message_stop" { completed = true; return nil }
        if type == "content_block_delta",
           let delta = value["delta"] as? [String: Any],
           delta["type"] as? String == "text_delta",
           let fragment = delta["text"] as? String {
            text += fragment
            return fragment
        }
        return nil
    }

    func result() throws -> String {
        guard completed else { throw ProviderError.interruptedStream }
        // A cut-off answer (max_tokens) or a declined one isn't taken as if it were whole.
        if let unfinished = ProviderError.unfinished(stopReason) { throw unfinished }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ProviderError.emptyResponse }
        return text
    }
}

struct AnthropicToolInvocation {
    let id: String
    let name: String
    let input: [String: Any]
    let arguments: String
}

/// Keeps complete content for the next model turn. Thinking stays in this
/// protocol state; only text deltas are returned for display.
struct AnthropicToolStreamState {
    private var blocks: [Int: [String: Any]] = [:]
    private var openBlocks = Set<Int>()
    private var partialInputs: [Int: String] = [:]
    private var finalizedInputs: [Int: String] = [:]
    private(set) var completed = false
    private(set) var stopReason: String?
    private(set) var usage = AnthropicUsage()

    mutating func consume(_ event: ServerSentEvent) throws -> String? {
        guard !completed, let bytes = event.data.data(using: .utf8),
              let value = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let type = value["type"] as? String else { throw ProviderError.invalidResponse }
        if event.name == "error" || type == "error" { throw ProviderError.streamError }
        switch type {
        case "content_block_start":
            guard let index = value["index"] as? Int, index >= 0, blocks[index] == nil,
                  let block = value["content_block"] as? [String: Any], block["type"] is String else {
                throw ProviderError.invalidResponse
            }
            blocks[index] = block; openBlocks.insert(index)
            if block["type"] as? String == "text" { return block["text"] as? String }
        case "content_block_delta":
            guard let index = value["index"] as? Int, openBlocks.contains(index), var block = blocks[index],
                  let delta = value["delta"] as? [String: Any], let deltaType = delta["type"] as? String else {
                throw ProviderError.invalidResponse
            }
            switch deltaType {
            case "text_delta":
                guard block["type"] as? String == "text", let text = delta["text"] as? String else { throw ProviderError.invalidResponse }
                block["text"] = (block["text"] as? String ?? "") + text
                blocks[index] = block
                return text
            case "input_json_delta":
                guard block["type"] as? String == "tool_use", let fragment = delta["partial_json"] as? String else { throw ProviderError.invalidToolInput }
                let input = (partialInputs[index] ?? "") + fragment
                guard input.utf8.count <= 4 * 1024 * 1024 else { throw ProviderError.invalidToolInput }
                partialInputs[index] = input
            case "thinking_delta":
                guard block["type"] as? String == "thinking", let text = delta["thinking"] as? String else { throw ProviderError.invalidResponse }
                block["thinking"] = (block["thinking"] as? String ?? "") + text
            case "signature_delta":
                guard block["type"] as? String == "thinking", let signature = delta["signature"] as? String else { throw ProviderError.invalidResponse }
                block["signature"] = (block["signature"] as? String ?? "") + signature
            case "citations_delta":
                if let citation = delta["citation"] {
                    var citations = block["citations"] as? [Any] ?? []
                    citations.append(citation); block["citations"] = citations
                }
            default: break
            }
            blocks[index] = block
        case "content_block_stop":
            guard let index = value["index"] as? Int, openBlocks.remove(index) != nil, var block = blocks[index] else { throw ProviderError.invalidResponse }
            if block["type"] as? String == "tool_use" {
                if var partial = partialInputs.removeValue(forKey: index) {
                    // A tool without arguments (end_conversation) streams one empty fragment: its input is {}.
                    if partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { partial = "{}" }
                    guard let bytes = partial.data(using: .utf8),
                          let input = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw ProviderError.invalidToolInput }
                    block["input"] = input
                    finalizedInputs[index] = partial
                }
                guard let id = block["id"] as? String, !id.isEmpty,
                      let name = block["name"] as? String, !name.isEmpty,
                      block["input"] is [String: Any] else { throw ProviderError.invalidToolInput }
            }
            blocks[index] = block
        case "message_start":
            usage.merge(value)
        case "message_delta":
            usage.merge(value)
            if let delta = value["delta"] as? [String: Any], let reason = delta["stop_reason"] as? String { stopReason = reason }
        case "message_stop":
            guard openBlocks.isEmpty else { throw ProviderError.invalidToolInput }
            completed = true
        default: break
        }
        return nil
    }

    func result() throws -> (content: [[String: Any]], tools: [AnthropicToolInvocation]) {
        guard completed else { throw ProviderError.interruptedStream }
        if let unfinished = ProviderError.unfinished(stopReason) { throw unfinished }
        let content = blocks.keys.sorted().compactMap { blocks[$0] }
        let tools = blocks.keys.sorted().compactMap { index -> AnthropicToolInvocation? in
            guard let block = blocks[index] else { return nil }
            guard block["type"] as? String == "tool_use", let id = block["id"] as? String,
                  let name = block["name"] as? String, let input = block["input"] as? [String: Any] else { return nil }
            return AnthropicToolInvocation(id: id, name: name, input: input, arguments: finalizedInputs[index] ?? CommandToolContext.json(input))
        }
        if !tools.isEmpty, stopReason != "tool_use" { throw ProviderError.invalidToolInput }
        if tools.isEmpty, stopReason == "tool_use" { throw ProviderError.invalidToolInput }
        return (content, tools)
    }
}

/// Prompt caching for the Messages API. A request is read from cache up to each `cache_control` marker when every
/// byte before it (tools, then system, then messages) matches an earlier request's, so the markers go at the end of
/// what repeats:
/// - the last tool, so the tools are reused even where the system prompt differs (the conversation kinds);
/// - the end of the system prompt's stable part. What changes per request (the time, the tasks, the snippets said)
///   comes in the newest user message, leaving previous message prefixes unchanged;
/// - the newest message, so conversations and tool loops reuse their growing history.
/// That is three of the four markers a request may carry. The TTL is the default five minutes: a tool loop's rounds,
/// a conversation's turns and a burst of dictations arrive well within it, and a lone request pays only the 1.25×
/// write, not the 1-hour TTL's 2×. A prefix shorter than the model's minimum (512 tokens on the 5.5 and 5.6 models, 4096 on
/// Haiku 4.5) is simply not cached and costs nothing extra. Keys are sorted, so equal requests are equal bytes.
enum AnthropicPromptCache {
    static let marker: [String: Any] = ["type": "ephemeral"]
    private static let markable: Set<String> = ["text", "image", "document", "tool_use", "tool_result"]

    static func contextualMessages(_ messages: [[String: Any]], context: String) -> [[String: Any]] {
        guard !context.isEmpty, var last = messages.last else { return messages }
        if let text = last["content"] as? String { last["content"] = context + "\n\n" + text }
        else if let blocks = last["content"] as? [[String: Any]] { last["content"] = [["type": "text", "text": context]] + blocks }
        return messages.dropLast() + [last]
    }

    static func body(model: String, system: String, systemContext: String, messages: [[String: Any]], tools: [[String: Any]], cacheMessages: Bool = true) throws -> Data {
        var payload: [String: Any] = ["model": model, "max_tokens": 16000, "stream": true,
                                      "messages": cacheMessages ? markingLastBlock(messages) : messages]
        let blocks = self.system(system, context: systemContext)
        if !blocks.isEmpty { payload["system"] = blocks }
        if !tools.isEmpty { payload["tools"] = markingLast(tools) }
        if let effort = ReasoningEffort.anthropic(model) { payload["output_config"] = ["effort": effort] }
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    /// The stable part with the marker, then the context as its own block. A blank part joins the other, since the
    /// API refuses an empty text block.
    static func system(_ stable: String, context: String) -> [[String: Any]] {
        let blank = { (text: String) in text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if blank(stable) && blank(context) { return [] }
        if blank(stable) { return [["type": "text", "text": stable + context]] }
        if blank(context) { return [["type": "text", "text": stable + context, "cache_control": marker]] }
        return [["type": "text", "text": stable, "cache_control": marker], ["type": "text", "text": context]]
    }

    static func markingLast(_ tools: [[String: Any]]) -> [[String: Any]] {
        guard var last = tools.last else { return tools }
        last["cache_control"] = marker
        return tools.dropLast() + [last]
    }

    /// Marks this request's copy only: the conversation kept for the next round stays unmarked, so the marker moves.
    static func markingLastBlock(_ messages: [[String: Any]]) -> [[String: Any]] {
        guard var last = messages.last else { return messages }
        if let text = last["content"] as? String {
            guard !text.isEmpty else { return messages }
            last["content"] = [["type": "text", "text": text, "cache_control": marker]]
        } else if var blocks = last["content"] as? [[String: Any]], var block = blocks.last,
                  markable.contains(block["type"] as? String ?? "") {
            block["cache_control"] = marker
            blocks[blocks.count - 1] = block
            last["content"] = blocks
        } else { return messages }
        return messages.dropLast() + [last]
    }
}

/// The session for requests that carry the person's key or their data (a provider, Google's APIs). Nothing it sends
/// or receives is written to disk and it keeps no cookies: `URLSession.shared` saves answers, a mail's sender and
/// subject or a model's reply among them, unsealed in the app's cache folder.
enum PrivateSession {
    static let shared: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil; configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()
}

/// Direct calls to Anthropic; credentials never enter query strings or logs.
final class AnthropicClient: @unchecked Sendable {
    private let session: URLSession
    private let redirectGuard = AnthropicRedirectGuard()
    /// Each request's usage, cache writes and reads included, once its stream has finished.
    private let onUsage: (@Sendable (AnthropicUsage) -> Void)?
    init(session: URLSession = PrivateSession.shared, onUsage: (@Sendable (AnthropicUsage) -> Void)? = nil) { self.session = session; self.onUsage = onUsage }

    /// `systemContext` follows `system` word for word; it is what changes from one request to the next, so it sits
    /// after the cache marker (AnthropicPromptCache).
    func stream(
        apiKey: String,
        model: String,
        system: String,
        systemContext: String = "",
        prompt: String,
        onText: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ProviderError.missingModel }
        var request = try makeRequest(apiKey: apiKey, path: "messages")
        request.httpMethod = "POST"
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try AnthropicPromptCache.body(model: model, system: system, systemContext: systemContext,
                                                         messages: [["role": "user", "content": prompt]], tools: [], cacheMessages: false)
        var state = AnthropicStreamState()
        try await consumeEvents(request: request) { event in
            if let fragment = try state.consume(event) { await onText(fragment) }
            return state.completed
        }
        onUsage?(state.usage)
        return try state.result()
    }

    /// executeTool owns approval and native/MCP dispatch. This runner never
    /// interprets tool inputs as authority to perform an action itself.
    func run(
        apiKey: String,
        model: String,
        system: String,
        systemContext: String = "",
        messages: [[String: Any]],
        tools: [[String: Any]],
        onText: @escaping @Sendable (String) async -> Void,
        onTool: @escaping @Sendable ([String: Any]) async -> Void,
        executeTool: @escaping @Sendable (_ name: String, _ arguments: [String: Any]) async -> String,
        onRetainedContext: (@Sendable (CommandToolContext) async -> Void)? = nil,
        maxToolCalls: Int = 12
    ) async throws -> String {
        try Task.checkCancellation()
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ProviderError.missingModel }
        let allowed = Set(tools.compactMap { $0["name"] as? String })
        var conversation = try CommandToolContext.anthropicMessages(messages)
        var retainedContext = CommandToolContext()
        var events = ComputerEventFilter()
        var answer = ""
        var executed = 0
        var seenIDs = Set<String>()
        let limit = max(1, maxToolCalls)
        for iteration in 0..<limit {
            try Task.checkCancellation()
            var request = try makeRequest(apiKey: apiKey, path: "messages")
            request.httpMethod = "POST"
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.httpBody = try AnthropicPromptCache.body(model: model, system: system, systemContext: systemContext,
                                                             messages: conversation, tools: tools)
            var state = AnthropicToolStreamState()
            // The island shows native progress during computer use. Only the final reply
            // should be spoken, after the driver has checked the result.
            let privateRound = events.privateTurn
            if privateRound { answer = "" }
            var separatorNeeded = !answer.isEmpty
            try await consumeEvents(request: request) { event in
                if let fragment = try state.consume(event), !fragment.isEmpty {
                    if separatorNeeded {
                        separatorNeeded = false; answer += "\n\n"; await onText("\n\n")
                        try Task.checkCancellation()
                    }
                    answer += fragment
                    if !privateRound { await onText(fragment) }
                }
                return state.completed
            }
            onUsage?(state.usage)
            let round = try state.result()
            try Task.checkCancellation()
            guard !round.tools.isEmpty else {
                guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ProviderError.emptyResponse }
                try Task.checkCancellation()
                await onRetainedContext?(events.privateTurn ? CommandToolContext() : retainedContext)
                try Task.checkCancellation()
                return answer
            }
            guard iteration < limit - 1, executed + round.tools.count <= limit else { throw ProviderError.toolLimitReached }
            // Validate the complete round before any side effect can begin.
            for tool in round.tools {
                guard seenIDs.insert(tool.id).inserted else { throw ProviderError.invalidToolInput }
            }
            conversation.append(["role": "assistant", "content": round.content])
            var results: [[String: Any]] = []
            var retainedRound: [CommandToolCall] = []
            for tool in round.tools {
                try Task.checkCancellation()
                var card: [String: Any] = ["id": tool.id, "name": tool.name, "input": tool.input, "status": "running", "result": ""]
                let result: String
                let failed: Bool
                if allowed.contains(tool.name) {
                    if let shown = events.display(card) { await onTool(shown) }
                    try Task.checkCancellation()
                    result = await executeTool(tool.name, tool.input)
                    try Task.checkCancellation()
                    failed = Self.isToolError(result)
                } else {
                    result = "Error: This tool is not enabled for this request."
                    failed = true
                }
                executed += 1
                card["status"] = failed ? "error" : "completed"; card["result"] = result
                if let shown = events.display(card) { await onTool(shown) }
                try Task.checkCancellation()
                if allowed.contains(tool.name), let reason = ComputerTool.refusal(tool.name, result) {
                    await onRetainedContext?(CommandToolContext())
                    try Task.checkCancellation()
                    return reason
                }
                results.append(["type": "tool_result", "tool_use_id": tool.id, "content": result, "is_error": failed])
                retainedRound.append(CommandToolCall(id: tool.id, name: tool.name, argumentsJSON: tool.arguments,
                    resultJSON: CommandToolCall.resultJSON(result), isError: failed))
            }
            conversation.append(["role": "user", "content": results])
            if !events.privateTurn { retainedContext.append(round: retainedRound) }
        }
        throw ProviderError.toolLimitReached
    }

    private static func isToolError(_ result: String) -> Bool {
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("error:") || trimmed.lowercased().hasPrefix("tool reported an error:") { return true }
        guard let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        if json["is_error"] as? Bool == true || json["isError"] as? Bool == true { return true }
        if let error = json["error"], !(error is NSNull), (error as? Bool) != false { return true }
        return false
    }

    private func consumeEvents(
        request: URLRequest,
        onEvent: (ServerSentEvent) async throws -> Bool
    ) async throws {
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request, delegate: redirectGuard)
        if (response as? HTTPURLResponse)?.statusCode == 400 { throw ProviderError.http(400, body: try await Self.errorBody(bytes)) }
        try check(response)
        guard response.mimeType?.lowercased() == "text/event-stream" else { throw ProviderError.invalidResponse }
        var decoder = ServerSentEventDecoder()
        var chunk = Data()
        // Preserve empty SSE separator lines; AsyncBytes.lines may suppress them.
        for try await byte in bytes {
            try Task.checkCancellation()
            chunk.append(byte)
            guard byte == 10 || chunk.count >= 8192 else { continue }
            let events = try decoder.feed(chunk)
            chunk.removeAll(keepingCapacity: true)
            for event in events {
                let finished = try await onEvent(event)
                try Task.checkCancellation()
                if finished { return }
            }
        }
        var events = try decoder.feed(chunk)
        events += try decoder.finish()
        for event in events {
            let finished = try await onEvent(event)
            try Task.checkCancellation()
            if finished { return }
        }
    }

    /// At most the first 64 KB of an error's body; one cut off there, or by the connection, is read as far as it came.
    private static func errorBody(_ bytes: URLSession.AsyncBytes) async throws -> Data {
        var body = Data()
        do {
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 65_536 { break }
            }
        } catch { try Task.checkCancellation() }
        try Task.checkCancellation()
        return body
    }

    func models(apiKey: String) async throws -> [String] {
        try await modelInfos(apiKey: apiKey).map(\.id)
    }

    /// Every model the key can use, newest first, following the list's pagination.
    func modelInfos(apiKey: String) async throws -> [ModelCatalogBuilder.AnthropicModel] {
        var all: [ModelCatalogBuilder.AnthropicModel] = []
        var cursor: String?
        var seenCursors = Set<String>()
        repeat {
            try Task.checkCancellation()
            var request = try makeRequest(apiKey: apiKey, path: "models")
            var components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            var query = [URLQueryItem(name: "limit", value: "1000")]
            if let cursor { query.append(URLQueryItem(name: "after_id", value: cursor)) }
            components.queryItems = query
            request.url = components.url
            let (data, response) = try await session.data(for: request, delegate: redirectGuard)
            try check(response)
            let page = try JSONDecoder().decode(ModelPage.self, from: data)
            let dates = ISO8601DateFormatter()
            dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let plainDates = ISO8601DateFormatter()
            all.append(contentsOf: page.data.map { model in
                let created = model.created_at.flatMap { dates.date(from: $0) ?? plainDates.date(from: $0) }
                return .init(id: model.id, displayName: model.display_name ?? model.id, createdAt: created, line: model.line)
            })
            if page.has_more {
                guard let last = page.last_id, !last.isEmpty, seenCursors.insert(last).inserted else {
                    throw ProviderError.invalidResponse
                }
                cursor = last
            } else { cursor = nil }
        } while cursor != nil
        var seen = Set<String>()
        return all.filter { seen.insert($0.id).inserted }
    }

    private struct ModelPage: Decodable {
        struct Model: Decodable {
            let id: String; let display_name: String?; let created_at: String?
            /// "opus", "sonnet"…; "" for a model the list puts in no line, nil where the list doesn't say.
            let line: String?
            private enum Key: String, CodingKey { case id, display_name, created_at, line }
            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: Key.self)
                id = try values.decode(String.self, forKey: .id)
                display_name = try values.decodeIfPresent(String.self, forKey: .display_name)
                created_at = try values.decodeIfPresent(String.self, forKey: .created_at)
                line = values.contains(.line) ? try values.decodeIfPresent(String.self, forKey: .line) ?? "" : nil
            }
        }
        let data: [Model]
        let has_more: Bool
        let last_id: String?
    }

    private func makeRequest(apiKey: String, path: String) throws -> URLRequest {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw ProviderError.missingAPIKey }
        guard !key.contains("\n"), !key.contains("\r") else { throw ProviderError.missingAPIKey }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/\(path)")!)
        request.timeoutInterval = 120
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw ProviderError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw ProviderError.httpStatus(http.statusCode) }
    }
}

/// Never forward a custom API-key header to a redirect destination.
private final class AnthropicRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
