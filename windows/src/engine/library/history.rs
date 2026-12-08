//! History and its recordings, as on the Mac (`HistoryEntry` in Sources/Sayzen/Models.swift, `LocalStore` in
//! Storage.swift, History in AppModel.swift and AppBackend.swift). History is one file, `history.enc`, and each
//! recording one file in `Recordings\`, all sealed with the history key from `credentials.sealed`. A History that
//! can't be opened is never overwritten, except by Delete all.

use super::{date_of, iso8601, new_id, words_count, Library};
use crate::engine::credentials::{open_bytes, seal_bytes};
use crate::engine::error::{CommandError, CommandResult};
use crate::engine::settings::write_atomic;
use crate::engine::{Engine, Surface};
use base64::Engine as _;
use chrono::{Duration as Days, Local, NaiveDate};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::PathBuf;
use std::sync::Arc;

pub const FILE_NAME: &str = "history.enc";
pub const RECORDINGS: &str = "Recordings";
const HISTORY_CONTEXT: &[u8] = b"sayzen-history-v1";
const RECORDING_CONTEXT: &[u8] = b"sayzen-recording-v1";
/// The tool that hands a task to a coding agent; History replies to it like any handoff.
const AGENT_TOOL: &str = "mcp__sayzen__agent_task";

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
pub enum VoiceMode {
    Dictation,
    /// A spoken or typed question: Commands, or a turn of an Assistant conversation.
    #[serde(rename = "Command")]
    Assistant,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct StoredToolEntry {
    pub id: String,
    pub name: String,
    pub arguments: String,
    pub result: String,
    pub status: String,
    #[serde(rename = "serverID", default, skip_serializing_if = "Option::is_none")]
    pub server_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<f64>,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct StoredAssistantEntry {
    pub id: String,
    /// Seconds since 1970.
    pub date: f64,
    pub content: String,
    #[serde(default)]
    pub is_error: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub raw_content: Option<String>,
}

/// One turn: a dictation, a question and its answer, or a conversation's turn. The source app is its executable
/// (`slack.exe`), where the Mac keeps a bundle ID.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct HistoryEntry {
    pub id: String,
    /// Seconds since 1970.
    pub date: f64,
    pub mode: VoiceMode,
    pub text: String,
    pub answer: String,
    pub duration: f64,
    #[serde(rename = "sessionID", default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub raw_text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_app: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_entries: Option<Vec<StoredToolEntry>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selected_text_context: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image_thumbnail: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image_source_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image_source_app: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answer_raw_content: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub additional_assistant_entries: Option<Vec<StoredAssistantEntry>>,
    /// A turn of a hands-free conversation (Assistant), rather than a single held-key question (Commands).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conversation: Option<bool>,
}

impl HistoryEntry {
    pub fn new(mode: VoiceMode, text: impl Into<String>, answer: impl Into<String>, duration: f64) -> Self {
        Self {
            id: new_id(), date: super::now_seconds(), mode, text: text.into(), answer: answer.into(), duration,
            session_id: None, raw_text: None, audio_path: None, source_name: None, source_app: None, error: None, tool_entries: None,
            selected_text_context: None, image_thumbnail: None, image_source_name: None, image_source_app: None,
            answer_raw_content: None, additional_assistant_entries: None, conversation: None,
        }
    }

    /// The session a turn belongs to: its own id for a turn on its own.
    pub fn session_key(&self) -> &str { self.session_id.as_deref().unwrap_or(&self.id) }
}

#[derive(Default)]
pub struct HistoryState {
    loaded: bool,
    healthy: bool,
    entries: Vec<HistoryEntry>,
    /// The entry being heard again, so deleting it stops the retry.
    retrying: Option<String>,
}

fn history_file(engine: &Engine) -> PathBuf { engine.storage.join(FILE_NAME) }
fn recordings(engine: &Engine) -> PathBuf { engine.storage.join(RECORDINGS) }

fn corrupt() -> CommandError {
    CommandError::storage("Saved history could not be read. The existing file was preserved.", "corrupt_history")
}

/// A recording's file name: `<UUID>.enc` and nothing else, so a page can't name another file.
fn valid_audio_name(path: &str) -> bool {
    path.strip_suffix(".enc").is_some_and(|id| uuid::Uuid::parse_str(id).is_ok()) && !path.contains(['/', '\\'])
}

/// The history key, made on first use. A sealed file that exists is never given a new key.
fn history_key(engine: &Engine, create: bool) -> Result<[u8; 32], CommandError> {
    engine.credentials.history_key(create)?.ok_or_else(|| CommandError::storage("The local encryption key is invalid.", "invalid_key"))
}

fn save_entries(engine: &Engine, entries: &[HistoryEntry]) -> Result<(), CommandError> {
    let key = history_key(engine, true)?;
    let plain = serde_json::to_vec(entries).map_err(|e| CommandError::storage(e.to_string(), "encode"))?;
    let sealed = seal_bytes(&plain, &key, HISTORY_CONTEXT)?;
    write_atomic(&history_file(engine), &sealed).map_err(|e| CommandError::storage(format!("History could not be saved: {e}"), "history_write"))
}

fn load_entries(engine: &Engine) -> Result<Vec<HistoryEntry>, CommandError> {
    let file = history_file(engine);
    if !file.exists() { return Ok(vec![]); }
    let key = engine.credentials.history_key(false).ok().flatten().ok_or_else(corrupt)?;
    let data = std::fs::read(&file).map_err(|_| corrupt())?;
    let plain = open_bytes(&data, &key, HISTORY_CONTEXT).ok_or_else(corrupt)?;
    serde_json::from_slice(&plain).map_err(|_| corrupt())
}

fn remove_audio(engine: &Engine, path: &str) {
    if valid_audio_name(path) { let _ = std::fs::remove_file(recordings(engine).join(path)); }
}

fn remove_all_audio(engine: &Engine) {
    for entry in std::fs::read_dir(recordings(engine)).into_iter().flatten().flatten() {
        remove_audio(engine, &entry.file_name().to_string_lossy());
    }
}

/// Seals a recording under its entry's id and returns its file name.
fn save_audio(engine: &Engine, audio: &[u8], id: &str) -> Result<String, CommandError> {
    let key = history_key(engine, true)?;
    let name = format!("{id}.enc");
    let sealed = seal_bytes(audio, &key, RECORDING_CONTEXT)?;
    write_atomic(&recordings(engine).join(&name), &sealed).map_err(|e| CommandError::storage(format!("Audio could not be saved: {e}"), "audio_write"))?;
    Ok(name)
}

pub fn audio_data(engine: &Engine, path: &str) -> Result<Vec<u8>, CommandError> {
    if !valid_audio_name(path) { return Err(corrupt()); }
    let key = engine.credentials.history_key(false).ok().flatten().ok_or_else(corrupt)?;
    let data = std::fs::read(recordings(engine).join(path)).map_err(|_| CommandError::coded("This recording is no longer available.", "missing"))?;
    open_bytes(&data, &key, RECORDING_CONTEXT).ok_or_else(corrupt)
}

/// Settings › Privacy › Keep recordings: days, 0 for always, -1 for never.
fn retention_days(engine: &Engine) -> i64 {
    engine.settings().get("recording_retention_days").and_then(Value::as_f64).map(|d| d as i64).unwrap_or(30)
}

/// Saved turns whose words or answer mention `query`, newest first: the assistant's `search_history` tool.
pub fn search_records(engine: &Engine, query: &str, limit: usize) -> Vec<Value> {
    let state = engine.library.history(engine);
    let needle = query.to_lowercase();
    let mut matching: Vec<&HistoryEntry> = state.entries.iter()
        .filter(|e| needle.is_empty() || e.text.to_lowercase().contains(&needle) || e.answer.to_lowercase().contains(&needle)).collect();
    matching.sort_by(|a, b| b.date.total_cmp(&a.date));
    matching.into_iter().take(limit).map(|e| {
        let date = chrono::DateTime::from_timestamp_millis((e.date * 1000.0) as i64).map(|d| d.to_rfc3339_opts(chrono::SecondsFormat::Secs, true)).unwrap_or_default();
        serde_json::json!({"date": date, "transcript": e.text, "answer": e.answer})
    }).collect()
}

impl Library {
    /// History, read once. Recordings past the retention go as it is read.
    pub(super) fn history(&self, engine: &Engine) -> std::sync::MutexGuard<'_, HistoryState> {
        let mut state = self.history.lock().unwrap();
        if !state.loaded {
            state.loaded = true;
            match load_entries(engine) {
                Ok(entries) => { state.entries = entries; state.healthy = true; }
                Err(_) => { state.healthy = false; }
            }
        }
        prune(engine, &mut state, super::now_seconds());
        state
    }

    /// Adds a turn to History, the dictation pipeline's way in: with History off nothing is kept, and the recording is
    /// kept only while Keep recordings allows. Returns the entry's id when it was kept.
    pub fn append_history(&self, engine: &Engine, mut entry: HistoryEntry, audio: Option<&[u8]>) -> Result<Option<String>, CommandError> {
        self.prune_recordings(engine);
        let keep = engine.settings().get("save_history").and_then(Value::as_bool).unwrap_or(true);
        if !keep { return Ok(None); }
        let keep_audio = retention_days(engine) >= 0;
        let mut state = self.history(engine);
        if !state.healthy { return Err(corrupt()); }
        if let Some(audio) = audio.filter(|a| !a.is_empty() && keep_audio) { entry.audio_path = Some(save_audio(engine, audio, &entry.id)?); }
        let id = entry.id.clone();
        let mut next = state.entries.clone();
        next.insert(0, entry);
        save_entries(engine, &next)?;
        state.entries = next;
        drop(state);
        engine.platform.emit(None, "history-updated", Value::Null);
        Ok(Some(id))
    }

    /// Whether a saved conversation started or continued an agent task (its handoff, or in a hands-free conversation an
    /// `agent_task` call that returned the task), and whether it is a hands-free conversation: History replies only to
    /// its own tasks (`ownsAgentTaskHistory`).
    pub fn agent_task_in_session(&self, engine: &Engine, session: &str, task: &str) -> (bool, bool) {
        let state = self.history(engine);
        let mine: Vec<&HistoryEntry> = state.entries.iter().filter(|e| e.session_id.as_deref() == Some(session)).collect();
        (mine.iter().any(|e| started_task(e, task)), mine.iter().any(|e| e.conversation == Some(true)))
    }

    /// What History holds now, newest first: for other parts' tests.
    #[cfg(test)]
    pub(crate) fn saved_entries(&self, engine: &Engine) -> Vec<HistoryEntry> { self.history(engine).entries.clone() }

    /// A task's result joins the saved turn that started it, under the conversation that asked
    /// (`receiveAgentResult`): its answer, and the result's History shape for the reply box beneath it.
    pub fn receive_agent_result(&self, engine: &Engine, value: &Value) {
        let text = |key: &str| value.get(key).and_then(Value::as_str);
        let (Some(session), Some(task), Some(agent), Some(answer)) = (text("sessionId").and_then(|s| uuid::Uuid::parse_str(s).ok()), text("taskId"), text("agent"), text("answer")) else { return };
        let Ok(raw) = crate::engine::agents::handoff::result_payload(agent, task, text("title").unwrap_or(""), text("outcome").unwrap_or("finished"),
                                                                     value["summary"].as_bool().unwrap_or(false), text("errorKind")) else { return };
        let mut state = self.history(engine);
        if !state.healthy { return; }
        let same_session = |entry: &HistoryEntry| entry.session_id.as_deref().and_then(|s| uuid::Uuid::parse_str(s).ok()) == Some(session);
        let Some(index) = state.entries.iter().position(|e| same_session(e) && started_task(e, task)) else { return };
        let mut next = state.entries.clone();
        let entries = next[index].additional_assistant_entries.get_or_insert_with(Vec::new);
        entries.push(StoredAssistantEntry { id: new_id(), date: super::now_seconds(), content: answer.chars().take(128_000).collect(), is_error: false, raw_content: Some(raw) });
        let excess = entries.len().saturating_sub(128);
        entries.drain(..excess);
        if save_entries(engine, &next).is_err() { return; }
        state.entries = next;
        drop(state);
        engine.platform.emit(None, "history-updated", Value::Null);
    }

    /// Removes recordings older than the retention, keeping their entries and words. With "never", every recording
    /// goes. History is saved first, so a failed save never leaves an entry pointing at a deleted file.
    pub fn prune_recordings(&self, engine: &Engine) {
        let mut state = self.history(engine);
        prune(engine, &mut state, super::now_seconds());
    }

    /// The apps History's sessions began in: name, sessions and the latest, by executable.
    pub(super) fn history_apps(&self, engine: &Engine) -> HashMap<String, (Option<String>, usize, chrono::DateTime<chrono::Utc>)> {
        let state = self.history(engine);
        let mut apps: HashMap<String, (Option<String>, usize, chrono::DateTime<chrono::Utc>)> = HashMap::new();
        for group in groups(&state.entries) {
            let first = earliest(&group);
            let Some(exe) = first.source_app.as_deref().filter(|e| !e.is_empty()) else { continue };
            let date = date_of(first.date);
            let row = apps.entry(exe.to_lowercase()).or_insert((None, 0, date));
            row.1 += 1;
            if date >= row.2 { row.2 = date; row.0 = first.source_name.clone().or(row.0.take()); }
        }
        apps
    }

    fn delete(&self, engine: &Engine, clear_all: bool, matching: impl Fn(&HistoryEntry) -> bool) -> Result<(), CommandError> {
        let mut state = self.history(engine);
        if let Some(retrying) = state.retrying.clone() {
            if state.entries.iter().any(|e| e.id == retrying && (clear_all || matching(e))) { state.retrying = None; }
        }
        if !state.healthy && !clear_all { return Err(corrupt()); }
        let removed: Vec<HistoryEntry> = state.entries.iter().filter(|e| matching(e)).cloned().collect();
        if !clear_all && removed.is_empty() { return Ok(()); }
        let remaining: Vec<HistoryEntry> = if clear_all { vec![] } else { state.entries.iter().filter(|e| !matching(e)).cloned().collect() };
        save_entries(engine, &remaining).map_err(|e| CommandError::storage(format!("History could not be deleted: {}", e.message), "history_write"))?;
        state.entries = remaining;
        state.healthy = true;
        if clear_all {
            remove_all_audio(engine);
        } else {
            let retained: HashSet<&str> = state.entries.iter().filter_map(|e| e.audio_path.as_deref()).collect();
            let gone: HashSet<&str> = removed.iter().filter_map(|e| e.audio_path.as_deref()).collect();
            for path in gone.difference(&retained) { remove_audio(engine, path); }
        }
        Ok(())
    }
}

fn prune(engine: &Engine, state: &mut HistoryState, now: f64) {
    let days = retention_days(engine);
    if days == 0 || !state.healthy { return; }
    let cutoff = if days < 0 { now } else { now - days as f64 * 86_400.0 };
    let mut next = state.entries.clone();
    let mut removed = Vec::new();
    for entry in next.iter_mut().filter(|e| e.date < cutoff) {
        if let Some(path) = entry.audio_path.take() { removed.push(path); }
    }
    if removed.is_empty() || save_entries(engine, &next).is_err() { return; }
    state.entries = next;
    let kept: HashSet<&str> = state.entries.iter().filter_map(|e| e.audio_path.as_deref()).collect();
    for path in removed.iter().filter(|p| !kept.contains(p.as_str())) { remove_audio(engine, path); }
}

fn earliest<'a>(group: &[&'a HistoryEntry]) -> &'a HistoryEntry {
    group.iter().copied().min_by(|a, b| a.date.total_cmp(&b.date)).expect("groups are never empty")
}

/// History's sessions, the most recently active first.
pub fn groups(entries: &[HistoryEntry]) -> Vec<Vec<&HistoryEntry>> {
    let mut by_session: BTreeMap<&str, Vec<&HistoryEntry>> = BTreeMap::new();
    for entry in entries { by_session.entry(entry.session_key()).or_default().push(entry); }
    let mut groups: Vec<Vec<&HistoryEntry>> = by_session.into_values().collect();
    let latest = |group: &Vec<&HistoryEntry>| group.iter().map(|e| e.date).fold(f64::MIN, f64::max);
    groups.sort_by(|a, b| latest(b).total_cmp(&latest(a)));
    groups
}

/// History's three kinds: dictation, Commands (a held-key question and its follow-ups) and Assistant (a hands-free
/// conversation).
pub fn kind_of(group: &[&HistoryEntry]) -> &'static str {
    if group.is_empty() || earliest(group).mode == VoiceMode::Dictation { return "dictation"; }
    if group.iter().any(|e| e.conversation == Some(true)) { "assistant" } else { "command" }
}

fn groups_of_kind<'a>(entries: &'a [HistoryEntry], kind: Option<&Value>) -> Result<Vec<Vec<&'a HistoryEntry>>, CommandError> {
    let all = groups(entries);
    match kind {
        None | Some(Value::Null) => Ok(all),
        Some(value) => {
            let kind = value.as_str().filter(|k| ["dictation", "command", "assistant"].contains(k))
                .ok_or_else(|| CommandError::invalid("Unknown history kind."))?;
            Ok(all.into_iter().filter(|g| kind_of(g) == kind).collect())
        }
    }
}

/// One session as History shows it: the session, then every message in order.
pub fn session_value(turns: &[&HistoryEntry]) -> Value {
    if turns.is_empty() { return json!({"session": {}, "entries": []}); }
    let first = earliest(turns);
    let mut ordered: Vec<&HistoryEntry> = turns.to_vec();
    ordered.sort_by(|a, b| a.date.total_cmp(&b.date));
    let mut rows: Vec<(f64, usize, Value)> = Vec::new();
    let append = |value: Value, date: f64, rows: &mut Vec<(f64, usize, Value)>| { let order = rows.len(); rows.push((date, order, value)); };
    for turn in &ordered {
        let date = iso8601(date_of(turn.date));
        let turn_id = &turn.id;
        let assistant = turn.mode == VoiceMode::Assistant;
        let mut user = json!({"id": format!("{turn_id}-user"), "role": if assistant { Value::from("user") } else { Value::Null },
                              "content": if turn.text.is_empty() { turn.error.clone().unwrap_or_default() } else { turn.text.clone() },
                              "created_at": date, "is_error": turn.error.is_some() && turn.text.is_empty(),
                              "audio_path": turn.audio_path, "raw_content": turn.raw_text});
        if let Some(context) = history_context(turn) { user["context"] = context; }
        append(user, turn.date, &mut rows);
        for tool in turn.tool_entries.iter().flatten() {
            let arguments: Value = serde_json::from_str(&tool.arguments).unwrap_or_else(|_| json!({"input": tool.arguments}));
            let is_error = ["error", "failed", "blocked"].contains(&tool.status.as_str());
            let tool_name = tool.tool_name.clone().unwrap_or_else(|| tool.name.clone());
            let title = tool.title.clone().unwrap_or_else(|| tool.name.clone());
            let payload = super::toolcard::make(tool.server_id.as_deref().unwrap_or("unknown"), &tool_name, &tool.result, is_error);
            let mut entry = json!({"id": tool.id, "name": tool.name, "toolName": tool_name, "toolTitle": title, "label": title,
                                   "serverName": tool.server_name, "serverId": tool.server_id,
                                   "status": if tool.status == "completed" { "success" } else { tool.status.as_str() },
                                   "arguments": arguments, "payload": payload,
                                   "durationMs": tool.duration_ms.filter(|d| d.is_finite() && *d >= 0.0),
                                   "error": if is_error { Value::from(tool.result.clone()) } else { Value::Null }});
            // A task started or followed up in a hands-free conversation: History replies to it like any handoff.
            if tool.name == AGENT_TOOL && !is_error {
                if let Some(handoff) = agent_handoff(&tool.result) { entry["agentHandoff"] = handoff; }
            }
            append(json!({"id": format!("{turn_id}-tool-{}", tool.id), "role": "tool", "content": tool.name, "created_at": date,
                          "is_error": false, "audio_path": null, "raw_content": entry.to_string()}), turn.date, &mut rows);
        }
        if assistant {
            if !turn.answer.is_empty() || turn.answer_raw_content.is_some() {
                append(json!({"id": format!("{turn_id}-assistant"), "role": "assistant", "content": turn.answer, "created_at": date,
                              "is_error": false, "audio_path": null, "raw_content": turn.answer_raw_content}), turn.date, &mut rows);
            }
            for extra in turn.additional_assistant_entries.iter().flatten() {
                append(json!({"id": extra.id, "role": "assistant", "content": extra.content, "created_at": iso8601(date_of(extra.date)),
                              "is_error": extra.is_error, "audio_path": null, "raw_content": extra.raw_content}), extra.date, &mut rows);
            }
        }
        if let Some(error) = turn.error.as_ref().filter(|e| !e.is_empty() && !turn.text.is_empty()) {
            append(json!({"id": format!("{turn_id}-error"), "role": if assistant { Value::from("assistant") } else { Value::Null },
                          "content": error, "created_at": date, "is_error": true, "audio_path": turn.audio_path, "raw_content": null}), turn.date, &mut rows);
        }
    }
    rows.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
    let duration: f64 = turns.iter().map(|t| if t.duration.is_finite() { t.duration.max(0.0) } else { 0.0 }).sum();
    json!({
        "session": {"id": first.session_key(), "created_at": iso8601(date_of(first.date)), "mode": kind_of(turns),
                    "status": if ordered.last().is_some_and(|t| t.error.is_some()) { "failed" } else { "completed" },
                    "app_name": first.source_name.clone().unwrap_or_else(|| "Sayzen".into()), "app_icon_path": null,
                    "audio_duration_ms": (duration * 1000.0) as i64},
        "entries": rows.into_iter().map(|(_, _, value)| value).collect::<Vec<_>>(),
    })
}

fn agent_handoff(result: &str) -> Option<Value> {
    let result: Value = serde_json::from_str(result).ok()?;
    let handoff = result.get("handoff")?;
    let (task, agent) = (handoff.get("taskId")?.as_str()?, handoff.get("agent")?.as_str()?);
    let op = handoff.get("op").and_then(Value::as_str).unwrap_or("");
    if !["start", "reply"].contains(&op) { return None; }
    let mut value = json!({"agent": agent, "taskId": task, "op": op,
                           "title": result.get("title").and_then(Value::as_str).unwrap_or(""),
                           "brief": result.get("brief").and_then(Value::as_str).unwrap_or("")});
    if let Some(refused) = handoff.get("refused").and_then(Value::as_str) { value["refused"] = refused.into(); }
    Some(value)
}

fn history_context(turn: &HistoryEntry) -> Option<Value> {
    let mut context = Map::new();
    let source = |name: Option<&String>| -> Map<String, Value> {
        let mut value = Map::new();
        if let Some(name) = name.filter(|n| !n.is_empty()) { value.insert("name".into(), name.clone().into()); }
        value
    };
    let origin = source(turn.source_name.as_ref());
    if let Some(selected) = turn.selected_text_context.as_ref().filter(|s| !s.trim().is_empty()) {
        context.insert("selectedText".into(), selected.clone().into());
        if !origin.is_empty() { context.insert("source".into(), Value::Object(origin)); }
    }
    if let Some(thumbnail) = turn.image_thumbnail.as_ref().filter(|t| !t.is_empty()) {
        let kind = if turn.image_source_name.as_deref() == Some("screen") { "screen" } else { "clipboard" };
        let mut image = json!({"thumbnailDataUri": thumbnail, "kind": kind});
        let image_source = source(turn.image_source_name.as_ref().or(turn.source_name.as_ref()));
        if !image_source.is_empty() { image["source"] = Value::Object(image_source); }
        context.insert("image".into(), image);
    }
    (!context.is_empty()).then_some(Value::Object(context))
}

fn int_arg(args: &Value, key: &str) -> Option<i64> {
    args.get(key).and_then(|v| v.as_i64().or_else(|| v.as_f64().filter(|f| f.fract() == 0.0 && f.is_finite()).map(|f| f as i64)))
}

fn session_with_icon(engine: &Engine, turns: &[&HistoryEntry]) -> Value {
    let mut value = session_value(turns);
    if let Some(exe) = turns.first().and_then(|t| t.source_app.as_deref()) { value["session"]["app_icon_path"] = engine.platform.app_icon(exe).map(Value::from).unwrap_or(Value::Null); }
    value
}

fn session_id(args: &Value) -> Option<String> {
    args.get("sessionId").and_then(Value::as_str).and_then(|s| uuid::Uuid::parse_str(s).ok()).map(|u| u.to_string().to_uppercase())
}

fn local_day(seconds: f64) -> NaiveDate { date_of(seconds).with_timezone(&Local).date_naive() }

/// Home's figures from History, as on the Mac (Sources/Sayzen/UsageStatistics.swift): spoken dictations that wrote
/// text count; Commands and entries without a recorded duration don't.
pub struct Usage { pub dictations: usize, pub spoken_words: usize, pub written_words: usize, pub speaking_seconds: f64 }

/// The typing speed time saved is measured against.
pub const TYPING_WPM: f64 = 40.0;

impl Usage {
    pub fn new(entries: &[HistoryEntry]) -> Self {
        let mut usage = Usage { dictations: 0, spoken_words: 0, written_words: 0, speaking_seconds: 0.0 };
        for entry in entries.iter().filter(|e| e.mode == VoiceMode::Dictation && e.error.is_none() && e.duration.is_finite() && e.duration > 0.0 && words_count(&e.text) > 0) {
            let written = words_count(&entry.text);
            usage.dictations += 1;
            usage.written_words += written;
            usage.spoken_words += entry.raw_text.as_deref().map(words_count).filter(|w| *w > 0).unwrap_or(written);
            usage.speaking_seconds += entry.duration;
        }
        usage
    }
    pub fn words_per_minute(&self) -> f64 { if self.speaking_seconds > 0.0 { self.spoken_words as f64 / (self.speaking_seconds / 60.0) } else { 0.0 } }
    pub fn time_saved_seconds(&self) -> f64 { (self.written_words as f64 / TYPING_WPM * 60.0 - self.speaking_seconds).max(0.0) }
}

/// Days in a row with something in History, ending today or, before anything is saved today, yesterday.
pub fn current_streak(entries: &[HistoryEntry], today: NaiveDate) -> usize {
    let days: HashSet<NaiveDate> = entries.iter().map(|e| local_day(e.date)).collect();
    let mut day = if days.contains(&today) { today } else { today - Days::days(1) };
    let mut count = 0;
    while days.contains(&day) { count += 1; day -= Days::days(1); }
    count
}

fn best_streak(entries: &[HistoryEntry]) -> usize {
    let mut days: Vec<NaiveDate> = entries.iter().map(|e| local_day(e.date)).collect::<HashSet<_>>().into_iter().collect();
    days.sort();
    let (mut best, mut run, mut previous) = (0, 0, None::<NaiveDate>);
    for day in days {
        run = if previous.is_some_and(|p| day - p == Days::days(1)) { run + 1 } else { 1 };
        best = best.max(run);
        previous = Some(day);
    }
    best
}

fn seconds(entries: &[&HistoryEntry]) -> f64 { entries.iter().map(|e| if e.duration.is_finite() { e.duration.max(0.0) } else { 0.0 }).sum() }

fn analytics(entries: &[HistoryEntry]) -> Value {
    let all: Vec<&HistoryEntry> = entries.iter().collect();
    let days: HashSet<NaiveDate> = entries.iter().map(|e| local_day(e.date)).collect();
    let duration_ms = (seconds(&all) * 1000.0) as i64;
    let usage = Usage::new(entries);
    let groups = groups(entries);
    let commands = groups.iter().filter(|g| g.first().is_some_and(|e| e.mode == VoiceMode::Assistant)).count();
    let total_words: usize = entries.iter().map(|e| words_count(&e.text)).sum();
    let dictation_words: usize = entries.iter().filter(|e| e.mode == VoiceMode::Dictation).map(|e| words_count(&e.text)).sum();
    json!({
        "words_count": {"totals_usage": total_words, "dictation": dictation_words, "commands": total_words - dictation_words},
        "duration": {"speech_total_ms": duration_ms, "non_empty_total_ms": duration_ms, "dictation_ms": (usage.speaking_seconds * 1000.0) as i64},
        "productivity": {"words_per_minute": usage.words_per_minute(), "time_saved_ms": (usage.time_saved_seconds() * 1000.0) as i64,
                         "typing_wpm": TYPING_WPM, "dictations_counted": usage.dictations},
        "engagement": {"current_day_streak": current_streak(entries, Local::now().date_naive()), "active_days_total": days.len(), "best_day_streak": best_streak(entries)},
        "quality": {"command_usage_rate": if groups.is_empty() { 0.0 } else { commands as f64 / groups.len() as f64 }},
        "sessions": {"total": groups.len(), "command": commands, "dictation": groups.len() - commands},
    })
}

fn daily(entries: &[HistoryEntry]) -> Value {
    let mut days: BTreeMap<NaiveDate, Vec<&HistoryEntry>> = BTreeMap::new();
    for entry in entries { days.entry(local_day(entry.date)).or_default().push(entry); }
    Value::Array(days.into_iter().map(|(day, list)| json!({
        "date": day.format("%Y-%m-%d").to_string(),
        "words": list.iter().map(|e| words_count(&e.text)).sum::<usize>(),
        "sessions": list.iter().map(|e| e.session_key()).collect::<HashSet<_>>().len(),
        "speech_ms": (seconds(&list) * 1000.0) as i64,
    })).collect())
}

fn device(entries: &[HistoryEntry]) -> Value {
    let mut apps: HashMap<String, usize> = HashMap::new();
    for group in groups(entries) {
        if let Some(name) = earliest(&group).source_name.clone() { *apps.entry(name).or_default() += 1; }
    }
    let mut rows: Vec<(String, usize)> = apps.into_iter().collect();
    rows.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
    json!({"apps": rows.into_iter().map(|(name, count)| json!({"app_name": name, "sessions": count})).collect::<Vec<_>>()})
}

/// An MP4 container (`ftyp` at byte 4), as the Mac's AAC recordings are; anything else is offered as WAV.
pub fn is_mp4(data: &[u8]) -> bool { data.len() > 8 && &data[4..8] == b"ftyp" }

/// 16-bit PCM WAV of mono samples, how Windows keeps recordings until it compresses them.
pub fn encode_wav(samples: &[f32], rate: u32) -> Vec<u8> {
    let data_length = (samples.len() * 2) as u32;
    let mut out = Vec::with_capacity(44 + data_length as usize);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + data_length).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&rate.to_le_bytes());
    out.extend_from_slice(&(rate * 2).to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_length.to_le_bytes());
    for sample in samples { out.extend_from_slice(&((sample.clamp(-1.0, 1.0) * 32_767.0).round() as i16).to_le_bytes()); }
    out
}

/// A WAV recording (16-bit PCM or 32-bit float) as 16 kHz mono samples, what Whisper hears.
pub fn decode_wav(data: &[u8]) -> Option<Vec<f32>> {
    if data.len() < 12 || &data[..4] != b"RIFF" || &data[8..12] != b"WAVE" { return None; }
    let (mut offset, mut format, mut body) = (12, None, None);
    while offset + 8 <= data.len() {
        let id = &data[offset..offset + 4];
        let size = u32::from_le_bytes(data[offset + 4..offset + 8].try_into().ok()?) as usize;
        let end = (offset + 8).checked_add(size)?.min(data.len());
        let chunk = &data[offset + 8..end];
        if id == b"fmt " && chunk.len() >= 16 {
            let u16_at = |i: usize| u16::from_le_bytes([chunk[i], chunk[i + 1]]);
            format = Some((u16_at(0), u16_at(2).max(1) as usize, u32::from_le_bytes(chunk[4..8].try_into().ok()?), u16_at(14)));
        } else if id == b"data" {
            body = Some(chunk);
        }
        offset = end + (size & 1);
    }
    let ((tag, channels, rate, bits), body) = (format?, body?);
    let frames: Vec<f32> = match (tag, bits) {
        (1, 16) => body.chunks_exact(2 * channels).map(|frame| {
            frame.chunks_exact(2).map(|s| i16::from_le_bytes([s[0], s[1]]) as f32 / 32_768.0).sum::<f32>() / channels as f32
        }).collect(),
        (3, 32) => body.chunks_exact(4 * channels).map(|frame| {
            frame.chunks_exact(4).map(|s| f32::from_le_bytes([s[0], s[1], s[2], s[3]])).sum::<f32>() / channels as f32
        }).collect(),
        _ => return None,
    };
    if rate == 16_000 || frames.is_empty() || rate == 0 { return Some(frames); }
    let step = rate as f64 / 16_000.0;
    let count = (frames.len() as f64 / step) as usize;
    Some((0..count).map(|i| {
        let position = i as f64 * step;
        let index = position as usize;
        let next = frames.get(index + 1).copied().unwrap_or(frames[index]);
        frames[index] + (next - frames[index]) * (position - index as f64) as f32
    }).collect())
}

/// What speech-to-text heard.
#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct Transcript {
    pub text: String,
    /// The language Whisper settled on, when it chose.
    pub language: Option<String>,
}

/// Hears a recording again with the current model, Dictionary and snippets. A conversation turn keeps what it said
/// and did. Commands also answer again on the Mac, which needs the AI providers, not yet on Windows.
async fn retranscribe(engine: &Arc<Engine>, args: &Value) -> CommandResult {
    let library = &engine.library;
    let id = session_id(args).ok_or_else(|| CommandError::invalid("Invalid session ID"))?;
    let audio_path = args.get("audioPath").and_then(Value::as_str).unwrap_or("").to_owned();
    let original = {
        let mut state = library.history(engine);
        if state.retrying.is_some() { return Err(CommandError::invalid("Finish the current recording first.")); }
        let original = state.entries.iter().find(|e| (e.id == id || e.session_id.as_deref() == Some(id.as_str())) && e.audio_path.as_deref() == Some(audio_path.as_str()))
            .cloned().ok_or_else(|| CommandError::invalid("The audio does not belong to this session."))?;
        if original.mode == VoiceMode::Assistant && original.conversation != Some(true) { return Err(CommandError::not_ported("retranscribe_session")); }
        state.retrying = Some(original.id.clone());
        original
    };
    let result = hear_again(engine, &original, &audio_path).await;
    let mut state = library.history(engine);
    let still_ours = state.retrying.as_deref() == Some(original.id.as_str());
    state.retrying = None;
    if !still_ours { return Err(CommandError::coded("The recording was deleted.", "cancelled")); }
    let index = state.entries.iter().position(|e| e.id == original.id && e.audio_path.as_deref() == Some(audio_path.as_str()));
    let Some(index) = index else { return Err(CommandError::coded("The recording was deleted.", "cancelled")) };
    let mut next = state.entries.clone();
    match &result {
        Ok((text, heard)) => {
            next[index].text = text.clone();
            next[index].raw_text = Some(heard.clone());
            if original.conversation != Some(true) { next[index].answer = String::new(); next[index].error = None; next[index].tool_entries = None; }
        }
        Err(error) if error.code == "not_ported" => return Err(error.clone()),
        Err(error) => next[index].error = Some(error.message.clone()),
    }
    if state.healthy && save_entries(engine, &next).is_ok() { state.entries = next; }
    drop(state);
    engine.platform.emit(None, "history-updated", Value::Null);
    result.map(|_| Value::Null)
}

/// The words and Whisper's own text for a recording, with the Dictionary, snippets and the local style.
async fn hear_again(engine: &Arc<Engine>, original: &HistoryEntry, audio_path: &str) -> Result<(String, String), CommandError> {
    let data = audio_data(engine, audio_path)?;
    let samples = decode_wav(&data).ok_or_else(|| CommandError::coded("This recording can't be heard again on Windows.", "unsupported_audio"))?;
    let language = super::whisper_language(engine);
    let platform = engine.platform.clone();
    let heard = tokio::task::spawn_blocking(move || platform.transcribe(samples, &language)).await
        .map_err(|_| CommandError::invalid("Transcription stopped."))??;
    let text = super::super::recording::words::spoken_enter::stripping(heard.text.trim(), false).trim().to_owned();
    if text.is_empty() { return Err(CommandError::coded("Nothing was heard in the recording.", "empty_transcription")); }
    // Commands and the Assistant route by the agent's name, so a misheard "codecs" or "cloud code" is put right first.
    let corrected = if original.mode == VoiceMode::Assistant { crate::engine::agents::names::correct(&text) } else { text.clone() };
    let vocabulary = super::dictionary::vocabulary(engine);
    let snippets = super::snippets::snippets(engine);
    let clipboard: String = engine.platform.clipboard_text().unwrap_or_default().chars().take(128_000).collect();
    let prepared = super::vocabulary::text_rules::prepare_language(&corrected, &vocabulary, &snippets, &super::vocabulary::DynamicContext::new(clipboard), super::vocabulary::text_rules::english(&super::whisper_language(engine),heard.language.as_deref()));
    let mut written = prepared.text.clone();
    // Without the AI providers, Windows cleans up as the Mac does without a key: Whisper's text in the local style.
    if original.mode == VoiceMode::Dictation && !prepared.is_whole_snippet {
        let style = super::formatting::resolved_style(engine, None, None, None);
        written = super::formatting::CleanupPolicy::local(&style).postprocess(&written);
    }
    Ok((written, text))
}

/// Whether a saved entry started or continued the task: its handoff, or in a conversation an agent tool call that
/// returned the task (a turn can start several).
fn started_task(entry: &HistoryEntry, task: &str) -> bool {
    let handoff = entry.answer_raw_content.as_deref().and_then(|raw| serde_json::from_str::<Value>(raw).ok())
        .is_some_and(|value| value["agentHandoff"]["taskId"] == task);
    handoff || (entry.conversation == Some(true) && entry.tool_entries.iter().flatten().any(|tool| tool.name == AGENT_TOOL
        && serde_json::from_str::<Value>(&tool.result).is_ok_and(|value| value["taskId"] == task)))
}

fn missing_recording() -> CommandError { CommandError::coded("This recording is no longer available.", "missing") }

pub async fn invoke(engine: &Arc<Engine>, command: &str, args: &Value, _surface: Surface) -> Option<CommandResult> {
    let library = &engine.library;
    let audio_path = || args.get("audioPath").and_then(Value::as_str).unwrap_or("").to_owned();
    let known_audio = |path: &str| !path.is_empty() && library.history(engine).entries.iter().any(|e| e.audio_path.as_deref() == Some(path));
    Some(match command {
        "get_history" => {
            let page = int_arg(args, "page").unwrap_or(1).max(1) as usize;
            let limit = int_arg(args, "limit").unwrap_or(50).clamp(1, 200) as usize;
            let state = library.history(engine);
            match groups_of_kind(&state.entries, args.get("kind")) {
                Err(error) => Err(error),
                Ok(all) => {
                    let total = all.len();
                    let offset = if page > total / limit + 1 { total } else { ((page - 1) * limit).min(total) };
                    let end = (offset + limit).min(total);
                    Ok(json!({"sessions": all[offset..end].iter().map(|g| session_with_icon(engine, g)).collect::<Vec<_>>(),
                              "pagination": {"has_more": end < total, "page": page, "limit": limit, "total": total}}))
                }
            }
        }
        "get_session_detail" => {
            let state = library.history(engine);
            session_id(args).and_then(|id| groups(&state.entries).into_iter().find(|g| earliest(g).session_key() == id))
                .map(|g| session_with_icon(engine, &g)).ok_or_else(|| CommandError::coded("Session not found", "missing"))
        }
        "search_transcripts" => {
            let query = args.get("query").and_then(Value::as_str).unwrap_or("").trim().to_lowercase();
            let limit = int_arg(args, "limit").unwrap_or(15).clamp(1, 200) as usize;
            let state = library.history(engine);
            groups_of_kind(&state.entries, args.get("kind")).map(|all| Value::Array(all.iter().filter(|group| {
                query.is_empty() || group.iter().any(|e| e.text.to_lowercase().contains(&query) || e.answer.to_lowercase().contains(&query))
            }).take(limit).map(|g| session_with_icon(engine, g)).collect()))
        }
        "delete_history_session" => match session_id(args) {
            None => Err(CommandError::invalid("Invalid session ID")),
            Some(id) => library.delete(engine, false, |e| e.session_key() == id).map(|_| {
                engine.platform.emit(None, "history-updated", Value::Null);
                Value::Null
            }),
        },
        "delete_all_history" => library.delete(engine, true, |_| true).map(|_| {
            engine.platform.emit(None, "history-updated", Value::Null);
            Value::Null
        }),
        "get_audio_data" => {
            let path = audio_path();
            if !known_audio(&path) { return Some(Err(missing_recording())); }
            audio_data(engine, &path).map(|data| base64::engine::general_purpose::STANDARD.encode(data).into())
        }
        "download_audio" => {
            let path = audio_path();
            if !known_audio(&path) { return Some(Err(missing_recording())); }
            let audio = match audio_data(engine, &path) { Ok(audio) => audio, Err(error) => return Some(Err(error)) };
            let (name, filter, extension) = if is_mp4(&audio) { ("Recording.m4a", "MPEG-4 audio", "m4a") } else { ("Recording.wav", "WAV audio", "wav") };
            let platform = engine.platform.clone();
            let picked = tokio::task::spawn_blocking(move || platform.save_file_dialog(name, filter, extension)).await.ok().flatten();
            match picked {
                None => Ok(false.into()),
                Some(destination) => write_atomic(&destination, &audio).map(|_| true.into())
                    .map_err(|e| CommandError::storage(format!("The recording was not saved: {e}"), "write")),
            }
        }
        "retranscribe_session" => retranscribe(engine, args).await,
        "get_analytics" => Ok(analytics(&library.history(engine).entries)),
        "get_analytics_daily" => Ok(daily(&library.history(engine).entries)),
        "get_device_analytics" => Ok(device(&library.history(engine).entries)),
        "get_analytics_rank" => Err(CommandError::invalid("Rankings are not available in Sayzen.")),
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wav_round_trips_and_resamples() {
        let samples: Vec<f32> = (0..1600).map(|i| (i as f32 / 1600.0) - 0.5).collect();
        let decoded = decode_wav(&encode_wav(&samples, 16_000)).unwrap();
        assert_eq!(decoded.len(), 1600);
        assert!((decoded[800] - samples[800]).abs() < 0.001);
        assert_eq!(decode_wav(&encode_wav(&samples, 48_000)).unwrap().len(), 533);
        assert!(decode_wav(b"not audio").is_none());
        assert!(is_mp4(b"\0\0\0\x20ftypM4A "));
    }

    #[test]
    fn streaks_count_days_in_a_row() {
        let today = Local::now().date_naive();
        let at = |days_ago: i64| {
            let mut entry = HistoryEntry::new(VoiceMode::Dictation, "a b", "", 1.0);
            let noon = (today - Days::days(days_ago)).and_hms_opt(12, 0, 0).unwrap().and_local_timezone(Local).unwrap();
            entry.date = noon.timestamp() as f64;
            entry
        };
        let entries = vec![at(1), at(2), at(4), at(5), at(6)];
        assert_eq!(current_streak(&entries, today), 2);
        assert_eq!(best_streak(&entries), 3);
    }

    #[test]
    fn usage_counts_spoken_dictations_only() {
        let mut spoken = HistoryEntry::new(VoiceMode::Dictation, "one two three four", "", 6.0);
        spoken.raw_text = Some("one two three".into());
        let typed = HistoryEntry::new(VoiceMode::Assistant, "what is it", "", 0.0);
        let usage = Usage::new(&[spoken, typed]);
        assert_eq!((usage.dictations, usage.spoken_words, usage.written_words), (1, 3, 4));
        assert_eq!(usage.words_per_minute(), 30.0);
        assert_eq!(usage.time_saved_seconds(), 0.0);
    }
}
