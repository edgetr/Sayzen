//! The models and reasoning levels a coding agent's task can run with: `AgentModelCatalog` and `AgentModelLabel` in
//! Sources/Sayzen. The built-in list and the provider's per-model capabilities are separate inputs, so a selected
//! model never inherits another model's levels. Comparisons are byte-exact, as the agents' own CLIs compare.

use serde_json::{json, Value};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentModel {
    pub value: String,
    pub label: String,
    pub reasoning_levels: Vec<String>,
}

impl AgentModel {
    fn object(&self) -> Value { json!({"value": self.value, "label": self.label}) }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Selection {
    pub models: Vec<AgentModel>,
    pub reasoning_levels: Vec<String>,
    pub model: Option<String>,
    pub reasoning: Option<String>,
}

impl Selection {
    pub fn object(&self) -> Value {
        json!({"models": self.models.iter().map(AgentModel::object).collect::<Vec<_>>(), "reasoningLevels": self.reasoning_levels,
               "model": self.model, "reasoning": self.reasoning})
    }
}

pub struct AgentModelCatalog {
    pub agent: String,
    pub models: Vec<AgentModel>,
}

const CLAUDE_FAMILIES: [&str; 4] = ["opus", "sonnet", "haiku", "fable"];

fn claude_models() -> Vec<AgentModel> {
    CLAUDE_FAMILIES.iter().map(|family| {
        let version = if *family == "fable" { ("5-1", "5.1") } else { ("5-5", "5.5") };
        let mut name = family.to_string();
        name[..1].make_ascii_uppercase();
        AgentModel { value: format!("claude-{family}-{}", version.0), label: format!("Claude {name} {}", version.1), reasoning_levels: vec![] }
    }).collect()
}

fn nonempty(value: Option<&str>) -> Option<String> { value.map(str::trim).filter(|v| !v.is_empty()).map(str::to_owned) }

impl AgentModelCatalog {
    pub fn new(agent: &str, models: Option<Vec<AgentModel>>) -> Self {
        let models = models.unwrap_or_else(|| if agent == "claude" { claude_models() } else { vec![] });
        Self { agent: agent.into(), models }
    }

    /// From Codex's `model/list` answer.
    pub fn codex(result: &Value) -> Self {
        let models = result["data"].as_array().map(Vec::as_slice).unwrap_or(&[]).iter().filter_map(|row| {
            let model = row.get("model").and_then(Value::as_str).or_else(|| row.get("id").and_then(Value::as_str)).filter(|m| !m.is_empty())?;
            let levels = row["supportedReasoningEfforts"].as_array().map(Vec::as_slice).unwrap_or(&[]).iter()
                .filter_map(|level| level.get("reasoningEffort").and_then(Value::as_str).map(str::to_owned)).collect();
            Some(AgentModel { value: model.into(), label: row["displayName"].as_str().unwrap_or(model).into(), reasoning_levels: levels })
        }).collect();
        Self::new("codex", Some(models))
    }

    /// T3 Code chooses the model and its reasoning for each thread itself.
    pub fn default_reasoning_levels(&self) -> Vec<String> {
        let levels: &[&str] = match self.agent.as_str() {
            "claude" => &["low", "medium", "high", "xhigh", "max"],
            "codex" => &["minimal", "low", "medium", "high", "xhigh"],
            _ => &[],
        };
        levels.iter().map(|l| l.to_string()).collect()
    }

    pub fn resolve(&self, configured_model: Option<&str>, configured_reasoning: Option<&str>, task_model: Option<&str>, task_reasoning: Option<&str>) -> Selection {
        let configured = self.normalized_configured_model(configured_model);
        let effective = task_model.map(str::to_owned).or_else(|| configured.clone());
        let mut choices = self.models.clone();
        // The configured and the task's model stay offered even when a later catalog no longer lists them.
        for value in [configured.as_deref(), task_model].into_iter().flatten() {
            if !choices.iter().any(|c| c.value == value) {
                choices.push(AgentModel { value: value.into(), label: display(value, &self.agent), reasoning_levels: vec![] });
            }
        }
        let levels = self.reasoning_levels(effective.as_deref());
        let reasoning = nonempty(task_reasoning.or(configured_reasoning))
            .and_then(|value| levels.iter().find(|level| level.eq_ignore_ascii_case(&value)).cloned());
        Selection { models: choices, reasoning_levels: levels, model: effective, reasoning }
    }

    fn reasoning_levels(&self, model: Option<&str>) -> Vec<String> {
        let mut levels: Vec<String> = Vec::new();
        for item in self.models.iter().filter(|item| model.is_none_or(|m| item.value == m)) {
            for level in &item.reasoning_levels { if !levels.contains(level) { levels.push(level.clone()); } }
        }
        if levels.is_empty() { self.default_reasoning_levels() } else { levels }
    }

    /// Claude Code's aliases ("opus") name the current model of their family.
    pub fn normalized_configured_model(&self, value: Option<&str>) -> Option<String> {
        let value = nonempty(value)?;
        if self.agent == "claude" {
            if let Some(index) = CLAUDE_FAMILIES.iter().position(|family| family.eq_ignore_ascii_case(&value)) { return Some(claude_models()[index].value.clone()); }
        }
        Some(value)
    }
}

/// The label shown for an agent's model. Display only: the model's identity is never changed here.
pub fn display(value: &str, agent: &str) -> String {
    let catalog = AgentModelCatalog::new(agent, None);
    let normalized = catalog.normalized_configured_model(Some(value)).unwrap_or_else(|| value.to_owned());
    if let Some(known) = catalog.models.iter().find(|m| m.value == normalized) { return known.label.clone(); }
    humanized(&normalized)
}

/// "gpt-6.1-sol[1m]" -> "GPT-6.1 Sol (1m)"; an 8-digit date is left out.
fn humanized(value: &str) -> String {
    let original = value.trim();
    let (body, suffix) = match original.find('[') {
        Some(bracket) => (&original[..bracket], original[bracket + 1..].trim_end_matches(']').trim()),
        None => (original, ""),
    };
    let numeric = |text: &str| !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit() || b == b'.');
    let parts: Vec<&str> = body.split(['-', '_', ' ']).filter(|p| !p.is_empty()).collect();
    let mut words: Vec<String> = Vec::new();
    let mut index = 0;
    while index < parts.len() {
        let part = parts[index];
        let bytes = part.as_bytes();
        if bytes.len() == 8 && bytes.iter().all(u8::is_ascii_digit) { index += 1; continue; }
        if part.eq_ignore_ascii_case("gpt") {
            match parts.get(index + 1) {
                Some(next) => { words.push(format!("GPT-{next}")); index += 2; }
                None => { words.push("GPT".into()); index += 1; }
            }
            continue;
        }
        if numeric(part) {
            match words.last_mut() {
                Some(previous) if numeric(previous) => { previous.push('.'); previous.push_str(part); }
                _ => words.push(part.into()),
            }
        } else if bytes.len() >= 2 && bytes[0] == b'o' && bytes[1..].iter().all(u8::is_ascii_digit) {
            words.push(part.into());
        } else {
            let mut chars = part.chars();
            if let Some(first) = chars.next() { words.push(first.to_uppercase().chain(chars).collect()); }
        }
        index += 1;
    }
    let mut label = words.join(" ");
    if !suffix.is_empty() { label += &format!(" ({suffix})"); }
    if label.is_empty() { original.to_owned() } else { label }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn claude_aliases_name_the_current_model_and_keep_unknown_ones() {
        let catalog = AgentModelCatalog::new("claude", None);
        let selection = catalog.resolve(Some(" Opus "), Some("HIGH"), None, None);
        assert_eq!(selection.model.as_deref(), Some("claude-opus-5-5"));
        assert_eq!(selection.reasoning.as_deref(), Some("high"));
        let custom = catalog.resolve(Some("claude-sonnet-5-5"), None, Some("claude-sonnet-4-5-20250929[1m]"), Some("bogus"));
        assert_eq!(custom.models.last().unwrap().label, "Claude Sonnet 4.5 (1m)");
        assert_eq!(custom.reasoning, None);
        assert_eq!(custom.object()["reasoningLevels"], json!(["low", "medium", "high", "xhigh", "max"]));
    }

    #[test]
    fn codex_levels_come_from_the_selected_model_only() {
        let catalog = AgentModelCatalog::codex(&json!({"data": [
            {"model": "gpt-6.1-sol", "displayName": "GPT-6.1 Sol", "supportedReasoningEfforts": [{"reasoningEffort": "low"}, {"reasoningEffort": "high"}]},
            {"id": "gpt-6-luna", "supportedReasoningEfforts": [{"reasoningEffort": "minimal"}]}]}));
        let selection = catalog.resolve(Some("gpt-6.1-sol"), Some("minimal"), None, None);
        assert_eq!(selection.reasoning_levels, vec!["low", "high"]);
        assert_eq!(selection.reasoning, None);
        assert_eq!(catalog.resolve(None, None, None, None).reasoning_levels, vec!["low", "high", "minimal"]);
        assert_eq!(display("o4-mini", "codex"), "o4 Mini");
        assert_eq!(display("gpt-6-astra", "codex"), "GPT-6 Astra");
    }
}
