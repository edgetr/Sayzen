//! The Library's commands end to end: the Mac's shapes, validation, persistence across a reopen, and events.

use super::history::{encode_wav, HistoryEntry, VoiceMode};
use super::projects::Found;
use super::WisprFlowRows;
use crate::engine::tests::{engine, FakePlatform};
use crate::engine::{Engine, Surface};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;

async fn call(engine: &Arc<Engine>, command: &str, args: Value) -> Value {
    engine.invoke(command, args, Surface::Main).await.unwrap_or_else(|e| panic!("{command} failed: {}", e.message))
}

async fn fail(engine: &Arc<Engine>, command: &str, args: Value) -> crate::engine::error::CommandError {
    engine.invoke(command, args, Surface::Main).await.expect_err(command)
}

fn events(platform: &FakePlatform, name: &str) -> usize {
    platform.events.lock().unwrap().iter().filter(|(_, event, _)| event == name).count()
}

fn reopen(platform: &Arc<FakePlatform>, dir: &PathBuf) -> Arc<Engine> { Engine::new(platform.clone(), dir.clone()) }

fn dictation(text: &str, app: &str, session: Option<&str>) -> HistoryEntry {
    let mut entry = HistoryEntry::new(VoiceMode::Dictation, text, "", 2.0);
    entry.source_name = Some(app.into());
    entry.source_app = Some(format!("{}.exe", app.to_lowercase()));
    entry.session_id = session.map(str::to_owned);
    entry
}

#[tokio::test]
async fn history_lists_pages_details_and_searches_sessions() {
    let (platform, engine, dir) = engine();
    let wav = encode_wav(&vec![0.1; 1600], 16_000);
    engine.library.append_history(&engine, dictation("hello there", "Slack", None), Some(&wav)).unwrap();
    let mut question = HistoryEntry::new(VoiceMode::Assistant, "what time is it", "It's noon.", 1.0);
    question.tool_entries = Some(vec![super::history::StoredToolEntry { id: "t1".into(), name: "mcp__web__search".into(), arguments: "{\"q\":1}".into(),
        result: "found".into(), status: "completed".into(), ..Default::default() }]);
    let id = engine.library.append_history(&engine, question, None).unwrap().unwrap();
    assert_eq!(events(&platform, "history-updated"), 2);

    let page = call(&engine, "get_history", json!({"page": 1, "limit": 1})).await;
    assert_eq!(page["pagination"], json!({"has_more": true, "page": 1, "limit": 1, "total": 2}));
    let session = &page["sessions"][0];
    assert_eq!(session["session"]["mode"], "command");
    assert_eq!(session["session"]["id"], id);
    let roles: Vec<&Value> = session["entries"].as_array().unwrap().iter().map(|e| &e["role"]).collect();
    assert_eq!(roles, vec!["user", "tool", "assistant"]);
    let tool: Value = serde_json::from_str(session["entries"][1]["raw_content"].as_str().unwrap()).unwrap();
    assert_eq!((tool["status"].as_str(), tool["arguments"]["q"].as_i64()), (Some("success"), Some(1)));
    assert_eq!(tool["payload"]["content"][0]["text"], "found");

    let dictations = call(&engine, "get_history", json!({"kind": "dictation"})).await;
    let first = &dictations["sessions"][0];
    assert_eq!(first["session"]["app_name"], "Slack");
    assert_eq!(first["session"]["audio_duration_ms"], 2000);
    assert!(first["entries"][0]["role"].is_null());
    assert_eq!(fail(&engine, "get_history", json!({"kind": "music"})).await.message, "Unknown history kind.");
    assert_eq!(call(&engine, "get_history", json!({"page": 9})).await["sessions"], json!([]));

    let detail = call(&engine, "get_session_detail", json!({"sessionId": id.to_lowercase()})).await;
    assert_eq!(detail["session"]["id"], id);
    assert_eq!(fail(&engine, "get_session_detail", json!({"sessionId": "nope"})).await.code, "missing");
    let found = call(&engine, "search_transcripts", json!({"query": "NOON"})).await;
    assert_eq!(found.as_array().unwrap().len(), 1);
    assert_eq!(call(&engine, "search_transcripts", json!({"query": ""})).await.as_array().unwrap().len(), 2);

    // Reopened, History is read back from its sealed file.
    let reopened = reopen(&platform, &dir);
    assert_eq!(call(&reopened, "get_history", json!({})).await["pagination"]["total"], 2);
    assert!(!std::fs::read(dir.join("history.enc")).unwrap().windows(11).any(|w| w == b"hello there"));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn recordings_play_download_and_go_with_their_session() {
    let (platform, engine, dir) = engine();
    let wav = encode_wav(&vec![0.2; 800], 16_000);
    let session = super::new_id();
    engine.library.append_history(&engine, dictation("one", "Code", Some(&session)), Some(&wav)).unwrap();
    let path = call(&engine, "get_history", json!({})).await["sessions"][0]["entries"][0]["audio_path"].as_str().unwrap().to_owned();
    let audio = call(&engine, "get_audio_data", json!({"audioPath": path})).await;
    use base64::Engine as _;
    assert_eq!(base64::engine::general_purpose::STANDARD.decode(audio.as_str().unwrap()).unwrap(), wav);
    assert_eq!(fail(&engine, "get_audio_data", json!({"audioPath": "../credentials.sealed"})).await.code, "missing");

    assert_eq!(call(&engine, "download_audio", json!({"audioPath": path})).await, json!(false));
    *platform.save_to.lock().unwrap() = Some(dir.clone());
    assert_eq!(call(&engine, "download_audio", json!({"audioPath": path})).await, json!(true));
    assert_eq!(std::fs::read(dir.join("Recording.wav")).unwrap(), wav);

    assert_eq!(fail(&engine, "delete_history_session", json!({"sessionId": "x"})).await.message, "Invalid session ID");
    call(&engine, "delete_history_session", json!({"sessionId": session})).await;
    assert!(!dir.join("Recordings").join(&path).exists());
    assert_eq!(call(&engine, "get_history", json!({})).await["pagination"]["total"], 0);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn retention_and_unreadable_history() {
    let (platform, engine, dir) = engine();
    let wav = encode_wav(&vec![0.0; 160], 16_000);
    engine.library.append_history(&engine, dictation("kept words", "Slack", None), Some(&wav)).unwrap();
    call(&engine, "update_settings_intent", json!({"intent": {"type": "set_recording_retention", "days": -1}})).await;
    let entry = &call(&engine, "get_history", json!({})).await["sessions"][0]["entries"][0];
    assert!(entry["audio_path"].is_null());
    assert_eq!(entry["content"], "kept words");
    assert_eq!(std::fs::read_dir(dir.join("Recordings")).unwrap().count(), 0);
    // "Never": new recordings aren't kept at all.
    engine.library.append_history(&engine, dictation("more", "Slack", None), Some(&wav)).unwrap();
    assert_eq!(std::fs::read_dir(dir.join("Recordings")).unwrap().count(), 0);

    std::fs::write(dir.join("history.enc"), b"not sealed").unwrap();
    let reopened = reopen(&platform, &dir);
    assert_eq!(call(&reopened, "get_history", json!({})).await["pagination"]["total"], 0);
    let error = fail(&reopened, "delete_history_session", json!({"sessionId": super::new_id()})).await;
    assert_eq!(error.code, "corrupt_history");
    assert!(reopened.library.append_history(&reopened, dictation("x", "Slack", None), None).is_err());
    assert_eq!(std::fs::read(dir.join("history.enc")).unwrap(), b"not sealed");
    // Delete all may replace it.
    call(&reopened, "delete_all_history", json!({})).await;
    assert_eq!(call(&reopen(&platform, &dir), "get_history", json!({})).await["pagination"]["total"], 0);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_recording_is_heard_again_with_the_dictionary() {
    let (platform, engine, dir) = engine();
    let wav = encode_wav(&vec![0.0; 3200], 16_000);
    let id = engine.library.append_history(&engine, dictation("old words", "Slack", None), Some(&wav)).unwrap().unwrap();
    call(&engine, "save_dictionary_term", json!({"word": "Sayzen", "misspellings": ["say zen"]})).await;
    call(&engine, "update_settings_intent", json!({"intent": {"type": "set_selected_languages", "languages": ["any"]}})).await;
    *platform.heard.lock().unwrap() = "open say zen".into();
    let path = call(&engine, "get_history", json!({})).await["sessions"][0]["entries"][0]["audio_path"].as_str().unwrap().to_owned();
    assert_eq!(fail(&engine, "retranscribe_session", json!({"sessionId": id, "audioPath": "other.enc"})).await.message,
               "The audio does not belong to this session.");
    call(&engine, "retranscribe_session", json!({"sessionId": id, "audioPath": path})).await;
    assert_eq!(platform.transcribed.lock().unwrap().as_slice(), &[(3200, "en".to_owned())]);
    let entry = &call(&engine, "get_history", json!({})).await["sessions"][0]["entries"][0];
    assert_eq!((entry["content"].as_str(), entry["raw_content"].as_str()), (Some("open Sayzen"), Some("open say zen")));
    // A conversation turn heard again routes by the agent's name: a misheard one is put right, as when it was said.
    let mut turn = HistoryEntry::new(VoiceMode::Assistant, "old", "Sent.", 0.0);
    turn.conversation = Some(true);
    let turn = engine.library.append_history(&engine, turn, Some(&wav)).unwrap().unwrap();
    *platform.heard.lock().unwrap() = "ask codecs to fix the tests".into();
    let sessions = call(&engine, "get_history", json!({})).await["sessions"].clone();
    let session = sessions.as_array().unwrap().iter().find(|s| s["entries"][0]["id"].as_str().is_some_and(|i| i.starts_with(&turn))).unwrap().clone();
    let path = session["entries"][0]["audio_path"].as_str().unwrap().to_owned();
    call(&engine, "retranscribe_session", json!({"sessionId": turn, "audioPath": path})).await;
    let saved = engine.library.saved_entries(&engine);
    let heard = saved.iter().find(|e| e.id == turn).unwrap();
    assert_eq!((heard.text.as_str(), heard.raw_text.as_deref(), heard.answer.as_str()), ("ask Codex to fix the tests", Some("ask codecs to fix the tests"), "Sent."));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn insights_follow_history() {
    let (_platform, engine, dir) = engine();
    let mut first = dictation("one two three four", "Slack", None);
    first.raw_text = Some("one two three".into());
    engine.library.append_history(&engine, first, None).unwrap();
    engine.library.append_history(&engine, dictation("five", "Code", None), None).unwrap();
    engine.library.append_history(&engine, HistoryEntry::new(VoiceMode::Assistant, "a question", "", 0.0), None).unwrap();
    let analytics = call(&engine, "get_analytics", json!({})).await;
    assert_eq!(analytics["words_count"], json!({"totals_usage": 7, "dictation": 5, "commands": 2}));
    assert_eq!(analytics["sessions"], json!({"total": 3, "command": 1, "dictation": 2}));
    assert_eq!(analytics["engagement"]["current_day_streak"], 1);
    assert_eq!(analytics["productivity"]["dictations_counted"], 2);
    let daily = call(&engine, "get_analytics_daily", json!({})).await;
    assert_eq!((daily[0]["words"].as_i64(), daily[0]["sessions"].as_i64(), daily[0]["speech_ms"].as_i64()), (Some(7), Some(3), Some(4000)));
    let apps = call(&engine, "get_device_analytics", json!({})).await;
    assert_eq!(apps["apps"].as_array().unwrap().len(), 2);
    assert_eq!(fail(&engine, "get_analytics_rank", json!({})).await.message, "Rankings are not available in Sayzen.");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn dictionary_terms_persist_and_validate() {
    let (platform, engine, dir) = engine();
    let saved = call(&engine, "save_dictionary_term", json!({"word": "Volplane", "misspellings": ["wall plane"]})).await;
    assert_eq!((saved["outcome"].as_str(), saved["added"].as_i64()), (Some("created"), Some(1)));
    let id = saved["term"]["id"].as_str().unwrap().to_owned();
    assert_eq!(fail(&engine, "save_dictionary_term", json!({"word": "  "})).await.message, "Enter a word");
    assert_eq!(fail(&engine, "save_dictionary_term", json!({"word": "Other", "misspellings": ["Volplane"]})).await.code, "conflict");
    let updated = call(&engine, "update_dictionary_term", json!({"id": id, "word": "Volplane", "misspellings": []})).await;
    assert_eq!(updated["term"]["misspellings"], json!([]));
    assert_eq!(fail(&engine, "update_dictionary_term", json!({"id": "x", "word": "a", "misspellings": []})).await.code, "missing");
    let reopened = reopen(&platform, &dir);
    assert_eq!(call(&reopened, "get_dictionary", json!({})).await, json!([{"id": id, "word": "Volplane", "misspellings": []}]));
    call(&reopened, "delete_dictionary_term", json!({"id": id})).await;
    assert_eq!(call(&reopened, "get_dictionary", json!({})).await, json!([]));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn project_names_join_the_dictionary_and_stay_dismissed() {
    let (platform, engine, dir) = engine();
    engine.library.set_project_finder(Arc::new(|| vec![
        Found { name: "Carvis".into(), last_used_ms: 2 }, Found { name: "Glide".into(), last_used_ms: 1 },
    ]));
    call(&engine, "save_dictionary_term", json!({"word": "Sayzen", "misspellings": []})).await;
    assert_eq!(call(&engine, "scan_project_terms", json!({})).await, json!({"added": 2, "total": 2}));
    assert_eq!(events(&platform, "dictionary-updated"), 1);
    let dictionary = call(&engine, "get_dictionary", json!({})).await;
    assert_eq!(dictionary[1]["source"], "projects");
    let carvis = dictionary[1]["id"].as_str().unwrap().to_owned();
    call(&engine, "delete_dictionary_term", json!({"id": carvis})).await;
    assert_eq!(call(&engine, "scan_project_terms", json!({})).await, json!({"added": 0, "total": 1}));

    call(&engine, "update_settings_intent", json!({"intent": {"type": "set_boolean_preference", "key": "dictionary_from_projects", "enabled": false}})).await;
    assert_eq!(call(&engine, "get_dictionary", json!({})).await.as_array().unwrap().len(), 1);
    assert_eq!(fail(&engine, "scan_project_terms", json!({})).await.code, "disabled");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn corrections_are_learned_suggested_and_undone() {
    let (platform, engine, dir) = engine();
    assert!(engine.library.learn_from_edit(&engine, "the wall plane build is ready", "the Volplane build is ready", true));
    let learned = platform.events.lock().unwrap().iter().find(|(_, e, _)| e == "correction-learning:learned").map(|(_, _, p)| p.clone()).unwrap();
    assert_eq!((learned["word"].as_str(), learned["heard"].as_str()), (Some("Volplane"), Some("wall plane")));
    assert_eq!(call(&engine, "get_dictionary", json!({})).await[0]["misspellings"], json!(["wall plane"]));
    assert!(engine.library.undo_learned_correction(&engine, learned["learnedId"].as_str().unwrap()));
    assert_eq!(call(&engine, "get_dictionary", json!({})).await, json!([]));
    // Undone, the same edit doesn't teach it again.
    engine.library.learn_from_edit(&engine, "the wall plane build is ready", "the Volplane build is ready", true);
    assert_eq!(call(&engine, "get_dictionary", json!({})).await, json!([]));

    // A full Dictionary keeps the word as a suggestion.
    for i in 0..100 { call(&engine, "save_dictionary_term", json!({"word": format!("Word{i}"), "misspellings": []})).await; }
    engine.library.learn_from_edit(&engine, "ask carvis now", "ask Kervis now", true);
    let suggestions = call(&engine, "get_correction_suggestions", json!({})).await;
    assert_eq!((suggestions[0]["heardWord"].as_str(), suggestions[0]["correctWord"].as_str()), (Some("carvis"), Some("Kervis")));
    assert!(suggestions[0]["created_at"].as_str().unwrap().ends_with('Z'));
    let candidate = suggestions[0]["candidateId"].as_str().unwrap().to_owned();
    assert_eq!(fail(&engine, "accept_correction_suggestion", json!({"candidateId": candidate})).await.code, "dictionary_full");
    call(&engine, "delete_dictionary_term", json!({"id": call(&engine, "get_dictionary", json!({})).await[0]["id"]})).await;
    let accepted = call(&engine, "accept_correction_suggestion", json!({"candidateId": candidate})).await;
    assert_eq!((accepted["action"].as_str(), accepted["entry"]["word"].as_str()), (Some("created"), Some("Kervis")));
    assert_eq!(fail(&engine, "accept_correction_suggestion", json!({"candidateId": candidate})).await.code, "missing");
    call(&engine, "dismiss_correction_suggestion", json!({"candidateId": "gone"})).await;
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn snippets_persist_and_refuse_duplicates() {
    let (platform, engine, dir) = engine();
    call(&engine, "add_snippet", json!({"trigger": " my  email ", "content": " ege@example.com "})).await;
    assert_eq!(fail(&engine, "add_snippet", json!({"trigger": "My Email", "content": "x"})).await.code, "conflict");
    assert_eq!(fail(&engine, "add_snippet", json!({"trigger": "", "content": "x"})).await.message, "Enter a trigger phrase and snippet text.");
    let snippets = call(&engine, "get_snippets", json!({})).await;
    assert_eq!((snippets[0]["trigger"].as_str(), snippets[0]["content"].as_str()), (Some("my email"), Some("ege@example.com")));
    let id = snippets[0]["id"].as_str().unwrap().to_owned();
    call(&engine, "edit_snippet", json!({"id": id.to_lowercase(), "trigger": "work email", "content": "ege@work.com"})).await;
    assert_eq!(fail(&engine, "edit_snippet", json!({"id": "x", "trigger": "a", "content": "b"})).await.code, "missing");
    assert_eq!(call(&reopen(&platform, &dir), "get_snippets", json!({})).await[0]["trigger"], "work email");
    call(&engine, "delete_snippet", json!({"id": id})).await;
    assert_eq!(call(&engine, "get_snippets", json!({})).await, json!([]));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn command_presets_save_choose_and_delete() {
    let (platform, engine, dir) = engine();
    let presets = call(&engine, "get_command_presets", json!({})).await;
    assert_eq!(presets["presets"].as_array().unwrap().len(), 4);
    assert!(presets["active_id"].is_null());
    let saved = call(&engine, "save_command_preset", json!({"title": "Shorter", "prompt": "Make it shorter."})).await;
    let id = saved["presets"][4]["id"].as_str().unwrap().to_owned();
    assert_eq!(fail(&engine, "save_command_preset", json!({"title": "shorter", "prompt": "x"})).await.code, "conflict");
    assert_eq!(fail(&engine, "save_command_preset", json!({"title": "x".repeat(121), "prompt": "x"})).await.code, "too_long");
    assert_eq!(fail(&engine, "save_command_preset", json!({"id": "nope", "title": "a", "prompt": "b"})).await.code, "missing");
    assert_eq!(call(&engine, "set_active_command_preset", json!({"id": id})).await["active_id"], id);
    assert_eq!(engine.library.active_preset_prompt(&engine).as_deref(), Some("Make it shorter."));
    assert_eq!(call(&reopen(&platform, &dir), "get_command_presets", json!({})).await["presets"][4]["title"], "Shorter");
    let deleted = call(&engine, "delete_command_preset", json!({"id": id})).await;
    assert!(deleted["active_id"].is_null());
    assert_eq!(fail(&engine, "delete_command_preset", json!({"id": id})).await.code, "missing");
    assert_eq!(fail(&engine, "set_active_command_preset", json!({"id": id})).await.code, "missing");
    assert_eq!(events(&platform, "command-presets-changed"), 3);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn formatting_rules_apps_and_places() {
    let (platform, engine, dir) = engine();
    let rules = call(&engine, "get_formatting_rules", json!({})).await;
    assert_eq!(rules.as_array().unwrap().len(), 5);
    let draft = json!({"name": "Slack", "target": {"kind": "app", "identity": {"platform": "windows", "kind": "exe", "value": "Slack.exe"}, "label": "Slack"},
                       "category": "messages", "custom": true, "mode": "ai", "style": "casual", "custom_prompt": "Short.", "enabled": true});
    call(&engine, "add_formatting_rule", json!({"draft": draft})).await;
    assert_eq!(fail(&engine, "add_formatting_rule", json!({"draft": draft})).await.code, "conflict");
    let rules = call(&reopen(&platform, &dir), "get_formatting_rules", json!({})).await;
    let slack = rules[5].clone();
    assert_eq!(slack["target"]["identity"]["value"], "slack.exe");
    assert_eq!(fail(&engine, "delete_formatting_rule", json!({"id": "all-apps"})).await.code, "built_in");
    let mut edited = draft.clone();
    edited["style"] = "lowercase".into();
    call(&engine, "edit_formatting_rule", json!({"id": slack["id"], "draft": edited})).await;
    assert_eq!(call(&engine, "get_formatting_rules", json!({})).await[5]["style"], "lowercase");

    let apps = call(&engine, "get_formatting_apps", json!({})).await;
    let names: Vec<&str> = apps.as_array().unwrap().iter().map(|a| a["name"].as_str().unwrap()).collect();
    assert_eq!(names, vec!["Slack", "Visual Studio Code"]);
    assert_eq!((apps[0]["category"].as_str(), apps[0]["catalog_category"].as_str()), (Some("messages"), Some("messages")));
    assert_eq!(apps[0]["rule_id"], slack["id"]);
    assert_eq!(apps[1]["catalog_category"], "code");
    let installed = call(&engine, "get_installed_app_options", json!({})).await;
    assert_eq!(installed[0]["name"], "Figma");
    assert!(installed[0]["catalog_category"].is_null());

    engine.library.append_history(&engine, dictation("hi", "Code", None), None).unwrap();
    assert!(super::formatting::record_use(&engine, Some("Figma.exe"), Some("Figma"), Some("www.Example.com")));
    let places = call(&engine, "get_formatting_place_options", json!({})).await;
    assert_eq!(places["apps"].as_array().unwrap().len(), 2);
    assert_eq!(places["sites"][0]["host"], "example.com");
    call(&engine, "delete_formatting_rule", json!({"id": slack["id"]})).await;
    assert_eq!(call(&engine, "get_formatting_rules", json!({})).await.as_array().unwrap().len(), 5);

    let tags = call(&engine, "get_dynamic_tag_previews", json!({})).await;
    assert_eq!(tags["{sz.clipboard}"], "copied");
    assert!(tags["{sz.timezone}"].as_str().unwrap().contains(':'));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn wispr_flow_imports_what_was_chosen() {
    let (platform, engine, dir) = engine();
    assert_eq!(call(&engine, "check_wisprflow_available", json!({})).await, json!({"available": false, "dictionary_count": 0, "snippets_count": 0}));
    assert_eq!(fail(&engine, "get_wisprflow_preview", json!({})).await.code, "source_missing");
    *platform.wispr.lock().unwrap() = Some(WisprFlowRows {
        dictionary: vec![(Some("wall plane".into()), Some("Volplane".into())), (Some("Sayzen".into()), None), (None, None)],
        snippets: vec![(Some("my email".into()), Some("ege@example.com".into()))],
    });
    let available = call(&engine, "check_wisprflow_available", json!({})).await;
    assert_eq!(available, json!({"available": true, "dictionary_count": 2, "snippets_count": 1}));
    let preview = call(&engine, "get_wisprflow_preview", json!({})).await;
    assert_eq!(preview["warnings"], json!(["An invalid dictionary row was skipped."]));
    assert_eq!(fail(&engine, "import_wisprflow", json!({})).await.message, "Choose the dictionary entries and snippets to import.");
    let result = call(&engine, "import_wisprflow", json!({"dictionaryPhrases": ["wall plane", "Sayzen", "gone"], "snippetTriggers": ["my email"]})).await;
    assert_eq!(result["dictionary_imported"], 2);
    assert_eq!(result["dictionary_skipped"], 1);
    assert_eq!(result["snippets_imported"], 1);
    let again = call(&engine, "import_wisprflow", json!({"dictionaryPhrases": ["Sayzen"], "snippetTriggers": ["my email"]})).await;
    assert_eq!((again["dictionary_skipped"].as_i64(), again["snippets_skipped"].as_i64()), (Some(1), Some(1)));
    let dictionary = call(&engine, "get_dictionary", json!({})).await;
    assert_eq!(dictionary[0]["misspellings"], json!(["wall plane"]));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn retention_prunes_loaded_history_before_reads_and_appends() {
    let (_, engine, dir) = engine();
    let wav = encode_wav(&vec![0.0; 160], 16_000);
    for append_next in [false, true] {
        let mut old = dictation("words remain", "Slack", None);
        old.date -= 31.0 * 86_400.0;
        engine.library.append_history(&engine, old, Some(&wav)).unwrap();
        if append_next {
            engine.library.append_history(&engine, dictation("new", "Slack", None), None).unwrap();
        } else {
            call(&engine, "get_history", json!({})).await;
        }
        assert_eq!(std::fs::read_dir(dir.join("Recordings")).unwrap().count(), 0);
        assert!(engine.library.saved_entries(&engine).iter().all(|e| e.audio_path.is_none()));
    }
    std::fs::remove_dir_all(dir).unwrap();
}

/// G15: a fresh profile shows "Save history" on, as History really saves (`AppBackend.init` hydrates it from
/// `keepHistory`, true by default); an explicit off survives a reopen and keeps nothing new.
#[tokio::test]
async fn save_history_shows_what_history_does() {
    let (platform, engine, dir) = engine();
    assert_eq!(call(&engine, "get_settings", json!({})).await["save_history"], true);
    let off = json!({"intent": {"type": "set_boolean_preference", "key": "save_history", "enabled": false}});
    assert_eq!(call(&engine, "update_settings_intent", off).await["save_history"], false);
    let reopened = reopen(&platform, &dir);
    assert_eq!(call(&reopened, "get_settings", json!({})).await["save_history"], false);
    let before = events(&platform, "history-updated");
    let wav = encode_wav(&vec![0.1; 1600], 16_000);
    assert_eq!(reopened.library.append_history(&reopened, dictation("not kept", "Slack", None), Some(&wav)).unwrap(), None);
    assert_eq!(events(&platform, "history-updated"), before);
    assert!(!dir.join("history.enc").exists());
    assert!(!dir.join("Recordings").exists() || std::fs::read_dir(dir.join("Recordings")).unwrap().count() == 0);
    // A saved value that isn't a boolean reads as the default, on.
    std::fs::write(dir.join("frontend-state.json"), br#"{"completedOnboarding": true, "settings": {"save_history": null}}"#).unwrap();
    assert_eq!(call(&reopen(&platform, &dir), "get_settings", json!({})).await["save_history"], true);
    std::fs::remove_dir_all(dir).unwrap();
}
