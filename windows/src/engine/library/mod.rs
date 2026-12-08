//! The Library: History and Insights, the Dictionary, Snippets, Formatting, Commands' presets and the Wispr Flow
//! import, answering the Mac's commands with the Mac's shapes (AppBackend.swift). Most of it lives in
//! `frontend-state.json` through the engine's one `SettingsStore`; History and recordings are sealed files.

pub mod corrections;
pub mod dictionary;
pub mod formatting;
pub mod history;
pub mod import;
pub mod projects;
pub mod prompt;
pub mod snippets;
pub mod toolcard;

pub mod vocabulary;
#[cfg(test)]
mod tests;

pub use history::Transcript;
pub use import::WisprFlowRows;

use super::error::{CommandError, CommandResult};
use super::settings::{Effects, SettingsStore};
use super::{Engine, Surface};
use chrono::{DateTime, Utc};
use serde_json::Value;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use unicode_normalization::UnicodeNormalization;

/// An app installed on this PC, by its executable (`slack.exe`) and the name Windows shows for it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InstalledApp {
    pub exe: String,
    pub name: String,
}

type ProjectFinder = Arc<dyn Fn() -> Vec<projects::Found> + Send + Sync>;

/// What the Library keeps in memory between commands.
pub struct Library {
    history: Mutex<history::HistoryState>,
    suggestions: Mutex<corrections::Suggestions>,
    learned: Mutex<dictionary::LearnedCorrections>,
    active_preset: Mutex<Option<String>>,
    default_presets: Vec<snippets::Preset>,
    project_scan: tokio::sync::Mutex<()>,
    /// Replaces the home folder scan: for tests.
    project_finder: Mutex<Option<ProjectFinder>>,
    schedule_started: AtomicBool,
}

impl Default for Library {
    fn default() -> Self { Self::new() }
}

impl Library {
    pub fn new() -> Self {
        Self {
            history: Mutex::default(), suggestions: Mutex::default(), learned: Mutex::default(), active_preset: Mutex::new(None),
            default_presets: snippets::default_presets(), project_scan: tokio::sync::Mutex::new(()), project_finder: Mutex::new(None),
            schedule_started: AtomicBool::new(false),
        }
    }

    #[cfg(test)]
    pub fn set_project_finder(&self, finder: ProjectFinder) { *self.project_finder.lock().unwrap() = Some(finder); }
}

/// The Library's commands; `None` for any other command.
pub async fn invoke(engine: &Arc<Engine>, command: &str, args: &Value, surface: Surface) -> Option<CommandResult> {
    // Toasts reach only their own commands, as on the Mac.
    if surface == Surface::Toast { return None; }
    if let Some(result) = history::invoke(engine, command, args, surface).await { return Some(result); }
    if let Some(result) = dictionary::invoke(engine, command, args).await { return Some(result); }
    if let Some(result) = snippets::invoke(engine, command, args) { return Some(result); }
    if let Some(result) = formatting::invoke(engine, &engine.library, command, args).await { return Some(result); }
    import::invoke(engine, command, args).await
}

/// Follows a settings change: recordings past a shorter retention go, and project names come back with a scan.
pub fn settings_changed(engine: &Arc<Engine>, effects: Effects) {
    if effects.learn_corrections_off { super::recording::stop_correction_watch(engine); }
    if effects.retention_changed { engine.library.prune_recordings(engine); }
    if effects.project_names_toggled { scan_in_background(engine); }
}

/// After onboarding, project names are looked for at once rather than at the next hourly check.
pub fn onboarding_completed(engine: &Arc<Engine>) { scan_in_background(engine); }

/// A scan now, in the app only (once the schedule runs) and only while project names are on.
fn scan_in_background(engine: &Arc<Engine>) {
    let enabled = engine.settings().get("dictionary_from_projects").and_then(Value::as_bool).unwrap_or(true);
    if !enabled || !engine.library.schedule_started.load(Ordering::SeqCst) { return; }
    let engine = engine.clone();
    tokio::spawn(async move { let _ = engine.library.scan_projects(&engine).await; });
}

/// Starts the background project scans, in the app only: once after onboarding or when this version first runs, then
/// at most daily.
pub fn start_project_schedule(engine: &Arc<Engine>) {
    if engine.library.schedule_started.swap(true, Ordering::SeqCst) { return; }
    let engine = engine.clone();
    tokio::spawn(async move {
        loop {
            if dictionary::project_scan_due(&engine) { let _ = engine.library.scan_projects(&engine).await; }
            tokio::time::sleep(std::time::Duration::from_secs(3_600)).await;
        }
    });
}

/// Reads and changes `frontend-state.json` in one step: `change` returns its result and the keys to save, all saved
/// together or not at all.
pub(crate) fn transact<T>(engine: &Engine, change: impl FnOnce(&SettingsStore) -> Result<(T, Vec<(&'static str, Value)>), CommandError>) -> Result<T, CommandError> {
    let mut store = engine.settings.lock().unwrap();
    let (result, values) = change(&store)?;
    if !values.is_empty() { store.set_saved_values(values)?; }
    Ok(result)
}

/// Dictionary and snippet matching: trimmed, whitespace collapsed, composed.
pub fn cleaned(text: &str) -> String { text.split_whitespace().collect::<Vec<_>>().join(" ").nfc().collect() }
pub fn normalized(text: &str) -> String { cleaned(text).to_lowercase() }

/// A new id in the Mac's form (uppercase UUID).
pub fn new_id() -> String { uuid::Uuid::new_v4().to_string().to_uppercase() }

pub fn words_count(text: &str) -> usize { text.split_whitespace().count() }

pub fn now_seconds() -> f64 { Utc::now().timestamp_millis() as f64 / 1000.0 }

pub fn date_of(seconds: f64) -> DateTime<Utc> {
    DateTime::from_timestamp_millis((seconds * 1000.0) as i64).unwrap_or_default()
}

/// `2026-10-31T12:04:05Z`, as the Mac's `ISO8601DateFormatter` writes it.
pub fn iso8601(date: DateTime<Utc>) -> String { date.format("%Y-%m-%dT%H:%M:%SZ").to_string() }

/// The language Whisper is told to hear: "en", or "auto" when the person chose any language.
pub fn whisper_language(engine: &Engine) -> String {
    if engine.preferences().whisper_model() == "parakeet-tdt-0.6b-v2" { return "en".into(); }
    super::settings::spoken_languages::whisper_language(engine.settings().get("selected_languages").unwrap_or(&Value::Null)).into()
}
