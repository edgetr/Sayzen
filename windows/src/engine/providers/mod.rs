//! AI providers and the model layer: API keys and provider settings, the model pickers, the chat client and the
//! dictation cleanup request. The commands answer with the Mac's shapes (`AppBackend.invoke` and `providerSettings()`
//! in Sources/Sayzen/AppBackend.swift, and the provider half of AppModel).

pub mod agent_catalog;
mod anthropic;
pub mod catalog;
mod chat_completions;
pub mod client;
pub mod formatting;
mod messages;
pub mod preferences;
pub mod reasoning;
mod sse;

use super::credentials::api_key_account;
use super::error::{CommandError, CommandResult};
use super::{Engine, Surface};
use catalog::{CatalogStore, ModelCatalog, OpenRouterModel};
pub use client::{ApiKey, ChatClient, ChatError, Provider};
use preferences::Preferences;
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

/// Where preparing a local Whisper model stands (`WhisperStage`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum WhisperStage { #[default] Idle, Downloading, Loading, Ready, Failed }

impl WhisperStage {
    pub fn as_str(self) -> &'static str {
        match self { Self::Idle => "idle", Self::Downloading => "downloading", Self::Loading => "loading", Self::Ready => "ready", Self::Failed => "failed" }
    }
}

/// What speech-to-text reports about its models (`WhisperModelSelection` without the selection, which is a
/// preference). Lists are in the order Settings offers the models.
#[derive(Debug, Clone, PartialEq)]
pub struct WhisperState {
    /// The model whose pipeline is loaded, and whether it can transcribe.
    pub loaded: Option<String>,
    pub loaded_ready: bool,
    /// The model being downloaded or loaded right now.
    pub preparing: Option<String>,
    pub stage: WhisperStage,
    /// The download's completed fraction (0…1) while weights download.
    pub progress: Option<f64>,
    /// Models whose files are all on this PC.
    pub downloaded: Vec<String>,
    /// Models with a folder that misses files.
    pub incomplete: Vec<String>,
    /// One line for Settings ("Whisper base · runs locally").
    pub status: String,
}

impl WhisperState {
    /// Nothing downloaded or loaded: where a new install starts.
    pub fn none() -> Self {
        Self { loaded: None, loaded_ready: false, preparing: None, stage: WhisperStage::Idle, progress: None,
               downloaded: vec![], incomplete: vec![], status: "Local Whisper is not loaded".into() }
    }
}

/// The provider layer's share of the engine.
pub struct State {
    /// Behind a lock only so the tests can point it at a provider of their own.
    client: Mutex<ChatClient>,
    catalogs: Mutex<CatalogStore>,
    /// One refresh per provider at a time; a caller that waited gets the catalog the other one fetched.
    refreshing: [tokio::sync::Mutex<()>; 3],
    in_background: Mutex<HashSet<Provider>>,
    /// Every model OpenRouter offers, from its public list, kept for this session.
    directory: Mutex<Option<Vec<OpenRouterModel>>>,
    directory_loading: tokio::sync::Mutex<u64>,
    session: Mutex<Session>,
}

/// What Settings shows after the last key or model action (`AppModel.availableModels` and `keyStatus`).
#[derive(Default)]
struct Session { available_models: Vec<String>, key_status: String }

impl State {
    pub fn new(storage: &Path) -> Self {
        // Tests never reach a real provider: their engines talk to a closed local port unless a test serves one.
        #[cfg(not(test))]
        let client = ChatClient::new();
        #[cfg(test)]
        let client = client::tests::client_for("http://127.0.0.1:9/");
        Self {
            client: Mutex::new(client), catalogs: Mutex::new(CatalogStore::open(storage)),
            refreshing: Default::default(), in_background: Mutex::new(HashSet::new()),
            directory: Mutex::new(None), directory_loading: tokio::sync::Mutex::new(0),
            session: Mutex::new(Session::default()),
        }
    }

    fn catalog(&self, provider: Provider) -> ModelCatalog { self.catalogs.lock().unwrap().catalog(provider) }

    /// The client every request goes through: the Commands flow, the Assistant and dictation cleanup.
    pub fn client(&self) -> ChatClient { self.client.lock().unwrap().clone() }

    #[cfg(test)]
    pub(crate) fn use_client(&self, client: ChatClient) { *self.client.lock().unwrap() = client; }
}

fn now_ms() -> f64 { SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs_f64() * 1000.0).unwrap_or(0.0) }

impl Engine {
    pub fn preferences(&self) -> Preferences { Preferences::from_saved(self.settings.lock().unwrap().saved_value(preferences::KEY)) }

    /// The model ID a role sends, with its provider: `latest:` choices resolved to the newest version.
    pub fn assistant_model(&self, task: bool) -> (Provider, String, String) {
        let (provider, saved) = self.preferences().assistant_choice(task);
        let model = catalog::resolve(&saved, provider, Some(&self.providers.catalog(provider)));
        (provider, saved, model)
    }

    /// The model ID dictation cleanup and Commands send for a provider.
    pub fn selected_model(&self, provider: Provider) -> String {
        catalog::resolve(&self.preferences().saved_model_value(provider), provider, Some(&self.providers.catalog(provider)))
    }

    /// The saved key, or none. It goes only into a request to its own provider.
    pub fn api_key(&self, provider: Provider) -> Result<Option<ApiKey>, CommandError> {
        Ok(self.credentials.read_string(&api_key_account(provider.id()))?.filter(|key| !key.trim().is_empty()).map(ApiKey::new))
    }

    fn has_key(&self, provider: Provider) -> bool { self.credentials.contains(&api_key_account(provider.id())) }

    /// `providerSettings()`: whether keys are saved (never the keys), the models, the reasoning levels and Whisper.
    pub fn provider_settings(&self) -> Value {
        let preferences = self.preferences();
        let whisper = self.platform.whisper_state();
        let selected_whisper = preferences.whisper_model().to_owned();
        let in_use = (whisper.loaded_ready && whisper.loaded.as_deref() == Some(selected_whisper.as_str())).then(|| selected_whisper.clone());
        let state = if in_use.is_some() { WhisperStage::Ready }
            else if whisper.preparing.as_deref() == Some(selected_whisper.as_str()) {
                if matches!(whisper.stage, WhisperStage::Ready | WhisperStage::Idle) { WhisperStage::Loading } else { whisper.stage }
            } else if whisper.stage == WhisperStage::Failed { WhisperStage::Failed } else { WhisperStage::Idle };
        let progress = if state == WhisperStage::Downloading { json!(whisper.progress) } else { Value::Null };
        let files = if whisper.downloaded.contains(&selected_whisper) { "complete" } else if whisper.incomplete.contains(&selected_whisper) { "incomplete" } else { "missing" };
        let (orchestrator, task) = (self.assistant_model(false), self.assistant_model(true));
        let selected = preferences.selected_provider();
        let language = super::settings::spoken_languages::whisper_language(self.settings().get("selected_languages").unwrap_or(&Value::Null));
        let session = self.providers.session.lock().unwrap();
        let value = json!({
            "whisper_model": selected_whisper, "language": if selected_whisper == "parakeet-tdt-0.6b-v2" { "en" } else { language },
            "cleanup_engine": "provider", "on_device": {"available": false, "reason": "unsupported_platform"},
            "recommended_whisper_model": "parakeet-tdt-0.6b-v2",
            "llm_provider": selected.id(),
            "assistant_shared_model": preferences.assistant_shared_model.unwrap_or(true),
            "assistant_orchestrator_provider": orchestrator.0.id(), "assistant_orchestrator_model": orchestrator.1,
            "assistant_task_provider": task.0.id(), "assistant_task_model": task.1,
            "anthropic_model": preferences.saved_model_value(Provider::Anthropic), "openai_model": preferences.saved_model_value(Provider::OpenAI),
            "openrouter_model": preferences.saved_model_value(Provider::OpenRouter), "model_ready": in_use.is_some(),
            "anthropic_reasoning": preferences.anthropic_reasoning_level(), "openai_reasoning": preferences.openai_reasoning_level(),
            "model_status": whisper.status, "has_api_key": self.has_key(selected),
            "has_anthropic_key": self.has_key(Provider::Anthropic), "has_openai_key": self.has_key(Provider::OpenAI), "has_openrouter_key": self.has_key(Provider::OpenRouter),
            "available_models": session.available_models, "key_status": session.key_status,
            "model_state": state.as_str(), "model_progress": progress,
            "downloaded_models": whisper.downloaded, "incomplete_models": whisper.incomplete, "model_files": files,
            "whisper_in_use": in_use, "whisper_preparing_model": whisper.preparing,
            "whisper_preparing": whisper.preparing.is_some(), "whisper_download_progress": progress,
        });
        value
    }

    /// Settings pages reload what they show when this arrives, as the Mac sends it when the state changes.
    fn provider_settings_changed(&self) {
        self.platform.emit(Some(Surface::Main), "sayzen-provider-settings-changed", self.provider_settings());
    }

    /// Fetches the provider's current models and regroups the picker (newest per family, then older ones).
    pub async fn refresh_model_catalog(&self, provider: Provider) -> Result<ModelCatalog, CommandError> {
        let key = self.api_key(provider)?.ok_or_else(|| CommandError::invalid("Save this provider's API key first."))?;
        let asked = now_ms();
        let _refreshing = self.providers.refreshing[provider as usize].lock().await;
        // Another caller refreshed while this one waited: theirs is the answer.
        if self.providers.catalogs.lock().unwrap().fetched_at(provider).is_some_and(|fetched| fetched >= asked) { return Ok(self.providers.catalog(provider)); }
        let client = self.providers.client();
        let fail = |error: ChatError| error.command_error(provider);
        let catalog = match provider {
            Provider::Anthropic => {
                let models = client.anthropic_models(&key).await.map_err(fail)?.into_iter()
                    .map(|(id, display_name, created_at)| catalog::AnthropicModel { id, display_name, created_at }).collect::<Vec<_>>();
                catalog::anthropic(&models, now_ms())
            }
            Provider::OpenAI => {
                let models = client.openai_models(&key).await.map_err(fail)?.into_iter().map(|(id, created)| catalog::OpenAIModel { id, created }).collect::<Vec<_>>();
                catalog::openai(&models, now_ms())
            }
            Provider::OpenRouter => {
                // The model list is public and fetched without the key; only the usage rankings use it, and the
                // picker does without them: the free router and the built-in picks.
                let now = (now_ms() / 1000.0) as i64;
                let (rankings, models) = tokio::join!(client.openrouter_rankings(&key, 7, now), self.openrouter_directory(true));
                catalog::openrouter(&models.map_err(fail)?, &rankings.unwrap_or_default(), now_ms())
            }
        };
        self.providers.catalogs.lock().unwrap().store(provider, catalog.clone());
        Ok(catalog)
    }

    fn refresh_model_catalog_in_background(self: &Arc<Self>, provider: Provider) {
        if !self.providers.in_background.lock().unwrap().insert(provider) { return; }
        let engine = self.clone();
        tokio::spawn(async move {
            let refreshed = engine.refresh_model_catalog(provider).await.is_ok();
            engine.providers.in_background.lock().unwrap().remove(&provider);
            if refreshed { engine.platform.emit(Some(Surface::Main), "sayzen-provider-settings-changed", Value::Null); }
        });
    }

    /// OpenRouter's public list, fetched on first use. Concurrent callers share one request; a failure isn't kept.
    async fn openrouter_directory(&self, refresh: bool) -> Result<Vec<OpenRouterModel>, ChatError> {
        let generation = *self.providers.directory_loading.lock().await;
        if !refresh { if let Some(models) = self.providers.directory.lock().unwrap().clone() { return Ok(models); } }
        let mut loading = self.providers.directory_loading.lock().await;
        if *loading != generation { if let Some(models) = self.providers.directory.lock().unwrap().clone() { return Ok(models); } }
        let data = self.providers.client().openrouter_public_models().await?;
        let models = catalog::parse_openrouter_models(&data).ok_or(ChatError::InvalidResponse)?;
        *self.providers.directory.lock().unwrap() = Some(models.clone());
        *loading += 1;
        Ok(models)
    }

    /// Clears what Settings showed for the previous provider (`refreshProviderSelection`).
    fn reset_provider_session(&self) { *self.providers.session.lock().unwrap() = Session::default(); }
}

/// Unicode's control and format characters (Cc and Cf), which Foundation's `controlCharacters` holds.
pub(crate) fn is_control(c: char) -> bool {
    c.is_control() || matches!(c as u32, 0xAD | 0x600..=0x605 | 0x61C | 0x6DD | 0x70F | 0x890..=0x891 | 0x8E2 | 0x180E | 0x200B..=0x200F
        | 0x202A..=0x202E | 0x2060..=0x2064 | 0x2066..=0x206F | 0xFEFF | 0xFFF9..=0xFFFB | 0x110BD | 0x110CD | 0x13430..=0x1343F
        | 0x1BCA0..=0x1BCA3 | 0x1D173..=0x1D17A | 0xE0001 | 0xE0020..=0xE007F)
}

/// `Character.isNewline`.
fn is_newline(c: char) -> bool { matches!(c, '\n' | '\u{0B}' | '\u{0C}' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}') }

fn invalid_provider() -> CommandError { CommandError::coded("Choose Anthropic, OpenAI, or OpenRouter.", "invalid_provider") }

/// The provider a command names, or the selected one when it names none.
fn requested_provider(engine: &Engine, args: &Value) -> Result<Provider, CommandError> {
    match args.get("provider") {
        None => Ok(engine.preferences().selected_provider()),
        Some(value) => value.as_str().and_then(Provider::parse).ok_or_else(invalid_provider),
    }
}

/// The provider and model commands. `None` leaves the command to the rest of the engine.
/// As on the Mac, any of Sayzen's own pages may send these; none of them grants a permission.
pub async fn invoke(engine: &Arc<Engine>, command: &str, args: &Value, _surface: Surface) -> Option<CommandResult> {
    let result = match command {
        "sayzen_get_provider_settings" => Ok(engine.provider_settings()),
        "sayzen_save_provider_settings" => save_provider_settings(engine, args),
        "sayzen_save_key" => save_key(engine, args),
        "sayzen_remove_key" => remove_key(engine, args),
        "sayzen_refresh_models" => refresh_models(engine, args).await,
        "sayzen_get_model_catalog" => model_catalog(engine, args).await,
        "sayzen_search_openrouter_models" => search_openrouter(engine, args).await,
        "sayzen_ask_typed" => super::recording::ask_typed(engine, args.get("text").and_then(Value::as_str).unwrap_or("")),
        _ => return None,
    };
    Some(result)
}

fn save_provider_settings(engine: &Arc<Engine>, args: &Value) -> CommandResult {
    let value = args.get("settings").filter(|v| v.is_object()).unwrap_or(args);
    if value.get("cleanup_engine").is_some_and(|v| v.as_str() != Some("provider")) {
        return Err(CommandError::coded("Dictation cleanup on this PC uses your AI provider.", "invalid_cleanup_engine"));
    }
    let prior = engine.preferences();
    let previous_provider = prior.selected_provider();
    let selected = match value.get("llm_provider") {
        Some(raw) => raw.as_str().and_then(Provider::parse).ok_or_else(invalid_provider)?,
        None => previous_provider,
    };
    let clean = |text: &str| text.chars().count() <= 256 && !text.chars().any(is_control);
    let mut models = Vec::new();
    for provider in Provider::ALL {
        let Some(raw) = value.get(format!("{}_model", provider.id())) else { continue };
        let name = raw.as_str().ok_or_else(|| CommandError::coded("Enter a valid model ID.", "invalid_model"))?.trim();
        if !clean(name) || (provider == selected && name.is_empty()) {
            return Err(CommandError::coded("Enter a valid model ID for the selected provider.", "invalid_model"));
        }
        models.push((provider, name.to_owned()));
    }
    let mut assistant = Map::new();
    for key in ["assistant_orchestrator_provider", "assistant_task_provider", "assistant_orchestrator_model", "assistant_task_model"] {
        let Some(raw) = value.get(key) else { continue };
        let valid = raw.as_str().filter(|text| !text.is_empty() && clean(text) && (!key.ends_with("provider") || Provider::parse(text).is_some()));
        let text = valid.ok_or_else(|| CommandError::coded("Choose a provider and model.", "invalid_model"))?;
        assistant.insert(key.into(), text.into());
    }
    let shared = match value.get("assistant_shared_model") {
        Some(raw) => Some(raw.as_bool().ok_or_else(|| CommandError::coded("Choose whether both roles use one model.", "invalid_model"))?),
        None => None,
    };
    let mut levels = Vec::new();
    for (key, allowed) in [("anthropic_reasoning", &reasoning::ANTHROPIC_LEVELS[..]), ("openai_reasoning", &reasoning::OPENAI_LEVELS[..])] {
        let Some(raw) = value.get(key) else { continue };
        let level = raw.as_str().filter(|l| allowed.contains(l)).ok_or_else(|| CommandError::coded("Choose a reasoning level.", "invalid_reasoning"))?;
        levels.push((key, level.to_owned()));
    }
    let whisper = value.get("whisper_model").and_then(Value::as_str);
    let language = value.get("language").and_then(Value::as_str);
    let settings = {
        let mut store = engine.settings.lock().unwrap();
        store.transaction(|saved, settings| {
            let mut next = prior.clone();
            if let Some(shared) = shared { next.assistant_shared_model = Some(shared); }
            let text = |key: &str| assistant.get(key).and_then(Value::as_str).map(str::to_owned);
            if let Some(v) = text("assistant_orchestrator_provider") { next.assistant_orchestrator_provider = Some(v); }
            if let Some(v) = text("assistant_orchestrator_model") { next.assistant_orchestrator_model = Some(v); }
            if let Some(v) = text("assistant_task_provider") { next.assistant_task_provider = Some(v); }
            if let Some(v) = text("assistant_task_model") { next.assistant_task_model = Some(v); }
            for (key, level) in &levels {
                if *key == "anthropic_reasoning" { next.anthropic_reasoning = Some(level.clone()); } else { next.openai_reasoning = Some(level.clone()); }
            }
            if let Some(name) = whisper {
                let valid = (1..=128).contains(&name.len()) && name.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b));
                if !valid { return Err(CommandError::invalid("Invalid Whisper model name")); }
                next.whisper_model = Some(name.to_owned());
            }
            if let Some(language) = language {
                let choice = if language == "auto" { "any" } else { language };
                settings.insert("selected_languages".into(), json!(super::settings::spoken_languages::normalized(&json!([choice]))));
            }
            next.llm_provider = Some(selected.id().to_owned());
            for (provider, name) in &models { next.set_model(*provider, name.clone()); }
            saved.insert(preferences::KEY.into(), next.to_value());
            Ok(())
        })?;
        store.settings_value()
    };
    if previous_provider != selected { engine.reset_provider_session(); }
    engine.platform.emit(None, "settings-changed", settings);
    engine.provider_settings_changed();
    Ok(engine.provider_settings())
}

fn save_key(engine: &Arc<Engine>, args: &Value) -> CommandResult {
    let provider = requested_provider(engine, args)?;
    let key = args.get("apiKey").and_then(Value::as_str).unwrap_or("").trim();
    if key.is_empty() { return Err(CommandError::invalid("Enter an API key first.")); }
    if key.len() > 8192 || key.chars().any(is_newline) { return Err(CommandError::invalid("Enter a valid API key.")); }
    engine.credentials.write(&api_key_account(provider.id()), key.as_bytes())?;
    {
        let mut session = engine.providers.session.lock().unwrap();
        if engine.preferences().selected_provider() == provider { session.available_models.clear(); }
        session.key_status = "Key saved.".into();
    }
    engine.refresh_model_catalog_in_background(provider);
    engine.provider_settings_changed();
    Ok(engine.provider_settings())
}

fn remove_key(engine: &Arc<Engine>, args: &Value) -> CommandResult {
    let provider = requested_provider(engine, args)?;
    super::recording::cancel_if_using(engine, provider);
    if engine.preferences().selected_provider() == provider { engine.reset_provider_session(); }
    engine.credentials.remove(&api_key_account(provider.id()))?;
    engine.providers.session.lock().unwrap().key_status = "Key removed.".into();
    engine.provider_settings_changed();
    Ok(engine.provider_settings())
}

async fn refresh_models(engine: &Arc<Engine>, args: &Value) -> CommandResult {
    let provider = requested_provider(engine, args)?;
    let catalog = engine.refresh_model_catalog(provider).await?;
    let models: Vec<String> = catalog.featured.iter().chain(&catalog.legacy).map(|c| c.model_id.clone()).collect();
    if provider == engine.preferences().selected_provider() {
        let mut session = engine.providers.session.lock().unwrap();
        session.key_status = format!("{} models available.", models.len());
        session.available_models = models.clone();
    }
    Ok(json!(models))
}

/// Answers from the cache at once; a stale list refreshes in the background and the panel reloads when it lands.
async fn model_catalog(engine: &Arc<Engine>, args: &Value) -> CommandResult {
    let provider = requested_provider(engine, args)?;
    if args.get("refresh").and_then(Value::as_bool) == Some(true) { engine.refresh_model_catalog(provider).await?; }
    else if engine.has_key(provider) && engine.providers.catalogs.lock().unwrap().is_stale(provider, now_ms()) { engine.refresh_model_catalog_in_background(provider); }
    let selected = engine.preferences().saved_model_value(provider);
    let mut catalog = engine.providers.catalog(provider).object(&selected);
    // A model picked through the search is named once this session's OpenRouter list is loaded.
    let label = (provider == Provider::OpenRouter).then(|| engine.providers.directory.lock().unwrap().as_ref()
        .and_then(|models| models.iter().find(|m| m.id == selected).map(|m| m.name.clone()))).flatten();
    catalog["selected_label"] = json!(label);
    Ok(catalog)
}

/// Searches every model OpenRouter offers. The list is public, fetched once per session without the key.
async fn search_openrouter(engine: &Arc<Engine>, args: &Value) -> CommandResult {
    let query = args.get("query").and_then(Value::as_str).unwrap_or("");
    if query.chars().count() > 200 { return Err(CommandError::coded("Shorten the search.", "invalid_query")); }
    let refresh = args.get("refresh").and_then(Value::as_bool) == Some(true);
    let models = engine.openrouter_directory(refresh).await.map_err(|_| CommandError {
        message: "OpenRouter's model list could not be loaded. Try again.".into(), kind: "network", code: "catalog_unavailable", retryable: true,
    })?;
    let (found, total) = catalog::search_openrouter(&models, query, 40);
    let models: Vec<Value> = found.iter().map(|m| json!({"id": m.id, "name": m.name, "context_length": m.context_length, "free": m.is_free})).collect();
    Ok(json!({"models": models, "total": total}))
}

#[cfg(test)]
mod tests;
