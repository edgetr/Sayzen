import Foundation

enum VoiceMode: String, Codable, CaseIterable, Identifiable {
    case dictation = "Dictation", assistant = "Command"
    var id: String { rawValue }
}

enum VoicePhase: String {
    case idle, preparing, listening, transcribing, thinking, answer, error
    var isBusy: Bool { [.preparing, .listening, .transcribing, .thinking].contains(self) }
}

struct HistoryEntry: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    var mode: VoiceMode
    var text: String
    var answer: String
    var duration: TimeInterval
    var sessionID: UUID? = nil
    var rawText: String? = nil
    var audioPath: String? = nil
    var sourceName: String? = nil
    var sourceBundleID: String? = nil
    var error: String? = nil
    var toolEntries: [StoredToolEntry]? = nil
    var selectedTextContext: String? = nil
    var imageThumbnail: String? = nil
    var imageSourceName: String? = nil
    var imageSourceBundleID: String? = nil
    var answerRawContent: String? = nil
    var additionalAssistantEntries: [StoredAssistantEntry]? = nil
    /// A turn of a hands-free conversation (Assistant), rather than a single held-key question (Commands).
    var conversation: Bool? = nil
}

struct StoredAssistantEntry: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    var content: String
    var isError = false
    var rawContent: String? = nil
}

/// Tools whose results are the person's own data (mail, calendars, reminders, notes, and every connection's tools: Gmail,
/// Google Calendar, Drive, Notion…): read for one turn, never kept in History, and reduced to a note in later turns'
/// context. MCPRuntime adds each connection's tools as it lists them; a name once added stays for the session.
enum PersonalTools {
    static let mac: Set<String> = ["mcp__system__mail", "mcp__system__calendar", "mcp__system__reminders"]
    // Scripts and Shortcuts can read arbitrary private app data. File tools can return
    // complete document contents. None of their output (including errors) is a receipt.
    static let privateMacActions: Set<String> = [MacControl.script, MacControl.shortcuts, MacControl.files]
    static func privateReply(for names: [String]) -> String? {
        if names.contains(ComputerTool.name) { return ComputerTool.privateReply }
        guard names.contains(where: privateMacActions.contains) else { return nil }
        return MenuStrings(language: "en")["assistant_tasks.personal_result"]
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var connected = Set<String>()
    /// Reading, searching and rewriting the person's notes (NotesTools.personal).
    static let notes: Set<String> = ["mcp__sayzen__notes_search", "mcp__sayzen__notes_read", "mcp__sayzen__notes_edit"]
    static func contains(_ name: String) -> Bool {
        if name == ComputerTool.name || privateMacActions.contains(name) || mac.contains(name) || notes.contains(name) { return true }
        lock.lock(); defer { lock.unlock() }; return connected.contains(name)
    }
    static func add(_ names: some Sequence<String>) { lock.lock(); connected.formUnion(names); lock.unlock() }
}

extension StoredToolEntry {
    /// Later tool calls may quote a private result in any of their fields. Keep the
    /// action that began the private part of the turn, without its payload.
    static func history(_ entries: [StoredToolEntry]) -> [StoredToolEntry]? {
        guard !entries.isEmpty else { return nil }
        guard let first = entries.firstIndex(where: { PersonalTools.privateMacActions.contains($0.name) }) else { return entries }
        var kept = Array(entries[...first])
        kept[first].arguments = "{}"
        kept[first].result = ""
        return kept
    }

    /// What History keeps of a tool's result: everything, except what the person's own data tools read.
    static func kept(_ result: String, name: String) -> String {
        if name == ComputerTool.name || PersonalTools.privateMacActions.contains(name) { return "" }
        return PersonalTools.contains(name) && !result.isEmpty && !result.hasPrefix("Error") ? "(Read for that answer only; not kept.)" : result
    }
    /// What History keeps of what a tool was given: nothing for those tools either, since what one read can travel
    /// on in another's arguments (a Drive document's text into a page update).
    static func keptArguments(_ arguments: String, name: String) -> String { PersonalTools.contains(name) ? "{}" : arguments }
}

struct StoredToolEntry: Codable, Identifiable {
    var id: String
    var name: String
    var arguments: String
    var result: String
    var status: String
    var serverID: String? = nil
    var serverName: String? = nil
    var toolName: String? = nil
    var title: String? = nil
    var durationMs: Double? = nil
}

struct VocabularyEntry: Codable, Identifiable {
    var id = UUID()
    var spoken: String
    var written: String
}

struct SnippetEntry: Codable, Identifiable {
    var id = UUID()
    var trigger: String
    var content: String
}

struct CommandPreset: Codable, Identifiable {
    var id = UUID()
    var title: String
    var prompt: String
    static let defaults: [Self] = [
        .init(title: "Ask anything", prompt: "Answer the user's question clearly and concisely."),
        .init(title: "Make it professional", prompt: "Rewrite the user's text in a polished, professional tone. Return only the rewritten text."),
        .init(title: "Summarize", prompt: "Summarize the user's text. Keep the key facts and decisions."),
        .init(title: "Translate to English", prompt: "Translate the user's text to natural English. Return only the translation.")
    ]
}

struct Preferences: Codable {
    /// The selected speech model of either family (SpeechModelCatalog); a new install starts with Parakeet.
    var whisperModel = SpeechModelCatalog.recommended
    var language = "en"
    /// Whether what is dictated is known to be English: it is the language chosen, or the model hears no other
    /// (Parakeet). With "any language" Sayzen isn't told which one was spoken.
    var dictatesEnglish: Bool { language != "auto" || SpeechModelCatalog.family(whisperModel) == .parakeet }
    var anthropicModel = "latest:haiku"
    /// The old fixed default (Sonnet 4.6) was moved to the current one; after that, choosing Sonnet 4.6 sticks.
    var anthropicModelMigrated: Bool? = nil
    var llmProvider: String? = nil
    var openAIModel: String? = nil
    var openRouterModel: String? = nil
    var assistantSharedModel: Bool? = nil
    var assistantOrchestratorProvider: String? = nil
    var assistantOrchestratorModel: String? = nil
    var assistantTaskProvider: String? = nil
    var assistantTaskModel: String? = nil
    /// How hard Claude and GPT models reason (ReasoningEffort), chosen in Settings › AI; nil is medium.
    var anthropicReasoning: String? = nil
    var openAIReasoning: String? = nil
    /// Which model cleans up dictation (CleanupEngine): "on_device" or "provider"; nil is on-device.
    var cleanupEngine: String? = nil
    var autoPaste = true
    var copyToClipboard = false
    var interactionSounds = true
    var cleanUpText = false
    var showRecordingOverlay = true
    var showNotch = true
    var keepHistory = true
    var launchAtLogin = false
    var dictationShortcut = "controlOptionSpace"
    var assistantShortcut = "controlOptionShiftSpace"
    var formattingPrompt = "Fix punctuation, capitalization, and obvious transcription errors. Preserve the speaker's meaning and language. Remove filler words. Return only the corrected text."
    var systemPrompt = "You are Sayzen, a helpful voice assistant on macOS. Answer concisely in the language the user speaks. Do not claim to browse or perform actions you cannot perform."
    /// The default before spoken commands could see the screen. A saved copy of it is replaced with the current one.
    static let previousSystemPrompt = "You are Sayzen, a helpful voice assistant on macOS. Answer concisely in the language the user speaks. Do not claim to browse, read the screen, or perform actions you cannot perform."
}

struct SavedState: Codable {
    var preferences = Preferences()
    var vocabulary: [VocabularyEntry] = []
    var snippets: [SnippetEntry] = []
    var commands = CommandPreset.defaults
}
