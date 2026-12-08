import Foundation

/// Where a Whisper model's files live under Sayzen's models folder, and whether they are all there.
/// WhisperKit downloads `argmaxinc/whisperkit-coreml` into `<models>/models/argmaxinc/whisperkit-coreml/openai_whisper-<name>`
/// and keeps its download bookkeeping (partial files included) under `.cache/huggingface/download/` next to it.
enum WhisperModelFiles {
    /// The three Core ML models a variant needs, each compiled into an `.mlmodelc` folder.
    static let compiledModels = ["AudioEncoder", "TextDecoder", "MelSpectrogram"]
    /// The files inside each `.mlmodelc` that a complete download has. A folder alone, or one missing its weights, is not a model.
    static let compiledModelFiles = ["coremldata.bin", "model.mil", "weights/weight.bin"]

    static func repository(in modelsDirectory: URL) -> URL {
        modelsDirectory.appendingPathComponent("models/argmaxinc/whisperkit-coreml", isDirectory: true)
    }
    /// The folder WhisperKit downloads the named model into.
    static func folder(for model: String, in modelsDirectory: URL) -> URL {
        repository(in: modelsDirectory).appendingPathComponent("openai_whisper-\(model)", isDirectory: true)
    }
    /// WhisperKit's partial and finished-download records for the named model.
    static func downloadCache(for model: String, in modelsDirectory: URL) -> URL {
        repository(in: modelsDirectory).appendingPathComponent(".cache/huggingface/download/openai_whisper-\(model)", isDirectory: true)
    }

    /// Whether the folder holds every file Whisper needs to load: the configuration and, for each Core ML model,
    /// its compiled description, program and non-empty weights.
    static func isComplete(_ folder: URL, fileManager: FileManager = .default) -> Bool {
        guard nonEmptyFile(folder.appendingPathComponent("config.json"), fileManager) else { return false }
        return compiledModels.allSatisfy { name in
            let compiled = folder.appendingPathComponent("\(name).mlmodelc", isDirectory: true)
            return compiledModelFiles.allSatisfy { nonEmptyFile(compiled.appendingPathComponent($0), fileManager) }
        }
    }

    static func nonEmptyFile(_ url: URL, _ fileManager: FileManager) -> Bool {
        var directory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue,
              let size = (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return false }
        return size.int64Value > 0
    }

    /// Whether `url` is strictly inside `directory`, after resolving symbolic links. Only such folders are ever removed.
    static func isInside(_ url: URL, _ directory: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let base = directory.standardizedFileURL.resolvingSymlinksInPath().path
        return path.hasPrefix(base + "/")
    }
}

/// What the interface shows for the local speech models (Parakeet and Whisper), worked out in one place from the engine's state.
/// "In use" means the model the engine will transcribe with: the selected model, loaded and ready.
struct WhisperModelSelection: Equatable {
    /// The model chosen in Settings (`Preferences.whisperModel`).
    var selected: String
    /// The model whose pipeline is loaded, if any.
    var loaded: String?
    /// Whether the loaded pipeline is ready to transcribe.
    var loadedReady: Bool
    /// The model being downloaded or loaded right now, if any.
    var preparing: String?
    var stage: WhisperStage
    var progress: Double?
    /// Offered models whose files are complete on this Mac.
    var downloaded: Set<String>
    /// Offered models with a folder that misses files, for example after files were removed in Finder.
    var incomplete: Set<String> = []

    /// The model dictation will use right now, or nil when none is ready.
    var inUse: String? { loadedReady && loaded == selected ? selected : nil }
    var isReady: Bool { inUse != nil }
    /// The preparation stage as one value for the selected model.
    var selectedState: WhisperStage {
        if isReady { return .ready }
        if preparing == selected { return stage == .ready || stage == .idle ? .loading : stage }
        return stage == .failed ? .failed : .idle
    }

    struct Row: Equatable {
        let id: String
        let downloaded: Bool
        let selected: Bool
        let inUse: Bool
        let state: WhisperStage
        let progress: Double?
        /// complete, incomplete (a folder missing files) or missing (no folder).
        var files = "missing"
        /// parakeet or whisper, and english (hears English only) or multilingual.
        var family: String { SpeechModelCatalog.family(id).rawValue }
        var languages: String { SpeechModelCatalog.languages(id) }
        var dictionary: [String: Any] {
            ["id": id, "family": family, "languages": languages, "downloaded": downloaded, "selected": selected, "ready": inUse, "in_use": inUse,
             "state": state.rawValue, "progress": progress as Any? ?? NSNull(), "files": files]
        }
    }

    func rows(_ models: [String]) -> [Row] {
        models.map { id in
            let state: WhisperStage
            if inUse == id { state = .ready }
            else if preparing == id { state = stage == .downloading ? .downloading : stage == .failed ? .failed : .loading }
            else if id == selected && stage == .failed { state = .failed }
            else { state = .idle }
            return Row(id: id, downloaded: downloaded.contains(id), selected: id == selected, inUse: inUse == id,
                       state: state, progress: state == .downloading ? progress : nil,
                       files: downloaded.contains(id) ? "complete" : incomplete.contains(id) ? "incomplete" : "missing")
        }
    }
}

/// What macOS does when the fn (Globe) key is pressed alone: System Settings › Keyboard › "Press 🌐 key to".
/// Read from `com.apple.HIToolbox` `AppleFnUsageType`; an unset value means the system default
/// (Change Input Source with several input sources, otherwise Show Emoji & Symbols).
enum FnKeyUsage: String, Equatable {
    case doNothing = "do_nothing", changeInputSource = "change_input_source", emojiAndSymbols = "emoji_and_symbols"
    case startDictation = "start_dictation", systemDefault = "system_default", unknown

    init(setting raw: Any?) {
        guard let raw else { self = .systemDefault; return }
        let number: Int?
        if let value = raw as? NSNumber { number = value.intValue }
        else if let value = raw as? String { number = Int(value.trimmingCharacters(in: .whitespaces)) }
        else { number = nil }
        switch number {
        case 0: self = .doNothing
        case 1: self = .changeInputSource
        case 2: self = .emojiAndSymbols
        case 3: self = .startDictation
        default: self = .unknown
        }
    }

    /// Whether macOS also acts on a lone fn press, which can take the key from a Sayzen shortcut.
    var competesWithShortcut: Bool { self != .doNothing }

    /// Whether any shortcut is held or pressed on fn alone (keycode 63), as opposed to fn combined with another key.
    static func shortcutUsesFn(_ hotkeys: [String: Any]) -> Bool {
        ["push_to_talk", "persistent", "command", "persistent_command"].contains { slot in
            guard let binding = hotkeys[slot] as? [String: Any] else { return false }
            return (binding["primary_keycode"] as? NSNumber)?.intValue == 63
        }
    }

    /// The engine's answer to `get_fn_key_usage`.
    static func payload(raw: Any?, hotkeys: [String: Any], listenerReady: Bool) -> [String: Any] {
        let usage = FnKeyUsage(setting: raw), usesFn = shortcutUsesFn(hotkeys)
        return ["usage": usage.rawValue, "fn_shortcut": usesFn, "conflict": usesFn && usage.competesWithShortcut,
                "listener_ready": listenerReady]
    }

    /// The current setting, read fresh from the system's preferences each time.
    static func currentRawValue() -> Any? {
        let domain = "com.apple.HIToolbox" as CFString
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, domain)
    }
}
