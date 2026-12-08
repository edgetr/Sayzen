//! The provider half of the Mac's `Preferences` (Sources/Sayzen/Models.swift), kept in `frontend-state.json` under
//! `preferences` with the same key names. Keys this engine doesn't use (yet) are kept as they are.

use super::catalog;
use super::client::Provider;
use super::reasoning::{self, Levels};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

pub const KEY: &str = "preferences";
pub const DEFAULT_WHISPER_MODEL: &str = "parakeet-tdt-0.6b-v2";
/// The Mac's default, naming this system instead.
pub const DEFAULT_SYSTEM_PROMPT: &str = "You are Sayzen, a helpful voice assistant on Windows. Answer concisely in the language the user speaks. Do not claim to browse or perform actions you cannot perform.";

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Preferences {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub whisper_model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub llm_provider: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub anthropic_model: Option<String>,
    #[serde(rename = "openAIModel", skip_serializing_if = "Option::is_none")]
    pub openai_model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub open_router_model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub assistant_shared_model: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub assistant_orchestrator_provider: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub assistant_orchestrator_model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub assistant_task_provider: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub assistant_task_model: Option<String>,
    /// How hard Claude and GPT models reason; none is medium.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub anthropic_reasoning: Option<String>,
    #[serde(rename = "openAIReasoning", skip_serializing_if = "Option::is_none")]
    pub openai_reasoning: Option<String>,
    /// Commands' instructions; none is the default, so a better default reaches everyone who never changed it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub system_prompt: Option<String>,
    #[serde(flatten)]
    pub other: Map<String, Value>,
}

impl Preferences {
    /// An unreadable value is the defaults; the store refuses to save over a file it couldn't read anyway.
    pub fn from_saved(value: Option<&Value>) -> Self {
        let mut preferences: Self = value.and_then(|v| serde_json::from_value(v.clone()).ok()).unwrap_or_default();
        // Imported Mac settings cannot enable an unavailable cleanup runtime.
        if preferences.other.contains_key("cleanupEngine") { preferences.other.insert("cleanupEngine".into(), "provider".into()); }
        preferences.other.remove("cleanup_engine");
        preferences
    }

    pub fn to_value(&self) -> Value { serde_json::to_value(self).unwrap_or_else(|_| Value::Object(Map::new())) }

    pub fn selected_provider(&self) -> Provider {
        self.llm_provider.as_deref().and_then(Provider::parse).unwrap_or(Provider::Anthropic)
    }

    pub fn whisper_model(&self) -> &str { self.whisper_model.as_deref().unwrap_or(DEFAULT_WHISPER_MODEL) }

    pub fn system_prompt(&self) -> &str { self.system_prompt.as_deref().unwrap_or(DEFAULT_SYSTEM_PROMPT) }

    /// The picker value as saved, which may be a `latest:<family>` choice.
    pub fn saved_model_value(&self, provider: Provider) -> String {
        let saved = match provider {
            Provider::Anthropic => &self.anthropic_model,
            Provider::OpenAI => &self.openai_model,
            Provider::OpenRouter => &self.open_router_model,
        };
        saved.as_deref().filter(|value| !value.trim().is_empty()).map(str::to_owned).unwrap_or_else(|| catalog::default_value(provider))
    }

    pub fn set_model(&mut self, provider: Provider, value: String) {
        match provider {
            Provider::Anthropic => self.anthropic_model = Some(value),
            Provider::OpenAI => self.openai_model = Some(value),
            Provider::OpenRouter => self.open_router_model = Some(value),
        }
    }

    pub fn reasoning(&self) -> Levels { Levels::from_saved(self.anthropic_reasoning.as_deref(), self.openai_reasoning.as_deref()) }

    pub fn anthropic_reasoning_level(&self) -> &str { self.anthropic_reasoning.as_deref().unwrap_or(reasoning::DEFAULT_LEVEL) }
    pub fn openai_reasoning_level(&self) -> &str { self.openai_reasoning.as_deref().unwrap_or(reasoning::DEFAULT_LEVEL) }

    /// The orchestrator's provider and saved model, or the tasks' when Settings › Assistant gives them their own.
    pub fn assistant_choice(&self, task: bool) -> (Provider, String) {
        let separate = task && self.assistant_shared_model == Some(false);
        let (provider, model) = if separate { (&self.assistant_task_provider, &self.assistant_task_model) }
            else { (&self.assistant_orchestrator_provider, &self.assistant_orchestrator_model) };
        let provider = provider.as_deref().and_then(Provider::parse).unwrap_or_else(|| self.selected_provider());
        let saved = model.as_deref().filter(|m| !m.is_empty()).map(str::to_owned).unwrap_or_else(|| self.saved_model_value(provider));
        (provider, saved)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_macs_key_names_round_trip_and_unknown_keys_stay() {
        let saved = json!({"whisperModel": "small", "llmProvider": "openai", "openAIModel": "gpt-6.1-sol", "openRouterModel": "x/y",
                           "assistantSharedModel": false, "openAIReasoning": "high", "cleanUpText": true});
        let preferences = Preferences::from_saved(Some(&saved));
        assert_eq!(preferences.selected_provider(), Provider::OpenAI);
        assert_eq!(preferences.saved_model_value(Provider::OpenAI), "gpt-6.1-sol");
        assert_eq!(preferences.saved_model_value(Provider::Anthropic), "latest:haiku");
        assert_eq!(preferences.reasoning().openai, "high");
        assert_eq!(preferences.to_value(), saved);
    }

    #[test]
    fn tasks_use_their_own_model_only_when_the_roles_are_separate() {
        let mut preferences = Preferences { llm_provider: Some("openrouter".into()), assistant_task_provider: Some("anthropic".into()),
                                            assistant_task_model: Some("latest:opus".into()), ..Default::default() };
        assert_eq!(preferences.assistant_choice(true), (Provider::OpenRouter, "openrouter/free".into()));
        preferences.assistant_shared_model = Some(false);
        assert_eq!(preferences.assistant_choice(true), (Provider::Anthropic, "latest:opus".into()));
        assert_eq!(preferences.assistant_choice(false).0, Provider::OpenRouter);
    }
}

#[cfg(test)]
mod speech_defaults_tests {
    use super::*;
    #[test]
    fn defaults_and_saved_models_keep_their_family() {
        assert_eq!(Preferences::default().whisper_model(), "parakeet-tdt-0.6b-v2");
        let p = Preferences::from_saved(Some(&serde_json::json!({"whisperModel": "tiny", "cleanupEngine": "on_device"})));
        assert_eq!(p.whisper_model(), "tiny");
        assert_eq!(p.to_value()["cleanupEngine"], "provider");
    }
}
