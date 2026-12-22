import Foundation
import XCTest
@testable import Sayzen

private enum LoginUpdateFixtureError: Error { case denied }

/// The engine commands the main window relies on: what they accept, what they refuse, and that a failed save changes nothing.
@MainActor final class AppBackendTests: XCTestCase {
    private func fixture() -> (AppModel, AppBackend, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-contract-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        return (model, AppBackend(model: model, migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent-wispr/flow.sqlite"))), directory)
    }
    private func object(_ backend: AppBackend, _ command: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let value = try await backend.invoke(command, args)
        return try XCTUnwrap(value as? [String: Any], command)
    }
    private func rows(_ backend: AppBackend, _ command: String, _ args: [String: Any] = [:]) async throws -> [[String: Any]] {
        let value = try await backend.invoke(command, args)
        return try XCTUnwrap(value as? [[String: Any]], command)
    }
    private func reject(_ backend: AppBackend, _ command: String, _ args: [String: Any], code: String) async {
        do { _ = try await backend.invoke(command, args); XCTFail("Expected \(code) from \(command)") }
        catch let error as LocalCommandError { XCTAssertEqual(error.code, code) }
        catch { XCTFail("Unexpected error: \(error)") }
    }
    /// A backend over saved state written by an older Sayzen.
    private func backend(savedState: [String: Any], in directory: URL) throws -> AppBackend {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: savedState).write(to: directory.appendingPathComponent("frontend-state.json"))
        return AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false))
    }

    // MARK: Commands, Dictionary, snippets, formatting

    func testCommandPresetsCreateEditSelectDeleteAndPersist() async throws {
        let (model, backend, directory) = fixture()
        let created = try await object(backend, "save_command_preset", ["title": "  Reply   politely ", "prompt": "Draft a polite reply."])
        let row = try XCTUnwrap((created["presets"] as? [[String: Any]])?.last), id = try XCTUnwrap(row["id"] as? String)
        XCTAssertEqual(row["title"] as? String, "Reply politely")
        await reject(backend, "save_command_preset", ["title": "reply POLITELY", "prompt": "Other"], code: "conflict")
        await reject(backend, "save_command_preset", ["title": "", "prompt": "Other"], code: "invalid")
        _ = try await object(backend, "save_command_preset", ["id": id, "title": "Reply politely", "prompt": "Draft a short, polite reply."])
        _ = try await object(backend, "set_active_command_preset", ["id": id])
        XCTAssertEqual(model.selectedCommandID?.uuidString, id)
        let presets = try await object(AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false)), "get_command_presets")
        XCTAssertEqual((presets["presets"] as? [[String: Any]])?.last?["prompt"] as? String, "Draft a short, polite reply.")
        _ = try await object(backend, "delete_command_preset", ["id": id])
        XCTAssertNil(model.selectedCommandID)
        await reject(backend, "set_active_command_preset", ["id": id], code: "missing")
    }

    func testDictionaryMergesAliasesRejectsAmbiguityAndPersistsCanonicalID() async throws {
        let (_, backend, directory) = fixture()
        let created = try await object(backend, "save_dictionary_term", ["word": "  Sayzen  ", "misspellings": ["say zen", "SAY   ZEN", "sayzin", "Sayzen"]])
        let term = try XCTUnwrap(created["term"] as? [String: Any]), id = try XCTUnwrap(term["id"] as? String)
        XCTAssertEqual(term["misspellings"] as? [String], ["say zen", "sayzin"])
        let repeated = try await object(backend, "save_dictionary_term", ["word": "SAYZEN", "misspellings": ["say zen"]])
        XCTAssertEqual(repeated["outcome"] as? String, "unchanged")
        let merged = try await object(backend, "save_dictionary_term", ["word": "sayzen", "misspellings": ["seizen"]])
        XCTAssertEqual((merged["term"] as? [String: Any])?["id"] as? String, id)
        await reject(backend, "save_dictionary_term", ["word": "Other", "misspellings": ["sayzin"]], code: "conflict")
        await reject(backend, "update_dictionary_term", ["id": "missing", "word": "Other", "misspellings": []], code: "missing")
        _ = try await backend.invoke("save_dictionary_term", ["word": "WhisperKit", "misspellings": []])
        let relaunched = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        let saved = try await rows(AppBackend(model: relaunched), "get_dictionary")
        XCTAssertEqual(saved.first?["id"] as? String, id)
        XCTAssertEqual(saved.first?["misspellings"] as? [String], ["say zen", "sayzin", "seizen"])
        // A word with no other spelling still corrects its case after a relaunch.
        XCTAssertEqual(TextRules.apply("SAYZEN, say zen and whisperkit", vocabulary: relaunched.vocabulary, snippets: []), "Sayzen, Sayzen and WhisperKit")
    }

    func testSnippetValidationAndRollbackOnFailedPersistence() async throws {
        let (model, backend, directory) = fixture()
        _ = try await backend.invoke("add_snippet", ["trigger": "  my   signature ", "content": " Best,\nEge "])
        let snippets = try await rows(backend, "get_snippets")
        XCTAssertEqual(snippets.first?["trigger"] as? String, "my signature")
        await reject(backend, "add_snippet", ["trigger": "MY SIGNATURE", "content": "different"], code: "conflict")
        await reject(backend, "edit_snippet", ["id": UUID().uuidString, "trigger": "other", "content": "text"], code: "missing")
        let state = directory.appendingPathComponent("frontend-state.json")
        try FileManager.default.removeItem(at: state)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        do { _ = try await backend.invoke("add_snippet", ["trigger": "other", "content": "text"]); XCTFail("Expected write failure") } catch { }
        XCTAssertEqual(model.snippets.count, 1)
    }

    func testFormattingRulesRefuseDuplicatesOversizedPromptsAndBuiltInDeletion() async throws {
        let (_, backend, _) = fixture()
        let target: [String: Any] = ["kind": "app", "identity": ["platform": "macos", "kind": "bundle_id", "value": "com.sayzen.fixture"], "label": "Fixture"]
        var draft: [String: Any] = ["name": "Fixture", "target": target, "category": NSNull(), "custom": true, "mode": "raw", "style": "casual", "custom_prompt": "", "enabled": true]
        _ = try await backend.invoke("add_formatting_rule", ["draft": draft])
        XCTAssertFalse(backend.resolvedFormatting(appBundleID: "com.sayzen.fixture").useAI)
        await reject(backend, "add_formatting_rule", ["draft": draft], code: "conflict")
        let rules = try await rows(backend, "get_formatting_rules")
        let id = try XCTUnwrap(rules.first { $0["name"] as? String == "Fixture" }?["id"])
        draft["mode"] = "ai"; draft["custom_prompt"] = String(repeating: "😀", count: 501)
        await reject(backend, "edit_formatting_rule", ["id": id, "draft": draft], code: "invalid")
        await reject(backend, "delete_formatting_rule", ["id": FormattingRules.categoryID(.email)], code: "built_in")
        await reject(backend, "delete_formatting_rule", ["id": FormattingRules.everywhereID], code: "built_in")
    }

    // MARK: History

    func testHistoryGroupsSessionsCarriesContextAndToolCallsAndSearches() async throws {
        let (model, backend, _) = fixture()
        let group = UUID()
        var first = HistoryEntry(mode: .assistant, text: "First question", answer: "First answer", duration: 3)
        first.sessionID = group; first.selectedTextContext = "Selected fixture text"
        first.toolEntries = [.init(id: "tool-1", name: "mcp_tool", arguments: "{\"query\":\"fixture\"}", result: "{\"found\":1}", status: "completed",
                                   serverID: "fixture", serverName: "Fixture", toolName: "search", title: "Search fixture", durationMs: 125.5)]
        var second = HistoryEntry(mode: .assistant, text: "Follow-up", answer: "Unique response", duration: 2)
        second.date = first.date.addingTimeInterval(60); second.sessionID = group
        model.history = [second, first, HistoryEntry(mode: .dictation, text: "Other recording", answer: "", duration: 2)]
        let page = try await object(backend, "get_history", ["page": 1, "limit": 1])
        XCTAssertEqual((page["sessions"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((page["pagination"] as? [String: Any])?["total"] as? Int, 2)
        let detail = try await object(backend, "get_session_detail", ["sessionId": group.uuidString])
        let entries = try XCTUnwrap(detail["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.filter { $0["role"] as? String == "user" }.count, 2)
        XCTAssertEqual((entries.first?["context"] as? [String: Any])?["selectedText"] as? String, "Selected fixture text")
        let tool = try XCTUnwrap(entries.first { $0["role"] as? String == "tool" })
        let call = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(tool["raw_content"] as? String).utf8)) as? [String: Any])
        XCTAssertEqual(((call["payload"] as? [String: Any])?["structuredContent"] as? [String: Any])?["found"] as? Int, 1)
        let found = try await rows(backend, "search_transcripts", ["query": "unique response", "limit": 15])
        XCTAssertEqual((found.first?["session"] as? [String: Any])?["id"] as? String, group.uuidString)
    }

    /// History's three kinds: dictation, Commands and Assistant conversations, each with its own filter.
    func testConversationsAreTheirOwnKindAndKeepEachTurnsRecording() async throws {
        let (model, backend, _) = fixture()
        model.history = [HistoryEntry(mode: .dictation, text: "Notes for Monday", answer: "", duration: 2),
                         HistoryEntry(mode: .assistant, text: "What time is it?", answer: "Noon.", duration: 1)]
        let talk = UUID()
        model.appendConversationTurn(conversation: talk, said: "Fix the island in Sayzen.", reply: "Started it.", audio: [Float](repeating: 0.1, count: 16_000), tools: [])
        model.appendConversationTurn(conversation: talk, said: "That's all.", reply: "Bye.", audio: [Float](repeating: 0.1, count: 8_000), tools: [])
        func page(_ kind: String?) async throws -> [[String: Any]] {
            var args: [String: Any] = ["page": 1, "limit": 50]; if let kind { args["kind"] = kind }
            let value = try await object(backend, "get_history", args)
            return try XCTUnwrap(value["sessions"] as? [[String: Any]])
        }
        let all = try await page(nil), assistant = try await page("assistant"), dictation = try await page("dictation")
        XCTAssertEqual(all.count, 3); XCTAssertEqual(dictation.count, 1)
        XCTAssertEqual(assistant.count, 1, "both turns are one conversation")
        let said = (assistant.first?["entries"] as? [[String: Any]] ?? []).filter { $0["role"] as? String == "user" }
        XCTAssertEqual(said.compactMap { $0["audio_path"] as? String }.count, 2, "each thing said keeps its own recording")
        do { _ = try await page("everything"); XCTFail("an unknown kind is refused") } catch {}
        let found = try await backend.invoke("search_transcripts", ["query": "island", "kind": "assistant"])
        XCTAssertEqual((found as? [[String: Any]])?.count, 1)
    }

    // MARK: Settings

    func testOldActionShortcutsAreRetiredWithoutChangingCustomVoiceBindings() async throws {
        let (_, _, folder) = fixture()
        let key = ["primary_keycode": 13, "required_flags": 262144, "primary_is_modifier": false, "activation": "hold"] as [String: Any]
        let backend = try backend(savedState: ["schemaVersion": 2, "settings": [
            "hotkeys": ["command": key, "annotate": key, "paste_last": key, "enter_to_paste": false, "persistent": NSNull()]
        ]], in: folder)
        let settings = try XCTUnwrap(backend.settings["hotkeys"] as? [String: Any])
        XCTAssertEqual(settings["command"] as? NSDictionary, key as NSDictionary)
        XCTAssertTrue(settings["persistent"] is NSNull)
        XCTAssertEqual(settings["enter_to_paste"] as? Bool, false)
        for slot in ["annotate", "paste_last"] {
            XCTAssertNil(settings[slot])
            await reject(backend, "update_settings_intent", ["intent": ["type": "set_hotkey", "slot": slot, "binding": key]], code: "invalid")
        }
    }

    func testSettingsIntentsPersistAndStaleReassignmentDoesNotClearNewBinding() async throws {
        let (model, backend, _) = fixture()
        func binding(_ key: Int) -> [String: Any] { ["primary_keycode": key, "primary_is_modifier": false, "required_flags": 262144, "required_device_flags": 0, "activation": "press"] }
        func intent(_ value: [String: Any]) async throws { _ = try await backend.invoke("update_settings_intent", ["intent": value]) }
        try await intent(["type": "set_selected_languages", "languages": ["any"]])
        try await intent(["type": "set_hotkey", "slot": "push_to_talk", "binding": binding(0)])
        try await intent(["type": "set_hotkey", "slot": "push_to_talk", "binding": binding(1)])
        try await intent(["type": "reassign_hotkey", "from": "push_to_talk", "to": "command", "binding": binding(0), "from_binding": binding(0)])
        let settings = try await object(backend, "get_settings"), hotkeys = try XCTUnwrap(settings["hotkeys"] as? [String: Any])
        XCTAssertEqual((hotkeys["push_to_talk"] as? [String: Any])?["primary_keycode"] as? Int, 1)
        XCTAssertEqual((hotkeys["command"] as? [String: Any])?["primary_keycode"] as? Int, 0)
        XCTAssertEqual(settings["selected_languages"] as? [String], ["any"])
        XCTAssertEqual(model.preferences.language, "auto")
        try await intent(["type": "set_selected_languages", "languages": ["en"]])
        XCTAssertEqual(model.preferences.language, "en")
        for rejected: [String] in [["tr"], ["en", "any"], [], ["de"]] {
            do { try await intent(["type": "set_selected_languages", "languages": rejected]); XCTFail("\(rejected) was accepted") } catch {}
        }
        do { try await intent(["type": "set_ui_language", "language": "tr"]); XCTFail("Turkish interface was accepted") } catch {}
        try await intent(["type": "set_boolean_preference", "key": "save_history", "enabled": false])
        XCTAssertFalse(model.preferences.keepHistory)
        XCTAssertEqual(AppBackend(model: model).settings["save_history"] as? Bool, false)
        await reject(backend, "update_settings_intent", ["intent": ["type": "select_static_microphone", "reference": "missing-device", "name": "Missing"]], code: "missing")
        await reject(backend, "update_settings_intent", ["intent": ["type": "set_boolean_preference", "key": "api_key", "enabled": true]], code: "invalid")
        await reject(backend, "sayzen_delete_whisper_model", ["model": "../escape"], code: "invalid")
    }

    func testOnboardingStartsOnAFirstLaunchUntilCompleted() async throws {
        let (_, backend, directory) = fixture()
        func onboarded(_ backend: AppBackend) async throws -> Bool? { try await object(backend, "get_profile")["has_completed_onboarding"] as? Bool }
        let first = try await onboarded(backend)
        XCTAssertEqual(first, false, "a new install shows onboarding")
        let resumed = try await onboarded(AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false)))
        XCTAssertEqual(resumed, false, "quitting midway shows it again")
        _ = try await backend.invoke("complete_onboarding", [:])
        let completed = try await onboarded(AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false)))
        XCTAssertEqual(completed, true)
    }

    /// State saved by an older Sayzen: unchanged Right ⌥ Commands move to Right ⌘, the automatic microphone becomes the
    /// system input, and it counts as onboarded. Choices the person made stay.
    func testOlderSavedStateMigratesButKeepsChosenSettings() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-older-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let former = AppBackend.formerCommandDefaults
        let moved = try backend(savedState: ["schemaVersion": 2, "settings": [
            "hotkeys": ["command": former["command"]!, "persistent_command": former["persistent_command"]!],
            "microphone_mode": "auto", "preferred_microphone_reference": NSNull(), "auto_detect_include_bluetooth": true]], in: directory)
        let hotkeys = try XCTUnwrap(moved.settings["hotkeys"] as? [String: Any])
        XCTAssertEqual(hotkeys["command"] as? NSDictionary, AppBackend.commandHold as NSDictionary)
        XCTAssertEqual(hotkeys["persistent_command"] as? NSDictionary, AppBackend.commandHandsFree as NSDictionary)
        XCTAssertEqual(moved.microphoneSelection, .system)
        XCTAssertNil(moved.settings["auto_detect_include_bluetooth"])
        let profile = try await object(moved, "get_profile")
        XCTAssertEqual(profile["has_completed_onboarding"] as? Bool, true)

        let custom: [String: Any] = ["primary_keycode": 62, "primary_is_modifier": true, "required_flags": 0, "required_device_flags": 0, "activation": "hold"]
        let kept = try backend(savedState: ["schemaVersion": 2, "settings": ["hotkeys": ["command": custom], "microphone_mode": "static",
            "preferred_microphone_reference": "BuiltInMicrophoneDevice", "preferred_microphone_name": "MacBook Pro Microphone"]], in: directory)
        XCTAssertEqual((kept.settings["hotkeys"] as? [String: Any])?["command"] as? NSDictionary, custom as NSDictionary)
        XCTAssertEqual(kept.microphoneSelection, .device(uid: "BuiltInMicrophoneDevice"))
        // Choosing the system input again forgets the picked microphone.
        _ = try await kept.invoke("update_settings_intent", ["intent": ["type": "select_system_microphone"]])
        XCTAssertEqual(kept.microphoneSelection, .system)
        XCTAssertTrue(kept.settings["preferred_microphone_reference"] is NSNull)
    }

    func testStopOnlyCancelsTheOwnedConversation() async throws {
        let (model, backend, _) = fixture()
        model.phase = .thinking; model.mode = .assistant
        let stale = try await backend.invoke("stop_command_run", ["sessionId": UUID().uuidString])
        XCTAssertEqual(stale as? Bool, false)
        XCTAssertEqual(model.phase, .thinking)
        let current = try await backend.invoke("stop_command_run", ["sessionId": model.currentConversationID])
        XCTAssertEqual(current as? Bool, true)
        XCTAssertEqual(model.phase, .idle)
    }

    // MARK: Providers

    func testProviderSettingsPersistWithoutEverStoringAKey() async throws {
        let (model, backend, directory) = fixture()
        _ = try await backend.invoke("sayzen_save_provider_settings", ["settings": ["anthropic_model": "claude-fixture"]])
        model.availableModels = ["prior-provider-model"]; model.hasAPIKey = true
        let switched = try await object(backend, "sayzen_save_provider_settings", ["settings": ["llm_provider": "openai", "openai_model": "gpt-fixture", "apiKey": "must-not-be-persisted"]])
        XCTAssertEqual(model.selectedProvider, .openAI)
        XCTAssertEqual(switched["has_api_key"] as? Bool, false)
        XCTAssertEqual(switched["available_models"] as? [String], [], "the previous provider's models don't carry over")
        let reloaded = AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false))
        let persisted = try await object(reloaded, "sayzen_get_provider_settings")
        XCTAssertEqual(persisted["openai_model"] as? String, "gpt-fixture")
        XCTAssertEqual(persisted["anthropic_model"] as? String, "claude-fixture")
        XCTAssertFalse(String(decoding: try JSONSerialization.data(withJSONObject: persisted), as: UTF8.self).contains("must-not-be-persisted"))
        for file in ["frontend-state.json", "settings.json"] {
            let contents = String(decoding: try Data(contentsOf: directory.appendingPathComponent(file)), as: UTF8.self)
            XCTAssertFalse(contents.contains("must-not-be-persisted") || contents.contains("apiKey"), file)
        }
    }

    func testProviderValidationRejectsUnknownProvidersAndInvalidModelsBeforeMutation() async throws {
        let (model, backend, directory) = fixture()
        for value: [String: Any] in [["llm_provider": "unknown"], ["llm_provider": 4]] {
            await reject(backend, "sayzen_save_provider_settings", ["settings": value], code: "invalid_provider")
        }
        for value: [String: Any] in [["llm_provider": "openai", "openai_model": ""], ["anthropic_model": "bad\nmodel"], ["anthropic_model": String(repeating: "a", count: 257)]] {
            await reject(backend, "sayzen_save_provider_settings", ["settings": value], code: "invalid_model")
        }
        for command in ["sayzen_save_key", "sayzen_remove_key", "sayzen_refresh_models"] {
            await reject(backend, command, ["provider": "unknown", "apiKey": "fixture-never-stored"], code: "invalid_provider")
        }
        await reject(backend, "sayzen_save_key", ["provider": "openai", "apiKey": "  "], code: "invalid")
        XCTAssertEqual(model.selectedProvider, .anthropic)
        XCTAssertNil(model.preferences.openAIModel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("frontend-state.json").path))
    }

    func testWindowAccessRequiresItsOwnOptInAndCannotEnableDisplaySharing() async throws {
        for screenAllowed in [false, true] {
            let (model, backend, directory) = fixture()
            defer { model.shutdown() }
            XCTAssertEqual(backend.settings["computer_enabled"] as? Bool, false)
            XCTAssertFalse(model.commandsSeeScreen)
            let screenshot = ["intent": ["type": "set_boolean_preference", "key": "commands_see_screen", "enabled": true]] as [String: Any]
            await reject(backend, "update_settings_intent", ["intent": ["type": "set_boolean_preference", "key": "computer_enabled", "enabled": true]], code: "invalid")
            _ = try await backend.invoke("update_settings_intent", screenshot)
            XCTAssertTrue(model.commandsSeeScreen)
            try backend.setComputerEnabled(true, screenAllowed: screenAllowed)
            XCTAssertFalse(model.commandsSeeScreen)
            XCTAssertEqual(backend.settings["commands_see_screen"] as? Bool, screenAllowed)
            await reject(backend, "update_settings_intent", screenshot, code: "invalid")
            let restored = AppModel(storageDirectory: directory, enableSystemIntegration: false)
            defer { restored.shutdown() }
            let reopened = AppBackend(model: restored)
            XCTAssertTrue(reopened.settings["computer_enabled"] as? Bool == true)
            XCTAssertFalse(restored.commandsSeeScreen)
            try reopened.setComputerEnabled(false, screenAllowed: true)
            XCTAssertEqual(restored.commandsSeeScreen, screenAllowed)
        }
    }

    func testFailedComputerOptInPreservesTheOldSettingsAndScreenPolicy() async throws {
        let (model, backend, directory) = fixture()
        defer { model.shutdown() }
        _ = try await backend.invoke("update_settings_intent", ["intent": ["type": "set_boolean_preference", "key": "commands_see_screen", "enabled": true]])
        let state = directory.appendingPathComponent("settings.json")
        try FileManager.default.removeItem(at: state)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        var committed = false
        backend.onSettingsChanged = { _ in committed = true }
        XCTAssertThrowsError(try backend.setComputerEnabled(true, screenAllowed: false))
        XCTAssertFalse(committed)
        XCTAssertEqual(backend.settings["computer_enabled"] as? Bool, false)
        XCTAssertEqual(backend.settings["commands_see_screen"] as? Bool, true)
        XCTAssertTrue(model.commandsSeeScreen)
    }

    // MARK: Failed saves

    func testOwnSettingsWriteFailureRestoresFrontendProviderDictionaryAndLoginState() async throws {
        let (model, backend, directory) = fixture()
        _ = try await backend.invoke("sayzen_save_provider_settings", ["settings": ["anthropic_model": "claude-persisted"]])
        let state = directory.appendingPathComponent("settings.json"), frontend = directory.appendingPathComponent("frontend-state.json")
        let previousFrontend = try Data(contentsOf: frontend)
        try FileManager.default.removeItem(at: state)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        var loginUpdates: [Bool] = [], committedChanges = 0
        model.loginItemUpdater = { loginUpdates.append($0) }
        backend.onSettingsChanged = { _ in committedChanges += 1 }
        await reject(backend, "update_settings_intent", ["intent": ["type": "set_boolean_preference", "key": "launch_at_login", "enabled": true]], code: "settings_write")
        XCTAssertEqual(loginUpdates, [true, false])
        XCTAssertFalse(model.preferences.launchAtLogin)
        await reject(backend, "sayzen_save_provider_settings", ["settings": ["llm_provider": "openai", "openai_model": "must-not-stick"]], code: "settings_write")
        XCTAssertEqual(model.selectedProvider, .anthropic)
        await reject(backend, "save_dictionary_term", ["word": "Sayzen", "misspellings": ["say zin"]], code: "settings_write")
        XCTAssertTrue(backend.dictionary.isEmpty)
        XCTAssertTrue(model.vocabulary.isEmpty)
        XCTAssertEqual(committedChanges, 0)
        XCTAssertEqual(try Data(contentsOf: frontend), previousFrontend)
    }

    func testLoginItemFailureRejectsWithoutPersistingRetryCommitsAndMacOSWins() async throws {
        let (model, backend, directory) = fixture()
        _ = try await backend.invoke("sayzen_save_provider_settings", ["settings": ["anthropic_model": "claude-persisted"]])
        let state = directory.appendingPathComponent("settings.json"), previousState = try Data(contentsOf: state)
        var updates: [Bool] = []
        model.loginItemUpdater = { enabled in updates.append(enabled); if enabled { throw LoginUpdateFixtureError.denied } }
        let args: [String: Any] = ["intent": ["type": "set_boolean_preference", "key": "launch_at_login", "enabled": true]]
        await reject(backend, "update_settings_intent", args, code: "login_item")
        XCTAssertEqual(updates, [true, false])
        XCTAssertFalse(model.preferences.launchAtLogin)
        XCTAssertEqual(try Data(contentsOf: state), previousState)
        var system: Bool? = nil
        model.loginItemUpdater = { updates.append($0); system = $0 }
        model.loginItemStatus = { system }
        _ = try await backend.invoke("update_settings_intent", args)
        XCTAssertTrue(AppModel(storageDirectory: directory, enableSystemIntegration: false).preferences.launchAtLogin)
        // Turned off in System Settings › Login Items: the switch follows, and Sayzen registers nothing.
        system = false
        let settings = try await object(backend, "get_settings")
        XCTAssertEqual(settings["launch_at_login"] as? Bool, false)
        XCTAssertFalse(model.preferences.launchAtLogin)
        XCTAssertEqual(updates, [true, false, true])
    }

    func testCheckedSavePreservesCorruptSettingsAndCorruptFrontendState() async throws {
        let (_, backend, directory) = fixture()
        _ = try await backend.invoke("sayzen_save_provider_settings", ["settings": ["anthropic_model": "claude-persisted"]])
        let state = directory.appendingPathComponent("settings.json"), frontend = directory.appendingPathComponent("frontend-state.json")
        let previousState = try Data(contentsOf: state), previousFrontend = try Data(contentsOf: frontend), corrupt = Data("{preserve corrupt bytes".utf8)
        try corrupt.write(to: state)
        let brokenModel = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        await reject(AppBackend(model: brokenModel), "sayzen_save_provider_settings", ["settings": ["anthropic_model": "must-not-stick"]], code: "corrupt_settings")
        brokenModel.save()
        XCTAssertEqual(try Data(contentsOf: state), corrupt)
        XCTAssertEqual(try Data(contentsOf: frontend), previousFrontend)
        try previousState.write(to: state)
        try corrupt.write(to: frontend)
        let healthyModel = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        await reject(AppBackend(model: healthyModel), "add_snippet", ["trigger": "fixture", "content": "text"], code: "corrupt_state")
        XCTAssertTrue(healthyModel.snippets.isEmpty)
        XCTAssertEqual(try Data(contentsOf: frontend), corrupt)
    }

    func testRejectedFirstSaveRemovesNewFrontendFile() async throws {
        let (model, backend, directory) = fixture()
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("settings.json"), withIntermediateDirectories: false)
        await reject(backend, "save_dictionary_term", ["word": "Sayzen", "misspellings": ["say zin"]], code: "settings_write")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("frontend-state.json").path))
        XCTAssertTrue(model.vocabulary.isEmpty)
    }
}
