//! How hard the model reasons before it answers (`ReasoningEffort` in Sources/Sayzen/ProviderModelCatalog.swift),
//! chosen per provider in Settings › AI; medium until then. Older models, which don't take the setting, get none,
//! and an OpenAI model that refuses a level is asked without one until another level is chosen.

use std::collections::BTreeSet;
use std::sync::Mutex;

pub const DEFAULT_LEVEL: &str = "medium";
/// What Claude 5 and later accept in `output_config.effort`.
pub const ANTHROPIC_LEVELS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];
/// The `reasoning_effort` values every GPT family Sayzen sends one to accepts.
pub const OPENAI_LEVELS: [&str; 3] = ["low", "medium", "high"];

/// "model level" pairs a model turned down, for this run of Sayzen.
static REFUSED: Mutex<BTreeSet<String>> = Mutex::new(BTreeSet::new());

/// The levels chosen in Settings, carried by each request rather than kept globally, so a request says exactly
/// what it was sent with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Levels {
    pub anthropic: String,
    pub openai: String,
}

impl Default for Levels {
    fn default() -> Self { Self { anthropic: DEFAULT_LEVEL.into(), openai: DEFAULT_LEVEL.into() } }
}

impl Levels {
    /// A missing or unknown level is medium.
    pub fn from_saved(anthropic: Option<&str>, openai: Option<&str>) -> Self {
        let pick = |value: Option<&str>, levels: &[&str]| value.filter(|v| levels.contains(v)).unwrap_or(DEFAULT_LEVEL).to_owned();
        Self { anthropic: pick(anthropic, &ANTHROPIC_LEVELS), openai: pick(openai, &OPENAI_LEVELS) }
    }

    /// `output_config.effort` for Claude Fable, Opus, Sonnet and Haiku 5 and later.
    pub fn anthropic_effort(&self, model: &str) -> Option<String> {
        (anthropic_major(&model.to_lowercase())? >= 5).then(|| self.anthropic.clone())
    }

    /// `reasoning_effort` for the GPT Astra, Sol, Terra and Luna families, version 5 and later.
    pub fn openai_effort(&self, model: &str) -> Option<String> {
        if openai_major(&model.to_lowercase())? < 5 { return None; }
        let refused = REFUSED.lock().unwrap().contains(&format!("{model} {}", self.openai));
        (!refused).then(|| self.openai.clone())
    }
}

/// The model turned down `level`; it is asked without one until another level is chosen.
pub fn refuse(model: &str, level: &str) { REFUSED.lock().unwrap().insert(format!("{model} {level}")); }

fn digits(text: &str) -> bool { !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit()) }

/// `claude-(?:fable|opus|sonnet|haiku)-(\d+)(?:-\d+)*`, whole.
fn anthropic_major(model: &str) -> Option<u64> {
    let rest = model.strip_prefix("claude-")?;
    let mut parts = rest.split('-');
    if !["fable", "opus", "sonnet", "haiku"].contains(&parts.next()?) { return None; }
    let major = parts.next().filter(|p| digits(p))?;
    if !parts.all(digits) { return None; }
    major.parse().ok()
}

/// `gpt-(\d+)(?:\.\d+)*-(?:astra|sol|terra|luna)(?:-[\w-]+)?`, whole.
fn openai_major(model: &str) -> Option<u64> {
    let rest = model.strip_prefix("gpt-")?;
    let (version, rest) = rest.split_once('-')?;
    if !version.split('.').all(digits) { return None; }
    let family = ["astra", "sol", "terra", "luna"].into_iter().find(|family| rest.starts_with(family))?;
    let tail = &rest[family.len()..];
    let word = |c: char| c.is_alphanumeric() || c == '_' || c == '-';
    if !(tail.is_empty() || tail.strip_prefix('-').is_some_and(|t| !t.is_empty() && t.chars().all(word))) { return None; }
    version.split('.').next()?.parse().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_claude_5_and_gpt_5_families_take_a_level() {
        let levels = Levels::from_saved(Some("high"), Some("xhigh"));
        assert_eq!(levels.openai, "medium", "xhigh is not an OpenAI level");
        assert_eq!(levels.anthropic_effort("claude-haiku-5-5").as_deref(), Some("high"));
        assert_eq!(levels.anthropic_effort("Claude-Opus-5-5-20261001").as_deref(), Some("high"));
        assert_eq!(levels.anthropic_effort("claude-sonnet-4-5"), None);
        assert_eq!(levels.anthropic_effort("claude-3-haiku"), None);
        assert_eq!(levels.openai_effort("gpt-6-luna").as_deref(), Some("medium"));
        assert_eq!(levels.openai_effort("gpt-6.1-sol").as_deref(), Some("medium"));
        assert_eq!(levels.openai_effort("gpt-6-astra-2026-09-03").as_deref(), Some("medium"));
        assert_eq!(levels.openai_effort("gpt-4.1-mini"), None);
        assert_eq!(levels.openai_effort("gpt-4-luna"), None);
        assert_eq!(levels.openai_effort("gpt-6-lunar"), None);
    }

    #[test]
    fn a_refused_level_is_left_out_for_that_model_only() {
        let levels = Levels::from_saved(None, Some("low"));
        refuse("gpt-7-terra", "low");
        assert_eq!(levels.openai_effort("gpt-7-terra"), None);
        assert_eq!(Levels::from_saved(None, Some("high")).openai_effort("gpt-7-terra").as_deref(), Some("high"));
    }
}
