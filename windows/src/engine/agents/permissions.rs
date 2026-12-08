//! How much Claude Code or Codex may do without asking, in each CLI's own modes, and the requests that wait for the
//! person in the island (`AgentPermissions.swift`).

use serde_json::{json, Map, Value};
use std::path::Path;

pub const CLAUDE_MODES: [&str; 5] = ["auto", "manual", "acceptEdits", "plan", "bypass"];
pub const CODEX_MODES: [&str; 3] = ["ask", "approveForMe", "full"];

/// T3 Code has none here: its threads ask in T3 Code, by T3 Code's own settings.
pub fn modes(agent: &str) -> &'static [&'static str] {
    match agent { "claude" => &CLAUDE_MODES, "codex" => &CODEX_MODES, _ => &[] }
}

/// The mode for this agent: the one chosen in Sayzen, else the older full/project switch, else the CLI's default.
pub fn resolve(agent: &str, settings: &Map<String, Value>, home: &Path) -> String {
    if modes(agent).is_empty() { return String::new(); }
    if let Some(chosen) = settings.get("permissionMode").and_then(Value::as_str).filter(|m| modes(agent).contains(m)) { return chosen.into(); }
    if settings.get("permission").and_then(Value::as_str) == Some("full") { return if agent == "claude" { "bypass" } else { "full" }.into(); }
    cli_default(agent, home)
}

/// Whether requests in this mode come to the person; in the others the agent decides alone.
pub fn asks(agent: &str, mode: &str) -> bool { if agent == "claude" { mode != "bypass" } else { mode != "full" } }

pub fn claude_flag(mode: &str) -> &'static str {
    match mode { "manual" => "default", "acceptEdits" => "acceptEdits", "plan" => "plan", "bypass" => "bypassPermissions", _ => "auto" }
}

/// Codex thread settings: sandbox, approval policy and who reviews approvals.
pub fn codex_policy(mode: &str) -> Map<String, Value> {
    let value = match mode {
        "full" => json!({"sandbox": "danger-full-access", "approvalPolicy": "never"}),
        "ask" => json!({"sandbox": "workspace-write", "approvalPolicy": "on-request", "approvalsReviewer": "user"}),
        _ => json!({"sandbox": "workspace-write", "approvalPolicy": "on-request", "approvalsReviewer": "auto_review"}),
    };
    value.as_object().cloned().unwrap_or_default()
}

/// What the person set in the CLI: Claude's permissions.defaultMode, Codex's approval policy and sandbox.
pub fn cli_default(agent: &str, home: &Path) -> String {
    if agent == "claude" {
        let settings: Option<Value> = std::fs::read(home.join(".claude").join("settings.json")).ok().and_then(|b| serde_json::from_slice(&b).ok());
        let mode = settings.as_ref().and_then(|s| s.get("permissions")).and_then(|p| p.get("defaultMode")).and_then(Value::as_str);
        return match mode { Some("bypassPermissions") => "bypass", Some("acceptEdits") => "acceptEdits", Some("plan") => "plan", Some("default") => "manual", _ => "auto" }.into();
    }
    let text = std::fs::read_to_string(home.join(".codex").join("config.toml")).unwrap_or_default();
    let top = top_level_toml(&text);
    let get = |key: &str| top.iter().find(|(k, _)| k == key).map(|(_, v)| v.as_str());
    if get("approval_policy") == Some("never") && get("sandbox_mode") == Some("danger-full-access") { return "full".into(); }
    if get("approvals_reviewer") == Some("user") || get("approval_policy") == Some("untrusted") { return "ask".into(); }
    "approveForMe".into()
}

/// Simple `key = "value"` pairs before the first table: enough for the three settings read here.
pub fn top_level_toml(text: &str) -> Vec<(String, String)> {
    let mut values: Vec<(String, String)> = Vec::new();
    for raw in text.lines() {
        let line = raw.trim();
        if line.starts_with('[') { break; }
        let Some(equals) = line.find('=').filter(|_| !line.starts_with('#')) else { continue };
        let key = line[..equals].trim().to_owned();
        let raw = line[equals + 1..].trim();
        // A quoted value, in double or single quotes, ends at its closing quote; anything after it is a comment.
        let value = match raw.chars().next().filter(|quote| matches!(quote, '"' | '\'')) {
            Some(quote) => raw[1..].split(quote).next().unwrap_or("").to_owned(),
            None => raw.split('#').next().unwrap_or("").trim().to_owned(),
        };
        values.retain(|(k, _)| *k != key);
        values.push((key, value));
    }
    values
}

/// How an answer goes back: a Claude control request id, or a Codex JSON-RPC request id and method.
#[derive(Debug, Clone)]
pub enum Reply {
    Claude { request_id: String, input: Value, suggestions: Option<Value> },
    Codex { request_id: Value, method: String },
}

/// One request from a running agent that waits for the person.
#[derive(Debug, Clone)]
pub struct Request {
    pub id: String,
    pub task_id: String,
    pub owner: u64,
    pub agent: String,
    /// command, edit or tool: decides the island's wording.
    pub kind: String,
    /// The exact command, file or tool input being asked about, as the island shows it.
    pub detail: String,
    pub reason: String,
    pub tool: String,
    pub allows_always: bool,
    pub reply: Reply,
    /// The command or input in the form a safety check reads.
    #[cfg_attr(not(test), allow(dead_code, reason = "for RiskyCommand on agents' commands, which always ask for now"))]
    pub full: String,
    /// The folder a command runs in, when the agent says (Codex does).
    #[cfg_attr(not(test), allow(dead_code, reason = "for RiskyCommand on agents' commands, which always ask for now"))]
    pub working_folder: Option<String>,
    /// Files a patch deletes.
    pub deleted_paths: Vec<String>,
    pub changed_paths: Vec<String>,
    pub changes_known: bool,
}

/// The file an edit names: Edit, MultiEdit and Write name it as `file_path`, NotebookEdit as `notebook_path`. A request
/// naming the other one too (or only it) can't be told.
fn input_paths(tool: &str, input: &Value) -> Option<Vec<String>> {
    let (named, other) = if tool == "NotebookEdit" { ("notebook_path", "file_path") } else { ("file_path", "notebook_path") };
    if !input[other].is_null() { return None; }
    input[named].as_str().filter(|path| !path.is_empty()).map(|path| vec![path.to_owned()])
}

fn text(value: Option<&Value>) -> String {
    match value {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(items)) if items.iter().all(Value::is_string) => items.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" "),
        _ => String::new(),
    }
}

/// Pretty JSON with sorted keys and unescaped slashes, as the Mac's `JSONSerialization` writes it for the island.
pub fn describe(value: &Value) -> String {
    fn write(value: &Value, indent: usize, out: &mut String) {
        let pad = |n: usize| "  ".repeat(n);
        match value {
            Value::Object(map) if !map.is_empty() => {
                let mut keys: Vec<&String> = map.keys().collect();
                keys.sort();
                out.push_str("{\n");
                for (index, key) in keys.iter().enumerate() {
                    out.push_str(&pad(indent + 1));
                    out.push_str(&serde_json::to_string(key).unwrap_or_default());
                    out.push_str(" : ");
                    write(&map[*key], indent + 1, out);
                    if index + 1 < keys.len() { out.push(','); }
                    out.push('\n');
                }
                out.push_str(&pad(indent));
                out.push('}');
            }
            Value::Array(items) if !items.is_empty() => {
                out.push_str("[\n");
                for (index, item) in items.iter().enumerate() {
                    out.push_str(&pad(indent + 1));
                    write(item, indent + 1, out);
                    if index + 1 < items.len() { out.push(','); }
                    out.push('\n');
                }
                out.push_str(&pad(indent));
                out.push(']');
            }
            other => out.push_str(&serde_json::to_string(other).unwrap_or_default()),
        }
    }
    let mut out = String::new();
    write(value, 0, &mut out);
    out
}

/// Terminal colour codes and control characters are stripped before anything is shown.
fn clean(value: &str) -> String {
    let colours = regex::Regex::new(r"\x1B\[[0-9;]*[A-Za-z]").expect("pattern");
    colours.replace_all(value, "").chars().filter(|c| *c == '\n' || !super::is_control(*c)).take(500).collect()
}

impl Request {
    pub fn summary(&self) -> Value {
        json!({"id": self.id, "taskId": self.task_id, "agent": self.agent, "kind": self.kind, "detail": self.detail,
               "reason": self.reason, "tool": self.tool, "allowsAlways": self.allows_always})
    }

    /// Claude Code asks with a `can_use_tool` control request.
    pub fn claude(message: &Value, task: &str, owner: u64) -> Option<Self> {
        if message["type"] != "control_request" { return None; }
        let request_id = message.get("request_id")?.as_str()?.to_owned();
        let request = message.get("request")?.as_object()?;
        if request.get("subtype").and_then(Value::as_str) != Some("can_use_tool") { return None; }
        let tool = request.get("tool_name").and_then(Value::as_str).unwrap_or("tool").to_owned();
        let input = request.get("input").filter(|i| i.is_object())?.clone();
        let kind = match tool.as_str() {
            "Bash" => { if !input["command"].is_string() { return None; } "command" }
            "Edit" | "MultiEdit" | "Write" | "NotebookEdit" => "edit",
            _ => "tool",
        };
        let suggestions = request.get("permission_suggestions").cloned();
        let mut shown = json!({"input": input});
        if let Some(suggestions) = &suggestions { shown["permission_suggestions"] = suggestions.clone(); }
        let detail = describe(&shown);
        let reason = clean(&text(request.get("decision_reason").or(request.get("blocked_path"))));
        let full = if tool == "Bash" { text(input.get("command")) } else { detail.clone() };
        let paths = input_paths(&tool, &input);
        let changes_known = kind != "edit" || paths.is_some();
        Some(Self {
            id: super::new_uuid(), task_id: task.into(), owner, agent: "claude".into(), kind: kind.into(), detail, reason, tool,
            allows_always: kind == "edit" && suggestions.is_some(), reply: Reply::Claude { request_id, input, suggestions },
            full, working_folder: None, deleted_paths: vec![],
            changed_paths: paths.unwrap_or_default(), changes_known,
        })
    }

    /// Codex asks with JSON-RPC requests: v2 command and file-change approvals, and the older exec/patch forms.
    pub fn codex(message: &Value, task: &str, owner: u64, file_changes: &Map<String, Value>, deletions: &Map<String, Value>,
                 change_details: &Map<String, Value>) -> Option<Self> {
        let request_id = message.get("id")?.clone();
        let method = message.get("method")?.as_str()?.to_owned();
        let empty = Map::new();
        let params = message.get("params").and_then(Value::as_object).unwrap_or(&empty);
        let mut command: Option<String> = None;
        let mut deleted: Vec<String> = vec![];
        let mut changed_paths = vec![];
        let (kind, detail) = match method.as_str() {
            "item/commandExecution/requestApproval" => {
                if !params.get("command").is_some_and(Value::is_string) { return None; }
                let line = text(params.get("command"));
                let detail = line.clone() + &params.get("cwd").map(|cwd| format!("\n{}", text(Some(cwd)))).unwrap_or_default();
                command = Some(line);
                ("command", detail)
            }
            "execCommandApproval" => {
                let argv = params.get("command")?.as_array()?;
                if argv.is_empty() || !argv.iter().all(Value::is_string) { return None; }
                let line = argv.iter().filter_map(Value::as_str).map(|a| format!("'{}'", a.replace('\'', r"'\''"))).collect::<Vec<_>>().join(" ");
                command = Some(line.clone());
                ("command", line)
            }
            "item/fileChange/requestApproval" => {
                let item = text(params.get("itemId"));
                let paths = file_changes.get(&item)?.as_array()?;
                if paths.is_empty() || !paths.iter().all(|p| p.as_str().is_some_and(|p| !p.is_empty())) { return None; }
                changed_paths = paths.iter().filter_map(Value::as_str).map(str::to_owned).collect();
                let changes = change_details.get(&item)?.as_array()?;
                for change in changes { if let Some(to) = moved_to(change) { changed_paths.push(to.to_owned()); } }
                if changes.len() != paths.len() { return None; }
                deleted = deletions.get(&item).and_then(Value::as_array).map(|d| d.iter().filter_map(Value::as_str).map(str::to_owned).collect()).unwrap_or_default();
                ("edit", describe(&json!({"changes": changes})))
            }
            "applyPatchApproval" => {
                let changes = params.get("fileChanges")?.as_object()?;
                if changes.is_empty() || !changes.iter().all(|(k, v)| !k.is_empty() && v.is_object()) { return None; }
                changed_paths = changes.keys().cloned().collect();
                for change in changes.values() { if let Some(to) = moved_to(change) { changed_paths.push(to.to_owned()); } }
                let mut paths: Vec<&String> = changes.keys().collect();
                paths.sort();
                let detail = paths.iter().map(|path| match moved_to(&changes[*path]) { Some(to) => format!("{path} → {to}"), None => (*path).clone() }).collect::<Vec<_>>().join("\n");
                deleted = changes.iter().filter(|(_, change)| is_deletion(change)).map(|(path, _)| path.clone()).collect();
                ("edit", detail)
            }
            _ => return None,
        };
        let shown = describe(&Value::Object(params.clone()));
        let cwd = params.get("cwd").map(|c| text(Some(c))).filter(|c| !c.is_empty());
        Some(Self {
            id: super::new_uuid(), task_id: task.into(), owner, agent: "codex".into(), kind: kind.into(), detail: format!("{detail}\n{shown}"),
            reason: clean(&text(params.get("reason"))), tool: kind.into(), allows_always: kind == "edit",
            reply: Reply::Codex { request_id, method }, full: command.clone().unwrap_or(detail),
            working_folder: if command.is_some() { cwd } else { None }, deleted_paths: deleted, changed_paths, changes_known: true,
        })
    }

    /// The message that answers this request. `decision` is allow, always or deny.
    pub fn response(&self, decision: &str) -> Value {
        let decision = if decision == "always" && !self.allows_always { "allow" } else { decision };
        match &self.reply {
            Reply::Claude { request_id, input, suggestions } => {
                let answer = if decision == "deny" { json!({"behavior": "deny", "message": "The person declined this in Sayzen."}) } else {
                    let mut answer = json!({"behavior": "allow", "updatedInput": input});
                    if decision == "always" { if let Some(suggestions) = suggestions { answer["updatedPermissions"] = suggestions.clone(); } }
                    answer
                };
                json!({"type": "control_response", "response": {"subtype": "success", "request_id": request_id, "response": answer}})
            }
            Reply::Codex { request_id, method } => {
                let legacy = method == "execCommandApproval" || method == "applyPatchApproval";
                let value = match decision {
                    "allow" => json!(if legacy { "approved" } else { "accept" }),
                    "always" => json!(if legacy { "approved_for_session" } else { "acceptForSession" }),
                    _ => if legacy { json!({"denied": {"rejection": "The person declined this in Sayzen."}}) } else { json!("decline") },
                };
                json!({"id": request_id, "result": {"decision": value}})
            }
        }
    }
}

/// Declines a request nobody can answer (the agent asks in a mode that should not ask, or the island is gone).
pub fn refusal(message: &Value, agent: &str) -> Option<Value> {
    if agent == "claude" && message["type"] == "control_request" {
        let request_id = message.get("request_id")?.as_str()?;
        return Some(json!({"type": "control_response", "response": {"subtype": "success", "request_id": request_id,
            "response": {"behavior": "deny", "message": "Sayzen runs this task in the background and cannot approve requests."}}}));
    }
    if agent != "codex" { return None; }
    let request_id = message.get("id")?;
    let method = message.get("method")?.as_str()?;
    Some(match method {
        "item/tool/requestUserInput" => json!({"id": request_id, "result": {"answers": {}}}),
        "execCommandApproval" | "applyPatchApproval" => json!({"id": request_id, "result": {"decision": {"denied": {"rejection": "Sayzen cannot approve this request."}}}}),
        _ if method.contains("requestApproval") => json!({"id": request_id, "result": {"decision": "decline"}}),
        _ => json!({"id": request_id, "error": {"code": -32601, "message": "This background agent client does not support that request."}}),
    })
}

/// A patch change that removes its file, or moves it away: the file at its path is gone either way.
pub fn is_deletion(change: &Value) -> bool {
    let Some(object) = change.as_object() else { return false };
    if object.contains_key("delete") || change["type"] == "delete" || change["kind"] == "delete" { return true; }
    if moved_to(change).is_some() { return true; }
    change["kind"]["type"] == "delete"
}

/// Where a renamed file goes, in any of the shapes Codex sends.
pub fn moved_to(change: &Value) -> Option<String> {
    if !change.is_object() { return None; }
    [change, &change["kind"], &change["update"]].iter()
        .filter_map(|v| v.get("move_path").or(v.get("movePath")).and_then(Value::as_str))
        .find(|p| !p.is_empty()).map(str::to_owned)
}

/// The agent's account usage as the island shows it: subscription windows used, in percent.
pub mod usage {
    use serde_json::{Map, Value};

    /// Claude Code's `rate_limit_event`: unified 5-hour and 7-day windows, utilization 0…1.
    pub fn claude(message: &Value) -> Option<Map<String, Value>> {
        if message["type"] != "rate_limit_event" { return None; }
        let info = message.get("rate_limit_info")?.as_object()?;
        let mut result = Map::new();
        if let Some(windows) = info.get("unifiedWindows").and_then(Value::as_object) {
            if let Some(value) = windows.get("five_hour").and_then(|w| w["utilization"].as_f64()) { result.insert("fiveHour".into(), (value * 100.0).into()); }
            if let Some(value) = windows.get("seven_day").and_then(|w| w["utilization"].as_f64()) { result.insert("weekly".into(), (value * 100.0).into()); }
        }
        if result.is_empty() {
            if let Some(utilization) = info.get("utilization").and_then(Value::as_f64) {
                match info.get("rateLimitType").and_then(Value::as_str) {
                    Some("five_hour") => { result.insert("fiveHour".into(), (utilization * 100.0).into()); }
                    Some("seven_day") => { result.insert("weekly".into(), (utilization * 100.0).into()); }
                    _ => {}
                }
            }
        }
        (!result.is_empty()).then_some(result)
    }

    /// Codex's rate-limit snapshot: the primary (5-hour) and secondary (weekly) windows, used percent.
    pub fn codex(snapshot: Option<&Value>) -> Option<Map<String, Value>> {
        let snapshot = snapshot?.as_object()?;
        let mut result = Map::new();
        for key in ["primary", "secondary"] {
            let Some(window) = snapshot.get(key).and_then(Value::as_object) else { continue };
            let Some(used) = window.get("usedPercent").and_then(Value::as_f64) else { continue };
            let short = window.get("windowDurationMins").and_then(Value::as_f64).map(|m| m <= 360.0).unwrap_or(key == "primary");
            result.insert(if short { "fiveHour" } else { "weekly" }.into(), used.into());
        }
        (!result.is_empty()).then_some(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn home(claude: Option<&str>, codex: Option<&str>) -> std::path::PathBuf {
        let root = std::env::temp_dir().join(format!("sayzen-home-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(root.join(".claude")).unwrap();
        std::fs::create_dir_all(root.join(".codex")).unwrap();
        if let Some(claude) = claude { std::fs::write(root.join(".claude/settings.json"), claude).unwrap(); }
        if let Some(codex) = codex { std::fs::write(root.join(".codex/config.toml"), codex).unwrap(); }
        root
    }

    #[test]
    fn modes_start_from_the_clis_own_defaults() {
        let full = home(Some(r#"{"permissions":{"defaultMode":"bypassPermissions"}}"#),
                        Some("model = \"x\"\nsandbox_mode = \"danger-full-access\"\napproval_policy = \"never\"\n[profiles.a]\napproval_policy = \"on-request\"\n"));
        let none = Map::new();
        assert_eq!(resolve("claude", &none, &full), "bypass");
        assert_eq!(resolve("codex", &none, &full), "full");
        let cautious = home(Some(r#"{"permissions":{"defaultMode":"acceptEdits"}}"#), Some("approval_policy = \"on-request\"\r\napprovals_reviewer = \"user\" # mine\r\n"));
        assert_eq!(resolve("claude", &none, &cautious), "acceptEdits");
        assert_eq!(resolve("codex", &none, &cautious), "ask");
        let single = home(None, Some("approval_policy = 'untrusted'\nmodel = gpt # plain\n"));
        assert_eq!(resolve("codex", &none, &single), "ask");
        std::fs::remove_dir_all(single).unwrap();
        let empty = home(None, None);
        assert_eq!(resolve("claude", &none, &empty), "auto");
        assert_eq!(resolve("codex", &none, &empty), "approveForMe");
        let chosen = json!({"permissionMode": "ask"}).as_object().cloned().unwrap();
        assert_eq!(resolve("codex", &chosen, &full), "ask", "a choice in Sayzen wins");
        assert_eq!(resolve("t3", &chosen, &full), "");
        for dir in [full, cautious, empty] { std::fs::remove_dir_all(dir).unwrap(); }
        assert!(!asks("claude", "bypass") && asks("claude", "acceptEdits") && !asks("codex", "full") && asks("codex", "approveForMe"));
        assert_eq!(claude_flag("manual"), "default");
        assert_eq!(codex_policy("ask")["approvalsReviewer"], "user");
    }

    #[test]
    fn claude_requests_and_answers() {
        // As Claude Code sends it over stream-json with --permission-prompt-tool stdio.
        let line = r#"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"npm test -- dates"},"permission_suggestions":[{"type":"addRules"}],"decision_reason":"\u001b[31mnetwork\u001b[0m"}}"#;
        let request = Request::claude(&serde_json::from_str(line).unwrap(), "t", 1).unwrap();
        assert_eq!(request.kind, "command");
        assert!(request.detail.contains("\"command\" : \"npm test -- dates\""));
        assert_eq!((request.full.as_str(), request.reason.as_str()), ("npm test -- dates", "network"));
        let allow = &request.response("always")["response"]["response"];
        assert_eq!(allow["behavior"], "allow");
        assert!(allow.get("updatedPermissions").is_none(), "commands can't grant unseen future actions");
        assert!(!request.allows_always);
        assert_eq!(request.response("deny")["response"]["response"]["behavior"], "deny");
        let edit = Request::claude(&json!({"type": "control_request", "request_id": "r2", "request": {"subtype": "can_use_tool", "tool_name": "Edit",
            "input": {"file_path": "C:\\w\\a.txt"}, "permission_suggestions": [{"type": "setMode"}]}}), "t", 1).unwrap();
        assert!(edit.allows_always);
        assert_eq!(edit.response("always")["response"]["response"]["updatedPermissions"], json!([{"type": "setMode"}]));
        assert!(Request::claude(&json!({"type": "control_request", "request_id": "r3", "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {}}}), "t", 1).is_none());
        assert_eq!((edit.changed_paths.clone(), edit.changes_known), (vec!["C:\\w\\a.txt".to_owned()], true));
        // Each tool's own field names its file; naming the other one, or both, can't be told.
        let ask = |tool: &str, input: Value| Request::claude(&json!({"type": "control_request", "request_id": "r4",
            "request": {"subtype": "can_use_tool", "tool_name": tool, "input": input}}), "t", 1).unwrap();
        let notebook = ask("NotebookEdit", json!({"notebook_path": "C:\\w\\a.ipynb"}));
        assert_eq!((notebook.changed_paths, notebook.changes_known), (vec!["C:\\w\\a.ipynb".to_owned()], true));
        for (tool, input) in [("Write", json!({"file_path": "C:\\w\\a.txt", "notebook_path": "C:\\Users\\me\\x"})),
                              ("NotebookEdit", json!({"notebook_path": "C:\\w\\a.ipynb", "file_path": "C:\\Users\\me\\x"})),
                              ("NotebookEdit", json!({"file_path": "C:\\w\\a.ipynb"})), ("Edit", json!({"old_string": "a"}))] {
            let asked = ask(tool, input);
            assert!(!asked.changes_known && asked.changed_paths.is_empty(), "{tool}");
        }
    }

    #[test]
    fn codex_requests_and_answers() {
        let changes = json!({"i1": ["C:\\repo\\a.rs"]}).as_object().cloned().unwrap();
        let details = json!({"i1": [{"path": "C:\\repo\\a.rs", "kind": {"type": "update"}, "diff": "complete diff"}]}).as_object().cloned().unwrap();
        let v2 = json!({"id": 7, "method": "item/fileChange/requestApproval", "params": {"itemId": "i1", "reason": "write"}});
        let edit = Request::codex(&v2, "t", 1, &changes, &Map::new(), &details).unwrap();
        assert!(edit.detail.contains(r#""C:\\repo\\a.rs""#) && edit.detail.contains("complete diff"));
        assert_eq!(edit.response("always"), json!({"id": 7, "result": {"decision": "acceptForSession"}}));
        let legacy = json!({"id": 8, "method": "execCommandApproval", "params": {"command": ["rm", "-rf", "build"]}});
        let command = Request::codex(&legacy, "t", 1, &Map::new(), &Map::new(), &Map::new()).unwrap();
        assert!(command.detail.contains("'rm' '-rf' 'build'"));
        assert!(command.response("deny")["result"]["decision"]["denied"].is_object(), "older requests take the older denial shape");
        assert_eq!(command.response("allow")["result"]["decision"], "approved");
        let run = json!({"id": 9, "method": "item/commandExecution/requestApproval", "params": {"command": "Remove-Item -Recurse build", "cwd": "C:\\Users\\ege\\My Project"}});
        let elsewhere = Request::codex(&run, "t", 1, &Map::new(), &Map::new(), &Map::new()).unwrap();
        assert!(elsewhere.detail.starts_with("Remove-Item -Recurse build\nC:\\Users\\ege\\My Project"));
        assert_eq!(elsewhere.working_folder.as_deref(), Some("C:\\Users\\ege\\My Project"));
        let patch = json!({"id": 10, "method": "applyPatchApproval", "params": {"fileChanges": {"/Users/me/project/old.rs": {"type": "delete"}, "/w/task/new.rs": {"type": "add"},
            "/w/task/moved.rs": {"type": "update", "move_path": "/w/task/there.rs"}}}});
        let deleting = Request::codex(&patch, "t", 1, &Map::new(), &Map::new(), &Map::new()).unwrap();
        let mut deleted = deleting.deleted_paths.clone();
        deleted.sort();
        assert_eq!(deleted, ["/Users/me/project/old.rs", "/w/task/moved.rs"]);
        assert!(deleting.detail.contains("/w/task/moved.rs → /w/task/there.rs"), "both paths are shown");
        let unseen = json!({"id": 11, "method": "item/fileChange/requestApproval", "params": {"itemId": "never-seen"}});
        assert!(Request::codex(&unseen, "t", 1, &Map::new(), &Map::new(), &Map::new()).is_none(), "an unknown patch can't be approved from a partial list");
    }

    #[test]
    fn refusals_answer_in_each_protocol() {
        assert_eq!(refusal(&json!({"type": "control_request", "request_id": "r"}), "claude").unwrap()["response"]["response"]["behavior"], "deny");
        assert_eq!(refusal(&json!({"id": 3, "method": "item/tool/requestUserInput"}), "codex").unwrap(), json!({"id": 3, "result": {"answers": {}}}));
        assert_eq!(refusal(&json!({"id": 4, "method": "item/permissions/requestApproval"}), "codex").unwrap()["result"]["decision"], "decline");
        assert_eq!(refusal(&json!({"id": 5, "method": "mcpServer/elicitation"}), "codex").unwrap()["error"]["code"], -32601);
        assert!(refusal(&json!({"type": "assistant"}), "claude").is_none());
    }

    #[test]
    fn usage_windows() {
        let claude = usage::claude(&json!({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed",
            "unifiedWindows": {"five_hour": {"utilization": 0.38, "resetsAt": 1}, "seven_day": {"utilization": 0.61, "resetsAt": 2}}}})).unwrap();
        assert!((claude["fiveHour"].as_f64().unwrap() - 38.0).abs() < 0.01 && (claude["weekly"].as_f64().unwrap() - 61.0).abs() < 0.01);
        let codex = usage::codex(Some(&json!({"primary": {"usedPercent": 12, "windowDurationMins": 300}, "secondary": {"usedPercent": 40.0, "windowDurationMins": 10080}}))).unwrap();
        assert_eq!(Value::Object(codex), json!({"fiveHour": 12.0, "weekly": 40.0}));
    }
}
