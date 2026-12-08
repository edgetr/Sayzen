//! Formatting rules as the engine stores and the Formatting screen edits them, with the Mac's rules
//! (Sources/Sayzen/FormattingRules.swift, FormattingCatalog.swift, FormattingSiteIdentity.swift and
//! DictationCleanupPolicy.swift). Every rule has a look (`mode` raw or ai, `style`, optional `custom_prompt`), and
//! `target.kind` says where it applies: `all_apps` (Everywhere), `category` (one per kind of app), or the person's
//! own `app` or `site`. On Windows an app is named by its executable: `{platform: "windows", kind: "exe", value:
//! "slack.exe"}`, lowercased, since Windows file names ignore case.

use super::{cleaned, transact, InstalledApp, Library};
use crate::engine::error::{CommandError, CommandResult};
use crate::engine::Engine;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

pub const EVERYWHERE_ID: &str = "all-apps";
pub const STYLES: [&str; 3] = ["formal", "casual", "lowercase"];
const PROMPT_LIMIT: usize = 500;
pub const PLATFORM: &str = "windows";
pub const IDENTITY_KIND: &str = "exe";

/// What an app is, for formatting. Each kind has its own built-in way of writing, which the person can restyle.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Category { Email, Messages, Code, Notes }

impl Category {
    pub const ALL: [Category; 4] = [Category::Email, Category::Messages, Category::Code, Category::Notes];

    pub fn raw(self) -> &'static str {
        match self { Category::Email => "email", Category::Messages => "messages", Category::Code => "code", Category::Notes => "notes" }
    }
    pub fn parse(raw: &str) -> Option<Self> { Self::ALL.into_iter().find(|c| c.raw() == raw) }
    /// The rule name stored with the category's rule. The interface shows its own translated name.
    pub fn name(self) -> &'static str {
        match self { Category::Email => "Email", Category::Messages => "Messages", Category::Code => "Code", Category::Notes => "Notes and documents" }
    }
    /// Messages read casual, everything else polished.
    pub fn default_style(self) -> &'static str { if self == Category::Messages { "casual" } else { "formal" } }
}

/// An app or website Sayzen formats out of the box. A website belongs to its app: the app's category, and any change
/// the person makes to the app, apply on the website too.
pub struct CatalogEntry {
    pub category: Category,
    pub exes: &'static [&'static str],
    /// "host" or "host/path": a path matches itself and everything under it.
    pub sites: &'static [&'static str],
    /// The app turns pasted Markdown into formatting (headings, checklists), so notes may use it.
    pub markdown: bool,
}

const fn entry(category: Category, exes: &'static [&'static str], sites: &'static [&'static str]) -> CatalogEntry {
    CatalogEntry { category, exes, sites, markdown: false }
}

/// The Mac's catalog with each app's Windows executable, lowercased. Every name was read on 2026-10-31 from the
/// app's installed files, its official installer's contents, or the vendor's own documentation (docs/WINDOWS-PORT.md
/// lists the sources); an app whose name couldn't be confirmed keeps only its websites until it is. Mac-only apps
/// (Mail, Messages, Xcode, Bear, Pages…) keep only their websites, if any.
pub static CATALOG: &[CatalogEntry] = &[
    entry(Category::Email, &[], &["icloud.com/mail"]),
    entry(Category::Email, &[], &["mail.google.com"]),
    entry(Category::Email, &["outlook.exe", "olk.exe"], &["outlook.live.com", "outlook.office.com", "outlook.office365.com", "outlook.cloud.microsoft"]),
    entry(Category::Email, &["spark desktop.exe"], &[]),
    entry(Category::Email, &[], &["mail.superhuman.com"]),
    entry(Category::Email, &["proton mail.exe"], &["mail.proton.me"]),
    entry(Category::Email, &[], &["app.hey.com"]),
    entry(Category::Email, &["thunderbird.exe"], &[]),
    entry(Category::Email, &[], &["mail.yahoo.com", "app.fastmail.com"]),
    entry(Category::Messages, &["slack.exe"], &["app.slack.com"]),
    entry(Category::Messages, &["discord.exe", "discordptb.exe", "discordcanary.exe"], &["discord.com/channels"]),
    entry(Category::Messages, &["whatsapp.root.exe"], &["web.whatsapp.com"]),
    entry(Category::Messages, &["telegram.exe"], &["web.telegram.org"]),
    entry(Category::Messages, &["signal.exe"], &[]),
    entry(Category::Messages, &["ms-teams.exe", "teams.exe"], &["teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft"]),
    entry(Category::Messages, &[], &["messenger.com", "facebook.com/messages"]),
    entry(Category::Messages, &[], &["chat.google.com", "mail.google.com/chat"]),
    entry(Category::Code, &["claude.exe"], &["claude.ai/code"]),
    // On Windows the Codex app and ChatGPT are one package (`OpenAI.Codex`, ChatGPT.exe), so neither its exe nor its package
    // tells a coding session from a chat: only the website counts.
    entry(Category::Code, &[], &["chatgpt.com/codex"]),
    entry(Category::Code, &["t3 code (beta).exe", "t3 code (nightly).exe"], &[]),
    entry(Category::Code, &["opencode.exe"], &[]),
    entry(Category::Code, &["code.exe", "code - insiders.exe"], &["vscode.dev"]),
    entry(Category::Code, &["zed.exe"], &[]),
    entry(Category::Code, &["devenv.exe"], &[]),
    entry(Category::Code, &["antigravity.exe"], &[]),
    entry(Category::Code, &["sublime_text.exe"], &[]),
    entry(Category::Code, &["idea64.exe", "pycharm64.exe", "webstorm64.exe", "clion64.exe", "goland64.exe", "studio64.exe"], &[]),
    entry(Category::Code, &["windowsterminal.exe"], &[]),
    entry(Category::Code, &["wezterm-gui.exe"], &[]),
    entry(Category::Code, &["alacritty.exe"], &[]),
    entry(Category::Code, &[], &["github.com"]),
    entry(Category::Notes, &[], &["icloud.com/notes"]),
    entry(Category::Notes, &["onenote.exe"], &[]),
    CatalogEntry { category: Category::Notes, exes: &["notion.exe"], sites: &["notion.so", "notion.com"], markdown: true },
    CatalogEntry { category: Category::Notes, exes: &["obsidian.exe"], sites: &[], markdown: true },
    entry(Category::Notes, &[], &["docs.google.com/document"]),
    entry(Category::Notes, &["winword.exe"], &[]),
    entry(Category::Notes, &["notepad.exe"], &[]),
    CatalogEntry { category: Category::Notes, exes: &["craft.exe"], sites: &[], markdown: true },
    entry(Category::Notes, &["evernote.exe"], &[]),
];

/// Every catalogued executable, in catalog order.
pub fn catalog_exes() -> impl Iterator<Item = &'static str> { CATALOG.iter().flat_map(|e| e.exes.iter().copied()) }

pub fn catalog_entry_for_app(exe: Option<&str>) -> Option<&'static CatalogEntry> {
    let exe = exe.filter(|e| !e.is_empty())?.to_lowercase();
    CATALOG.iter().find(|e| e.exes.contains(&exe.as_str()))
}

/// The catalog entry for a page. The longest matching site wins, so mail.google.com/chat is Messages while the rest
/// of mail.google.com is Email.
pub fn catalog_entry_for_site(host: Option<&str>, path: Option<&str>) -> Option<&'static CatalogEntry> {
    let host = normalized_host(host?);
    if host.is_empty() { return None; }
    let path = path.unwrap_or("").to_lowercase();
    let mut best: Option<(&CatalogEntry, usize)> = None;
    for entry in CATALOG {
        for site in entry.sites {
            let (site_host, prefix) = match site.split_once('/') { Some((h, p)) => (h, format!("/{p}")), None => (*site, String::new()) };
            if site_host != host { continue; }
            if !(prefix.is_empty() || path == prefix || path.starts_with(&format!("{prefix}/"))) { continue; }
            if best.is_none_or(|(_, length)| site.chars().count() > length) { best = Some((entry, site.chars().count())); }
        }
    }
    best.map(|(entry, _)| entry)
}

fn normalized_host(host: &str) -> String {
    let lower = host.to_lowercase();
    lower.strip_prefix("www.").map(str::to_owned).unwrap_or(lower)
}

pub fn category_id(category: Category) -> String { format!("category-{}", category.raw()) }

fn object(value: Value) -> Map<String, Value> { match value { Value::Object(map) => map, _ => Map::new() } }

pub fn everywhere_default() -> Map<String, Value> {
    object(json!({"id": EVERYWHERE_ID, "name": "All apps", "target": {"kind": "all_apps"}, "mode": "ai", "style": "formal", "custom_prompt": "", "enabled": true}))
}

pub fn category_default(category: Category) -> Map<String, Value> {
    object(json!({"id": category_id(category), "name": category.name(), "target": {"kind": "category", "category": category.raw()},
                  "mode": "ai", "style": category.default_style(), "custom_prompt": "", "enabled": true}))
}

fn text<'a>(map: &'a Map<String, Value>, key: &str) -> Option<&'a str> { map.get(key).and_then(Value::as_str) }
fn target(rule: &Map<String, Value>) -> Option<&Map<String, Value>> { rule.get("target").and_then(Value::as_object) }

/// The stored rule list in its current shape: one Everywhere, one rule per kind, then one rule per place. Running it
/// again changes nothing. (The Mac also turns its older several-places rules into these; Windows never had them.)
pub fn migrate(stored: &[Value]) -> Vec<Map<String, Value>> {
    let mut everywhere: Option<Map<String, Value>> = None;
    let mut categories: HashMap<Category, Map<String, Value>> = HashMap::new();
    let mut places: Vec<Map<String, Value>> = Vec::new();
    let mut keys = HashSet::new();
    for rule in stored.iter().filter_map(Value::as_object) {
        let Some(target) = target(rule) else { continue };
        match text(target, "kind") {
            Some("all_apps") => { if everywhere.is_none() { everywhere = Some(rule.clone()); } }
            Some("category") => {
                if let Some(category) = text(target, "category").and_then(Category::parse) { categories.entry(category).or_insert_with(|| rule.clone()); }
            }
            Some("app" | "site") => {
                if let Some(key) = place_key(target) { if keys.insert(key) { places.push(rule.clone()); } }
            }
            _ => {}
        }
    }
    let mut rules = vec![everywhere.unwrap_or_else(everywhere_default)];
    rules.extend(Category::ALL.into_iter().map(|c| categories.remove(&c).unwrap_or_else(|| category_default(c))));
    rules.extend(places);
    rules
}

/// The executable a Windows `app` target names.
pub fn exe_of(target: &Map<String, Value>) -> Option<String> {
    if text(target, "kind") != Some("app") { return None; }
    let identity = target.get("identity")?.as_object()?;
    if text(identity, "platform") != Some(PLATFORM) || text(identity, "kind") != Some(IDENTITY_KIND) { return None; }
    text(identity, "value").map(str::to_owned)
}

pub fn identity(exe: &str) -> Value { json!({"platform": PLATFORM, "kind": IDENTITY_KIND, "value": exe.to_lowercase()}) }

/// One key per place, so no app or website has two rules.
pub fn place_key(target: &Map<String, Value>) -> Option<String> {
    match text(target, "kind") {
        Some("app") => {
            let identity = target.get("identity")?.as_object()?;
            Some(format!("app:{}:{}:{}", text(identity, "platform").unwrap_or(""), text(identity, "kind").unwrap_or(""), text(identity, "value").unwrap_or("")))
        }
        Some("site") => text(target, "host").map(|h| format!("site:{h}")),
        _ => None,
    }
}

pub fn valid_scope(scope: &Map<String, Value>) -> Result<Map<String, Value>, CommandError> {
    let label = cleaned(text(scope, "label").unwrap_or(""));
    if text(scope, "kind") == Some("app") {
        if let Some(identity) = scope.get("identity").and_then(Value::as_object) {
            let field = |key: &str| text(identity, key).filter(|v| !v.is_empty());
            if let (Some(platform), Some(kind), Some(value)) = (field("platform"), field("kind"), field("value")) {
                let value = if platform == PLATFORM && kind == IDENTITY_KIND { value.to_lowercase() } else { value.to_owned() };
                let label = if label.is_empty() { value.clone() } else { label };
                return Ok(object(json!({"kind": "app", "identity": {"platform": platform, "kind": kind, "value": value}, "label": label})));
            }
        }
    }
    if text(scope, "kind") == Some("site") {
        if let Some(raw) = text(scope, "host") {
            let host = raw.trim().to_lowercase();
            if !valid_host(&host) { return Err(CommandError::invalid("Enter a valid website host.")); }
            let stored = host.strip_prefix("www.").map(str::to_owned).unwrap_or_else(|| host.clone());
            return Ok(object(json!({"kind": "site", "host": stored, "label": if label.is_empty() { host } else { label }})));
        }
    }
    Err(CommandError::invalid("Invalid formatting application or website."))
}

/// What `https://<host>` would parse to a host: no path, user, query or space, and an optional numeric port.
fn valid_host(host: &str) -> bool {
    if host.is_empty() || host.chars().any(|c| "/@?# ".contains(c)) { return false; }
    let (name, port) = match host.rsplit_once(':') { Some((n, p)) => (n, Some(p)), None => (host, None) };
    !name.is_empty() && port.is_none_or(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()))
        && name.chars().all(|c| c.is_alphanumeric() || "-._~!$&'()*+,;=%".contains(c))
}

/// Validates an add or edit of `draft` against `rules` and returns the rule to store under `id`.
pub fn validated(draft: &Map<String, Value>, id: &str, editing: Option<&Map<String, Value>>, rules: &[Map<String, Value>]) -> Result<Map<String, Value>, CommandError> {
    let invalid = || CommandError::invalid("Invalid formatting rule.");
    let target_value = draft.get("target").and_then(Value::as_object).ok_or_else(invalid)?;
    let kind = text(target_value, "kind").ok_or_else(invalid)?;
    let mode = text(draft, "mode").filter(|m| ["raw", "ai"].contains(m)).ok_or_else(invalid)?;
    let style = text(draft, "style").filter(|s| STYLES.contains(s)).ok_or_else(invalid)?;
    let enabled = draft.get("enabled").and_then(Value::as_bool).ok_or_else(invalid)?;
    let prompt = text(draft, "custom_prompt").unwrap_or("");
    if prompt.chars().count() > PROMPT_LIMIT { return Err(CommandError::invalid("Extra instructions can be at most 500 characters.")); }
    let mut rule = object(json!({"id": id, "mode": mode, "style": style, "custom_prompt": if mode == "raw" { "" } else { prompt.trim() }, "enabled": enabled}));
    let editing_target = editing.and_then(target);
    match kind {
        "all_apps" | "category" => {
            // Everywhere and the kinds are built in: they can be restyled, never added or moved.
            let same = editing_target.is_some_and(|t| text(t, "kind") == Some(kind)
                && (kind == "all_apps" || text(t, "category") == text(target_value, "category")));
            let (Some(editing), true) = (editing, same) else {
                return Err(CommandError::coded("Built-in formatting rules can be changed, but not added.", "built_in"));
            };
            rule.insert("name".into(), editing.get("name").cloned().unwrap_or(Value::Null));
            rule.insert("target".into(), Value::Object(editing_target.cloned().unwrap_or_default()));
        }
        "app" | "site" => {
            let scope = valid_scope(target_value)?;
            let key = place_key(&scope).ok_or_else(|| CommandError::invalid("Invalid formatting application or website."))?;
            if editing_target.is_some_and(|t| place_key(t).as_deref() != Some(key.as_str())) {
                return Err(CommandError::invalid("A rule's app can't be changed."));
            }
            if rules.iter().any(|r| text(r, "id") != Some(id) && target(r).and_then(place_key).as_deref() == Some(key.as_str())) {
                return Err(CommandError::coded("That app already has its own formatting.", "conflict"));
            }
            let category = match draft.get("category") {
                None | Some(Value::Null) => None,
                Some(raw) => Some(raw.as_str().and_then(Category::parse).ok_or_else(|| CommandError::invalid("Invalid kind of app."))?),
            };
            let name = cleaned(text(draft, "name").or_else(|| text(&scope, "label")).unwrap_or(""));
            rule.insert("name".into(), if name.is_empty() { scope.get("label").cloned().unwrap_or(Value::Null) } else { name.into() });
            rule.insert("target".into(), Value::Object(scope));
            rule.insert("category".into(), category.map(|c| Value::from(c.raw())).unwrap_or(Value::Null));
            rule.insert("custom".into(), draft.get("custom").and_then(Value::as_bool).unwrap_or(false).into());
            rule.insert("enabled".into(), true.into());
        }
        _ => return Err(CommandError::invalid("Invalid formatting rule target.")),
    }
    Ok(rule)
}

pub fn is_built_in(rule: &Map<String, Value>) -> bool {
    matches!(target(rule).and_then(|t| text(t, "kind")), Some("all_apps" | "category"))
}

/// The look that applies to one dictation, and the kind of place it goes to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Resolved {
    pub mode: String,
    pub style: String,
    pub custom_prompt: String,
    pub category: Option<Category>,
    /// The app or website turns pasted Markdown into formatting.
    pub markdown: bool,
}

/// Picks the look for the focused app and, in a browser, the page. The most specific wins: the person's own rule for
/// a website, then a catalogued website (following the person's rule for its app, if any), then the person's rule
/// for the app, then the catalogued app's kind, then Everywhere. `None` when Everywhere is off.
pub fn resolve(rules: &[Map<String, Value>], app_exe: Option<&str>, website_host: Option<&str>, website_path: Option<&str>) -> Option<Resolved> {
    let host = website_host.map(normalized_host);
    let app = app_exe.map(str::to_lowercase);
    let markdown = catalog_entry_for_site(host.as_deref(), website_path).or_else(|| catalog_entry_for_app(app.as_deref())).is_some_and(|e| e.markdown);
    let look = |rule: &Map<String, Value>, category: Option<Category>| Resolved {
        mode: text(rule, "mode").unwrap_or("ai").into(), style: text(rule, "style").unwrap_or("formal").into(),
        custom_prompt: text(rule, "custom_prompt").unwrap_or("").into(), category, markdown,
    };
    let enabled = |rule: &&Map<String, Value>| rule.get("enabled").and_then(Value::as_bool) == Some(true);
    let everywhere = rules.iter().filter(enabled).find(|r| target(r).and_then(|t| text(t, "kind")) == Some("all_apps")).map(|r| look(r, None));
    let kind = |category: Category| rules.iter().filter(enabled).find(|r| {
        target(r).is_some_and(|t| text(t, "kind") == Some("category") && text(t, "category") == Some(category.raw()))
    }).map(|r| look(r, Some(category))).or_else(|| everywhere.clone());
    let place = |key: &str| rules.iter().find(|r| target(r).and_then(place_key).as_deref() == Some(key));
    let app_rule = |exe: &str| place(&format!("app:{PLATFORM}:{IDENTITY_KIND}:{exe}"));
    let follow = |rule: &Map<String, Value>| {
        let category = text(rule, "category").and_then(Category::parse);
        if rule.get("custom").and_then(Value::as_bool) == Some(true) { return Some(look(rule, category)); }
        category.map(kind).unwrap_or_else(|| everywhere.clone())
    };
    if let Some(host) = &host {
        if let Some(rule) = place(&format!("site:{host}")) { return follow(rule); }
    }
    if let Some(entry) = catalog_entry_for_site(host.as_deref(), website_path) {
        if let Some(rule) = entry.exes.iter().find_map(|e| app_rule(e)) { return follow(rule); }
        return kind(entry.category);
    }
    if let Some(exe) = app.as_deref().filter(|e| !e.is_empty()) {
        if let Some(rule) = app_rule(exe) { return follow(rule); }
    }
    if let Some(entry) = catalog_entry_for_app(app.as_deref()) { return kind(entry.category); }
    everywhere
}

/// The cleanup prompt for a resolved look: the base, the style, the layout for the kind of place, then the person's
/// own words.
pub fn prompt_for(resolved: &Resolved) -> String {
    super::prompt::system(&resolved.style, resolved.category, resolved.markdown, &resolved.custom_prompt)
}

/// A website's identity for formatting places: lowercase, no www prefix, and an explicit port kept.
pub fn site_host(url: &str) -> Option<String> {
    let (scheme, rest) = url.split_once("://")?;
    if !["http", "https"].contains(&scheme.to_lowercase().as_str()) { return None; }
    let authority = rest.split(['/', '?', '#']).next()?;
    let host_port = authority.rsplit_once('@').map(|(_, h)| h).unwrap_or(authority);
    let (raw, port) = match host_port.rsplit_once(':') {
        Some((h, p)) if !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()) => (h, Some(p)),
        Some((h, "")) => (h, None),
        Some(_) => return None,
        None => (host_port, None),
    };
    let raw = raw.to_lowercase();
    if raw.is_empty() || !raw.chars().all(|c| c.is_ascii_alphanumeric() || "._-".contains(c)) { return None; }
    let host = raw.strip_prefix("www.").unwrap_or(&raw).to_owned();
    if host.is_empty() { return None; }
    Some(match port { Some(port) => format!("{host}:{}", port.parse::<u16>().ok()?), None => host })
}

/// The page's path, lowercased, for the catalog's path-specific sites. Query and fragment are never read.
pub fn site_path(url: &str) -> Option<String> {
    site_host(url)?;
    let rest = url.split_once("://")?.1;
    let after = rest.find(['/', '?', '#']).map(|i| &rest[i..]).unwrap_or("");
    let path = after.split(['?', '#']).next().unwrap_or("");
    Some(path.to_lowercase())
}

/// The dictation cleanup decided once per voice or retry operation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CleanupPolicy {
    pub use_ai: bool,
    pub prompt: String,
    raw_style: Option<String>,
}

/// The Mac's default cleanup prompt (`Preferences.formattingPrompt`).
pub const DEFAULT_CLEANUP_PROMPT: &str = "Fix punctuation, capitalization, and obvious transcription errors. Preserve the speaker's meaning and language. Remove filler words. Return only the corrected text.";

impl CleanupPolicy {
    pub fn postprocess(&self, text: &str) -> String {
        match &self.raw_style { Some(style) => super::vocabulary::text_rules::apply_raw_style(text, style), None => text.to_owned() }
    }

    /// No AI: Whisper's text with the local style rules applied. Used when no provider key is saved.
    pub fn local(style: &str) -> Self { Self { use_ai: false, prompt: String::new(), raw_style: Some(style.into()) } }

    /// `formatting` is the resolved rule's (use AI, prompt); `clean_up_text` and `formatting_prompt` the older global
    /// preference.
    pub fn resolve(clean_up_text: bool, formatting_prompt: &str, formatting: Option<(bool, &str)>, style: &str, required: bool) -> Self {
        // The formatting rule decides first: As spoken (a raw rule) means no AI, even where cleanup is required.
        let use_ai = formatting.map(|f| f.0).unwrap_or(required || clean_up_text);
        if !(required && use_ai) {
            let prompt = formatting.and_then(|(ai, p)| ai.then_some(p)).unwrap_or(formatting_prompt);
            return Self { use_ai, prompt: prompt.into(), raw_style: (!use_ai).then(|| style.into()) };
        }
        // Lowercase is also applied after inference, so the visible style doesn't depend on the provider.
        let raw_style = (style == "lowercase").then(|| style.to_owned());
        if let Some((_, prompt)) = formatting.filter(|(_, p)| !p.trim().is_empty()) {
            return Self { use_ai: true, prompt: prompt.into(), raw_style };
        }
        let base = if formatting_prompt.trim().is_empty() { DEFAULT_CLEANUP_PROMPT } else { formatting_prompt };
        Self { use_ai: true, prompt: format!("{base}\n{}", super::prompt::style_instruction(style)), raw_style }
    }
}

/// The rules as stored, in their current shape.
pub fn rules(engine: &Engine) -> Vec<Map<String, Value>> {
    let store = engine.settings.lock().unwrap();
    migrate(store.saved_value("formattingRules").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]))
}

/// The style and AI cleanup for one dictation's place.
pub fn resolved_style(engine: &Engine, app_exe: Option<&str>, host: Option<&str>, path: Option<&str>) -> String {
    resolve(&rules(engine), app_exe, host, path).map(|r| r.style).unwrap_or_else(|| "formal".into())
}

pub fn resolved_formatting(engine: &Engine, app_exe: Option<&str>, host: Option<&str>, path: Option<&str>) -> (bool, String) {
    match resolve(&rules(engine), app_exe, host, path) {
        Some(resolved) if resolved.mode == "ai" => (true, prompt_for(&resolved)),
        _ => (false, String::new()),
    }
}

/// Called once for a real recording's foreground app and page, even when History is off: the Formatting screen offers
/// the places used most.
pub fn record_use(engine: &Engine, app_exe: Option<&str>, app_name: Option<&str>, website_host: Option<&str>) -> bool {
    let date = super::iso8601(chrono::Utc::now());
    transact(engine, |store| {
        let mut places = store.saved_value("formattingPlaces").and_then(Value::as_object).cloned().unwrap_or_default();
        let mut changed = false;
        if let Some(exe) = app_exe.map(str::trim).filter(|e| !e.is_empty()) {
            let identity = identity(exe);
            let mut apps = places.get("apps").and_then(Value::as_array).cloned().unwrap_or_default();
            let index = apps.iter().position(|a| a.get("identity") == Some(&identity));
            let uses = index.and_then(|i| apps[i].get("uses").and_then(Value::as_i64)).unwrap_or(0) + 1;
            let row = json!({"identity": identity, "name": cleaned(app_name.unwrap_or(exe)), "uses": uses, "last_used_at": date});
            match index { Some(i) => apps[i] = row, None => apps.push(row) }
            places.insert("apps".into(), apps.into());
            changed = true;
        }
        let scope = website_host.and_then(|h| valid_scope(&object(json!({"kind": "site", "host": h}))).ok());
        if let Some(host) = scope.as_ref().and_then(|s| text(s, "host")) {
            let mut sites = places.get("sites").and_then(Value::as_array).cloned().unwrap_or_default();
            let index = sites.iter().position(|s| s.get("host").and_then(Value::as_str) == Some(host));
            let uses = index.and_then(|i| sites[i].get("uses").and_then(Value::as_i64)).unwrap_or(0) + 1;
            let row = json!({"host": host, "uses": uses, "last_used_at": date});
            match index { Some(i) => sites[i] = row, None => sites.push(row) }
            places.insert("sites".into(), sites.into());
            changed = true;
        }
        Ok(((), if changed { vec![("formattingPlaces", Value::Object(places))] } else { vec![] }))
    }).is_ok()
}

fn mutate_rule(engine: &Engine, command: &str, args: &Value) -> Result<(), CommandError> {
    let draft = args.get("draft").and_then(Value::as_object).ok_or_else(|| CommandError::invalid("Invalid formatting rule."))?;
    let editing = command == "edit_formatting_rule";
    let id = if editing { args.get("id").and_then(Value::as_str).unwrap_or("").to_owned() } else { super::new_id() };
    transact(engine, |store| {
        let mut rules = migrate(store.saved_value("formattingRules").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]));
        let index = rules.iter().position(|r| text(r, "id") == Some(id.as_str()));
        if editing && index.is_none() { return Err(CommandError::coded("Formatting rule not found.", "missing")); }
        let rule = validated(draft, &id, index.map(|i| &rules[i]), &rules)?;
        match index { Some(i) => rules[i] = rule, None => rules.push(rule) }
        Ok(((), vec![("formattingRules", rules_value(rules))]))
    })
}

fn rules_value(rules: Vec<Map<String, Value>>) -> Value { Value::Array(rules.into_iter().map(Value::Object).collect()) }

fn name_order(a: &Value, b: &Value) -> std::cmp::Ordering {
    let name = |v: &Value| v.get("name").and_then(Value::as_str).unwrap_or("").to_lowercase();
    name(a).cmp(&name(b))
}

fn installed_by_exe(apps: &[InstalledApp]) -> HashMap<String, &InstalledApp> {
    apps.iter().map(|a| (a.exe.to_lowercase(), a)).collect()
}

/// The apps the Formatting screen lists: every catalogued app installed on this PC, then the person's own apps
/// (installed) and websites, each with what it is and the rule made for it, if any.
fn formatting_apps(engine: &Engine, installed: &[InstalledApp]) -> Vec<Value> {
    let installed = installed_by_exe(installed);
    let places: Vec<Map<String, Value>> = rules(engine).into_iter().filter(|r| !is_built_in(r)).collect();
    let rule_for = |exe: &str| places.iter().find(|p| target(p).and_then(exe_of).as_deref() == Some(exe));
    let mut rows = Vec::new();
    let mut seen = HashSet::new();
    let mut app_row = |exe: &str, rule: Option<&Map<String, Value>>, rows: &mut Vec<Value>| {
        let exe = exe.to_lowercase();
        let Some(app) = installed.get(&exe) else { return };
        if !seen.insert(exe.clone()) { return; }
        let catalog = catalog_entry_for_app(Some(&exe)).map(|e| e.category.raw());
        let category = match rule { Some(rule) => rule.get("category").cloned().unwrap_or(Value::Null), None => catalog.map(Value::from).unwrap_or(Value::Null) };
        rows.push(json!({"key": format!("app:{exe}"), "kind": "app", "identity": identity(&exe), "host": null, "name": app.name,
                         "icon_url": engine.platform.app_icon(&exe), "category": category, "catalog_category": catalog,
                         "rule_id": rule.and_then(|r| r.get("id").cloned()).unwrap_or(Value::Null)}));
    };
    for exe in catalog_exes() { app_row(exe, rule_for(exe), &mut rows); }
    for place in &places {
        let Some(target) = target(place) else { continue };
        if let Some(exe) = exe_of(target) { app_row(&exe, Some(place), &mut rows); continue; }
        let (Some("site"), Some(host)) = (text(target, "kind"), text(target, "host")) else { continue };
        rows.push(json!({"key": format!("site:{host}"), "kind": "site", "identity": null, "host": host,
                         "name": text(place, "name").unwrap_or(host), "icon_url": null,
                         "category": place.get("category").cloned().unwrap_or(Value::Null),
                         "catalog_category": catalog_entry_for_site(Some(host), None).map(|e| e.category.raw()),
                         "rule_id": place.get("id").cloned().unwrap_or(Value::Null)}));
    }
    rows.sort_by(name_order);
    rows
}

fn installed_options(engine: &Engine, installed: Vec<InstalledApp>) -> Vec<Value> {
    let mut seen = HashSet::new();
    let mut rows: Vec<Value> = installed.into_iter().filter(|a| seen.insert(a.exe.to_lowercase())).map(|app| {
        let exe = app.exe.to_lowercase();
        json!({"identity": identity(&exe), "id": exe, "bundle_id": exe, "name": app.name, "icon_path": engine.platform.app_icon(&exe), "icon_url": engine.platform.app_icon(&exe),
               "catalog_category": catalog_entry_for_app(Some(&exe)).map(|e| e.category.raw())})
    }).collect();
    rows.sort_by(name_order);
    rows
}

/// The places used most: what dictation recorded, and the apps History names.
fn place_options(engine: &Engine, library: &Library) -> Value {
    let places = engine.settings.lock().unwrap().saved_value("formattingPlaces").and_then(Value::as_object).cloned().unwrap_or_default();
    let mut apps: HashMap<String, Map<String, Value>> = HashMap::new();
    for row in places.get("apps").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_object) {
        let Some(identity) = row.get("identity").and_then(Value::as_object) else { continue };
        let (Some(exe), Some(uses)) = (text(identity, "value").filter(|v| !v.is_empty()), row.get("uses").and_then(Value::as_i64).filter(|u| *u > 0)) else { continue };
        if text(identity, "platform") != Some(PLATFORM) || text(identity, "kind") != Some(IDENTITY_KIND) { continue; }
        apps.insert(exe.to_owned(), object(json!({"identity": identity, "name": text(row, "name").unwrap_or(exe), "uses": uses,
                                                     "last_used_at": text(row, "last_used_at").unwrap_or("")})));
    }
    for (exe, (name, count, latest)) in library.history_apps(engine) {
        let prior = apps.get(&exe);
        let last_used = super::iso8601(latest);
        let prior_last = prior.and_then(|p| text(p, "last_used_at")).unwrap_or("").to_owned();
        let prior_name = prior.and_then(|p| text(p, "name")).map(str::to_owned);
        let prior_uses = prior.and_then(|p| p.get("uses").and_then(Value::as_i64)).unwrap_or(0);
        apps.insert(exe.clone(), object(json!({"identity": identity(&exe), "name": name.or(prior_name).unwrap_or_else(|| exe.clone()),
                                                 "uses": prior_uses.max(count as i64), "last_used_at": last_used.max(prior_last)})));
    }
    let ranked = |mut rows: Vec<Value>| {
        rows.sort_by(|a, b| {
            let uses = |v: &Value| v.get("uses").and_then(Value::as_i64).unwrap_or(0);
            let last = |v: &Value| v.get("last_used_at").and_then(Value::as_str).unwrap_or("").to_owned();
            uses(b).cmp(&uses(a)).then(last(b).cmp(&last(a)))
        });
        rows
    };
    let sites: Vec<Value> = places.get("sites").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_object).filter_map(|row| {
        let host = text(row, "host")?;
        valid_scope(&object(json!({"kind": "site", "host": host}))).ok()?;
        let uses = row.get("uses").and_then(Value::as_i64).filter(|u| *u > 0)?;
        Some(json!({"host": host, "uses": uses, "last_used_at": text(row, "last_used_at").unwrap_or("")}))
    }).collect();
    json!({"apps": ranked(apps.into_values().map(Value::Object).collect()), "sites": ranked(sites)})
}

pub fn dynamic_tag_previews(context: &super::vocabulary::DynamicContext) -> Value {
    json!({
        "{sz.clipboard}": context.expand("{sz.clipboard}"),
        "{sz.datetime}": context.expand("{sz.datetime}"),
        "{sz.timezone}": context.expand("{sz.timezone}"),
    })
}

/// The installed apps, listed off the async threads: it reads the Start menu, the registry and package manifests.
async fn installed(engine: &Arc<Engine>) -> Vec<InstalledApp> {
    let platform = engine.platform.clone();
    tokio::task::spawn_blocking(move || platform.installed_apps()).await.unwrap_or_default()
}

pub async fn invoke(engine: &Arc<Engine>, library: &Library, command: &str, args: &Value) -> Option<CommandResult> {
    let id = args.get("id").and_then(Value::as_str).unwrap_or("");
    Some(match command {
        "get_formatting_rules" => Ok(rules_value(rules(engine))),
        "add_formatting_rule" | "edit_formatting_rule" => mutate_rule(engine, command, args).map(|_| Value::Null),
        "delete_formatting_rule" => transact(engine, |store| {
            let mut rules = migrate(store.saved_value("formattingRules").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]));
            let rule = rules.iter().find(|r| text(r, "id") == Some(id)).ok_or_else(|| CommandError::coded("Formatting rule not found.", "missing"))?;
            if is_built_in(rule) {
                return Err(CommandError::coded("Built-in formatting rules can be edited or disabled, but not deleted.", "built_in"));
            }
            rules.retain(|r| text(r, "id") != Some(id));
            Ok((Value::Null, vec![("formattingRules", rules_value(rules))]))
        }),
        "get_formatting_place_options" => Ok(place_options(engine, library)),
        "get_formatting_apps" => Ok(Value::Array(formatting_apps(engine, &installed(engine).await))),
        "get_installed_app_options" => Ok(Value::Array(installed_options(engine, installed(engine).await))),
        "get_dynamic_tag_previews" => {
            let clipboard: String = engine.platform.clipboard_text().unwrap_or_default().chars().take(128_000).collect();
            Ok(dynamic_tag_previews(&super::vocabulary::DynamicContext::new(clipboard)))
        }
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rule(value: Value) -> Map<String, Value> { object(value) }

    #[test]
    fn migration_fills_in_the_built_in_rules_once() {
        let rules = migrate(&[]);
        assert_eq!(rules.len(), 5);
        assert_eq!(rules[0]["id"], EVERYWHERE_ID);
        assert_eq!(rules[2]["style"], "casual");
        let again = migrate(&rules.iter().cloned().map(Value::Object).collect::<Vec<_>>());
        assert_eq!(again, rules);
    }

    #[test]
    fn resolving_prefers_the_most_specific_place() {
        let mut rules = migrate(&[]);
        rules.push(rule(json!({"id": "x", "name": "Slack", "target": {"kind": "app", "identity": identity("Slack.exe"), "label": "Slack"},
                               "category": "notes", "custom": true, "mode": "raw", "style": "lowercase", "custom_prompt": "", "enabled": true})));
        let slack = resolve(&rules, Some("SLACK.EXE"), None, None).unwrap();
        assert_eq!((slack.mode.as_str(), slack.style.as_str(), slack.category), ("raw", "lowercase", Some(Category::Notes)));
        // The website follows its app's rule.
        assert_eq!(resolve(&rules, Some("chrome.exe"), Some("www.app.slack.com"), None).unwrap().style, "lowercase");
        assert_eq!(resolve(&rules, None, Some("mail.google.com"), Some("/chat/room")).unwrap().category, Some(Category::Messages));
        assert_eq!(resolve(&rules, None, Some("mail.google.com"), Some("/mail")).unwrap().category, Some(Category::Email));
        assert!(resolve(&rules, Some("notion.exe"), None, None).unwrap().markdown);
        assert_eq!(resolve(&rules, Some("unknown.exe"), None, None).unwrap().category, None);
        rules[0].insert("enabled".into(), false.into());
        assert!(resolve(&rules, Some("unknown.exe"), None, None).is_none());
    }

    #[test]
    fn drafts_are_validated() {
        let rules = migrate(&[]);
        let draft = rule(json!({"target": {"kind": "app", "identity": identity("Code.exe")}, "mode": "ai", "style": "formal", "enabled": true, "category": "code"}));
        let made = validated(&draft, "a", None, &rules).unwrap();
        assert_eq!(made["target"]["label"], "code.exe");
        let added = [rules.clone(), vec![made]].concat();
        assert_eq!(validated(&draft, "b", None, &added).unwrap_err().code, "conflict");
        let built_in = rule(json!({"target": {"kind": "all_apps"}, "mode": "ai", "style": "formal", "enabled": true}));
        assert_eq!(validated(&built_in, "c", None, &rules).unwrap_err().code, "built_in");
        let site = rule(json!({"target": {"kind": "site", "host": "bad host"}, "mode": "ai", "style": "formal", "enabled": true}));
        assert!(validated(&site, "d", None, &rules).is_err());
    }

    #[test]
    fn site_identity_and_cleanup_policy_follow_the_mac() {
        assert_eq!(site_host("https://WWW.Example.com:8080/a?b").as_deref(), Some("example.com:8080"));
        assert_eq!(site_host("file:///C:/x"), None);
        assert_eq!(site_path("https://claude.ai/Code/x?y").as_deref(), Some("/code/x"));
        let local = CleanupPolicy::local("lowercase");
        assert_eq!(local.postprocess("Hello"), "hello");
        let ai = CleanupPolicy::resolve(false, "", None, "casual", true);
        assert!(ai.use_ai && ai.prompt.ends_with("Use a natural, conversational tone."));
        assert!(!CleanupPolicy::resolve(true, "p", Some((false, "")), "formal", true).use_ai);
    }

    #[test]
    fn prompts_carry_the_style_and_layout() {
        let prompt = prompt_for(&Resolved { mode: "ai".into(), style: "casual".into(), custom_prompt: "Be brief.".into(), category: Some(Category::Notes), markdown: true });
        assert!(prompt.contains("Use a natural, conversational tone."));
        assert!(prompt.contains("- [ ] Call the designer"));
        assert!(prompt.ends_with("Return only the text, without the tags.\nBe brief."));
    }
}
