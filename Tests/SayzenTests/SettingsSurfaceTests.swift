import XCTest
@testable import Sayzen

final class SettingsSurfaceTests: XCTestCase {
    @MainActor func testSettingsChangesRequireTheActualMainSurface() throws {
        let root = FileManager.default.temporaryDirectory
        let assets = LocalAssetRegistry()
        let main = WebSurface(label: "main", page: "app/index.html", root: root, assets: assets, loadNow: false)
        XCTAssertNoThrow(try WebCoordinator.validateSettingsCommand("update_settings_intent", surface: main, main: main))
        for label in ["command", "overlay", "toast", "main"] {
            let other = WebSurface(label: label, page: "app/index.html", root: root, assets: assets, loadNow: false)
            XCTAssertThrowsError(try WebCoordinator.validateSettingsCommand("update_settings_intent", surface: other, main: main)) { error in
                XCTAssertEqual((error as? LocalCommandError)?.code, "forbidden")
            }
            XCTAssertNoThrow(try WebCoordinator.validateSettingsCommand("get_settings", surface: other, main: main))
        }
    }

    /// Keys, providers, History, the Dictionary and the agents' settings change only from the main window too, and
    /// nothing the pill or the island sends is caught by that rule.
    @MainActor func testOnlyTheMainWindowChangesWhatThePersonSet() throws {
        let root = FileManager.default.temporaryDirectory
        let assets = LocalAssetRegistry()
        let main = WebSurface(label: "main", page: "app/index.html", root: root, assets: assets, loadNow: false)
        let island = WebSurface(label: "command-modal", page: "app/island.html", root: root, assets: assets, loadNow: false)
        for name in ["sayzen_save_key", "sayzen_remove_key", "sayzen_save_provider_settings", "sayzen_delete_whisper_model", "delete_all_history",
                     "delete_dictionary_term", "add_snippet", "set_active_command_preset", "edit_formatting_rule", "update_agent_config",
                     "connect_agent", "install_agent", "sign_in_agent", "set_agent_task_run", "reset_onboarding", "app_restart",
                     "get_history", "get_session_detail", "search_transcripts", "get_audio_data", "get_dynamic_tag_previews",
                     "reply_agent_task_from_history", "open_mcp_server_folder", "sayzen_ask_typed", "set_command_modal_highlighted_text",
                     "get_licence_notice", "computer_status", "computer_set_enabled", "computer_try"] {
            XCTAssertNoThrow(try WebCoordinator.validateSettingsCommand(name, surface: main, main: main), name)
            XCTAssertThrowsError(try WebCoordinator.validateSettingsCommand(name, surface: island, main: main), name) { error in
                XCTAssertEqual((error as? LocalCommandError)?.code, "forbidden")
            }
        }
        // Every command a page in web/src/overlay sends.
        let overlayCommands = ["annotate_back", "annotate_copy", "annotate_discard", "annotate_open_note", "annotate_pen", "annotate_prepare",
            "annotate_remove_frame", "annotate_save_note", "annotate_send", "annotate_stop", "assistant_task_stop", "close_command_modal",
            "command_island_left", "conversation_close", "conversation_end", "get_settings", "island_glass", "island_marker",
            "island_notice_ended", "island_notice_ready", "mark_command_modal_webview_ready", "mark_overlay_webview_ready", "meeting_dismiss",
            "meeting_open_note", "meeting_respond", "meeting_retry", "meeting_stop", "open_agent_task", "open_external", "open_home",
            "paste_command_offer", "resize_command_modal", "respond_agent_permission", "respond_mcp_tool_approval", "reveal_in_finder",
            "set_island_confirmation", "stop_agent_task", "voice_glass", "computer_stop", "computer_practice_close", "computer_practice_start"]
        XCTAssertTrue(WebCoordinator.mainWindowCommands.isDisjoint(with: overlayCommands))
    }
}
