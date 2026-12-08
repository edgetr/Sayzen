//! The provider commands through `Engine::invoke`, as the pages send them.

use super::client::tests::{anthropic_text, client_for, serve};
use crate::engine::tests::{engine, FakePlatform};
use crate::engine::{Engine, Surface};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

const SECRET: &str = "sk-ant-api03-very-secret";

async fn invoke(engine: &Arc<Engine>, command: &str, args: Value) -> Result<Value, crate::engine::error::CommandError> {
    engine.invoke(command, args, Surface::Main).await
}

/// Nothing a page or the island can see carries the key: results, events and snapshots.
fn assert_no_key(platform: &FakePlatform, results: &[Value]) {
    let events = platform.events.lock().unwrap();
    let snapshots = platform.snapshots.lock().unwrap();
    let everything = format!("{results:?}{events:?}{snapshots:?}");
    assert!(!everything.contains(SECRET) && !everything.contains("very-secret"));
}

fn cleanup(dir: PathBuf) { let _ = std::fs::remove_dir_all(dir); }

#[tokio::test]
async fn provider_settings_have_the_macs_fields_and_no_keys() {
    let (_platform, engine, dir) = engine();
    let settings = invoke(&engine, "sayzen_get_provider_settings", json!({})).await.unwrap();
    for key in ["whisper_model", "language", "llm_provider", "assistant_shared_model", "assistant_orchestrator_provider", "assistant_orchestrator_model",
                "assistant_task_provider", "assistant_task_model", "anthropic_model", "openai_model", "openrouter_model", "model_ready",
                "anthropic_reasoning", "openai_reasoning", "model_status", "has_api_key", "has_anthropic_key", "has_openai_key", "has_openrouter_key",
                "available_models", "key_status", "model_state", "model_progress", "downloaded_models", "incomplete_models", "model_files",
                "whisper_in_use", "whisper_preparing_model", "whisper_preparing", "whisper_download_progress"] {
        assert!(settings.get(key).is_some(), "{key}");
    }
    assert_eq!(settings["llm_provider"], "anthropic");
    assert_eq!(settings["anthropic_model"], "latest:haiku");
    assert_eq!(settings["openai_model"], "latest:luna");
    assert_eq!(settings["openrouter_model"], "openrouter/free");
    assert_eq!(settings["assistant_orchestrator_model"], "latest:haiku");
    assert_eq!(settings["whisper_model"], "parakeet-tdt-0.6b-v2");
    assert_eq!(settings["language"], "en");
    assert_eq!(settings["model_state"], "idle");
    assert_eq!(settings["model_files"], "missing");
    assert_eq!(settings["model_ready"], false);
    assert_eq!(settings["anthropic_reasoning"], "medium");
    assert_eq!(settings["has_api_key"], false);
    cleanup(dir);
}

#[tokio::test]
async fn keys_are_checked_saved_sealed_and_removed_without_ever_reaching_a_page() {
    let (platform, engine, dir) = engine();
    let empty = invoke(&engine, "sayzen_save_key", json!({"provider": "anthropic", "apiKey": "   "})).await.unwrap_err();
    assert_eq!(empty.message, "Enter an API key first.");
    let broken = invoke(&engine, "sayzen_save_key", json!({"provider": "anthropic", "apiKey": "sk-1\u{2028}x"})).await.unwrap_err();
    assert_eq!(broken.message, "Enter a valid API key.");
    let unknown = invoke(&engine, "sayzen_save_key", json!({"provider": "gemini", "apiKey": "x"})).await.unwrap_err();
    assert_eq!(unknown.code, "invalid_provider");

    let saved = invoke(&engine, "sayzen_save_key", json!({"provider": "anthropic", "apiKey": format!("  {SECRET}\n")})).await.unwrap();
    assert_eq!(saved["has_anthropic_key"], true);
    assert_eq!(saved["has_api_key"], true);
    assert_eq!(saved["key_status"], "Key saved.");
    assert_eq!(engine.credentials.read_string("anthropic-api-key").unwrap().as_deref(), Some(SECRET));
    let file = std::fs::read(dir.join("credentials.sealed")).unwrap();
    assert!(!file.windows(SECRET.len()).any(|w| w == SECRET.as_bytes()));

    // Saving a key for another provider leaves the selected one's flag alone.
    let openai = invoke(&engine, "sayzen_save_key", json!({"provider": "openai", "apiKey": "sk-proj-other"})).await.unwrap();
    assert_eq!((openai["has_openai_key"].as_bool(), openai["has_api_key"].as_bool()), (Some(true), Some(true)));

    let removed = invoke(&engine, "sayzen_remove_key", json!({})).await.unwrap();
    assert_eq!(removed["has_anthropic_key"], false);
    assert_eq!(removed["key_status"], "Key removed.");
    assert!(platform.events.lock().unwrap().iter().any(|(surface, event, _)| *surface == Some(Surface::Main) && event == "sayzen-provider-settings-changed"));
    assert_no_key(&platform, &[saved, openai, removed]);
    cleanup(dir);
}

#[tokio::test]
async fn provider_settings_are_validated_and_kept_in_the_frontend_state() {
    let (platform, engine, dir) = engine();
    let save = |settings: Value| { let engine = engine.clone(); async move { invoke(&engine, "sayzen_save_provider_settings", json!({"settings": settings})).await } };
    assert_eq!(save(json!({"llm_provider": "gemini"})).await.unwrap_err().code, "invalid_provider");
    assert_eq!(save(json!({"anthropic_model": "  "})).await.unwrap_err().message, "Enter a valid model ID for the selected provider.");
    assert_eq!(save(json!({"openai_model": 5})).await.unwrap_err().message, "Enter a valid model ID.");
    assert_eq!(save(json!({"openai_model": "gpt\u{200B}6"})).await.unwrap_err().code, "invalid_model");
    assert_eq!(save(json!({"assistant_task_provider": "mistral"})).await.unwrap_err().message, "Choose a provider and model.");
    assert_eq!(save(json!({"assistant_shared_model": "no"})).await.unwrap_err().code, "invalid_model");
    assert_eq!(save(json!({"openai_reasoning": "max"})).await.unwrap_err().code, "invalid_reasoning");
    assert_eq!(save(json!({"whisper_model": "../evil"})).await.unwrap_err().message, "Invalid Whisper model name");
    // An empty model for a provider that isn't selected falls back to its default.
    let saved = save(json!({"llm_provider": "openrouter", "openrouter_model": " x-ai/grok-5 ", "anthropic_model": "", "openai_reasoning": "high",
                            "anthropic_reasoning": "xhigh", "assistant_shared_model": false, "assistant_task_provider": "anthropic",
                            "assistant_task_model": "latest:opus", "language": "tr", "whisper_model": "small"})).await.unwrap();
    assert_eq!(saved["llm_provider"], "openrouter");
    assert_eq!(saved["openrouter_model"], "x-ai/grok-5");
    assert_eq!(saved["anthropic_model"], "latest:haiku");
    assert_eq!(saved["assistant_orchestrator_provider"], "openrouter");
    assert_eq!(saved["assistant_task_model"], "latest:opus");
    assert_eq!((saved["openai_reasoning"].as_str(), saved["anthropic_reasoning"].as_str()), (Some("high"), Some("xhigh")));
    // A legacy Turkish choice is any language, which Whisper detects.
    assert_eq!((saved["language"].as_str(), saved["whisper_model"].as_str()), (Some("auto"), Some("small")));
    assert_eq!(engine.assistant_model(true).2, "claude-opus-5-5");
    assert!(platform.events.lock().unwrap().iter().any(|(_, event, payload)| event == "settings-changed" && payload["selected_languages"] == json!(["any"])));

    let file: Value = serde_json::from_slice(&std::fs::read(dir.join("frontend-state.json")).unwrap()).unwrap();
    assert_eq!(file["preferences"]["llmProvider"], "openrouter");
    assert_eq!(file["preferences"]["openRouterModel"], "x-ai/grok-5");
    assert_eq!(file["preferences"]["openAIReasoning"], "high");
    assert_eq!(file["preferences"]["assistantSharedModel"], false);
    assert_eq!(file["settings"]["selected_languages"], json!(["any"]));
    assert_eq!(save(json!({"language": "en"})).await.unwrap()["language"], "en");
    assert_eq!(save(json!({"language": "auto"})).await.unwrap()["language"], "auto");
    assert_eq!(save(json!({"language": "de"})).await.unwrap()["language"], "en");
    let reopened = Engine::new(Arc::new(FakePlatform::default()), dir.clone());
    assert_eq!(invoke(&reopened, "sayzen_get_provider_settings", json!({})).await.unwrap()["openrouter_model"], "x-ai/grok-5");
    cleanup(dir);
}

#[tokio::test]
async fn catalogs_answer_from_the_cache_and_refresh_from_the_provider() {
    let (platform, engine, dir) = engine();
    let catalog = invoke(&engine, "sayzen_get_model_catalog", json!({"provider": "openai"})).await.unwrap();
    assert_eq!(catalog["selected"], "latest:luna");
    assert_eq!(catalog["featured"][3], json!({"value": "latest:luna", "label": "GPT-6 Luna", "model_id": "gpt-6-luna"}));
    assert_eq!((catalog["allows_custom"].as_bool(), catalog["fetched_at"].is_null(), catalog["selected_label"].is_null()), (Some(false), true, true));
    let missing = invoke(&engine, "sayzen_get_model_catalog", json!({"provider": "openai", "refresh": true})).await.unwrap_err();
    assert_eq!(missing.message, "Save this provider's API key first.");

    engine.credentials.write("anthropic-api-key", SECRET.as_bytes()).unwrap();
    let page = json!({"data": [{"id": "claude-haiku-5-7", "display_name": "Claude Haiku 5.7", "created_at": "2026-10-01T00:00:00Z"},
                               {"id": "claude-haiku-5-5", "display_name": "Claude Haiku 5.5", "created_at": "2026-06-01T00:00:00Z"}],
                      "has_more": false, "last_id": "claude-haiku-5-5"});
    let server = serve(vec![(200, "application/json", page.to_string())]).await;
    engine.providers.use_client(client_for(&server.base));
    let refreshed = invoke(&engine, "sayzen_get_model_catalog", json!({"provider": "anthropic", "refresh": true})).await.unwrap();
    assert_eq!(refreshed["featured"][3]["model_id"], "claude-haiku-5-7");
    assert_eq!(refreshed["legacy"][0]["model_id"], "claude-haiku-5-5");
    assert!(refreshed["fetched_at"].as_f64().is_some());
    assert_eq!(engine.selected_model(super::Provider::Anthropic), "claude-haiku-5-7");
    {
        let requests = server.requests.lock().unwrap();
        assert!(requests[0].0.starts_with("GET /models?limit=1000 "));
        assert!(requests[0].1.iter().any(|(k, v)| k == "x-api-key" && v == SECRET));
    }
    // The catalog is kept for the next launch.
    let reopened = Engine::new(Arc::new(FakePlatform::default()), dir.clone());
    assert_eq!(reopened.selected_model(super::Provider::Anthropic), "claude-haiku-5-7");
    assert_no_key(&platform, &[catalog, refreshed]);
    cleanup(dir);
}

#[tokio::test]
async fn a_refused_key_reads_like_the_mac() {
    let (_platform, engine, dir) = engine();
    engine.credentials.write("openai-api-key", b"sk-bad").unwrap();
    let server = serve(vec![(401, "application/json", "{}".into())]).await;
    engine.providers.use_client(client_for(&server.base));
    let error = invoke(&engine, "sayzen_refresh_models", json!({"provider": "openai"})).await.unwrap_err();
    assert_eq!((error.kind, error.code), ("system", "sayzen_command_failed"));
    assert_eq!(error.message, "The provider rejected this API key. Check it in Settings.");
    cleanup(dir);
}

#[tokio::test]
async fn openrouter_search_loads_the_public_list_once_without_the_key() {
    let (_platform, engine, dir) = engine();
    engine.credentials.write("openrouter-api-key", SECRET.as_bytes()).unwrap();
    let list = json!({"data": [{"id": "x-ai/grok-5", "name": "xAI: Grok 5", "context_length": 256000, "pricing": {"prompt": "0.1", "completion": "0.2"}},
                               {"id": "x-ai/grok-5:free", "name": "xAI: Grok 5 (free)", "pricing": {"prompt": "0", "completion": "0"}}]});
    let server = serve(vec![(200, "application/json", list.to_string())]).await;
    engine.providers.use_client(client_for(&server.base));
    let found = invoke(&engine, "sayzen_search_openrouter_models", json!({"query": "grok"})).await.unwrap();
    assert_eq!(found, json!({"models": [{"id": "x-ai/grok-5", "name": "xAI: Grok 5", "context_length": 256000, "free": false},
                                        {"id": "x-ai/grok-5:free", "name": "xAI: Grok 5 (free)", "context_length": null, "free": true}], "total": 2}));
    // Served from this session's list: the fake provider answers only once.
    assert_eq!(invoke(&engine, "sayzen_search_openrouter_models", json!({"query": "free"})).await.unwrap()["total"], 1);
    {
        let requests = server.requests.lock().unwrap();
        assert_eq!(requests.len(), 1);
        assert!(!requests[0].1.iter().any(|(k, _)| k == "authorization" || k == "cookie"));
    }
    let long = invoke(&engine, "sayzen_search_openrouter_models", json!({"query": "x".repeat(201)})).await.unwrap_err();
    assert_eq!(long.code, "invalid_query");
    // The picker names the model chosen through the search.
    invoke(&engine, "sayzen_save_provider_settings", json!({"settings": {"openrouter_model": "x-ai/grok-5"}})).await.unwrap();
    let catalog = invoke(&engine, "sayzen_get_model_catalog", json!({"provider": "openrouter"})).await.unwrap();
    assert_eq!(catalog["selected_label"], "xAI: Grok 5");
    assert_eq!(catalog["allows_custom"], true);
    cleanup(dir);
}

#[tokio::test]
async fn an_unreachable_directory_is_a_retryable_network_error() {
    let (_platform, engine, dir) = engine();
    let error = invoke(&engine, "sayzen_search_openrouter_models", json!({"query": "grok"})).await.unwrap_err();
    assert_eq!((error.kind, error.code, error.retryable), ("network", "catalog_unavailable", true));
    cleanup(dir);
}

async fn wait_for_phase(platform: &FakePlatform, phase: &str) -> Value {
    for _ in 0..200 {
        if let Some((_, snapshot)) = platform.snapshots.lock().unwrap().iter().rev().find(|(_, s)| s["phase"] == phase) { return snapshot.clone(); }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("the island never reached {phase}");
}

#[tokio::test]
async fn a_typed_question_streams_its_answer_to_the_island() {
    let (platform, engine, dir) = engine();
    engine.credentials.write("anthropic-api-key", SECRET.as_bytes()).unwrap();
    let server = serve(vec![(200, "text/event-stream", anthropic_text("Paris."))]).await;
    engine.providers.use_client(client_for(&server.base));
    assert_eq!(invoke(&engine, "sayzen_ask_typed", json!({"text": "  capital of France?  "})).await.unwrap(), Value::Null);
    let answer = wait_for_phase(&platform, "answer").await;
    assert_eq!((answer["mode"].as_str(), answer["transcript"].as_str(), answer["answer"].as_str()), (Some("command"), Some("capital of France?"), Some("Paris.")));
    let all = platform.snapshots.lock().unwrap();
    // The pill and the island get the same snapshot, as on the Mac.
    assert!(all.iter().all(|(surface, _)| matches!(surface, Surface::Command | Surface::Overlay)));
    let snapshots: Vec<_> = all.iter().filter(|(surface, _)| *surface == Surface::Command).cloned().collect();
    assert_eq!(snapshots[0].1["phase"], "thinking");
    // Each snapshot is the island's whole state: the turn, the Assistant's task rail and the agents together.
    assert!(snapshots.iter().all(|(_, s)| s["assistantTasks"].is_array() && s["agentsWorking"].is_array() && s.get("agentPermission").is_some()));
    drop(all);
    let body = server.requests.lock().unwrap()[0].2.clone();
    assert_eq!(body["messages"][0]["content"][0]["text"], "capital of France?");
    // Sayzen's own tools are offered, under the names the Mac gives them.
    let tools: Vec<&str> = body["tools"].as_array().unwrap().iter().filter_map(|t| t["name"].as_str()).collect();
    assert!(tools.contains(&"mcp__web__web_search") && tools.contains(&"mcp__system__run_command"));
    assert!(!tools.iter().any(|t| t.contains("run_script") || t.contains("shortcuts")));
    assert!(body["system"][0]["text"].as_str().unwrap().contains("voice assistant on Windows"));
    assert_no_key(&platform, &[answer]);
    cleanup(dir);
}

#[tokio::test]
async fn a_typed_question_without_a_key_fails_with_the_macs_words() {
    let (platform, engine, dir) = engine();
    invoke(&engine, "sayzen_ask_typed", json!({"text": "hello"})).await.unwrap();
    let failed = wait_for_phase(&platform, "error").await;
    assert_eq!(failed["error"], "Add the selected provider's API key in Settings.");
    // Blank questions are ignored.
    let before = platform.snapshots.lock().unwrap().len();
    invoke(&engine, "sayzen_ask_typed", json!({"text": "   "})).await.unwrap();
    assert_eq!(platform.snapshots.lock().unwrap().len(), before);
    cleanup(dir);
}

#[tokio::test]
async fn windows_cleanup_is_provider_only_and_rejects_unavailable_engine_atomically() {
    let (_, engine, dir) = engine();
    let settings = invoke(&engine, "sayzen_get_provider_settings", json!({})).await.unwrap();
    assert_eq!(settings["cleanup_engine"], "provider");
    assert_eq!(settings["on_device"], json!({"available": false, "reason": "unsupported_platform"}));
    assert_eq!(settings["recommended_whisper_model"], "parakeet-tdt-0.6b-v2");
    assert!(invoke(&engine, "sayzen_save_provider_settings", json!({"settings": {"cleanup_engine": "on_device", "whisper_model": "small"}})).await.is_err());
    assert_eq!(engine.preferences().whisper_model(), "parakeet-tdt-0.6b-v2");
    invoke(&engine, "sayzen_save_provider_settings", json!({"settings": {"cleanup_engine": "provider", "whisper_model": "base"}})).await.unwrap();
    assert_eq!(engine.preferences().whisper_model(), "base");
    std::fs::remove_dir_all(dir).unwrap();
}
