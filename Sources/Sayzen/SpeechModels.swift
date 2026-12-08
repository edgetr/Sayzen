import Combine
import Foundation

/// The speech models Sayzen offers. Parakeet hears English best and is the default; Whisper's models hear many
/// languages. The `whisper_model` setting holds the selected id of either family, so older saves keep working.
enum SpeechModelCatalog {
    /// NVIDIA Parakeet TDT 0.6B v2, English only (`ParakeetService`).
    static let parakeet = "parakeet-tdt-0.6b-v2"
    /// What a new install selects and onboarding recommends.
    static let recommended = parakeet
    /// Parakeet first, then Whisper smallest first.
    static let offered = [parakeet] + WhisperService.offeredModels

    enum Family: String { case parakeet, whisper }
    static func family(_ model: String) -> Family { model == parakeet ? .parakeet : .whisper }
    /// "english" for a model that hears English only, "multilingual" for one that hears many languages.
    static func languages(_ model: String) -> String { family(model) == .parakeet ? "english" : "multilingual" }
    /// The engine's name in status lines: "Whisper" or "Parakeet".
    static func engineName(_ model: String) -> String { family(model) == .parakeet ? "Parakeet" : "Whisper" }
    /// The model in status lines: "Whisper base", or "Parakeet".
    static func label(_ model: String) -> String { family(model) == .parakeet ? "Parakeet" : "Whisper \(model)" }
}

/// Every transcription goes through here: the final pass, the live words, the spoken "enter", Commands,
/// conversations, "Hey Sayzen", History's re-transcription and onboarding's Try it. It sends each to the selected
/// model's engine, Parakeet or Whisper, and keeps one of them loaded at a time. Whisper's calls reach
/// `WhisperService` unchanged.
@MainActor
final class SpeechModels: ObservableObject {
    @Published private(set) var isReady = false
    @Published private(set) var status = "Local Whisper is not loaded"
    @Published private(set) var stage = WhisperStage.idle
    @Published private(set) var downloadProgress: Double?

    let whisper: WhisperService
    let parakeet: ParakeetService
    /// The engine whose state is shown and which transcribes: the one last prepared.
    private(set) var active: SpeechModelCatalog.Family
    private var subscriptions = Set<AnyCancellable>()

    init(whisper: WhisperService, parakeet: ParakeetService, active: SpeechModelCatalog.Family = .whisper) {
        self.whisper = whisper; self.parakeet = parakeet; self.active = active
        whisper.$isReady.sink { [weak self] in if self?.active == .whisper { self?.isReady = $0 } }.store(in: &subscriptions)
        whisper.$status.sink { [weak self] in if self?.active == .whisper { self?.status = $0 } }.store(in: &subscriptions)
        whisper.$stage.sink { [weak self] in if self?.active == .whisper { self?.stage = $0 } }.store(in: &subscriptions)
        whisper.$downloadProgress.sink { [weak self] in if self?.active == .whisper { self?.downloadProgress = $0 } }.store(in: &subscriptions)
        parakeet.$isReady.sink { [weak self] in if self?.active == .parakeet { self?.isReady = $0 } }.store(in: &subscriptions)
        parakeet.$status.sink { [weak self] in if self?.active == .parakeet { self?.status = $0 } }.store(in: &subscriptions)
        parakeet.$stage.sink { [weak self] in if self?.active == .parakeet { self?.stage = $0 } }.store(in: &subscriptions)
        parakeet.$downloadProgress.sink { [weak self] in if self?.active == .parakeet { self?.downloadProgress = $0 } }.store(in: &subscriptions)
    }

    /// Where every model is kept.
    var directory: URL { whisper.directory }

    /// The model whose engine is loaded, if any.
    var loadedModelName: String? { active == .parakeet ? parakeet.loadedModelName : whisper.loadedModelName }

    /// Loads `model`, downloading it first when its files are not here. Choosing the other family unloads the
    /// engine that was loaded, so only one model is in memory.
    func prepare(model: String) async throws {
        let family = SpeechModelCatalog.family(model.trimmingCharacters(in: .whitespacesAndNewlines))
        if family != active {
            switch active {
            case .whisper: whisper.unload()
            case .parakeet: parakeet.unload()
            }
            activate(family)
        }
        switch family {
        case .whisper: try await whisper.prepare(model: model)
        case .parakeet: try await parakeet.prepare(model: model.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// The words in a recording. `language` and the Dictionary prompt apply to Whisper; Parakeet hears English.
    func transcribe(audioPath: String, language: String?, vocabulary: [VocabularyEntry] = []) async throws -> String {
        switch active {
        case .whisper: return try await whisper.transcribe(audioPath: audioPath, language: language, vocabulary: vocabulary)
        case .parakeet: return try await parakeet.transcribe(audioPath: audioPath)
        }
    }

    /// The words in audio already in memory (16 kHz mono), as a final transcription: a meeting's pieces, never on disk.
    func transcribe(samples: [Float], language: String?, vocabulary: [VocabularyEntry] = []) async throws -> String {
        switch active {
        case .whisper: return try await whisper.transcribe(samples: samples, language: language, vocabulary: vocabulary)
        case .parakeet: return try await parakeet.transcribe(samples: samples)
        }
    }

    /// A quick pass over in-memory audio for the live words and the spoken "enter".
    func preview(samples: [Float], language: String?) async throws -> LivePreview {
        switch active {
        case .whisper: return try await whisper.preview(samples: samples, language: language)
        case .parakeet: return try await parakeet.preview(samples: samples)
        }
    }

    /// Whether the active engine takes the Dictionary as a prompt. Parakeet does not, so a caller without its own
    /// Dictionary pass applies one.
    var takesVocabularyPrompt: Bool { active == .whisper }

    func isPreparing(_ model: String) -> Bool {
        SpeechModelCatalog.family(model) == .parakeet ? parakeet.isPreparing(model) : whisper.isPreparing(model)
    }
    func hasCachedModel(_ model: String) -> Bool {
        SpeechModelCatalog.family(model) == .parakeet ? parakeet.hasCachedModel(model) : whisper.hasCachedModel(model)
    }
    func hasIncompleteModel(_ model: String) -> Bool {
        SpeechModelCatalog.family(model) == .parakeet ? parakeet.hasIncompleteModel(model) : whisper.hasIncompleteModel(model)
    }
    func deleteModel(_ model: String) throws {
        if SpeechModelCatalog.family(model) == .parakeet { try parakeet.deleteModel(model) } else { try whisper.deleteModel(model) }
    }

    func unload() {
        whisper.unload(); parakeet.unload()
    }

    /// Makes `model`'s engine the one shown, before anything is prepared (at launch, for the saved selection).
    func follow(_ model: String) {
        let family = SpeechModelCatalog.family(model)
        let preparing = WhisperService.offeredModels.contains(where: whisper.isPreparing) || parakeet.isPreparing(SpeechModelCatalog.parakeet)
        guard family != active, whisper.loadedModelName == nil, parakeet.loadedModelName == nil, !preparing else { return }
        activate(family)
    }

    /// Shows the newly active engine's state at once.
    private func activate(_ family: SpeechModelCatalog.Family) {
        active = family
        switch family {
        case .whisper: isReady = whisper.isReady; status = whisper.status; stage = whisper.stage; downloadProgress = whisper.downloadProgress
        case .parakeet: isReady = parakeet.isReady; status = parakeet.status; stage = parakeet.stage; downloadProgress = parakeet.downloadProgress
        }
    }
}
