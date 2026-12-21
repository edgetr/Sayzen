import AppKit
import AVFoundation
import Foundation
import ApplicationServices
import UniformTypeIdentifiers

struct LocalCommandError: LocalizedError {
    let message: String
    let kind: String
    let code: String
    let retryable: Bool
    /// What the page needs to act on this failure beyond its code (a question to ask), sent as the error's `detail`.
    let detail: [String: any Sendable]?
    init(message: String, kind: String = "validation", code: String = "invalid", retryable: Bool = false, detail: [String: any Sendable]? = nil) {
        self.message = message; self.kind = kind; self.code = code; self.retryable = retryable; self.detail = detail
    }
    var errorDescription: String? { message }
    /// The error as a page receives it.
    static func payload(_ error: Error) -> [String: Any] {
        if let error = error as? AgentRuntimeError { return error.payload }
        let local = error as? LocalCommandError
        var payload: [String: Any] = ["kind": local?.kind ?? "system", "code": local?.code ?? "sayzen_command_failed", "message": error.localizedDescription, "retryable": local?.retryable ?? false]
        if let detail = local?.detail { payload["detail"] = detail as [String: Any] }
        return payload
    }
}

/// Sayzen's version from its Info.plist (Resources/Info.plist); "dev" when the engine runs outside the app bundle.
enum SayzenVersion {
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }
}

/// The engine commands the interface uses for settings, history, dictionary, snippets, formatting, providers and
/// onboarding, backed by Sayzen's own local data.
@MainActor final class AppBackend {
    let model: AppModel
    var onEvent: ((String, Any) -> Void)?
    var applicationIcon: ((String) -> String?)?
    let correctionLearning = CorrectionLearning()
    let localMigration: LocalMigration
    private(set) var settings: [String: Any]
    private(set) var dictionary: [[String: Any]]
    private(set) var formattingRules: [[String: Any]]
    private var saved: [String: Any]
    private let stateURL: URL
    private let null = NSNull()
    private var storageHealthy = true
    private var retentionChanged = false
    private var pendingOpenScreen: String?
    var onSettingsChanged: (([String: Any]) -> Void)?
    init(model: AppModel, migration: LocalMigration = .init()) {
        self.model = model
        self.localMigration = migration
        stateURL = model.storageDirectory.appendingPathComponent("frontend-state.json")
        // A first launch has no saved state: onboarding hasn't happened yet. (Older installs whose state predates the
        // flag count as onboarded.) The flag goes out with the first save; until then each launch is still a first one.
        let firstLaunch = !FileManager.default.fileExists(atPath: stateURL.path)
        var loaded: [String: Any] = firstLaunch ? ["completedOnboarding": false] : [:]
        if !firstLaunch {
            do {
                guard let value = try JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any] else { throw LocalCommandError(message: "Invalid saved UI settings") }
                loaded = value
            } catch { storageHealthy = false }
        }
        saved = loaded
        settings = Self.defaultSettings
        if let previous = saved["settings"] as? [String: Any] {
            settings.merge(previous) { _, new in new }
            if let agent = settings["default_agent"] as? String, !AgentKind.ids.contains(agent) {
                settings["default_agent"] = NSNull()
            }
            var hotkeys = Self.defaultSettings["hotkeys"] as? [String: Any] ?? [:]
            if let previousHotkeys = previous["hotkeys"] as? [String: Any] { hotkeys.merge(previousHotkeys) { _, new in new } }
            for (slot, former) in Self.formerCommandDefaults where (hotkeys[slot] as? NSDictionary)?.isEqual(to: former) == true {
                hotkeys[slot] = Self.defaultSettings["hotkeys"].flatMap { ($0 as? [String: Any])?[slot] }
            }
            // A slot added since (Annotate) starts off where the person already uses its default keys for another.
            for slot in ["annotate"] where (previous["hotkeys"] as? [String: Any])?[slot] == nil
                && hotkeys.contains(where: { $0.key != slot && Self.sameHotkey($0.value, hotkeys[slot]) }) {
                hotkeys[slot] = NSNull()
            }
            settings["hotkeys"] = hotkeys
            MicrophoneSelection.migrate(&settings)
            // Sayzen speaks English only now; an older Turkish choice becomes English, and Turkish dictation "any language".
            settings["ui_language"] = "en"
            settings["selected_languages"] = SpokenLanguages.normalized(settings["selected_languages"] as? [String] ?? [])
        }
        if let existing = saved["dictionary"] as? [[String: Any]] {
            dictionary = existing.compactMap(Self.validStoredTerm)
            if dictionary.count != existing.count { storageHealthy = false }
        } else {
            var terms: [[String: Any]] = []
            for value in model.vocabulary {
                if let index = terms.firstIndex(where: { Self.normalized($0["word"] as? String ?? "") == Self.normalized(value.written) }) {
                    var aliases = terms[index]["misspellings"] as? [String] ?? []
                    if !aliases.contains(where: { Self.normalized($0) == Self.normalized(value.spoken) }) { aliases.append(value.spoken) }
                    terms[index]["misspellings"] = aliases
                } else { terms.append(["id": value.id.uuidString, "word": value.written, "misspellings": [value.spoken]]) }
            }
            dictionary = terms
        }
        // Older rules (several apps and websites per rule) become one rule per place; see FormattingRules.migrate.
        formattingRules = FormattingRules.migrate(saved["formattingRules"] as? [[String: Any]] ?? [])
        if let storedSnippets = saved["snippets"] as? [[String: Any]] {
            model.snippets = storedSnippets.compactMap { item in
                guard let id = (item["id"] as? String).flatMap(UUID.init(uuidString:)), let trigger = item["trigger"] as? String, let content = item["content"] as? String else { return nil }
                return SnippetEntry(id: id, trigger: trigger, content: TextRules.currentSnippetTags(content))
            }
            if model.snippets.count != storedSnippets.count { storageHealthy = false }
        }
        // History saving lives in the engine's preferences; older saved settings start from that value.
        if settings["save_history"] as? Bool == nil { settings["save_history"] = model.preferences.keepHistory }
        syncPreferences()
        correctionLearning.onCorrection = { [weak self] in self?.learnCorrection($0) }
    }
    /// Commands: hold Right ⌘, or tap it twice to go hands-free. Right ⌥ was the default until it proved to be a
    /// typing key (⌥Q is @ on some keyboards), and Right ⌘ with Space would reach Spotlight.
    nonisolated(unsafe) static let commandHold: [String: Any] = ["primary_keycode": 54, "primary_is_modifier": true, "required_flags": 0, "required_device_flags": 0, "activation": "hold"]
    nonisolated(unsafe) static let commandHandsFree: [String: Any] = ["primary_keycode": 54, "primary_is_modifier": true, "required_flags": 0, "required_device_flags": 0, "activation": "double_tap_toggle"]
    /// The earlier defaults. Someone who never changed them moves to the new ones; a shortcut they chose stays.
    nonisolated(unsafe) static let formerCommandDefaults: [String: [String: Any]] = [
        "command": ["primary_keycode": 61, "primary_is_modifier": true, "required_flags": 0, "required_device_flags": 0, "activation": "hold"],
        "persistent_command": ["primary_keycode": 49, "primary_is_modifier": false, "required_flags": 524288, "required_device_flags": 64, "activation": "press"],
    ]

    /// The accent presets the interface knows how to paint.
    static let accents: Set<String> = ["iris", "ultramarine", "clay", "graphite", "rose"]
    static var defaultSettings: [String: Any] { [
        "ui_language": "en", "appearance": "dark", "accent": "graphite", "microphone_mode": "system",
        "preferred_microphone_reference": NSNull(), "preferred_microphone_name": NSNull(), "show_virtual_microphones": false,
        "selected_languages": ["en"], "copy_to_clipboard": false, "mute_background": true, "live_words": true,
        "interaction_sounds": true, "floating_controls_vertical_offset": 0,
        "launch_at_login": false, "show_in_topbar": true, "show_in_dock": true,
        "beta_features_enabled": true, "dictionary_from_projects": true, "commands_see_screen": false, "computer_enabled": false, "learn_corrections": true,
        // The hands-free assistant and its agents.
        "approve_everything": false, "agent_worktrees": true, "keep_awake": true, "default_agent": NSNull(),
        // Coding agents may read notes through `Sayzen mcp` only once the person turns this on.
        "notes_agent_access": false,
        // Meetings: calls are recognised (and offered in the island) unless turned off; recording always waits for the
        // person's choice, per app: "ask" (the default), "always" or "never". Audio is kept only when asked.
        "meetings_enabled": true, "meetings_keep_audio": false, "meeting_apps": [String: String](),
        // Annotate: on, since nothing is recorded until its shortcut (or the menu) starts it; the longest recording.
        "annotate_enabled": true, "annotate_max_seconds": AnnotateSettings.defaultLength,
        "agent_finish_default": "pr", "agent_finish_rules": [String: String](), "assistant_silence_minutes": 2, "wake_word": "agents",
        // Sayzen on its own: how often the pulse looks (minutes, 0 off), and whether answers are read aloud.
        // What runs the pulse and schedules: Sayzen itself, or a connected Claude Code or Codex (developers).
        "pulse_minutes": 60, "speak_replies": false, "pulse_runner": "sayzen",
        "recording_retention_days": 30,
        "hotkeys": ["push_to_talk": ["primary_keycode": 63, "primary_is_modifier": true, "required_flags": 0, "required_device_flags": 0, "activation": "hold"],
                    "persistent": ["primary_keycode": 49, "primary_is_modifier": false, "required_flags": 8388608, "required_device_flags": 0, "activation": "press"],
                    "command": Self.commandHold, "persistent_command": Self.commandHandsFree,
                    // Control-Option-V types the last dictation again.
                    "paste_last": ["primary_keycode": 9, "primary_is_modifier": false, "required_flags": 0xC0000, "required_device_flags": 0, "activation": "press"],
                    // Control-Option-A starts and stops Annotate. macOS assigns no Control-Option-letter shortcut
                    // (Control-Option is VoiceOver's modifier only while VoiceOver is on, as for Control-Option-V).
                    "annotate": ["primary_keycode": 0, "primary_is_modifier": false, "required_flags": 0xC0000, "required_device_flags": 0, "activation": "press"],
                    "enter_to_paste": true]
    ] }
    private func save() throws {
        guard storageHealthy else { throw LocalCommandError(message: "Saved UI data could not be read. The existing file was preserved.", kind: "storage", code: "corrupt_state") }
        let next = stateForSaving()
        let data = try JSONSerialization.data(withJSONObject: next, options: [.sortedKeys])
        let previousFile = FileManager.default.fileExists(atPath: stateURL.path) ? try Data(contentsOf: stateURL) : nil
        let previousPreferences = model.preferences, previousVocabulary = model.vocabulary
        try data.write(to: stateURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        do { syncPreferences(); try model.saveChecked() }
        catch {
            model.preferences = previousPreferences; model.vocabulary = previousVocabulary
            let original = error
            do {
                if let previousFile { try previousFile.write(to: stateURL, options: [.atomic, .completeFileProtectionUnlessOpen]) }
                else { try FileManager.default.removeItem(at: stateURL) }
            } catch {
                storageHealthy = false
                throw LocalCommandError(message: "Settings were not saved, and the previous UI state could not be restored: \(error.localizedDescription)", kind: "storage", code: "state_rollback")
            }
            throw original
        }
        saved = next
        // This save carried any counted uses still waiting to be written.
        formattingUseWrite?.cancel(); formattingUseWrite = nil
        onSettingsChanged?(settings)
    }
    /// "Open at login" shows what macOS has, so turning Sayzen off in System Settings › Login Items turns the switch off.
    func followLoginItem() {
        guard let enabled = model.systemLoginItem, enabled != (settings["launch_at_login"] as? Bool ?? false) else { return }
        let prior = settings
        model.adoptLoginItem(enabled); settings["launch_at_login"] = enabled
        do { try save() } catch { settings = prior; model.adoptLoginItem(!enabled) }
    }
    private func transaction<T>(_ change: () throws -> T) throws -> T {
        let priorSaved = saved, priorSettings = settings, priorDictionary = dictionary, priorRules = formattingRules, priorSnippets = model.snippets
        let priorPreferences = model.preferences, priorVocabulary = model.vocabulary, priorCommands = model.commands
        let priorRetention = model.recordingRetentionDays
        let priorScreen = model.commandsSeeScreen
        do { let result = try change(); try save(); return result }
        catch { saved = priorSaved; settings = priorSettings; dictionary = priorDictionary; formattingRules = priorRules; model.snippets = priorSnippets; model.preferences = priorPreferences; model.vocabulary = priorVocabulary; model.commands = priorCommands; model.recordingRetentionDays = priorRetention; model.commandsSeeScreen = priorScreen; throw error }
    }
    /// Opt-in has its own main-window command, outside generic preference updates.
    func setComputerEnabled(_ enabled: Bool, screenAllowed: Bool) throws {
        try transaction {
            settings["computer_enabled"] = enabled
            // A future Screen Recording grant for a window must not silently enable whole-display sharing.
            if enabled && !screenAllowed { settings["commands_see_screen"] = false }
        }
        onEvent?("settings-changed", settings)
    }

    private func syncPreferences() {
        model.preferences.copyToClipboard = settings["copy_to_clipboard"] as? Bool ?? false
        model.preferences.interactionSounds = settings["interaction_sounds"] as? Bool ?? true
        model.preferences.launchAtLogin = settings["launch_at_login"] as? Bool ?? false
        model.preferences.keepHistory = settings["save_history"] as? Bool ?? true
        model.commandsSeeScreen = settings["commands_see_screen"] as? Bool == true && settings["computer_enabled"] as? Bool != true
        model.recordingRetentionDays = Int(settings["recording_retention_days"] as? Double ?? (settings["recording_retention_days"] as? Int).map(Double.init) ?? 30)
        model.preferences.language = SpokenLanguages.whisperLanguage(settings["selected_languages"] as? [String] ?? [])
        model.vocabulary = Self.vocabulary(dictionary)
    }
    private var catalogRefreshes = Set<LLMProvider>()
    private func refreshModelCatalogInBackground(_ provider: LLMProvider) {
        guard catalogRefreshes.insert(provider).inserted else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.catalogRefreshes.remove(provider) }
            if (try? await self.model.refreshModelCatalog(provider: provider)) != nil { self.onEvent?("sayzen-provider-settings-changed", NSNull()) }
        }
    }
    /// Whisper's state comes from `AppModel.whisperSelection` alone, so every screen agrees on what is selected and in use.
    func providerSettings() -> [String: Any] {
        let whisper = model.whisperSelection
        let orchestrator = model.assistantModel(), task = model.assistantModel(task: true)
        let progress: Any = whisper.selectedState == .downloading ? whisper.progress as Any? ?? null : null
        return [
            "whisper_model": whisper.selected, "language": model.preferences.language,
            "llm_provider": model.selectedProvider.rawValue,
            "assistant_shared_model": model.preferences.assistantSharedModel ?? true,
            "assistant_orchestrator_provider": orchestrator.provider.rawValue, "assistant_orchestrator_model": orchestrator.saved,
            "assistant_task_provider": task.provider.rawValue, "assistant_task_model": task.saved,
            "anthropic_model": model.savedModelValue(for: .anthropic), "openai_model": model.savedModelValue(for: .openAI), "openrouter_model": model.savedModelValue(for: .openRouter), "model_ready": whisper.isReady,
            "anthropic_reasoning": model.preferences.anthropicReasoning ?? ReasoningEffort.defaultLevel, "openai_reasoning": model.preferences.openAIReasoning ?? ReasoningEffort.defaultLevel,
            "model_status": model.whisperSetupStatus, "has_api_key": model.providerHasKey(model.selectedProvider),
            "has_anthropic_key": model.providerHasKey(.anthropic), "has_openai_key": model.providerHasKey(.openAI), "has_openrouter_key": model.providerHasKey(.openRouter),
            "available_models": model.availableModels, "key_status": model.keyStatus,
            "model_state": whisper.selectedState.rawValue,
            "model_progress": progress, "downloaded_models": SpeechModelCatalog.offered.filter(whisper.downloaded.contains),
            "incomplete_models": SpeechModelCatalog.offered.filter(whisper.incomplete.contains),
            "recommended_whisper_model": SpeechModelCatalog.recommended,
            "model_files": whisper.rows([whisper.selected]).first?.files ?? "missing",
            "whisper_in_use": whisper.inUse as Any? ?? null, "whisper_preparing_model": whisper.preparing as Any? ?? null,
            "whisper_preparing": whisper.preparing != nil, "whisper_download_progress": progress,
            "cleanup_engine": model.cleanupEngine.rawValue, "on_device": model.onDeviceModel.availability().payload
        ]
    }
    /// The local speech models Settings offers, Parakeet then Whisper, with what is on this Mac and which one dictation uses.
    func whisperModels() -> [[String: Any]] {
        model.whisperSelection.rows(SpeechModelCatalog.offered).map(\.dictionary)
    }
    /// Whether the person finished first-run setup.
    var completedOnboarding: Bool { saved["completedOnboarding"] as? Bool ?? true }
    private func requestedProvider(_ args: [String: Any]) throws -> LLMProvider {
        guard let raw = args["provider"] else { return model.selectedProvider }
        guard let value = raw as? String, let provider = LLMProvider(rawValue: value) else { throw LocalCommandError(message: "Choose Anthropic, OpenAI, or OpenRouter.", code: "invalid_provider") }
        return provider
    }
    func requestOpenScreen(_ screen: String) {
        pendingOpenScreen = screen
        onEvent?("open-screen-requested", null)
    }
    func invoke(_ command: String, _ args: [String: Any]) async throws -> Any? {
        func string(_ key: String) -> String { args[key] as? String ?? "" }
        switch command {
        case "get_profile":
            // There is no account: the name comes from macOS.
            let name = NSFullUserName().split(separator: " ").map(String.init)
            return ["first_name": name.first ?? "", "last_name": name.dropFirst().joined(separator: " "),
                    "has_completed_onboarding": saved["completedOnboarding"] as? Bool ?? true, "storage_problems": storageProblems]
        case "storage_reveal":
            // The saved files of a part that couldn't be read, shown in Finder.
            let files = storageFiles(part: string("part")).filter { FileManager.default.fileExists(atPath: $0.path) }
            guard !files.isEmpty else { throw LocalCommandError(message: "That file is no longer there.", kind: "storage", code: "not_found") }
            NSWorkspace.shared.activateFileViewerSelecting(files); return nil
        case "storage_start_over":
            try startOver(part: string("part"))
            onEvent?("profile-changed", null); return nil
        case "get_settings": followLoginItem(); return settings
        case "complete_onboarding", "reset_onboarding", "mark_onboarding_reached_tryit":
            let prior = saved
            if command == "complete_onboarding" { saved["completedOnboarding"] = true }
            else if command == "reset_onboarding" { saved["completedOnboarding"] = false; saved["onboardingReachedTryIt"] = false }
            else { saved["onboardingReachedTryIt"] = true }
            do { try save() } catch { saved = prior; throw error }
            onEvent?("profile-changed", null)
            if command == "complete_onboarding", projectSchedule { scanProjectsInBackground() }
            return nil
        case "update_settings_intent":
            guard let intent = args["intent"] as? [String: Any] else { throw LocalCommandError(message: "Missing settings change") }
            retentionChanged = false
            try transaction { try apply(intent) }; onEvent?("settings-changed", settings)
            if retentionChanged { model.pruneRecordings(); onEvent?("history-updated", null) }
            if intent["key"] as? String == "dictionary_from_projects" {
                onEvent?("dictionary-updated", null)
                if projectNamesEnabled, projectSchedule { scanProjectsInBackground() }
            }
            return settings
        case "get_history":
            let page = max(1, args["page"] as? Int ?? 1), limit = max(1, min(200, args["limit"] as? Int ?? 50))
            let all = try sessionGroups(kind: args["kind"]), offset = page > all.count / limit + 1 ? all.count : min((page - 1) * limit, all.count), end = min(offset + limit, all.count)
            return ["sessions": all[offset..<end].map(historySession), "pagination": ["has_more": end < all.count, "page": page, "limit": limit, "total": all.count]]
        case "get_session_detail":
            guard let id = UUID(uuidString: string("sessionId")), let group = sessionGroups.first(where: { ($0.first?.sessionID ?? $0.first?.id) == id }) else { throw LocalCommandError(message: "Session not found", code: "missing") }
            return historySession(group)
        case "search_transcripts":
            let query = string("query").trimmingCharacters(in: .whitespacesAndNewlines)
            let limit = max(1, min(200, args["limit"] as? Int ?? 15))
            return Array(try sessionGroups(kind: args["kind"]).filter { group in query.isEmpty || group.contains { $0.text.localizedCaseInsensitiveContains(query) || $0.answer.localizedCaseInsensitiveContains(query) } }.prefix(limit)).map(historySession)
        case "delete_history_session":
            guard let id = UUID(uuidString: string("sessionId")) else { throw LocalCommandError(message: "Invalid session ID") }
            try model.deleteSessionChecked(id); onEvent?("history-updated", null); return nil
        case "delete_all_history": try model.clearHistoryChecked(); onEvent?("history-updated", null); return nil
        case "get_audio_data":
            let path = string("audioPath"); guard model.history.contains(where: { $0.audioPath == path }), !path.isEmpty else { throw LocalCommandError(message: "This recording is no longer available.", code: "missing") }
            return try model.audioData(path: path).base64EncodedString()
        case "download_audio":
            let path = string("audioPath"); guard model.history.contains(where: { $0.audioPath == path }), !path.isEmpty else { throw LocalCommandError(message: "This recording is no longer available.", code: "missing") }
            let audio = try model.audioData(path: path), panel = NSSavePanel()
            let mp4 = RecordingAudio.isMP4(audio)
            panel.nameFieldStringValue = mp4 ? "Recording.m4a" : "Recording.wav"; panel.allowedContentTypes = [mp4 ? .mpeg4Audio : .wav]
            let response = await withCheckedContinuation { continuation in panel.begin { continuation.resume(returning: $0) } }
            if response == .OK, let destination = panel.url { try audio.write(to: destination, options: .atomic); return true }
            return false
        case "retranscribe_session":
            guard let id = UUID(uuidString: string("sessionId")) else { throw LocalCommandError(message: "Invalid session ID") }
            try await model.retranscribeSession(id: id, audioPath: string("audioPath")); onEvent?("history-updated", null); return nil
        case "get_analytics": return analytics()
        case "get_analytics_daily": return dailyAnalytics()
        case "get_device_analytics":
            let grouped = Dictionary(grouping: sessionGroups.compactMap { $0.min(by: { $0.date < $1.date }) }.filter { $0.sourceName != nil }) { $0.sourceName! }
            return ["apps": grouped.map { ["app_name": $0.key, "sessions": $0.value.count] }.sorted { ($0["sessions"] as? Int ?? 0) > ($1["sessions"] as? Int ?? 0) }]
        case "get_analytics_rank": throw LocalCommandError(message: "Rankings are not available in Sayzen.")
        case "get_dictionary": return dictionary
        case "save_dictionary_term", "update_dictionary_term":
            return try transaction { try mutateTerm(command: command, args: args) }
        case "delete_dictionary_term":
            // A project name that is removed stays removed: later scans skip it.
            try transaction {
                dismissProjectTerms(dictionary.filter { $0["id"] as? String == string("id") })
                dictionary.removeAll { $0["id"] as? String == string("id") }
            }; return nil
        case "delete_all_dictionary_terms": try transaction { dismissProjectTerms(dictionary); dictionary.removeAll() }; return nil
        case "scan_project_terms":
            guard projectNamesEnabled else { throw LocalCommandError(message: "Turn on project names first.", code: "disabled") }
            return try await scanProjects()
        case "accept_correction_suggestion": return try acceptCorrection(id: string("candidateId"))
        case "get_correction_suggestions":
            let formatter = ISO8601DateFormatter()
            return correctionLearning.candidates().map { ["candidateId": $0.id, "heardWord": $0.heardWord, "correctWord": $0.correctWord, "created_at": formatter.string(from: $0.createdAt)] }
        case "dismiss_correction_suggestion": correctionLearning.consume(id: string("candidateId")); return nil
        case "get_snippets": return model.snippets.map { ["id": $0.id.uuidString, "trigger": $0.trigger, "content": $0.content] }
        case "add_snippet", "edit_snippet":
            try transaction { try mutateSnippet(command: command, args: args) }; return nil
        case "delete_snippet": try transaction { model.snippets.removeAll { $0.id.uuidString == string("id") } }; return nil
        case "get_command_presets": return commandPresets()
        case "save_command_preset":
            try transaction { try mutateCommandPreset(args) }; onEvent?("command-presets-changed", null); return commandPresets()
        case "delete_command_preset":
            try transaction {
                guard model.commands.contains(where: { $0.id.uuidString == string("id") }) else { throw LocalCommandError(message: "Command not found.", code: "missing") }
                model.commands.removeAll { $0.id.uuidString == string("id") }
                if model.selectedCommandID?.uuidString == string("id") { model.selectedCommandID = nil }
            }
            onEvent?("command-presets-changed", null); return commandPresets()
        case "set_active_command_preset":
            // The chosen preset's instructions join every ask until it is cleared (nil id).
            if let id = args["id"] as? String {
                guard let preset = model.commands.first(where: { $0.id.uuidString == id }) else { throw LocalCommandError(message: "Command not found.", code: "missing") }
                model.selectedCommandID = preset.id
            } else { model.selectedCommandID = nil }
            onEvent?("command-presets-changed", null); return commandPresets()
        case "get_dynamic_tag_previews":
            return Self.dynamicTagPreviews(context: .init(clipboard: String((NSPasteboard.general.string(forType: .string) ?? "").prefix(128_000))))
        case "get_formatting_rules": return formattingRules
        case "add_formatting_rule", "edit_formatting_rule":
            try transaction { try mutateRule(command: command, args: args) }; return nil
        case "delete_formatting_rule":
            guard let rule = formattingRules.first(where: { $0["id"] as? String == string("id") }) else { throw LocalCommandError(message: "Formatting rule not found.", code: "missing") }
            guard !FormattingRules.isBuiltIn(rule) else { throw LocalCommandError(message: "Built-in formatting rules can be edited or disabled, but not deleted.", code: "built_in") }
            try transaction { formattingRules.removeAll { $0["id"] as? String == string("id") } }; return nil
        case "get_formatting_place_options": return formattingPlaceOptions()
        case "get_formatting_apps": return formattingApps()
        case "get_installed_app_options": return await installedApps()
        case "get_microphone_list": return MicrophoneDevices.list(includeVirtual: settings["show_virtual_microphones"] as? Bool ?? false)
        case "check_permissions":
            let microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, accessibility = AXIsProcessTrusted()
            return ["microphone": microphone, "accessibility": accessibility, "microphone_granted": microphone, "accessibility_granted": accessibility,
                    "microphone_denied": [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .audio)),
                    "input_monitoring": CGPreflightListenEventAccess(), "screen_recording": CGPreflightScreenCaptureAccess()]
        case "request_microphone_permission":
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { _ = await AVCaptureDevice.requestAccess(for: .audio) }
            else if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized { model.requestMicrophone() }
            return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case "request_accessibility_permission": model.requestAccessibility(); return AXIsProcessTrusted()
        case "request_input_monitoring_permission":
            // macOS asks only once; after that the person turns it on in System Settings.
            let asked = UserDefaults.standard.bool(forKey: "sayzen.input-monitoring-requested")
            UserDefaults.standard.set(true, forKey: "sayzen.input-monitoring-requested")
            if !CGRequestListenEventAccess() && asked { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!) }
            return CGPreflightListenEventAccess()
        case "request_screen_recording_permission":
            // Optional: Commands work without it, just without the screen. macOS asks only once; after that the person
            // turns it on in System Settings.
            let asked = UserDefaults.standard.bool(forKey: "sayzen.screen-recording-requested")
            UserDefaults.standard.set(true, forKey: "sayzen.screen-recording-requested")
            if !CGRequestScreenCaptureAccess() && asked { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }
            return CGPreflightScreenCaptureAccess()
        case "get_binding_display": return NativeHotkeys.bindingDisplay(args["binding"] as? [String: Any] ?? [:])
        case "get_binding_advisory": return NativeHotkeys.bindingAdvisory(args["binding"] as? [String: Any] ?? [:])
        case "start_hotkey_capture", "stop_hotkey_capture", "start_mic_monitor", "stop_mic_monitor", "set_tray_icon_theme": return nil
        case "queued_hotkey_start":
            let voiceMode: VoiceMode = args["commandMode"] as? Bool == true || string("mode") == "command" ? .assistant : .dictation
            if !model.phase.isBusy { model.toggleRecording(mode: voiceMode, followUp: voiceMode == .assistant && model.mode == .assistant && model.phase == .answer) }; return nil
        case "queued_hotkey_stop": if model.phase == .listening { model.toggleRecording(mode: model.mode) }; return nil
        case "stop_command_run":
            let id = string("sessionId"), owned = id == model.currentConversationID || id == model.currentTurnID
            if owned { model.cancelSession(id: id) }; return owned
        case "cancel_recording", "hide_command_modal", "close_command_modal": model.cancel(); return nil
        case "start_command_recording", "command_modal_record", "start_command_followup": model.toggleRecording(mode: .assistant, followUp: model.mode == .assistant && model.phase == .answer); return nil
        case "copy_command_text": model.copyText(string("text")); return nil
        case "paste_command_text", "accept_command_paste", "paste_command_offer": model.pasteAnswer(); return nil
        case "open_external":
            guard let url = URL(string: string("url")), ["http", "https", "mailto", "x-apple.systempreferences"].contains(url.scheme ?? "") else { throw LocalCommandError(message: "Invalid link") }
            NSWorkspace.shared.open(url); return nil
        case "sayzen_get_provider_settings": return providerSettings()
        case "sayzen_save_provider_settings":
            let value = args["settings"] as? [String: Any] ?? args
            let prior = model.preferences, previousProvider = model.selectedProvider
            let previousAssistant = model.assistantModel()
            let selected: LLMProvider
            if let raw = value["llm_provider"] {
                guard let name = raw as? String, let parsed = LLMProvider(rawValue: name) else { throw LocalCommandError(message: "Choose Anthropic, OpenAI, or OpenRouter.", code: "invalid_provider") }
                selected = parsed
            } else { selected = previousProvider }
            var models: [LLMProvider: String] = [:]
            for (provider, key) in [(LLMProvider.anthropic, "anthropic_model"), (.openAI, "openai_model"), (.openRouter, "openrouter_model")] {
                if let raw = value[key] {
                    guard let name = raw as? String else { throw LocalCommandError(message: "Enter a valid model ID.", code: "invalid_model") }
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.count <= 256, !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }), provider != selected || !trimmed.isEmpty else { throw LocalCommandError(message: "Enter a valid model ID for the selected provider.", code: "invalid_model") }
                    models[provider] = trimmed
                }
            }
            // How hard each provider's models reason: one of the levels that provider takes.
            var assistant: [String: String] = [:]
            for key in ["assistant_orchestrator_provider", "assistant_task_provider", "assistant_orchestrator_model", "assistant_task_model"] {
                guard let raw = value[key] else { continue }
                guard let text = raw as? String, !text.isEmpty, text.count <= 256,
                      !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                      !key.hasSuffix("provider") || LLMProvider(rawValue: text) != nil else { throw LocalCommandError(message: "Choose a provider and model.", code: "invalid_model") }
                assistant[key] = text
            }
            if let shared = value["assistant_shared_model"], !(shared is Bool) { throw LocalCommandError(message: "Choose whether both roles use one model.", code: "invalid_model") }
            // Dictation cleanup on this Mac or through the provider. On-device is accepted even where Apple Intelligence
            // is off: dictation then uses the provider (or the local rules) until it is on.
            var cleanupEngine: CleanupEngine?
            if let raw = value["cleanup_engine"] {
                guard let name = raw as? String, let engine = CleanupEngine(rawValue: name) else { throw LocalCommandError(message: "Choose On this Mac or Your AI provider.", code: "invalid_cleanup_engine") }
                cleanupEngine = engine
            }
            var reasoning: [LLMProvider: String] = [:]
            for (provider, key, levels) in [(LLMProvider.anthropic, "anthropic_reasoning", ReasoningEffort.anthropicLevels), (.openAI, "openai_reasoning", ReasoningEffort.openAILevels)] {
                guard let raw = value[key] else { continue }
                guard let level = raw as? String, levels.contains(level) else { throw LocalCommandError(message: "Choose a reasoning level.", code: "invalid_reasoning") }
                reasoning[provider] = level
            }
            do {
                try transaction {
                    if let shared = value["assistant_shared_model"] as? Bool { model.preferences.assistantSharedModel = shared }
                    if let cleanupEngine { model.preferences.cleanupEngine = cleanupEngine.rawValue }
                    if let text = assistant["assistant_orchestrator_provider"] { model.preferences.assistantOrchestratorProvider = text }
                    if let text = assistant["assistant_orchestrator_model"] { model.preferences.assistantOrchestratorModel = text }
                    if let text = assistant["assistant_task_provider"] { model.preferences.assistantTaskProvider = text }
                    if let text = assistant["assistant_task_model"] { model.preferences.assistantTaskModel = text }
                    if let level = reasoning[.anthropic] { model.preferences.anthropicReasoning = level }
                    if let level = reasoning[.openAI] { model.preferences.openAIReasoning = level }
                    if let name = value["whisper_model"] as? String {
                        guard name.range(of: "^[a-zA-Z0-9_.-]{1,128}$", options: .regularExpression) != nil else { throw LocalCommandError(message: "Invalid Whisper model name") }
                        model.preferences.whisperModel = name
                    }
                    if let language = value["language"] as? String { settings["selected_languages"] = SpokenLanguages.normalized([language == "auto" ? "any" : language]) }
                    model.preferences.llmProvider = selected.rawValue
                    if let name = models[.anthropic] { model.preferences.anthropicModel = name }
                    if let name = models[.openAI] { model.preferences.openAIModel = name }
                    if let name = models[.openRouter] { model.preferences.openRouterModel = name }
                }
            } catch { model.preferences = prior; throw error }
            let assistantModel = model.assistantModel()
            if previousAssistant.provider != assistantModel.provider || previousAssistant.model != assistantModel.model {
                model.computer?.invalidate()
            }
            if previousProvider != selected { model.refreshProviderSelection() }
            onEvent?("settings-changed", settings); return providerSettings()
        case "sayzen_save_key":
            let provider = try requestedProvider(args), key = string("apiKey").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { throw LocalCommandError(message: "Enter an API key first.") }
            try model.saveProviderKey(provider, key: key)
            refreshModelCatalogInBackground(provider)
            return providerSettings()
        case "sayzen_remove_key":
            try model.removeProviderKey(requestedProvider(args)); return providerSettings()
        case "sayzen_refresh_models":
            let provider = try requestedProvider(args); return try await model.refreshModels(provider: provider)
        case "sayzen_get_model_catalog":
            // Answers from the cache at once; a stale list refreshes in the background and the panel reloads when it lands.
            let provider = try requestedProvider(args)
            if args["refresh"] as? Bool == true { try await model.refreshModelCatalog(provider: provider) }
            else if model.providerHasKey(provider), model.modelCatalogs.isStale(provider) { refreshModelCatalogInBackground(provider) }
            let selected = model.savedModelValue(for: provider)
            var catalog = model.modelCatalogs.catalog(for: provider).object(selected: selected)
            // A model picked through the search is named once this session's OpenRouter list is loaded.
            catalog["selected_label"] = provider == .openRouter ? model.openRouterDirectory.name(of: selected) as Any? ?? NSNull() : NSNull()
            return catalog
        case "sayzen_search_openrouter_models":
            // Searches every model OpenRouter offers. The list is public, fetched once per session without the key.
            let query = string("query")
            guard query.count <= 200 else { throw LocalCommandError(message: "Shorten the search.", code: "invalid_query") }
            let models: [ModelCatalogBuilder.OpenRouterModel]
            do { models = try await model.openRouterDirectory.all(refresh: args["refresh"] as? Bool == true) }
            catch is CancellationError { throw CancellationError() }
            catch { throw LocalCommandError(message: "OpenRouter's model list could not be loaded. Try again.", kind: "network", code: "catalog_unavailable", retryable: true) }
            let found = ModelCatalogBuilder.searchOpenRouter(models, query: query, limit: 40)
            return ["models": found.results.map { ["id": $0.id, "name": $0.name, "context_length": $0.contextLength as Any? ?? NSNull(), "free": $0.isFree] as [String: Any] },
                    "total": found.total]
        case "sayzen_load_whisper":
            if let selected = args["model"] as? String {
                guard selected.range(of: "^[a-zA-Z0-9_.-]{1,128}$", options: .regularExpression) != nil else { throw LocalCommandError(message: "Invalid Whisper model name") }
                try transaction { model.preferences.whisperModel = selected }
            }
            model.prepareWhisper(); return providerSettings()
        case "sayzen_ask_typed": model.commandInput = string("text"); model.askTyped(); return nil
        case "check_wisprflow_available": return try await localMigration.availabilityAsync().payload
        case "get_wisprflow_preview": return try await localMigration.previewAsync().payload
        case "import_wisprflow": return try await importWisprFlow(args)
        case "sayzen_get_whisper_models": return whisperModels()
        case "sayzen_cancel_whisper_download":
            // Stops the download (or load) under way; a download's partial files are removed and its row offers Download again.
            model.cancelWhisperPreparation(); onEvent?("sayzen-provider-settings-changed", providerSettings()); return whisperModels()
        case "sayzen_delete_whisper_model":
            let name = string("model")
            guard SpeechModelCatalog.offered.contains(name) else { throw LocalCommandError(message: "Invalid Whisper model name") }
            let wasSelected = name == model.preferences.whisperModel
            try model.deleteWhisperModel(name)
            // Dictation moves to another downloaded model if there is one; otherwise the selection waits for a new download.
            if wasSelected, let next = model.downloadedWhisperModels.first {
                try transaction { model.preferences.whisperModel = next }
                model.prepareWhisper()
            }
            onEvent?("sayzen-provider-settings-changed", providerSettings()); return whisperModels()
        case "get_storage_usage":
            // What Sayzen keeps on this Mac, by kind, in bytes. Sizes are read off the main thread.
            let storage = model.storageDirectory, worktrees = GitWorkspace.root
            return await Task.detached(priority: .utility) {
                ["recordings": Self.folderSize(storage.appendingPathComponent("Recordings")), "history": Self.folderSize(storage.appendingPathComponent("history.enc")),
                 "models": Self.folderSize(storage.appendingPathComponent("Models")), "worktrees": Self.folderSize(worktrees)] as [String: Any]
            }.value
        case "get_data_locations":
            return ["data": model.storageDirectory.path, "models": model.whisperModelsDirectory.path]
        case "reveal_data_location":
            let folder = string("kind") == "models" ? model.whisperModelsDirectory : model.storageDirectory
            guard model.allowsSystemIntegration else { return nil }
            if FileManager.default.fileExists(atPath: folder.path) { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            else { throw LocalCommandError(message: "This folder does not exist yet.", code: "missing") }
            return nil
        case "take_open_screen":
            let screen = pendingOpenScreen; pendingOpenScreen = nil; return screen as Any? ?? null
        default: throw LocalCommandError(message: "Local command not yet implemented: \(command)")
        }
    }
    private func importWisprFlow(_ args: [String: Any]) async throws -> [String: Any] {
        guard let dictionaryPhrases = args["dictionaryPhrases"] as? [String], let snippetTriggers = args["snippetTriggers"] as? [String] else { throw LocalCommandError(message: "Choose the dictionary entries and snippets to import.") }
        let selectedDictionary = Set(dictionaryPhrases), selectedSnippets = Set(snippetTriggers)
        var dictionaryImported = 0, snippetsImported = 0, dictionarySkipped = 0, snippetsSkipped = 0, dictionaryFull = 0, warnings: [String] = []
        if !selectedDictionary.isEmpty || !selectedSnippets.isEmpty {
            let preview = try await localMigration.previewAsync()
            try Task.checkCancellation()
            warnings = preview.warnings
            let foundDictionary = Set(preview.dictionary.map(\.phrase)), foundSnippets = Set(preview.snippets.map(\.trigger))
            dictionarySkipped += selectedDictionary.subtracting(foundDictionary).count
            snippetsSkipped += selectedSnippets.subtracting(foundSnippets).count
            if !selectedDictionary.isSubset(of: foundDictionary) || !selectedSnippets.isSubset(of: foundSnippets) { warnings.append("Some selected items are no longer present in the Wispr Flow profile.") }
            try transaction {
                for item in preview.dictionary where selectedDictionary.contains(item.phrase) {
                    let replacement = item.replacement.map(Self.cleaned) ?? ""
                    do {
                        let result = try mutateTerm(command: "save_dictionary_term", args: ["word": replacement.isEmpty ? item.phrase : replacement, "misspellings": replacement.isEmpty ? [] : [item.phrase]])
                        if result["outcome"] as? String == "unchanged" { dictionarySkipped += 1 }
                        else { dictionaryImported += 1 }
                    } catch let error as LocalCommandError {
                        if error.code == "dictionary_full" { dictionaryFull += 1 }
                        else { dictionarySkipped += 1; warnings.append("A selected dictionary entry could not be imported: \(error.localizedDescription)") }
                    }
                }
                for item in preview.snippets where selectedSnippets.contains(item.trigger) {
                    if model.snippets.contains(where: { Self.normalized($0.trigger) == Self.normalized(item.trigger) }) { snippetsSkipped += 1; continue }
                    do { try mutateSnippet(command: "add_snippet", args: ["trigger": item.trigger, "content": item.content]); snippetsImported += 1 }
                    catch let error as LocalCommandError { snippetsSkipped += 1; warnings.append("A selected snippet could not be imported: \(error.localizedDescription)") }
                }
            }
        }
        return ["dictionary_imported": dictionaryImported, "snippets_imported": snippetsImported, "dictionary_skipped": dictionarySkipped,
                "dictionary_skipped_full": dictionaryFull, "snippets_skipped": snippetsSkipped, "warnings": warnings]
    }
    private func apply(_ intent: [String: Any]) throws {
        func requiredString(_ key: String) throws -> String {
            guard let value = intent[key] as? String, !value.isEmpty else { throw LocalCommandError(message: "Missing \(key)") }; return value
        }
        func enabled() throws -> Bool {
            guard let value = intent["enabled"] as? Bool else { throw LocalCommandError(message: "Missing enabled value") }; return value
        }
        switch intent["type"] as? String ?? "" {
        case "set_ui_language":
            guard intent["language"] as? String == "en" else { throw LocalCommandError(message: "Sayzen's interface is in English only.") }; settings["ui_language"] = "en"
        case "set_appearance":
            let value = try requiredString("appearance")
            guard ["dark", "light", "auto"].contains(value) else { throw LocalCommandError(message: "Invalid appearance") }; settings["appearance"] = value
        case "set_accent":
            let value = try requiredString("accent")
            guard Self.accents.contains(value) else { throw LocalCommandError(message: "Invalid accent") }; settings["accent"] = value
        case "set_selected_languages":
            guard let value = intent["languages"] as? [String], value.count == 1, SpokenLanguages.all.contains(value[0]) else { throw LocalCommandError(message: "Sayzen hears English, or any language its model knows.") }; settings["selected_languages"] = SpokenLanguages.normalized(value)
        // "select_auto_microphone" is the earlier name; the system input replaced Sayzen's own pick.
        case "select_system_microphone", "select_auto_microphone":
            settings["microphone_mode"] = "system"; settings["preferred_microphone_reference"] = null; settings["preferred_microphone_name"] = null
        case "select_static_microphone", "set_microphone", "set_preferred_microphone":
            let reference = try requiredString("reference")
            guard let item = MicrophoneDevices.list().first(where: { $0["id"] as? String == reference }) else { throw LocalCommandError(message: "The selected microphone is unavailable.", code: "missing") }
            settings["preferred_microphone_reference"] = reference; settings["preferred_microphone_name"] = item["name"]; settings["microphone_mode"] = "static"
        case "set_show_virtual_microphones": settings["show_virtual_microphones"] = try enabled()
        case "set_floating_controls_vertical_offset":
            guard let value = intent["offset"] as? Double, value.isFinite else { throw LocalCommandError(message: "Invalid overlay offset") }; settings["floating_controls_vertical_offset"] = min(80, max(0, value.rounded()))
        case "set_boolean_preference":
            let key = try requiredString("key")
            guard ["copy_to_clipboard", "mute_background", "live_words", "interaction_sounds", "launch_at_login", "show_in_topbar", "show_in_dock", "beta_features_enabled", "save_history", "dictionary_from_projects", "commands_see_screen", "learn_corrections", "approve_everything", "agent_worktrees", "keep_awake", "speak_replies", "notes_agent_access", "meetings_enabled", "meetings_keep_audio", "annotate_enabled"].contains(key) else { throw LocalCommandError(message: "Unknown preference") }
            let flag = try enabled()
            guard !(key == "commands_see_screen" && flag && settings["computer_enabled"] as? Bool == true) else {
                throw LocalCommandError(message: MenuStrings(language: "en")["computer.paused"])
            }
            settings[key] = flag
            if key == "learn_corrections", settings[key] as? Bool == false { correctionLearning.cancelObservation() }
            // Turning project names off takes them out of the Dictionary; turning it on brings them back with a scan.
            if key == "dictionary_from_projects", settings[key] as? Bool == false { dictionary.removeAll(where: Self.isProjectTerm) }
        case "set_hotkey":
            let slot = try requiredString("slot"); try Self.validateHotkeySlot(slot)
            var hotkeys = settings["hotkeys"] as? [String: Any] ?? [:]
            hotkeys[slot] = try Self.validHotkey(intent["binding"]); settings["hotkeys"] = hotkeys
        case "reassign_hotkey":
            let from = try requiredString("from"), to = try requiredString("to"); try Self.validateHotkeySlot(from); try Self.validateHotkeySlot(to)
            let binding = try Self.validHotkey(intent["binding"])
            var hotkeys = settings["hotkeys"] as? [String: Any] ?? [:]
            if from != to, Self.sameHotkey(hotkeys[from], intent["from_binding"] ?? binding) { hotkeys[from] = null }
            hotkeys[to] = binding; settings["hotkeys"] = hotkeys
        case "set_default_agent":
            let agent = intent["agent"]
            guard agent == nil || agent is NSNull || AgentKind.ids.contains(agent as? String ?? "") else { throw LocalCommandError(message: AgentKind.choiceMessage) }
            settings["default_agent"] = agent as? String ?? null
        case "set_agent_finish_rule":
            let rule = try requiredString("rule")
            guard GitWorkspace.FinishRule(rawValue: rule) != nil else { throw LocalCommandError(message: "Unknown rule.") }
            if let picked = intent["repository"] as? String, !picked.isEmpty {
                guard picked.hasPrefix("/"), picked.utf8.count <= 4096 else { throw LocalCommandError(message: "Choose a project folder.") }
                // A rule belongs to the repository a folder is in: tasks look it up by that root.
                let repository = GitWorkspace.repositoryRoot(near: picked) ?? picked
                var rules = settings["agent_finish_rules"] as? [String: String] ?? [:]
                rules[repository] = rule; if rules.count > 200 { rules.removeValue(forKey: rules.keys.sorted().first!) }
                settings["agent_finish_rules"] = rules
            } else { settings["agent_finish_default"] = rule }
        case "clear_agent_finish_rule":
            var rules = settings["agent_finish_rules"] as? [String: String] ?? [:]
            rules.removeValue(forKey: try requiredString("repository")); settings["agent_finish_rules"] = rules
        case "set_assistant_silence_minutes":
            guard let minutes = intent["minutes"] as? Double, [1, 2, 5, 10].contains(minutes) else { throw LocalCommandError(message: "Choose 1, 2, 5 or 10 minutes.") }
            settings["assistant_silence_minutes"] = minutes
        case "set_pulse_minutes":
            guard let minutes = intent["minutes"] as? Double, AssistantAutonomy.pulseChoices.contains(minutes) else { throw LocalCommandError(message: "Choose off, 15, 30, 60, 120 or 240 minutes.") }
            settings["pulse_minutes"] = minutes
        case "set_pulse_runner":
            let runner = try requiredString("runner")
            guard ["sayzen", "claude", "codex"].contains(runner) else { throw LocalCommandError(message: "Choose Sayzen, Claude Code or Codex.") }
            settings["pulse_runner"] = runner
        case "set_wake_word":
            let mode = try requiredString("mode")
            guard ["off", "agents", "always"].contains(mode) else { throw LocalCommandError(message: "Unknown wake word setting.") }
            settings["wake_word"] = mode
        case "set_recording_retention":
            guard let days = intent["days"] as? Double, [-1, 0, 7, 30].contains(days) else { throw LocalCommandError(message: "Unknown retention.") }
            settings["recording_retention_days"] = days
            retentionChanged = true
        case "set_meeting_policy":
            let service = try requiredString("service"), policy = try requiredString("policy")
            guard MeetingCatalog.ids.contains(service), MeetingPolicy(rawValue: policy) != nil else { throw LocalCommandError(message: "Choose ask, always or never for a meeting app.") }
            var policies = settings["meeting_apps"] as? [String: String] ?? [:]
            policies[service] = policy == "ask" ? nil : policy
            settings["meeting_apps"] = policies
        case "set_annotate_length":
            guard let seconds = (intent["seconds"] as? NSNumber)?.doubleValue, AnnotateSettings.lengthChoices.contains(seconds) else { throw LocalCommandError(message: "Choose 1, 2, 3 or 5 minutes.") }
            settings["annotate_max_seconds"] = seconds
        case "set_enter_to_paste":
            var hotkeys = settings["hotkeys"] as? [String: Any] ?? [:]; hotkeys["enter_to_paste"] = try enabled(); settings["hotkeys"] = hotkeys
        default: throw LocalCommandError(message: "Unknown settings change", code: "unsupported")
        }
    }
    private func historySession(_ turns: [HistoryEntry]) -> [String: Any] {
        guard let first = turns.min(by: { $0.date < $1.date }) else { return ["session": [:], "entries": []] }
        let formatter = ISO8601DateFormatter(), id = (first.sessionID ?? first.id).uuidString
        var rows: [(date: Date, order: Int, value: [String: Any])] = []
        func append(_ value: [String: Any], at date: Date) { rows.append((date, rows.count, value)) }
        let ordered = turns.sorted { $0.date < $1.date }
        for turn in ordered {
            let date = formatter.string(from: turn.date), turnID = turn.id.uuidString
            var user: [String: Any] = ["id": turnID + "-user", "role": turn.mode == .assistant ? "user" : null, "content": turn.text.isEmpty ? turn.error ?? "" : turn.text,
                            "created_at": date, "is_error": turn.error != nil && turn.text.isEmpty, "audio_path": turn.audioPath as Any? ?? null,
                            "raw_content": turn.rawText as Any? ?? null]
            if let context = historyContext(turn) { user["context"] = context }
            append(user, at: turn.date)
            for tool in turn.toolEntries ?? [] {
                let arguments = tool.arguments.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? ["input": tool.arguments]
                let isError = ["error", "failed", "blocked"].contains(tool.status)
                let payload = ToolCardPayload.make(serverID: tool.serverID ?? "unknown", toolName: tool.toolName ?? tool.name, result: tool.result, isError: isError)
                let raw: [String: Any] = ["id": tool.id, "name": tool.name, "toolName": tool.toolName ?? tool.name, "toolTitle": tool.title ?? tool.name,
                                          "label": tool.title ?? tool.name, "serverName": tool.serverName as Any? ?? null, "serverId": tool.serverID as Any? ?? null,
                                          "status": tool.status == "completed" ? "success" : tool.status, "arguments": arguments, "payload": payload,
                                          "durationMs": tool.durationMs.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } as Any? ?? null,
                                          "error": isError ? tool.result as Any : null]
                var entry = raw
                // A task started or followed up in a hands-free conversation: History replies to it like any handoff.
                if tool.name == AgentToolDefinition.name, !isError, let result = tool.result.data(using: .utf8).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any],
                   let handoff = result["handoff"] as? [String: Any], let task = handoff["taskId"] as? String, let agent = handoff["agent"] as? String, ["start", "reply"].contains(handoff["op"] as? String ?? "") {
                    var value: [String: Any] = ["agent": agent, "taskId": task, "op": handoff["op"] ?? "start", "title": result["title"] as? String ?? "", "brief": result["brief"] as? String ?? ""]
                    if let refused = handoff["refused"] as? String { value["refused"] = refused }
                    entry["agentHandoff"] = value
                }
                let rawString = (try? JSONSerialization.data(withJSONObject: entry)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                append(["id": turnID + "-tool-" + tool.id, "role": "tool", "content": tool.name, "created_at": date,
                        "is_error": false, "audio_path": null, "raw_content": rawString], at: turn.date)
            }
            if turn.mode == .assistant {
                if !turn.answer.isEmpty || turn.answerRawContent != nil {
                    append(["id": turnID + "-assistant", "role": "assistant", "content": turn.answer, "created_at": date,
                            "is_error": false, "audio_path": null, "raw_content": turn.answerRawContent as Any? ?? null], at: turn.date)
                }
                for assistant in turn.additionalAssistantEntries ?? [] {
                    append(["id": assistant.id.uuidString, "role": "assistant", "content": assistant.content,
                            "created_at": formatter.string(from: assistant.date), "is_error": assistant.isError,
                            "audio_path": null, "raw_content": assistant.rawContent as Any? ?? null], at: assistant.date)
                }
            }
            if let error = turn.error, !error.isEmpty, !turn.text.isEmpty {
                append(["id": turnID + "-error", "role": turn.mode == .assistant ? "assistant" : null, "content": error, "created_at": date,
                        "is_error": true, "audio_path": turn.audioPath as Any? ?? null, "raw_content": null], at: turn.date)
            }
        }
        let entries = rows.sorted { $0.date != $1.date ? $0.date < $1.date : $0.order < $1.order }.map(\.value)
        return ["session": ["id": id, "created_at": formatter.string(from: first.date), "mode": Self.kind(of: turns),
                            "status": ordered.last?.error == nil ? "completed" : "failed", "app_name": first.sourceName ?? "Sayzen", "app_icon_path": first.sourceBundleID.flatMap { applicationIcon?($0) } as Any? ?? null,
                            "audio_duration_ms": Int(turns.reduce(0) { $0 + max(0, $1.duration.isFinite ? $1.duration : 0) } * 1000),
                            "running": model.isRunningCommand(sessionID: id)], "entries": entries]
    }
    private func historyContext(_ turn: HistoryEntry) -> [String: Any]? {
        var context: [String: Any] = [:]
        func source(name: String?, bundleID: String?) -> [String: Any] {
            var value: [String: Any] = [:]
            if let name, !name.isEmpty { value["name"] = name }
            if let icon = bundleID.flatMap({ applicationIcon?($0) }) { value["iconPath"] = icon }
            return value
        }
        let origin = source(name: turn.sourceName, bundleID: turn.sourceBundleID)
        if let selected = turn.selectedTextContext, !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            context["selectedText"] = selected
            if !origin.isEmpty { context["source"] = origin }
        }
        if let thumbnail = turn.imageThumbnail, !thumbnail.isEmpty {
            var image: [String: Any] = ["thumbnailDataUri": thumbnail,
                                        "kind": turn.imageSourceName == CommandImageContext.Source.screen.rawValue ? "screen" : "clipboard"]
            let imageSource = source(name: turn.imageSourceName ?? turn.sourceName, bundleID: turn.imageSourceBundleID ?? turn.sourceBundleID)
            if !imageSource.isEmpty { image["source"] = imageSource }
            context["image"] = image
        }
        return context.isEmpty ? nil : context
    }
    private func analytics() -> [String: Any] {
        let days = Set(model.history.map { Calendar.current.startOfDay(for: $0.date) }).count
        let duration = model.history.reduce(0) { $0 + max(0, $1.duration.isFinite ? $1.duration : 0) }
        // Speed and time saved count spoken dictations only (UsageStatistics says why).
        let usage = model.usage
        let groups = sessionGroups, commands = groups.filter { $0.first?.mode == .assistant }.count
        let dictationWords = model.history.filter { $0.mode == .dictation }.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        return ["words_count": ["totals_usage": model.totalWords, "dictation": dictationWords, "commands": model.totalWords - dictationWords],
                "duration": ["speech_total_ms": Int(duration * 1000), "non_empty_total_ms": Int(duration * 1000), "dictation_ms": Int(usage.speakingSeconds * 1000)],
                "productivity": ["words_per_minute": usage.wordsPerMinute, "time_saved_ms": Int(usage.timeSavedSeconds * 1000), "typing_wpm": UsageStatistics.typingWPM, "dictations_counted": usage.dictations],
                "engagement": ["current_day_streak": UsageStatistics.currentStreak(model.history), "active_days_total": days, "best_day_streak": bestDayStreak],
                "quality": ["command_usage_rate": groups.isEmpty ? 0.0 : Double(commands) / Double(groups.count)], "sessions": ["total": groups.count, "command": commands, "dictation": groups.count - commands]]
    }
    private func dailyAnalytics() -> [[String: Any]] {
        let grouped = Dictionary(grouping: model.history) { Calendar.current.startOfDay(for: $0.date) }
        return grouped.sorted { $0.key < $1.key }.map { day, entries in
            let components = Calendar.current.dateComponents([.year, .month, .day], from: day)
            return ["date": String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0), "words": entries.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }, "sessions": Set(entries.map { $0.sessionID ?? $0.id }).count, "speech_ms": Int(entries.reduce(0) { $0 + max(0, $1.duration.isFinite ? $1.duration : 0) } * 1000)]
        }
    }
    /// Called once for a real recording's captured foreground target, including when activity saving is disabled.
    @discardableResult func recordFormattingUse(appBundleID: String?, appName: String?, websiteHost: String?) -> Bool {
        var places = saved["formattingPlaces"] as? [String: Any] ?? [:]
        let date = ISO8601DateFormatter().string(from: Date())
        var changed = false
        if let bundleID = appBundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !bundleID.isEmpty {
            var apps = places["apps"] as? [[String: Any]] ?? []
            let identity = ["platform": "macos", "kind": "bundle_id", "value": bundleID]
            let index = apps.firstIndex { ($0["identity"] as? [String: String]) == identity }
            let row: [String: Any] = ["identity": identity, "name": Self.cleaned(appName ?? bundleID), "uses": (index.flatMap { apps[$0]["uses"] as? Int } ?? 0) + 1, "last_used_at": date]
            if let index { apps[index] = row } else { apps.append(row) }
            places["apps"] = apps; changed = true
        }
        if let websiteHost, let scope = try? FormattingRules.validScope(["kind": "site", "host": websiteHost]), let host = scope["host"] as? String {
            var sites = places["sites"] as? [[String: Any]] ?? []
            let index = sites.firstIndex { $0["host"] as? String == host }
            let row: [String: Any] = ["host": host, "uses": (index.flatMap { sites[$0]["uses"] as? Int } ?? 0) + 1, "last_used_at": date]
            if let index { sites[index] = row } else { sites.append(row) }
            places["sites"] = sites; changed = true
        }
        guard changed else { return true }
        guard storageHealthy else { return false }
        // Known at once (the Formatting screen reads it from here) and written a moment later, off the key press:
        // a full save here read and wrote two files and told every surface its settings had changed, before the
        // recording could start, to count one use.
        saved["formattingPlaces"] = places
        scheduleFormattingUseWrite()
        return true
    }
    private var formattingUseWrite: DispatchWorkItem?
    private func scheduleFormattingUseWrite() {
        formattingUseWrite?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.formattingUseWrite != nil else { return }
                // Not in the middle of a dictation either: once Sayzen is at rest.
                if self.model.phase.isBusy { self.scheduleFormattingUseWrite() } else { self.flushFormattingUse() }
            }
        }
        formattingUseWrite = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }
    /// Writes the counted uses now (at quit, and when the wait is over). Only the state file: no setting changed, so
    /// nothing else is saved or told. A later full save carries them anyway.
    func flushFormattingUse() {
        guard formattingUseWrite != nil else { return }
        formattingUseWrite?.cancel(); formattingUseWrite = nil
        guard storageHealthy, let data = try? JSONSerialization.data(withJSONObject: stateForSaving(), options: [.sortedKeys]) else { return }
        try? data.write(to: stateURL, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
    /// What couldn't be read at launch, for the main window to explain (`StorageNotice` in the pages): `settings` (this
    /// window's saved state, frontend-state.json, and the engine's settings.json) and `history`.
    var storageProblems: [[String: Any]] {
        var settingsFiles: [String] = storageHealthy ? [] : ["frontend-state.json"]
        var problems: [[String: Any]] = []
        for item in model.unreadableStorage {
            if item.part == "settings" { settingsFiles.append(item.file) }
            else { problems.append(["part": item.part, "files": [item.file], "cause": item.cause]) }
        }
        if !settingsFiles.isEmpty { problems.insert(["part": "settings", "files": settingsFiles, "cause": "unreadable"], at: 0) }
        return problems
    }
    private func storageFiles(part: String) -> [URL] {
        (storageProblems.first { $0["part"] as? String == part }?["files"] as? [String] ?? []).map { model.storageDirectory.appendingPathComponent($0) }
    }
    /// Sets the unreadable files of `part` aside, kept beside the new ones (`LocalStore.setAside`), and saves what is in
    /// use now: for settings, everything that could be read and the defaults for the rest; for History, an empty one.
    private func startOver(part: String) throws {
        let now = Date()
        switch part {
        case "settings":
            try model.startSettingsOver(at: now)
            if !storageHealthy {
                try LocalStore.setAside(stateURL, at: now)
                storageHealthy = true
                // The person had been through onboarding: the file they had says so even if it couldn't be read.
                saved["completedOnboarding"] = true
                try save()
            }
        case "history":
            try model.startHistoryOver(at: now)
            onEvent?("history-updated", null)
        default: throw LocalCommandError(message: "Unknown saved data.", kind: "storage", code: "invalid")
        }
    }
    private func stateForSaving() -> [String: Any] {
        var next = saved
        next["schemaVersion"] = 2; next["settings"] = settings; next["dictionary"] = dictionary; next["formattingRules"] = formattingRules
        next["snippets"] = model.snippets.map { ["id": $0.id.uuidString, "trigger": $0.trigger, "content": $0.content] }
        return next
    }
    private func formattingPlaceOptions() -> [String: Any] {
        let places = saved["formattingPlaces"] as? [String: Any] ?? [:]
        var apps: [String: [String: Any]] = [:]
        for row in places["apps"] as? [[String: Any]] ?? [] {
            guard let identity = row["identity"] as? [String: String], let bundleID = identity["value"], !bundleID.isEmpty,
                  identity["platform"] == "macos", identity["kind"] == "bundle_id", let count = row["uses"] as? Int, count > 0 else { continue }
            apps[bundleID] = ["identity": identity, "name": row["name"] as? String ?? bundleID, "uses": count, "last_used_at": row["last_used_at"] as? String ?? ""]
        }
        let historical = Dictionary(grouping: sessionGroups.compactMap { $0.min(by: { $0.date < $1.date }) }.filter { $0.sourceBundleID != nil }) { $0.sourceBundleID! }
        for (bundleID, entries) in historical where !bundleID.isEmpty {
            let latest = entries.max { $0.date < $1.date }!
            let prior = apps[bundleID]
            let lastUsed = ISO8601DateFormatter().string(from: latest.date)
            apps[bundleID] = ["identity": ["platform": "macos", "kind": "bundle_id", "value": bundleID], "name": latest.sourceName ?? prior?["name"] as? String ?? bundleID,
                              "uses": max(entries.count, prior?["uses"] as? Int ?? 0), "last_used_at": max(lastUsed, prior?["last_used_at"] as? String ?? "")]
        }
        func ranked(_ rows: [[String: Any]]) -> [[String: Any]] { rows.sorted { lhs, rhs in
            let left = lhs["uses"] as? Int ?? 0, right = rhs["uses"] as? Int ?? 0
            return left != right ? left > right : (lhs["last_used_at"] as? String ?? "") > (rhs["last_used_at"] as? String ?? "")
        } }
        let sites = (places["sites"] as? [[String: Any]] ?? []).compactMap { row -> [String: Any]? in
            guard let host = row["host"] as? String, (try? FormattingRules.validScope(["kind": "site", "host": host])) != nil, let count = row["uses"] as? Int, count > 0 else { return nil }
            return ["host": host, "uses": count, "last_used_at": row["last_used_at"] as? String ?? ""]
        }
        return ["apps": ranked(Array(apps.values)), "sites": ranked(sites)]
    }
    /// Every installed app, for the add picker. The folders are listed, each app's bundle read and (the first time)
    /// some 150 icons drawn off the main actor; here the icons are only registered and the rows put together.
    private func installedApps() async -> [[String: Any]] {
        let roots = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        let drawsIcons = applicationIcon != nil, look = LocalAssetRegistry.IconAppearance()
        let apps: [(id: String, url: URL)] = await Task.detached(priority: .userInitiated) {
            var urls: [URL] = [], seen = Set<String>()
            for root in roots { urls += (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil)) ?? [] }
            let apps = urls.filter { $0.pathExtension == "app" }.compactMap { url -> (id: String, url: URL)? in
                guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { return nil }
                guard seen.insert(id).inserted else { return nil }
                return (id, url)
            }
            if drawsIcons { LocalAssetRegistry.drawApplicationIcons(apps.map(\.id), as: look) }
            return apps
        }.value
        return apps.map { id, url in
            let icon = applicationIcon?(id)
            return ["identity": ["platform": "macos", "kind": "bundle_id", "value": id], "id": id, "bundle_id": id, "name": Self.applicationName(at: url),
                    "icon_path": icon as Any? ?? null, "icon_url": icon.flatMap(LocalAssetRegistry.url(for:))?.absoluteString as Any? ?? null,
                    "catalog_category": FormattingCatalog.entry(bundleID: id)?.category.rawValue as Any? ?? null]
        }.sorted { ($0["name"] as? String ?? "").localizedCaseInsensitiveCompare($1["name"] as? String ?? "") == .orderedAscending }
    }

    private var sessionGroups: [[HistoryEntry]] {
        Dictionary(grouping: model.history) { $0.sessionID ?? $0.id }.values.sorted {
            ($0.map(\.date).max() ?? .distantPast) > ($1.map(\.date).max() ?? .distantPast)
        }
    }
    /// Bytes on disk under a folder (or one file), counted without following links.
    nonisolated static func folderSize(_ url: URL) -> Int {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) else { return 0 }
        guard directory.boolValue else { return (try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0 }
        var total = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        for case let item as URL in FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) ?? FileManager.DirectoryEnumerator() {
            guard let values = try? item.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += values.totalFileAllocatedSize ?? 0
        }
        return total
    }
    /// History's three kinds: dictation, Commands (a held-key question and its follow-ups) and Assistant (a hands-free
    /// conversation).
    static func kind(of turns: [HistoryEntry]) -> String {
        guard let first = turns.min(by: { $0.date < $1.date }) else { return "dictation" }
        if first.mode == .dictation { return "dictation" }
        return turns.contains { $0.conversation == true } ? "assistant" : "command"
    }
    private func sessionGroups(kind: Any?) throws -> [[HistoryEntry]] {
        guard let kind, !(kind is NSNull) else { return sessionGroups }
        guard let value = kind as? String, ["dictation", "command", "assistant"].contains(value) else { throw LocalCommandError(message: "Unknown history kind.") }
        return sessionGroups.filter { Self.kind(of: $0) == value }
    }
    private var bestDayStreak: Int {
        let days = Set(model.history.map { Calendar.current.startOfDay(for: $0.date) }).sorted()
        var best = 0, run = 0, previous: Date?
        for day in days {
            run = previous.flatMap { Calendar.current.dateComponents([.day], from: $0, to: day).day } == 1 ? run + 1 : 1
            best = max(best, run); previous = day
        }
        return best
    }

    /// Dictionary and snippet matching: trim, collapse whitespace, lowercase.
    static func cleaned(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping }
    static func normalized(_ text: String) -> String { cleaned(text).lowercased() }
    static func dynamicTagPreviews(context: TextRules.DynamicContext) -> [String: String] {
        Dictionary(uniqueKeysWithValues: ["{sz.clipboard}", "{sz.datetime}", "{sz.timezone}"].map { ($0, context.expand($0)) })
    }
    private static func validStoredTerm(_ term: [String: Any]) -> [String: Any]? {
        guard let id = term["id"] as? String, !id.isEmpty, let word = term["word"] as? String, !cleaned(word).isEmpty,
              let aliases = term["misspellings"] as? [String] else { return nil }
        var valid: [String: Any] = ["id": id, "word": word, "misspellings": aliases]
        if term["source"] as? String == projectSource { valid["source"] = projectSource }
        return valid
    }
    // MARK: Learning from corrections

    var learnCorrectionsEnabled: Bool { settings["learn_corrections"] as? Bool ?? true }
    /// A word learned from an edit, with the Dictionary before and after, so Undo can take it out again.
    private struct LearnedCorrection { let word: String; let heard: String; let before: [[String: Any]]; let after: [[String: Any]]; let at: Date }
    private var learnedCorrections: [String: LearnedCorrection] = [:]
    /// Corrections taken back with Undo this session; the same edit doesn't teach them again.
    private var declinedCorrections: Set<String> = []
    private static func correctionKey(heard: String, word: String) -> String { normalized(heard) + "\u{1F}" + normalized(word) }

    /// After a dictation is pasted, watch the inserted text for the person's corrections (Settings › Dictation ›
    /// Learn from my corrections).
    func observeInsertion(_ text: String, target: DesktopInsertion.Target) {
        guard learnCorrectionsEnabled else { correctionLearning.cancelObservation(); return }
        correctionLearning.observeInsertion(text, target: target)
    }

    /// Adds a corrected word to the Dictionary, with what was heard as its misspelling, and announces it so the
    /// notification can offer Undo. A word Sayzen already writes from the Dictionary isn't relearned from a later edit
    /// of it, and one that clashes with another term is dropped. When the Dictionary is full the word waits among the
    /// Dictionary's suggestions instead.
    func learnCorrection(_ candidate: CorrectionCandidate) {
        let heardKey = Self.normalized(candidate.heardWord)
        guard learnCorrectionsEnabled, !declinedCorrections.contains(Self.correctionKey(heard: candidate.heardWord, word: candidate.correctWord)),
              !dictionary.contains(where: { !Self.isProjectTerm($0) && Self.normalized($0["word"] as? String ?? "") == heardKey }) else {
            correctionLearning.consume(id: candidate.id); return
        }
        let before = dictionary
        do {
            let result = try transaction { try mutateTerm(command: "save_dictionary_term", args: ["word": candidate.correctWord, "misspellings": [candidate.heardWord]]) }
            correctionLearning.consume(id: candidate.id)
            guard result["outcome"] as? String != "unchanged" else { return }
            let word = (result["term"] as? [String: Any])?["word"] as? String ?? candidate.correctWord
            let now = Date()
            learnedCorrections = learnedCorrections.filter { now.timeIntervalSince($0.value.at) <= 600 }
            if learnedCorrections.count >= 16, let oldest = learnedCorrections.min(by: { $0.value.at < $1.value.at })?.key { learnedCorrections.removeValue(forKey: oldest) }
            learnedCorrections[candidate.id] = LearnedCorrection(word: word, heard: candidate.heardWord, before: before, after: dictionary, at: now)
            onEvent?("dictionary-updated", null)
            onEvent?("correction-learning:learned", ["learnedId": candidate.id, "word": word, "heard": candidate.heardWord,
                                                     "spelling": Self.normalized(word) == heardKey ? "yes" : "no"])
        } catch let error as LocalCommandError where error.code == "dictionary_full" {
            onEvent?("correction-learning:suggestion", ["candidateId": candidate.id, "heardWord": candidate.heardWord, "correctWord": candidate.correctWord])
        } catch { correctionLearning.consume(id: candidate.id) }
    }

    /// Undo for a learned word. If the Dictionary hasn't changed since, it goes back exactly as it was; otherwise
    /// only the heard spelling comes out, and the word too if learning created it and nothing else was added to it.
    @discardableResult func undoLearnedCorrection(id: String) -> Bool {
        guard let record = learnedCorrections.removeValue(forKey: id) else { return false }
        declinedCorrections.insert(Self.correctionKey(heard: record.heard, word: record.word))
        let key = Self.normalized(record.word), heard = Self.normalized(record.heard)
        do {
            try transaction {
                if (dictionary as NSArray).isEqual(to: record.after) { dictionary = record.before; return }
                guard let index = dictionary.firstIndex(where: { Self.normalized($0["word"] as? String ?? "") == key }) else { return }
                let created = !record.before.contains { Self.normalized($0["word"] as? String ?? "") == key }
                let aliases = (dictionary[index]["misspellings"] as? [String] ?? []).filter { Self.normalized($0) != heard }
                if created && aliases.isEmpty { dictionary.remove(at: index) } else { dictionary[index]["misspellings"] = aliases }
            }
        } catch { return false }
        onEvent?("dictionary-updated", null)
        return true
    }

    private func acceptCorrection(id: String) throws -> [String: Any] {
        guard let candidate = correctionLearning.candidate(id: id) else { throw LocalCommandError(message: "This correction suggestion has expired.", code: "missing") }
        do {
            let result = try transaction { try mutateTerm(command: "save_dictionary_term", args: ["word": candidate.correctWord, "misspellings": [candidate.heardWord]]) }
            correctionLearning.consume(id: id)
            let outcome = result["outcome"] as? String ?? "updated"
            return ["action": outcome == "unchanged" ? "already_exists" : outcome, "entry": result["term"] ?? NSNull()]
        } catch let error as LocalCommandError where error.code == "conflict" {
            correctionLearning.consume(id: id)
            let keys = Set([Self.normalized(candidate.heardWord), Self.normalized(candidate.correctWord)])
            let conflict = dictionary.first { term in
                !keys.isDisjoint(with: Set([Self.normalized(term["word"] as? String ?? "")] + (term["misspellings"] as? [String] ?? []).map(Self.normalized)))
            }
            return ["action": "conflict", "conflictWord": conflict?["word"] as? String ?? candidate.correctWord]
        }
    }
    private func mutateTerm(command: String, args: [String: Any]) throws -> [String: Any] {
        guard let rawWord = args["word"] as? String else { throw LocalCommandError(message: "Enter a word") }
        let word = Self.cleaned(rawWord), normalizedWord = Self.normalized(rawWord)
        guard !word.isEmpty else { throw LocalCommandError(message: "Enter a word") }
        guard let requested = args["misspellings"] as? [String] else { throw LocalCommandError(message: "Misspellings must be a list of words") }
        let editing = command == "update_dictionary_term", id = args["id"] as? String ?? ""
        let index = dictionary.firstIndex { editing ? $0["id"] as? String == id : Self.normalized($0["word"] as? String ?? "") == normalizedWord }
        if editing && index == nil { throw LocalCommandError(message: "Dictionary term not found.", code: "missing") }
        // Project names don't count toward the limit. A word written or edited by hand does, and takes the place
        // of a project name it overlaps.
        if index.map({ Self.isProjectTerm(dictionary[$0]) }) ?? true, handWrittenCount >= Self.handWrittenLimit { throw LocalCommandError(message: "The dictionary holds up to 100 terms. Delete one before adding another.", code: "dictionary_full") }
        let prior = index.map { dictionary[$0] }, oldAliases = prior?["misspellings"] as? [String] ?? []
        let candidates = editing ? requested : oldAliases + requested
        var aliases: [String] = [], seen = Set<String>()
        for value in candidates {
            let clean = Self.cleaned(value), key = Self.normalized(value)
            if !key.isEmpty, key != normalizedWord, seen.insert(key).inserted { aliases.append(clean) }
        }
        let proposedKeys = Set([normalizedWord] + aliases.map(Self.normalized))
        for (offset, other) in dictionary.enumerated() where offset != index && !Self.isProjectTerm(other) {
            let keys = Set([Self.normalized(other["word"] as? String ?? "")] + (other["misspellings"] as? [String] ?? []).map(Self.normalized))
            if !proposedKeys.isDisjoint(with: keys) { throw LocalCommandError(message: "That word or misspelling already belongs to another dictionary term.", code: "conflict") }
        }
        let wasProject = prior.map(Self.isProjectTerm) ?? false
        let storedWord = editing || wasProject ? word : prior?["word"] as? String ?? word
        let term: [String: Any] = ["id": prior?["id"] as? String ?? UUID().uuidString, "word": storedWord, "misspellings": aliases]
        let oldKeys = Set(oldAliases.map(Self.normalized)), added = aliases.filter { !oldKeys.contains(Self.normalized($0)) }.count
        let unchanged = prior != nil && prior?["word"] as? String == storedWord && oldAliases == aliases
        if let index { dictionary[index] = term } else { dictionary.insert(term, at: dictionary.firstIndex(where: Self.isProjectTerm) ?? dictionary.endIndex) }
        let termID = term["id"] as? String
        // A project name the hand-written word overlaps gives way to it.
        dictionary.removeAll { other in
            Self.isProjectTerm(other) && other["id"] as? String != termID && proposedKeys.contains(Self.normalized(other["word"] as? String ?? ""))
        }
        if wasProject, let index = dictionary.firstIndex(where: { $0["id"] as? String == termID }) {
            // An edited project name is the person's own word now, kept with theirs, ahead of the project names.
            let edited = dictionary.remove(at: index)
            dictionary.insert(edited, at: dictionary.firstIndex(where: Self.isProjectTerm) ?? dictionary.endIndex)
        }
        return ["term": term, "added": added, "outcome": prior == nil ? "created" : unchanged && !wasProject ? "unchanged" : "updated"]
    }

    // MARK: Project names

    /// The `source` of Dictionary terms taken from the person's projects rather than written by hand.
    static let projectSource = "projects"
    /// Hand-written terms; project names come on top of these.
    static let handWrittenLimit = 100
    nonisolated static let projectTermLimit = 200
    static let projectScanInterval: TimeInterval = 86_400
    static func isProjectTerm(_ term: [String: Any]) -> Bool { term["source"] as? String == projectSource }
    private var handWrittenCount: Int { dictionary.count { !Self.isProjectTerm($0) } }
    var projectNamesEnabled: Bool { settings["dictionary_from_projects"] as? Bool ?? true }
    private var projectState: [String: Any] { saved["projectTerms"] as? [String: Any] ?? [:] }
    private var dismissedProjectNames: Set<String> { Set(projectState["dismissed"] as? [String] ?? []) }

    /// The words Whisper is conditioned on and text rules rewrite, in priority order: every hand-written word with
    /// its spellings, then project names, most recently used first. Whisper's prompt keeps what fits its token
    /// budget in this order (WhisperVocabularyPrompt). A project name is also rewritten after transcription only
    /// when its capitals can't be an ordinary word's (FitLink, macOS); "Glide" or "Sage" only guide Whisper, so
    /// "the planes glide" is left alone.
    static func vocabulary(_ dictionary: [[String: Any]]) -> [VocabularyEntry] {
        let handWritten = dictionary.filter { !isProjectTerm($0) }.flatMap { term -> [VocabularyEntry] in
            let word = term["word"] as? String ?? ""
            let misspellings = term["misspellings"] as? [String] ?? []
            return ([word] + misspellings).map { VocabularyEntry(spoken: $0, written: word) }
        }
        let projects = dictionary.filter(isProjectTerm).compactMap { term -> VocabularyEntry? in
            guard let word = term["word"] as? String, !word.isEmpty else { return nil }
            return VocabularyEntry(spoken: hasDistinctiveCapitals(word) ? word : "", written: word)
        }
        return handWritten + projects
    }

    /// Capitals after a word's first letter, or digits: a spelling no ordinary word has.
    static func hasDistinctiveCapitals(_ name: String) -> Bool {
        name.split(separator: " ").contains { word in
            word.dropFirst().contains(where: \.isUppercase) || (word.contains(where: \.isNumber) && word.contains(where: \.isLetter))
        }
    }

    /// The Dictionary with its project names replaced by `found` (most recent first): hand-written terms stay
    /// first and untouched, a name already written by hand or dismissed is skipped, and names that stay keep
    /// their ids.
    static func mergingProjectTerms(_ dictionary: [[String: Any]], found: [ProjectNameScanner.Found], dismissed: Set<String>,
                                    limit: Int = projectTermLimit) -> [[String: Any]] {
        let handWritten = dictionary.filter { !isProjectTerm($0) }
        var ids: [String: String] = [:]
        for term in dictionary where isProjectTerm(term) { ids[normalized(term["word"] as? String ?? "")] = term["id"] as? String }
        var taken = Set(handWritten.flatMap { [normalized($0["word"] as? String ?? "")] + ($0["misspellings"] as? [String] ?? []).map(normalized) })
        var projects: [[String: Any]] = []
        for item in found where projects.count < limit {
            let word = cleaned(item.name), key = normalized(word)
            guard !key.isEmpty, !dismissed.contains(key), taken.insert(key).inserted else { continue }
            projects.append(["id": ids[key] ?? UUID().uuidString, "word": word, "misspellings": [String](), "source": projectSource])
        }
        return handWritten + projects
    }

    private func dismissProjectTerms(_ terms: [[String: Any]]) {
        let names = terms.filter(Self.isProjectTerm).map { Self.normalized($0["word"] as? String ?? "") }
        guard !names.isEmpty else { return }
        var state = projectState
        state["dismissed"] = Array((Array(dismissedProjectNames) + names).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.suffix(1_000)).sorted()
        saved["projectTerms"] = state
    }

    /// Finds the project names on this Mac. Tests replace it; the default scans the home folder off the main thread.
    var findProjectNames: @Sendable () async -> [ProjectNameScanner.Found] = {
        await Task.detached(priority: .utility) {
            let home = FileManager.default.homeDirectoryForCurrentUser
            return ProjectNameScanner(home: home, knownProjects: ProjectNameScanner.agentProjects(home: home)).scan()
        }.value
    }
    private var projectSchedule = false
    private var projectScan: Task<[String: Any], Error>?

    /// Starts the background scans, in the app only: once after onboarding or when this version first runs, then
    /// at most daily.
    func startProjectNameSchedule() {
        guard !projectSchedule else { return }
        projectSchedule = true
        scanProjectsInBackground(onlyIfDue: true)
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3_600))
                guard let self else { return }
                self.scanProjectsInBackground(onlyIfDue: true)
            }
        }
    }

    var projectScanDue: Bool {
        guard projectNamesEnabled, completedOnboarding else { return false }
        guard projectState["version"] as? String == SayzenVersion.current, let last = projectState["lastScan"] as? Double else { return true }
        return Date().timeIntervalSince1970 - last >= Self.projectScanInterval
    }

    private func scanProjectsInBackground(onlyIfDue: Bool = false) {
        guard projectNamesEnabled, !onlyIfDue || projectScanDue else { return }
        Task { @MainActor [weak self] in _ = try? await self?.scanProjects() }
    }

    /// Scans, then folds the names into the Dictionary. A scan already running is shared.
    func scanProjects() async throws -> [String: Any] {
        if let projectScan { return try await projectScan.value }
        let task = Task { @MainActor [weak self] () throws -> [String: Any] in
            guard let self else { return [:] }
            let found = await self.findProjectNames()
            // The setting may have been turned off while the scan ran.
            guard self.projectNamesEnabled else { return ["added": 0, "total": 0] }
            let before = Set(self.dictionary.filter(Self.isProjectTerm).map { Self.normalized($0["word"] as? String ?? "") })
            let merged = Self.mergingProjectTerms(self.dictionary, found: found, dismissed: self.dismissedProjectNames)
            let projects = merged.filter(Self.isProjectTerm)
            try self.transaction {
                self.dictionary = merged
                var state = self.projectState
                state["lastScan"] = Date().timeIntervalSince1970; state["version"] = SayzenVersion.current
                self.saved["projectTerms"] = state
            }
            self.onEvent?("dictionary-updated", self.null)
            return ["added": projects.count { !before.contains(Self.normalized($0["word"] as? String ?? "")) }, "total": projects.count]
        }
        projectScan = task
        defer { projectScan = nil }
        return try await task.value
    }
    private func commandPresets() -> [String: Any] {
        ["presets": model.commands.map { ["id": $0.id.uuidString, "title": $0.title, "prompt": $0.prompt] },
         "active_id": model.selectedCommandID.flatMap { id in model.commands.contains { $0.id == id } ? id.uuidString : nil } as Any? ?? null]
    }
    private func mutateCommandPreset(_ args: [String: Any]) throws {
        let title = Self.cleaned(args["title"] as? String ?? ""), prompt = (args["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !prompt.isEmpty else { throw LocalCommandError(message: "Enter a name and instructions for the command.") }
        guard title.count <= 120, prompt.count <= 8_000 else { throw LocalCommandError(message: "The command is too long.", code: "too_long") }
        var index: Int?
        if let id = args["id"] as? String {
            guard let found = model.commands.firstIndex(where: { $0.id.uuidString == id }) else { throw LocalCommandError(message: "Command not found.", code: "missing") }
            index = found
        }
        if model.commands.enumerated().contains(where: { $0.offset != index && Self.normalized($0.element.title) == Self.normalized(title) }) { throw LocalCommandError(message: "A command already has that name.", code: "conflict") }
        if let index { model.commands[index].title = title; model.commands[index].prompt = prompt }
        else { model.commands.append(.init(title: title, prompt: prompt)) }
    }
    private func mutateSnippet(command: String, args: [String: Any]) throws {
        let trigger = Self.cleaned(args["trigger"] as? String ?? ""), content = (args["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trigger.isEmpty, !content.isEmpty else { throw LocalCommandError(message: "Enter a trigger phrase and snippet text.") }
        let editing = command == "edit_snippet", id = args["id"] as? String ?? ""
        let index = editing ? model.snippets.firstIndex { $0.id.uuidString == id } : nil
        if editing && index == nil { throw LocalCommandError(message: "Snippet not found.", code: "missing") }
        if model.snippets.enumerated().contains(where: { $0.offset != index && Self.normalized($0.element.trigger) == Self.normalized(trigger) }) { throw LocalCommandError(message: "A snippet already uses that trigger phrase.", code: "conflict") }
        if let index { model.snippets[index].trigger = trigger; model.snippets[index].content = content }
        else { model.snippets.append(.init(trigger: trigger, content: content)) }
    }

    private func mutateRule(command: String, args: [String: Any]) throws {
        guard let draft = args["draft"] as? [String: Any] else { throw LocalCommandError(message: "Invalid formatting rule.") }
        let editing = command == "edit_formatting_rule", id = editing ? args["id"] as? String ?? "" : UUID().uuidString
        let index = formattingRules.firstIndex { $0["id"] as? String == id }
        if editing && index == nil { throw LocalCommandError(message: "Formatting rule not found.", code: "missing") }
        let rule = try FormattingRules.validated(draft: draft, id: id, editing: index.map { formattingRules[$0] }, in: formattingRules)
        if let index { formattingRules[index] = rule } else { formattingRules.append(rule) }
    }
    /// The apps the Formatting screen lists: every catalogued app installed on this Mac, then the user's own
    /// apps (installed) and websites, each with what it is and the rule the user made for it, if any.
    private func formattingApps() -> [[String: Any]] {
        var rows: [[String: Any]] = [], seen = Set<String>()
        let places = formattingRules.filter { !FormattingRules.isBuiltIn($0) }
        func rule(for bundleID: String) -> [String: Any]? { places.first { ($0["target"] as? [String: Any]).flatMap(FormattingRules.bundleID(of:)) == bundleID } }
        func appRow(_ bundleID: String, rule: [String: Any]?) {
            guard seen.insert(bundleID).inserted, let url = applicationURL(bundleID) else { return }
            let catalog = FormattingCatalog.entry(bundleID: bundleID)?.category
            rows.append(["key": "app:\(bundleID)", "kind": "app", "identity": ["platform": "macos", "kind": "bundle_id", "value": bundleID], "host": null,
                         "name": Self.applicationName(at: url), "icon_url": iconURL(bundleID) as Any? ?? null,
                         "category": rule.map { $0["category"] ?? null } ?? catalog?.rawValue ?? null, "catalog_category": catalog?.rawValue ?? null,
                         "rule_id": rule?["id"] ?? null])
        }
        for bundleID in FormattingCatalog.bundleIDs { appRow(bundleID, rule: rule(for: bundleID)) }
        for place in places {
            guard let target = place["target"] as? [String: Any] else { continue }
            if let bundleID = FormattingRules.bundleID(of: target) { appRow(bundleID, rule: place); continue }
            guard target["kind"] as? String == "site", let host = target["host"] as? String else { continue }
            rows.append(["key": "site:\(host)", "kind": "site", "identity": null, "host": host, "name": place["name"] as? String ?? host, "icon_url": null,
                         "category": place["category"] ?? null, "catalog_category": FormattingCatalog.entry(host: host, path: nil)?.category.rawValue ?? null,
                         "rule_id": place["id"] ?? null])
        }
        return rows.sorted { ($0["name"] as? String ?? "").localizedCaseInsensitiveCompare($1["name"] as? String ?? "") == .orderedAscending }
    }
    /// Where an app is installed, by bundle ID; nil when it isn't on this Mac. Tests replace it.
    var applicationURL: (String) -> URL? = { bundleID in
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID), !url.path.contains("/.Trash/") else { return nil }
        return url
    }
    private func iconURL(_ bundleID: String) -> String? { applicationIcon?(bundleID).flatMap(LocalAssetRegistry.url(for:))?.absoluteString }
    /// The app's name as Finder shows it, without the bidirectional marks some bundles put around it.
    static func applicationName(at url: URL) -> String {
        var name = FileManager.default.displayName(atPath: url.path)
        if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
        let visible = cleaned(String(String.UnicodeScalarView(name.unicodeScalars.filter { $0.properties.generalCategory != .format })))
        return visible.isEmpty ? url.deletingPathExtension().lastPathComponent : visible
    }
    func resolvedFormattingStyle(appBundleID: String?, websiteHost: String? = nil, websitePath: String? = nil) -> String {
        FormattingRules.resolve(formattingRules, appBundleID: appBundleID, websiteHost: websiteHost, websitePath: websitePath)?.style ?? "formal"
    }
    func resolvedFormatting(appBundleID: String?, websiteHost: String? = nil, websitePath: String? = nil) -> (useAI: Bool, prompt: String) {
        guard let resolved = FormattingRules.resolve(formattingRules, appBundleID: appBundleID, websiteHost: websiteHost, websitePath: websitePath),
              resolved.mode == "ai" else { return (false, "") }
        return (true, FormattingRules.prompt(for: resolved))
    }
    /// The same place's look for the on-device cleanup, which writes its own shorter instructions (OnDeviceCleanupPrompt).
    func resolvedCleanupLook(appBundleID: String?, websiteHost: String? = nil, websitePath: String? = nil) -> CleanupLook? {
        guard let resolved = FormattingRules.resolve(formattingRules, appBundleID: appBundleID, websiteHost: websiteHost, websitePath: websitePath),
              resolved.mode == "ai" else { return nil }
        return CleanupLook(style: resolved.style, category: resolved.category, markdown: resolved.markdown, custom: resolved.customPrompt)
    }
    /// What the next recording opens. Reading it touches no audio device: it runs at the key press.
    var microphoneSelection: MicrophoneSelection { MicrophoneSelection.from(settings: settings) }
    private static func validateHotkeySlot(_ slot: String) throws {
        guard NativeHotkeySlot(rawValue: slot) != nil else { throw LocalCommandError(message: "Invalid shortcut slot") }
    }
    private static func validHotkey(_ value: Any?) throws -> Any {
        if value == nil || value is NSNull { return NSNull() }
        guard let binding = value as? [String: Any], let code = binding["primary_keycode"] as? Int, (0...65_535).contains(code),
              binding["primary_is_modifier"] is Bool, let flags = binding["required_flags"] as? Int, flags >= 0,
              let activation = binding["activation"] as? String, ["press", "hold", "double_tap_hold", "double_tap_toggle"].contains(activation) else { throw LocalCommandError(message: "Invalid shortcut binding") }
        return binding
    }
    private static func sameHotkey(_ lhs: Any?, _ rhs: Any?) -> Bool {
        guard let left = lhs as? [String: Any], let right = rhs as? [String: Any] else { return false }
        return left["primary_keycode"] as? Int == right["primary_keycode"] as? Int && left["primary_is_modifier"] as? Bool == right["primary_is_modifier"] as? Bool && left["required_flags"] as? Int == right["required_flags"] as? Int && (left["required_device_flags"] as? Int ?? 0) == (right["required_device_flags"] as? Int ?? 0)
    }
}
