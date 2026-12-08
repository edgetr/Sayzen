//! The model pickers: `ModelCatalog`, `ModelCatalogBuilder` and `ModelCatalogStore` in
//! Sources/Sayzen/ProviderModelCatalog.swift. Featured Anthropic and OpenAI entries are `latest:<family>`, so a saved
//! choice follows new releases of that family; older models pin an exact ID.

use super::client::Provider;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::cmp::Ordering;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};

pub const LATEST_PREFIX: &str = "latest:";
/// A catalog older than this is refreshed in the background when its picker is opened.
pub const STALE_AFTER_MS: f64 = 6.0 * 60.0 * 60.0 * 1000.0;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ModelChoice {
    pub value: String,
    pub label: String,
    pub model_id: String,
}

impl ModelChoice {
    fn new(value: &str, label: &str, model_id: &str) -> Self { Self { value: value.into(), label: label.into(), model_id: model_id.into() } }
    fn pinned(id: &str, label: &str) -> Self { Self::new(id, label, id) }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ModelCatalog {
    pub featured: Vec<ModelChoice>,
    pub legacy: Vec<ModelChoice>,
    /// Milliseconds since 1970; none for the built-in list.
    pub fetched_at: Option<f64>,
}

impl ModelCatalog {
    /// OpenRouter's picker leads with the free router and also takes any model ID.
    pub fn allows_custom_model(&self) -> bool { self.featured.first().is_some_and(|choice| choice.model_id == FREE_ROUTER_ID) }

    /// `sayzen_get_model_catalog`'s shape, before `selected_label`.
    pub fn object(&self, selected: &str) -> Value {
        let encode = |choices: &[ModelChoice]| choices.iter().map(|c| json!({"value": c.value, "label": c.label, "model_id": c.model_id})).collect::<Vec<_>>();
        json!({"featured": encode(&self.featured), "legacy": encode(&self.legacy), "allows_custom": self.allows_custom_model(),
               "selected": selected, "fetched_at": self.fetched_at})
    }
}

struct Family { key: &'static str, fallback_id: &'static str, fallback_label: &'static str }

impl Family {
    fn value(&self) -> String { format!("{LATEST_PREFIX}{}", self.key) }
    fn fallback(&self) -> ModelChoice { ModelChoice::new(&self.value(), self.fallback_label, self.fallback_id) }
}

// Picker order. The fallback IDs are used until the provider's model list has been fetched once.
const ANTHROPIC_FAMILIES: [Family; 4] = [
    Family { key: "fable", fallback_id: "claude-fable-5-1", fallback_label: "Fable 5.1" },
    Family { key: "opus", fallback_id: "claude-opus-5-5", fallback_label: "Opus 5.5" },
    Family { key: "sonnet", fallback_id: "claude-sonnet-5-5", fallback_label: "Sonnet 5.5" },
    Family { key: "haiku", fallback_id: "claude-haiku-5-5", fallback_label: "Haiku 5.5" },
];
const OPENAI_FAMILIES: [Family; 4] = [
    Family { key: "astra", fallback_id: "gpt-6-astra", fallback_label: "GPT-6 Astra" },
    Family { key: "sol", fallback_id: "gpt-6.1-sol", fallback_label: "GPT-6.1 Sol" },
    Family { key: "terra", fallback_id: "gpt-5.6-terra", fallback_label: "GPT-5.6 Terra" },
    Family { key: "luna", fallback_id: "gpt-6-luna", fallback_label: "GPT-6 Luna" },
];
const FREE_ROUTER_ID: &str = "openrouter/free";
const OPENROUTER_POPULAR_COUNT: usize = 3;

fn free_router() -> ModelChoice { ModelChoice::new(FREE_ROUTER_ID, "Free models router", FREE_ROUTER_ID) }

/// Offered after the free router until OpenRouter's usage rankings are known (they need the person's key).
fn openrouter_recommended() -> Vec<ModelChoice> {
    vec![
        ModelChoice::pinned("anthropic/claude-sonnet-5.5", "Anthropic: Claude Sonnet 5.5"),
        ModelChoice::pinned("google/gemini-3.5-flash", "Google: Gemini 3.5 Flash"),
        ModelChoice::pinned("deepseek/deepseek-v4.1-flash", "DeepSeek: DeepSeek V4.1 Flash"),
    ]
}

/// The newest Haiku and Luna: quick and inexpensive for cleanup and short answers, at medium reasoning. A `latest:`
/// value follows each new release of the family.
pub fn default_value(provider: Provider) -> String {
    match provider {
        Provider::Anthropic => ANTHROPIC_FAMILIES[3].value(),
        Provider::OpenAI => OPENAI_FAMILIES[3].value(),
        Provider::OpenRouter => FREE_ROUTER_ID.into(),
    }
}

pub fn fallback(provider: Provider) -> ModelCatalog {
    let featured = match provider {
        Provider::Anthropic => ANTHROPIC_FAMILIES.iter().map(Family::fallback).collect(),
        Provider::OpenAI => OPENAI_FAMILIES.iter().map(Family::fallback).collect(),
        Provider::OpenRouter => std::iter::once(free_router()).chain(openrouter_recommended()).collect(),
    };
    ModelCatalog { featured, legacy: vec![], fetched_at: None }
}

/// Turns a saved picker value into the model ID sent to the provider.
pub fn resolve(value: &str, provider: Provider, catalog: Option<&ModelCatalog>) -> String {
    if !value.starts_with(LATEST_PREFIX) { return value.to_owned(); }
    let built_in = fallback(provider);
    let find = |catalog: &ModelCatalog| catalog.featured.iter().find(|c| c.value == value).map(|c| c.model_id.clone());
    catalog.and_then(find).or_else(|| find(&built_in)).or_else(|| built_in.featured.first().map(|c| c.model_id.clone())).unwrap_or_else(|| value.to_owned())
}

// Anthropic

pub struct AnthropicModel { pub id: String, pub display_name: String, pub created_at: Option<String> }

/// Newest of each family, then every other model, newest first. Dates are ISO 8601 in UTC, which sort as text.
pub fn anthropic(models: &[AnthropicModel], fetched_at: f64) -> ModelCatalog {
    let mut newest_first: Vec<&AnthropicModel> = models.iter().collect();
    newest_first.sort_by(|a, b| b.created_at.as_deref().unwrap_or("").cmp(a.created_at.as_deref().unwrap_or("")));
    let label = |model: &AnthropicModel| model.display_name.strip_prefix("Claude ").unwrap_or(&model.display_name).to_owned();
    let featured: Vec<ModelChoice> = ANTHROPIC_FAMILIES.iter().map(|family| {
        match newest_first.iter().find(|model| anthropic_family(model) == Some(family.key)) {
            Some(newest) => ModelChoice::new(&family.value(), &label(newest), &newest.id),
            None => family.fallback(),
        }
    }).collect();
    let featured_ids: HashSet<&str> = featured.iter().map(|c| c.model_id.as_str()).collect();
    let legacy = newest_first.iter().filter(|m| !featured_ids.contains(m.id.as_str())).map(|m| ModelChoice::pinned(&m.id, &label(m))).collect();
    ModelCatalog { featured, legacy, fetched_at: Some(fetched_at) }
}

/// "Claude Opus 5.5" -> "opus"; the ID's words for unusual display names.
fn anthropic_family(model: &AnthropicModel) -> Option<&'static str> {
    let keys: Vec<&'static str> = ANTHROPIC_FAMILIES.iter().map(|f| f.key).collect();
    let find = |words: Vec<String>| words.into_iter().find_map(|word| keys.iter().copied().find(|key| *key == word));
    find(model.display_name.to_lowercase().split(' ').map(str::to_owned).collect())
        .or_else(|| find(model.id.split('-').map(str::to_owned).collect()))
}

// OpenAI

pub struct OpenAIModel { pub id: String, pub created: i64 }

/// Chat-capable families only; audio, image, embedding and similar endpoints are left out.
const OPENAI_EXCLUDED: [&str; 14] = ["image", "realtime", "audio", "tts", "transcribe", "whisper", "embedding",
                                      "moderation", "search", "dall-e", "live", "codex", "instruct", "translate"];

/// `gpt-(\d+(?:\.\d+)*)-(\w+)`, whole: the version's numbers and the family word.
fn openai_family(id: &str) -> Option<(Vec<u64>, &str)> {
    let (version, family) = id.strip_prefix("gpt-")?.split_once('-')?;
    let numbers = version.split('.').map(|part| if !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()) { part.parse().ok() } else { None })
        .collect::<Option<Vec<u64>>>()?;
    let word = !family.is_empty() && family.chars().all(|c| c.is_alphanumeric() || c == '_');
    word.then_some((numbers, family))
}

pub fn openai(models: &[OpenAIModel], fetched_at: f64) -> ModelCatalog {
    let mut newest: HashMap<&str, (Vec<u64>, &OpenAIModel)> = HashMap::new();
    for model in models {
        let Some((version, key)) = openai_family(&model.id) else { continue };
        let Some(family) = OPENAI_FAMILIES.iter().find(|f| f.key == key) else { continue };
        if let Some((current, current_model)) = newest.get(family.key) {
            if !is_newer(&version, model.created, current, current_model.created) { continue; }
        }
        newest.insert(family.key, (version, model));
    }
    let featured: Vec<ModelChoice> = OPENAI_FAMILIES.iter().map(|family| match newest.get(family.key) {
        Some((_, model)) => ModelChoice::new(&family.value(), &openai_label(&model.id), &model.id),
        None => family.fallback(),
    }).collect();
    let featured_ids: HashSet<&str> = featured.iter().map(|c| c.model_id.as_str()).collect();
    let mut legacy: Vec<&OpenAIModel> = models.iter().filter(|model| {
        let id = model.id.to_lowercase();
        let reasoning = id.len() >= 2 && id.starts_with('o') && id.as_bytes()[1].is_ascii_digit();
        (id.starts_with("gpt-") || reasoning) && !featured_ids.contains(model.id.as_str()) && !OPENAI_EXCLUDED.iter().any(|word| id.contains(word))
    }).collect();
    legacy.sort_by(|a, b| b.created.cmp(&a.created).then_with(|| a.id.cmp(&b.id)));
    ModelCatalog { featured, legacy: legacy.into_iter().map(|m| ModelChoice::pinned(&m.id, &openai_label(&m.id))).collect(), fetched_at: Some(fetched_at) }
}

fn is_newer(version: &[u64], created: i64, other: &[u64], other_created: i64) -> bool {
    for index in 0..version.len().max(other.len()) {
        let (a, b) = (version.get(index).copied().unwrap_or(0), other.get(index).copied().unwrap_or(0));
        if a != b { return a > b; }
    }
    created > other_created
}

/// "gpt-6.1-sol" -> "GPT-6.1 Sol", "gpt-6-astra-2026-09-03" -> "GPT-6 Astra (2026-09-03)", "o4-mini" -> "o4 Mini".
pub fn openai_label(id: &str) -> String {
    let mut parts: Vec<&str> = id.split('-').filter(|p| !p.is_empty()).collect();
    let mut date = String::new();
    if parts.len() >= 3 {
        let last = &parts[parts.len() - 3..];
        if last.iter().all(|p| p.parse::<i64>().is_ok()) && last[0].chars().count() == 4 {
            date = format!(" ({})", last.join("-"));
            parts.truncate(parts.len() - 3);
        }
    }
    let Some(first) = parts.first() else { return id.to_owned() };
    let gpt = first.to_lowercase() == "gpt" && parts.len() > 1;
    let mut head = if gpt { format!("GPT-{}", parts[1]) } else { (*first).to_owned() };
    for word in &parts[if gpt { 2 } else { 1 }..] {
        let mut chars = word.chars();
        if let Some(initial) = chars.next() { head.push(' '); head.extend(initial.to_uppercase()); head.push_str(chars.as_str()); }
    }
    head + &date
}

// OpenRouter

#[derive(Debug, Clone, PartialEq)]
pub struct OpenRouterModel {
    pub id: String,
    pub name: String,
    pub canonical_slug: Option<String>,
    pub outputs_text: bool,
    pub context_length: Option<u64>,
    pub is_free: bool,
}

/// Reads OpenRouter's `GET /api/v1/models`. Entries without an ID are skipped; a repeated ID keeps the first.
pub fn parse_openrouter_models(data: &[u8]) -> Option<Vec<OpenRouterModel>> {
    let value: Value = serde_json::from_slice(data).ok()?;
    let mut seen = HashSet::new();
    let mut models = Vec::new();
    for model in value.get("data")?.as_array()? {
        let id = model.get("id")?.as_str()?;
        if id.is_empty() || id.chars().count() > 256 || !seen.insert(id.to_owned()) { continue; }
        let zero = |key: &str| model["pricing"][key].as_str().and_then(|p| p.parse::<f64>().ok()) == Some(0.0);
        let name = model["name"].as_str().map(str::trim).filter(|n| !n.is_empty()).map(|n| n.chars().take(200).collect()).unwrap_or_else(|| id.to_owned());
        let outputs_text = model["architecture"]["output_modalities"].as_array().map(|m| m.iter().any(|v| v == "text")).unwrap_or(true);
        models.push(OpenRouterModel {
            id: id.to_owned(), name, canonical_slug: model["canonical_slug"].as_str().map(str::to_owned), outputs_text,
            context_length: model["context_length"].as_u64().filter(|n| *n > 0),
            is_free: id.ends_with(":free") || (zero("prompt") && zero("completion")),
        });
    }
    Some(models)
}

/// Case and accent folding for search, as Foundation's `.caseInsensitive, .diacriticInsensitive` does.
fn fold(text: &str) -> String {
    use unicode_normalization::char::is_combining_mark;
    use unicode_normalization::UnicodeNormalization;
    text.nfd().filter(|c| !is_combining_mark(*c)).collect::<String>().to_lowercase()
}

/// Filters OpenRouter's list as the person types. Every word of the query must appear in the model's name or ID;
/// exact and leading matches come first, then base models before their `:free`-style variants, then by name.
pub fn search_openrouter(models: &[OpenRouterModel], query: &str, limit: usize) -> (Vec<OpenRouterModel>, usize) {
    let phrase = fold(query).split_whitespace().collect::<Vec<_>>().join(" ");
    if phrase.is_empty() { return (vec![], 0); }
    let terms: Vec<&str> = phrase.split(' ').collect();
    let after = |text: &str, separator: &str| text.split_once(separator).map(|(_, rest)| rest.to_owned()).unwrap_or_else(|| text.to_owned());
    let mut matches: Vec<(&OpenRouterModel, u8, bool)> = Vec::new();
    for model in models.iter().filter(|m| m.outputs_text) {
        let (id, name) = (fold(&model.id), fold(&model.name));
        let haystack = format!("{id} {name}");
        if !terms.iter().all(|term| haystack.contains(term)) { continue; }
        let rank = if id == phrase || after(&id, "/") == phrase { 0 }
            else if [id.clone(), name.clone(), after(&id, "/"), after(&name, ": ")].iter().any(|t| t.starts_with(&phrase)) { 1 }
            else if haystack.contains(&phrase) { 2 } else { 3 };
        matches.push((model, rank, model.id.contains(':')));
    }
    matches.sort_by(|a, b| a.1.cmp(&b.1).then(a.2.cmp(&b.2)).then_with(|| natural(&a.0.name, &b.0.name)).then_with(|| a.0.id.cmp(&b.0.id)));
    let total = matches.len();
    (matches.into_iter().take(limit).map(|(model, _, _)| model.clone()).collect(), total)
}

/// Finder-like order (`localizedStandardCompare`): case-insensitive, with runs of digits compared as numbers.
fn natural(left: &str, right: &str) -> Ordering {
    let (mut a, mut b) = (left.chars().peekable(), right.chars().peekable());
    loop {
        match (a.peek().copied(), b.peek().copied()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(x), Some(y)) if x.is_ascii_digit() && y.is_ascii_digit() => {
                let take = |it: &mut std::iter::Peekable<std::str::Chars>| { let mut n = String::new(); while let Some(c) = it.peek().filter(|c| c.is_ascii_digit()) { n.push(*c); it.next(); } n };
                let (m, n) = (take(&mut a), take(&mut b));
                let (m, n) = (m.trim_start_matches('0'), n.trim_start_matches('0'));
                let order = m.len().cmp(&n.len()).then_with(|| m.cmp(n));
                if order != Ordering::Equal { return order; }
            }
            (Some(x), Some(y)) => {
                let order = fold(&x.to_string()).cmp(&fold(&y.to_string()));
                if order != Ordering::Equal { return order; }
                a.next();
                b.next();
            }
        }
    }
}

pub fn openrouter(models: &[OpenRouterModel], rankings: &[(String, f64)], fetched_at: f64) -> ModelCatalog {
    let mut totals: HashMap<String, f64> = HashMap::new();
    for (slug, tokens) in rankings.iter().filter(|(slug, _)| slug != "other") {
        // Variants such as ":free" count toward their base model.
        *totals.entry(slug.split(':').next().unwrap_or("").to_owned()).or_default() += tokens;
    }
    let mut by_slug: HashMap<String, &OpenRouterModel> = HashMap::new();
    for model in models.iter().filter(|m| m.outputs_text && !m.id.starts_with("openrouter/") && !m.id.contains(':')) {
        by_slug.insert(model.canonical_slug.clone().unwrap_or_else(|| model.id.clone()), model);
        by_slug.entry(model.id.clone()).or_insert(model);
    }
    let mut ranked: Vec<(&String, &f64)> = totals.iter().collect();
    ranked.sort_by(|a, b| b.1.partial_cmp(a.1).unwrap_or(Ordering::Equal).then_with(|| a.0.cmp(b.0)));
    let mut seen = HashSet::new();
    let popular: Vec<ModelChoice> = ranked.into_iter().filter_map(|(slug, _)| by_slug.get(slug.as_str()))
        .filter(|m| seen.insert(m.id.clone())).take(OPENROUTER_POPULAR_COUNT).map(|m| ModelChoice::pinned(&m.id, &m.name)).collect();
    // Without rankings, the built-in picks that OpenRouter still lists, under its current names.
    let recommended = if popular.is_empty() {
        let mut listed: HashMap<&str, &OpenRouterModel> = HashMap::new();
        for model in models { listed.entry(model.id.as_str()).or_insert(model); }
        openrouter_recommended().iter().filter_map(|choice| listed.get(choice.model_id.as_str()).map(|m| ModelChoice::pinned(&m.id, &m.name))).collect()
    } else { popular };
    ModelCatalog { featured: std::iter::once(free_router()).chain(recommended).collect(), legacy: vec![], fetched_at: Some(fetched_at) }
}

/// The last fetched catalog per provider, kept in `model-catalogs.json` so pickers and `latest:` choices work offline
/// and at launch. It is a cache: an unreadable file is the built-in lists.
pub struct CatalogStore {
    path: PathBuf,
    catalogs: BTreeMap<String, ModelCatalog>,
}

impl CatalogStore {
    pub fn open(directory: &Path) -> Self {
        let path = directory.join("model-catalogs.json");
        let catalogs = std::fs::read(&path).ok().and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or_default();
        Self { path, catalogs }
    }

    pub fn catalog(&self, provider: Provider) -> ModelCatalog { self.catalogs.get(provider.id()).cloned().unwrap_or_else(|| fallback(provider)) }

    pub fn fetched_at(&self, provider: Provider) -> Option<f64> { self.catalogs.get(provider.id()).and_then(|c| c.fetched_at) }

    pub fn is_stale(&self, provider: Provider, now_ms: f64) -> bool {
        self.fetched_at(provider).is_none_or(|fetched| now_ms - fetched > STALE_AFTER_MS)
    }

    pub fn store(&mut self, provider: Provider, catalog: ModelCatalog) {
        self.catalogs.insert(provider.id().to_owned(), catalog);
        if let Ok(data) = serde_json::to_vec(&self.catalogs) { let _ = crate::engine::settings::write_atomic(&self.path, &data); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn anthropic_model(id: &str, name: &str, created: &str) -> AnthropicModel {
        AnthropicModel { id: id.into(), display_name: name.into(), created_at: Some(created.into()) }
    }

    #[test]
    fn anthropic_features_the_newest_of_each_family() {
        let catalog = anthropic(&[
            anthropic_model("claude-haiku-5-5", "Claude Haiku 5.5", "2026-08-01T00:00:00Z"),
            anthropic_model("claude-haiku-5-7", "Claude Haiku 5.7", "2026-10-01T00:00:00Z"),
            anthropic_model("claude-opus-5-5", "Claude Opus 5.5", "2026-07-01T00:00:00Z"),
            anthropic_model("claude-x-1", "Something", "2026-09-01T00:00:00Z"),
        ], 5.0);
        assert_eq!(catalog.featured[3], ModelChoice::new("latest:haiku", "Haiku 5.7", "claude-haiku-5-7"));
        assert_eq!(catalog.featured[0], ModelChoice::new("latest:fable", "Fable 5.1", "claude-fable-5-1"), "a family not listed keeps its fallback");
        assert_eq!(catalog.legacy.iter().map(|c| c.value.as_str()).collect::<Vec<_>>(), vec!["claude-x-1", "claude-haiku-5-5"]);
        assert_eq!(resolve("latest:haiku", Provider::Anthropic, Some(&catalog)), "claude-haiku-5-7");
        assert_eq!(resolve("latest:haiku", Provider::Anthropic, None), "claude-haiku-5-5");
        assert_eq!(resolve("claude-opus-5-5", Provider::Anthropic, Some(&catalog)), "claude-opus-5-5");
        assert_eq!(resolve("latest:unknown", Provider::OpenAI, None), "gpt-6-astra");
    }

    #[test]
    fn openai_groups_families_and_leaves_out_non_chat_models() {
        let models: Vec<OpenAIModel> = [("gpt-6-luna", 10), ("gpt-6.2-luna", 5), ("gpt-6.2-luna-2026-09-03", 20), ("gpt-6-sol", 3),
            ("gpt-4o-audio-preview", 9), ("o4-mini", 8), ("text-embedding-3", 1), ("dall-e-3", 1), ("gpt-6-codex", 9)]
            .into_iter().map(|(id, created)| OpenAIModel { id: id.into(), created }).collect();
        let catalog = openai(&models, 1.0);
        assert_eq!(catalog.featured[3], ModelChoice::new("latest:luna", "GPT-6.2 Luna", "gpt-6.2-luna"));
        assert_eq!(catalog.featured[1].model_id, "gpt-6-sol");
        assert_eq!(catalog.legacy.iter().map(|c| c.model_id.as_str()).collect::<Vec<_>>(), vec!["gpt-6.2-luna-2026-09-03", "gpt-6-luna", "o4-mini"]);
        assert_eq!(openai_label("gpt-6-astra-2026-09-03"), "GPT-6 Astra (2026-09-03)");
        assert_eq!(openai_label("o4-mini"), "o4 Mini");
    }

    fn router_model(id: &str, name: &str) -> OpenRouterModel {
        OpenRouterModel { id: id.into(), name: name.into(), canonical_slug: None, outputs_text: true, context_length: None, is_free: id.ends_with(":free") }
    }

    #[test]
    fn openrouter_ranks_popular_models_or_falls_back_to_listed_picks() {
        let models = vec![router_model("google/gemini-3.5-flash", "Google: Gemini 3.5 Flash"), router_model("x-ai/grok-5", "xAI: Grok 5"),
                          router_model("x-ai/grok-5:free", "xAI: Grok 5 (free)"), router_model("openrouter/auto", "Auto")];
        let ranked = openrouter(&models, &[("x-ai/grok-5:free".into(), 50.0), ("x-ai/grok-5".into(), 60.0), ("google/gemini-3.5-flash".into(), 100.0), ("other".into(), 1e9)], 1.0);
        assert_eq!(ranked.featured.iter().map(|c| c.model_id.as_str()).collect::<Vec<_>>(), vec!["openrouter/free", "x-ai/grok-5", "google/gemini-3.5-flash"]);
        assert!(ranked.allows_custom_model());
        let unranked = openrouter(&models, &[], 1.0);
        assert_eq!(unranked.featured.iter().map(|c| c.model_id.as_str()).collect::<Vec<_>>(), vec!["openrouter/free", "google/gemini-3.5-flash"]);
    }

    #[test]
    fn openrouter_search_ranks_and_folds() {
        let data = r#"{"data":[
            {"id":"x-ai/grok-5","name":"xAI: Grok 5","context_length":256000,"pricing":{"prompt":"0.000003","completion":"0.000015"}},
            {"id":"x-ai/grok-5:free","name":"xAI: Grok 5 (free)","pricing":{"prompt":"0","completion":"0"}},
            {"id":"mistral/grok-like","name":"Mistral: Grök Like"},
            {"id":"img/maker","name":"Image maker grok","architecture":{"output_modalities":["image"]}},
            {"id":"","name":"nothing"},
            {"id":"x-ai/grok-5","name":"duplicate"}]}"#;
        let models = parse_openrouter_models(data.as_bytes()).unwrap();
        assert_eq!(models.len(), 4);
        assert_eq!(models[0].context_length, Some(256000));
        assert!(models[1].is_free && !models[0].is_free);
        let (found, total) = search_openrouter(&models, "  GROK ", 40);
        assert_eq!(total, 3);
        assert_eq!(found.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), vec!["mistral/grok-like", "x-ai/grok-5", "x-ai/grok-5:free"]);
        assert_eq!(search_openrouter(&models, "grok-5", 40).0[0].id, "x-ai/grok-5");
        assert_eq!(search_openrouter(&models, "   ", 40), (vec![], 0));
        assert_eq!(search_openrouter(&models, "grok", 1).1, 3);
    }

    #[test]
    fn natural_order_compares_numbers_as_numbers() {
        assert_eq!(natural("Model 9", "model 10"), Ordering::Less);
        assert_eq!(natural("a", "B"), Ordering::Less);
    }

    #[test]
    fn the_store_keeps_catalogs_across_launches() {
        let dir = std::env::temp_dir().join(format!("sayzen-catalog-{}", uuid::Uuid::new_v4()));
        let mut store = CatalogStore::open(&dir);
        assert!(store.is_stale(Provider::OpenAI, 0.0));
        assert_eq!(store.catalog(Provider::OpenAI), fallback(Provider::OpenAI));
        let fetched = openai(&[OpenAIModel { id: "gpt-7-luna".into(), created: 1 }], 1_000.0);
        store.store(Provider::OpenAI, fetched.clone());
        let reopened = CatalogStore::open(&dir);
        assert_eq!(reopened.catalog(Provider::OpenAI), fetched);
        assert!(!reopened.is_stale(Provider::OpenAI, 2_000.0));
        assert!(reopened.is_stale(Provider::OpenAI, 1_000.0 + STALE_AFTER_MS + 1.0));
        let _ = std::fs::remove_dir_all(dir);
    }
}
