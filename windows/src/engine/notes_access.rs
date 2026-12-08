//! Read-only coding-agent Notes contract; no platform or credential access in the shim.
use super::{
    error::{CommandError, CommandResult},
    notes::{self, Store},
    process, Engine, Surface,
};
use serde_json::{json, Value};
use std::{sync::Arc, time::Duration};
use unicode_segmentation::UnicodeSegmentation;
pub const REQUEST: usize = 64 * 1024;
pub const RESPONSE: usize = 2 * 1024 * 1024;
pub const OFF: &str = "Sayzen isn't letting coding agents read notes. Turn on Settings \u{203a} Agents \u{203a} Let coding agents read your notes.";
pub const INSTRUCTIONS: &str = "Read-only access to the notes the user keeps in Sayzen on this Mac: their own notes, notes Sayzen took for them, and meeting notes. Find notes with search_notes or list_notes, then read one with read_note. The Sayzen app must be open, with Settings › Agents › Let coding agents read your notes on.";
pub const NAMES: [&str; 3] = ["search_notes", "read_note", "list_notes"];
pub fn definitions() -> Value {
    json!([
        {
            "name": "search_notes",
            "title": "Search notes",
            "description": "Search the notes the user keeps in Sayzen (their own notes, notes Sayzen took for them, and meeting notes) for words in the title or text. Every word must appear; case and accents are ignored. Title matches come first, then the newest. Returns each match's id, title, kind, when it last changed (updated_at) and a snippet. An empty query gives the most recent notes.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": {
                        "type": "string",
                        "description": "Words to look for."
                    },
                    "limit": {
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 50,
                        "description": "At most this many notes (default 10)."
                    }
                },
                "required": [
                    "query"
                ],
                "additionalProperties": false
            },
            "annotations": {
                "title": "Search notes",
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            }
        },
        {
            "name": "read_note",
            "title": "Read a note",
            "description": "Read one of the user's notes by its id (from search_notes or list_notes): its title, kind, Markdown text and when it last changed. A long note comes in parts of 60000 characters: when truncated is true, call again with offset set to next_offset. Meeting notes also carry the meeting (its app, times, attendees and transcript turns {speaker: you or them, start, end in seconds, text}); a long transcript comes in pages: while meeting.transcript_next_offset is there, call again with transcript_offset set to it.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "id": {
                        "type": "string",
                        "description": "The note's id."
                    },
                    "transcript_offset": {"type":"integer","minimum":0,"description":"A meeting note's first transcript turn to give, by index (default 0)."},
                    "offset": {
                        "type": "integer",
                        "minimum": 0,
                        "description": "Where to start in the note's text, in characters (default 0)."
                    }
                },
                "required": [
                    "id"
                ],
                "additionalProperties": false
            },
            "annotations": {
                "title": "Read a note",
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            }
        },
        {
            "name": "list_notes",
            "title": "List notes",
            "description": "List the user's notes in Sayzen, newest first: id, title, kind, when each last changed and its first words. kind keeps one kind: note (the user's own), meeting (a meeting's notes) or sayzen (notes Sayzen took for them).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "kind": {
                        "type": "string",
                        "enum": [
                            "note",
                            "meeting",
                            "sayzen"
                        ],
                        "description": "Only notes of this kind."
                    },
                    "limit": {
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 100,
                        "description": "At most this many notes (default 20)."
                    }
                },
                "required": [],
                "additionalProperties": false
            },
            "annotations": {
                "title": "List notes",
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            }
        }
    ])
}
fn count(
    a: &Value,
    k: &str,
    default: usize,
    max: usize,
    min: usize,
) -> Result<usize, CommandError> {
    if a[k].is_null() {
        return Ok(default);
    }
    let n = a[k]
        .as_f64()
        .filter(|n| n.is_finite() && n.fract() == 0. && *n >= min as f64 && *n < 9e15)
        .ok_or_else(|| notes::invalid(&format!("{k} must be a whole number from {min}.")))?;
    Ok((n as usize).min(max))
}
fn iso(t: i64) -> String {
    chrono::DateTime::from_timestamp_millis(t)
        .unwrap_or_default()
        .to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
}
pub fn run(tool: &str, a: &Value, s: &Store) -> CommandResult {
    match tool {
        "search_notes" | "list_notes" => {
            let query = notes::optional(a, "query")?.unwrap_or("");
            if query.graphemes(true).count() > 500 {
                return Err(notes::invalid("That search is too long."));
            }
            let kind = if tool == "list_notes" {
                notes::optional(a, "kind")?
            } else {
                None
            };
            if kind.is_some_and(|k| !["note", "meeting", "sayzen"].contains(&k)) {
                return Err(notes::invalid("kind is note, meeting or sayzen."));
            }
            let limit = count(
                a,
                "limit",
                if tool == "search_notes" { 10 } else { 20 },
                if tool == "search_notes" { 50 } else { 100 },
                1,
            )?;
            let found = if tool == "list_notes" {
                s.list_kind(kind, limit)?
                    .into_iter()
                    .map(|n| (n, String::new()))
                    .collect()
            } else {
                s.search(query, limit)?
            };
            let values=found.into_iter().filter(|(n,_)|kind.is_none_or(|k|n.shown_kind()==k)).take(limit).map(|(n,snippet)|{
                let mut v=json!({"id":n.id,"title":n.title,"kind":n.shown_kind(),"updated_at":iso(n.updated_at)});
                v[if tool=="search_notes"{"snippet"}else{"preview"}]=if tool=="search_notes"{snippet.into()}else{n.list_item()["preview"].clone()};v
            }).collect::<Vec<_>>();
            Ok(json!({"notes":values}))
        }
        "read_note" => {
            let id = notes::optional(a, "id")?.unwrap_or("").trim();
            if id.is_empty() || id.graphemes(true).count() > 100 {
                return Err(notes::invalid(
                    "Name the note by its id (from search_notes or list_notes).",
                ));
            }
            let n = s.note(id)?;
            let length = n.body.graphemes(true).count();
            let offset = count(a, "offset", 0, usize::MAX, 0)?.min(length);
            let body = n
                .body
                .graphemes(true)
                .skip(offset)
                .take(60000)
                .collect::<String>();
            let next = (offset + 60000).min(length);
            let meeting = if let Some(turns) = n.meeting["transcript"].as_array() {
                let offset = count(a, "transcript_offset", 0, usize::MAX, 0)?.min(turns.len());
                let mut meeting = n.meeting.clone();
                let mut page = vec![];
                let mut used = 0;
                // Match MeetingNoteAccess.page: text characters plus 40 per turn, 3/4 of 200000.
                for turn in turns.iter().skip(offset) {
                    let size = turn["text"].as_str().unwrap_or("").graphemes(true).count() + 40;
                    if !page.is_empty() && used + size > 150000 { break; }
                    page.push(turn.clone());
                    used += size;
                }
                let next = offset + page.len();
                meeting["transcript"] = json!(page);
                meeting["transcript_offset"] = offset.into();
                meeting["transcript_total"] = turns.len().into();
                if next < turns.len() { meeting["transcript_next_offset"] = next.into(); }
                meeting
            } else if serde_json::to_vec(&json!([n.meeting]))
                .unwrap_or_default()
                .len()
                <= 200000
            {
                n.meeting.clone()
            } else {
                json!({"omitted":"The meeting's details are too long to send here."})
            };
            let mut v = json!({"id":n.id,"title":n.title,"kind":n.shown_kind(),"created_at":iso(n.created_at),"updated_at":iso(n.updated_at),"body":body,"length":length,"offset":offset,"truncated":next<length,"meeting":meeting});
            if next < length {
                v["next_offset"] = json!(next)
            }
            Ok(v)
        }
        _ => Err(notes::invalid("Unknown tool.")),
    }
}
pub fn encode(v: &Value) -> Vec<u8> {
    let mut b = serde_json::to_vec(v).unwrap();
    if b.len() >= RESPONSE {
        b = br#"{"ok":false,"error":"Sayzen's answer is too long."}"#.to_vec()
    }
    b.push(b'\n');
    b
}
#[derive(Default)]
pub struct Protocol {
    pub client: String,
}
impl Protocol {
    pub fn handle(
        &mut self,
        line: &str,
        call: &mut impl FnMut(&str, &Value, &str) -> (String, bool),
    ) -> Option<Value> {
        let parsed = if line.len() <= 1024 * 1024 {
            serde_json::from_str::<Value>(line).ok()
        } else {
            None
        };
        let Some(v) = parsed else {
            return Some(error(Value::Null, -32700, "Parse error"));
        };
        if let Some(batch) = v.as_array() {
            if batch.is_empty() {
                return Some(error(Value::Null, -32600, "Invalid Request"));
            }
            let answers = batch
                .iter()
                .filter_map(|m| self.message(m, call))
                .collect::<Vec<_>>();
            return if answers.is_empty() {
                None
            } else {
                Some(json!(answers))
            };
        }
        self.message(&v, call)
    }
    fn message(
        &mut self,
        m: &Value,
        call: &mut impl FnMut(&str, &Value, &str) -> (String, bool),
    ) -> Option<Value> {
        if !m.is_object() {
            return Some(error(Value::Null, -32600, "Invalid Request"));
        }
        let id = m.get("id");
        if id.is_some_and(|i| !i.is_number() && !i.is_string()) {
            return Some(error(Value::Null, -32600, "Invalid Request"));
        }
        if m["jsonrpc"] != "2.0" || !m["method"].is_string() {
            if m.get("method").is_none() && (m.get("result").is_some() || m.get("error").is_some())
            {
                return None;
            }
            return id.map(|i| error(i.clone(), -32600, "Invalid Request"));
        }
        let id = id?.clone();
        let p = &m["params"];
        let result = match m["method"].as_str().unwrap() {
            "initialize" => {
                self.client = p["clientInfo"]["name"]
                    .as_str()
                    .unwrap_or("")
                    .chars()
                    .take(100)
                    .collect();
                let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
                let requested = p["protocolVersion"].as_str().unwrap_or("");
                json!({"protocolVersion":if versions.contains(&requested){requested}else{versions[0]},"capabilities":{"tools":{"listChanged":false}},"serverInfo":{"name":"sayzen-notes","title":"Sayzen notes","version":env!("CARGO_PKG_VERSION")},"instructions":INSTRUCTIONS})
            }
            "ping" => json!({}),
            "tools/list" => json!({"tools":definitions()}),
            "tools/call" => {
                let name = p["name"].as_str().unwrap_or("");
                if !NAMES.contains(&name)
                    || (!p["arguments"].is_null() && !p["arguments"].is_object())
                {
                    return Some(error(id, -32602, "Unknown tool or invalid arguments"));
                }
                let a = if p["arguments"].is_null() {
                    json!({})
                } else {
                    p["arguments"].clone()
                };
                let (text, is_error) = call(name, &a, &self.client);
                json!({"content":[{"type":"text","text":text}],"isError":is_error})
            }
            _ => return Some(error(id, -32601, "Method not found")),
        };
        Some(json!({"jsonrpc":"2.0","id":id,"result":result}))
    }
}
fn error(id: Value, code: i32, message: &str) -> Value {
    json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":message}})
}
#[derive(Default)]
pub struct Access {
    pub listening: bool,
    pub error: Option<String>,
    pub clients: Vec<Value>,
    pub task: Option<tokio::task::JoinHandle<()>>,
    pub stop: Option<tokio::sync::oneshot::Sender<()>>,
}
pub fn status(e: &Engine) -> Value {
    let a = e.notes_access.lock().unwrap();
    let exe = std::env::current_exe().unwrap_or_default();
    json!({"enabled":e.settings()["notes_agent_access"]==true,"listening":a.listening,"error":a.error,"server_name":"sayzen-notes","command":format!("\"{}\" mcp",exe.display()),"placement_problem":placement(&exe),"agents":[{"id":"claude","name":"Claude Code","installed":e.platform.search_path().resolve("claude").is_some()},{"id":"codex","name":"Codex","installed":e.platform.search_path().resolve("codex").is_some()}],"clients":a.clients})
}
pub fn placement(exe: &std::path::Path) -> Option<&'static str> {
    if exe.starts_with(std::env::temp_dir()) {
        Some("volume")
    } else {
        None
    }
}
pub fn changed(e: &Engine) {
    e.platform
        .emit(Some(Surface::Main), "notes-access-changed", status(e))
}
fn format_characters() -> &'static regex::Regex {
    static FORMAT: std::sync::LazyLock<regex::Regex> =
        std::sync::LazyLock::new(|| regex::Regex::new(r"\p{Cf}").unwrap());
    &FORMAT
}
pub fn answer(e: &Engine, r: &Value) -> Value {
    let mut access = e.notes_access.lock().unwrap();
    if !access.listening || e.settings()["notes_agent_access"] != true {
        return json!({"ok":false,"error":OFF});
    }
    if r["v"] != 1 || !r["arguments"].is_object() {
        return json!({"ok":false,"error":"Invalid notes request."});
    }
    match run(r["tool"].as_str().unwrap_or(""), &r["arguments"], &e.notes) {
        Ok(v) => {
            let raw = r["client"].as_str().unwrap_or("").trim();
            let lower = raw.to_lowercase();
            let label = if lower.contains("claude") {
                "Claude Code".into()
            } else if lower.contains("codex") {
                "Codex".into()
            } else {
                raw.chars()
                    .filter(|c| !c.is_control() && !format_characters().is_match(&c.to_string()))
                    .take(40)
                    .collect::<String>()
            };
            let mut client = access
                .clients
                .iter()
                .position(|c| c["name"] == label)
                .map(|i| access.clients.remove(i))
                .unwrap_or_else(|| json!({"name":label,"reads":0}));
            client["reads"] = json!(client["reads"].as_u64().unwrap_or(0) + 1);
            client["last_at"] = json!(notes::now());
            access.clients.insert(0, client);
            access.clients.truncate(20);
            drop(access);
            changed(e);
            json!({"ok":true,"result":v})
        }
        Err(err) => json!({"ok":false,"error":err.message}),
    }
}
pub fn registration(agent: &str, exe: &str) -> Option<Vec<String>> {
    let a = match agent {
        "claude" => vec![
            "mcp",
            "add",
            "--scope",
            "user",
            "sayzen-notes",
            "--",
            exe,
            "mcp",
        ],
        "codex" => vec!["mcp", "add", "sayzen-notes", "--", exe, "mcp"],
        _ => return None,
    };
    Some(a.into_iter().map(str::to_owned).collect())
}
pub async fn invoke(
    e: &Arc<Engine>,
    command: &str,
    args: &Value,
    surface: Surface,
) -> Option<CommandResult> {
    if !["notes_access_status", "notes_access_add"].contains(&command) {
        return None;
    }
    Some(async {if surface!=Surface::Main{return Err(CommandError::forbidden("Notes access is set up in the main window."))}if command=="notes_access_status"{return Ok(status(e))}
        let agent=args["agent"].as_str().unwrap_or("");let exe=std::env::current_exe().map_err(|_|notes::invalid("Executable unavailable."))?;let arguments=registration(agent,&exe.to_string_lossy()).ok_or_else(||notes::invalid("Choose Claude Code or Codex."))?;
        if placement(&exe).is_some(){return Err(notes::error("notes_access_location","Move Sayzen out of the temporary folder first."))}
        let path=e.platform.search_path();let program=path.resolve(agent).ok_or_else(||notes::error("agent_missing","The coding agent isn't installed."))?;
        let launch=process::Launch{program,arguments,directory:std::env::var_os("USERPROFILE").map(Into::into),environment:process::environment(std::env::vars(),&[if agent=="claude"{"CLAUDE_"}else{"CODEX_"}],&[],&path.joined())};
        let child=e.platform.spawn(&launch).map_err(|err|notes::invalid(&err.to_string()))?;let r=process::run(child,None,Duration::from_secs(30),16000).await;
        let said=format!("{}\n{}",r.output,r.errors);let already=agent=="claude"&&said.to_lowercase().contains("already exists");let message=if r.timed_out{"It didn't answer in time."}else{said.lines().filter(|l|!l.trim().is_empty()).next_back().unwrap_or("")};
        Ok(json!({"agent":agent,"ok":(!r.timed_out&&r.status==0)||already,"already":already,"message":message.chars().take(300).collect::<String>()}))
    }.await)
}
#[cfg(test)]
mod tests;
