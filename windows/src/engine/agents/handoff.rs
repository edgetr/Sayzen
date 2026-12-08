//! What Commands and the Assistant need to hand a task over: the `agent_task` tool the model calls
//! (`AgentToolDefinition.swift`), the request's own attachments (`AgentTaskAttachment.swift`), the History shapes of
//! handoffs and results (`AgentHistoryPayload.swift`), and the key the island says to hold for a reply
//! (`AgentReplyKeyHint.swift`).

use crate::engine::error::CommandError;
use serde_json::{json, Map, Value};

pub const TOOL_NAME: &str = "mcp__sayzen__agent_task";
pub const TOOL_DESCRIPTION: &str = "Start a background Claude Code, Codex or T3 Code task, reply to (steer) an earlier task, check how tasks are going (status), stop one, or discard one and its changes. Use status for progress questions. A start may wait for the person's approval, depending on their settings.";
/// What Commands' system prompt says when it offers the tool; Assistant workers have their own instructions.
pub const SYSTEM_INSTRUCTIONS: &str = "Background work can be sent to Claude Code, Codex or T3 Code using mcp__sayzen__agent_task. Use op status for status or progress questions (with task_id or project for one task). Up to three tasks run at once; more wait their turn. A task in a git project works on its own branch; when it finishes, its work is pushed and a pull request is opened by the project's rule, so never tell an agent to push. op stop stops a task and keeps its work; op discard stops it and throws its changes away (and closes its pull request). T3 Code tasks are threads in the T3 Code app, which owns their branch, worktree, model and permission requests: Sayzen pushes nothing for them, and can't stop or discard them (it opens them in T3 Code instead, so say so); a T3 Code task waiting for the user is answered in T3 Code. Work and answers about an earlier task go to op reply with that task_id, including later turns without the agent's name. Answer a quick question yourself; unrelated input is a new command. A successful handoff is separate from the agent's later result: never claim the work finished just because it was sent. If the user declines a handoff, say nothing was sent; do not do or retry the task yourself. If no agent is connected, direct the user to Commands → Agents. Never silently substitute a different unavailable or disconnected agent. Respect an openInApp refusal and direct the user to that app. The request comes from speech recognition: \"codecs\" or \"code x\" in the agent's place mean Codex, and \"cloud code\" means Claude Code; \"T3\", \"T-3\", \"tee three\" or \"T3 code\" mean T3 Code. Claude, Codex and T3 Code are never each other.";

/// The tool's input schema, word for word the Mac's.
pub fn tool_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "op": {"type": "string", "enum": ["start", "reply", "status", "list", "stop", "discard"],
                   "description": "start a new task; reply to steer or follow up an earlier task; status for how tasks are going (all, or one by task_id or project); stop to stop a running task and keep its work; discard to stop it and throw its changes away. Asking whether a task is done or how it is going is op status, never start or reply."},
            "agent": {"type": "string", "enum": ["claude", "codex", "t3"],
                      "description": "claude when the user says Claude or Claude Code, codex when they say Codex, t3 when they say T3 Code or T3. Leave out to use the default agent."},
            "title": {"type": "string", "description": "start: a 3 to 7 word label for the task in the language of the user's latest request, for example 'Reply to Mark about Thursday'."},
            "task": {"type": "string", "description": "start and reply: a complete brief the agent can act on without this conversation: the goal and every detail, name and date the user said. Write it in the language of the user's latest request."},
            "project": {"type": "string", "description": "The project, repo or folder the user named, as they said it, for example 'the API' or 'sayzen-docs'; or a path when they say where it is, for example '~/Desktop/Volplane' for 'Volplane, it's on my desktop'. For status, the project whose task to report. Leave out when none is named."},
            "attach_image": {"type": "boolean", "description": "true when the user refers to what is on screen, or mentions a screenshot, picture or image. Sayzen attaches the screen as it was when they spoke, or the picture they copied when they say so; never ask the user for it. Not for T3 Code, which takes no picture."},
            "task_id": {"type": "string", "description": "reply, status, stop, discard: the task id from status or an earlier result. Leave out to reply to the latest task of that agent."},
            "model": {"type": "string", "description": "start and reply: only when the user names a model for this task, as said, for example 'opus', 'sonnet', 'haiku' or a GPT or Codex model name. Leave out otherwise: the agent's default model runs. Not for T3 Code, which picks its own."},
            "reasoning": {"type": "string", "enum": ["minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
                          "description": "start and reply: only when the user asks for more or less thinking or reasoning for this task. Leave out otherwise: the agent's default reasoning runs."}
        },
        "required": ["op"]
    })
}

fn invalid(field: &str) -> CommandError { CommandError::invalid(format!("Invalid agent history {field}.")) }

fn validate(agent: &str, task_id: &str, title: &str) -> Result<(), CommandError> {
    if !super::kind::IDS.contains(&agent) { return Err(invalid("agent")); }
    if task_id.is_empty() || task_id.len() > 256 || task_id.chars().any(|c| c.is_whitespace() || super::is_control(c)) { return Err(invalid("task ID")); }
    bounded(title, "title", 1_024)
}

fn bounded(value: &str, field: &str, bytes: usize) -> Result<(), CommandError> {
    if value.len() > bytes || value.contains('\0') { Err(invalid(field)) } else { Ok(()) }
}

fn sorted(value: Map<String, Value>) -> String {
    let mut keys: Vec<_> = value.into_iter().collect();
    keys.sort_by(|a, b| a.0.cmp(&b.0));
    Value::Object(keys.into_iter().collect()).to_string()
}

/// The raw content History keeps for a handoff: `{"agentHandoff": {…}}`.
pub fn handoff_payload(agent: &str, task_id: &str, title: &str, brief: &str, op: &str, refused: Option<&str>) -> Result<String, CommandError> {
    validate(agent, task_id, title)?;
    bounded(brief, "brief", 65_536)?;
    if !["start", "reply"].contains(&op) { return Err(invalid("operation")); }
    if refused.is_some_and(|r| r != "openInApp") { return Err(invalid("refusal")); }
    let mut value = Map::new();
    for (key, text) in [("agent", agent), ("taskId", task_id), ("title", title), ("brief", brief), ("op", op)] { value.insert(key.into(), text.into()); }
    // A History reader treats any value here, even false, as refused.
    if let Some(refused) = refused { value.insert("refused".into(), refused.into()); }
    let mut sorted_value: Vec<_> = value.into_iter().collect();
    sorted_value.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(sorted(Map::from_iter([("agentHandoff".to_owned(), Value::Object(sorted_value.into_iter().collect()))])))
}

/// The raw content History keeps for a task's result: `{"agentResult": {…}}`.

pub fn result_payload(agent: &str, task_id: &str, title: &str, outcome: &str, summary: bool, error_kind: Option<&str>) -> Result<String, CommandError> {
    validate(agent, task_id, title)?;
    if !["finished", "error"].contains(&outcome) { return Err(invalid("outcome")); }
    if let Some(kind) = error_kind {
        if !["signInNeeded", "rateLimited", "notFound", "crashed", "timedOut", "agent"].contains(&kind) || outcome != "error" { return Err(invalid("error kind")); }
    }
    let mut value: Vec<(String, Value)> = vec![("agent".into(), agent.into()), ("outcome".into(), outcome.into()), ("summary".into(), summary.into()),
                                               ("taskId".into(), task_id.into()), ("title".into(), title.into())];
    if let Some(kind) = error_kind { value.push(("errorKind".into(), kind.into())); }
    value.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(sorted(Map::from_iter([("agentResult".to_owned(), Value::Object(value.into_iter().collect()))])))
}

/// A request's own selection, page and words, and its picture: only its approval can remove them, and they never
/// follow later clipboard or focus changes.
#[derive(Debug, Clone, Default)]

pub struct Attachment {
    pub image: Option<(String, Vec<u8>)>,
    context: Vec<(&'static str, String)>,
}

impl Attachment {
    pub fn new(image: Option<(String, Vec<u8>)>, user_words: &str, selection: &str, page_url: Option<&str>) -> Self {
        let mut context = Vec::new();
        if !user_words.is_empty() { context.push(("userWords", user_words.chars().take(32_000).collect())); }
        if !selection.is_empty() { context.push(("selection", selection.chars().take(32_000).collect())); }
        if let Some(url) = page_url { context.push(("pageURL", url.to_owned())); }
        Self { image, context }
    }

    #[cfg(test)]
    pub fn remove(&mut self, field: &str) { self.context.retain(|(key, _)| *key != field); }

    pub fn preview(&self, prepared: &Map<String, Value>, application: Option<&str>) -> Map<String, Value> {
        let mut shown: Map<String, Value> = prepared.iter().filter(|(k, _)| !k.starts_with('_')).map(|(k, v)| (k.clone(), v.clone())).collect();
        for (key, value) in &self.context { shown.insert((*key).into(), value.clone().into()); }
        if self.context.iter().any(|(k, _)| *k == "selection") { shown.insert("selectionApp".into(), application.map(Value::from).unwrap_or(Value::Null)); }
        shown
    }

    pub fn applying(&self, arguments: &Map<String, Value>) -> Map<String, Value> {
        let mut input = arguments.clone();
        for field in ["userWords", "selection", "pageURL"] {
            match self.context.iter().find(|(k, _)| *k == field) {
                Some((_, value)) => { input.insert(format!("_{field}"), value.clone().into()); }
                None => { input.remove(&format!("_{field}")); }
            }
        }
        match &self.image {
            Some((media_type, data)) => { input.insert("_image".into(), json!({"mediaType": media_type, "data": super::base64(data)})); }
            None => { input.insert("attach_image".into(), false.into()); }
        }
        input
    }
}

/// The key the island tells the person to hold (or press) to reply to a task: Commands' hold shortcut, else its
/// hands-free one.

#[cfg(test)]

pub fn reply_key_hint(settings: &Value) -> Option<Value> {
    for slot in ["command", "persistent_command"] {
        let raw = &settings["hotkeys"][slot];
        if crate::engine::hotkeys::Binding::parse(raw).is_none() { continue; }
        let display = crate::engine::hotkeys::display(raw);
        let Some(primary) = display[0].as_str().filter(|p| !p.is_empty()) else { continue };
        let mut keys: Vec<Value> = display[1].as_array().cloned().unwrap_or_default();
        keys.push(primary.into());
        let activation = raw["activation"].as_str().filter(|a| ["double_tap_hold", "double_tap_toggle"].contains(a)).unwrap_or("press");
        return Some(json!({"keys": keys, "doubleTap": activation != "press", "press": slot == "persistent_command" && activation != "double_tap_hold"}));
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn history_payloads_keep_the_macs_shape() {
        assert_eq!(handoff_payload("codex", "T-1", "Fix", "Fix the test", "reply", Some("openInApp")).unwrap(),
                   r#"{"agentHandoff":{"agent":"codex","brief":"Fix the test","op":"reply","refused":"openInApp","taskId":"T-1","title":"Fix"}}"#);
        assert!(handoff_payload("cursor", "T-1", "Fix", "", "start", None).is_err());
        assert!(handoff_payload("claude", "T 1", "Fix", "", "start", None).is_err());
        assert_eq!(result_payload("t3", "T-1", "Fix", "error", false, Some("crashed")).unwrap(),
                   r#"{"agentResult":{"agent":"t3","errorKind":"crashed","outcome":"error","summary":false,"taskId":"T-1","title":"Fix"}}"#);
        assert!(result_payload("t3", "T-1", "Fix", "finished", false, Some("crashed")).is_err());
        assert_eq!(tool_schema()["properties"]["agent"]["enum"], json!(["claude", "codex", "t3"]));
    }

    #[test]
    fn attachments_belong_to_their_request() {
        let mut attachment = Attachment::new(None, "fix it", "selected", Some("https://example.com"));
        attachment.remove("pageURL");
        let prepared = json!({"op": "start", "_executablePath": "x"}).as_object().cloned().unwrap();
        let shown = attachment.preview(&prepared, Some("Code.exe"));
        assert_eq!(Value::Object(shown), json!({"op": "start", "userWords": "fix it", "selection": "selected", "selectionApp": "Code.exe"}));
        let input = attachment.applying(&prepared);
        assert_eq!((input["_selection"].as_str(), input.get("_pageURL"), &input["attach_image"]), (Some("selected"), None, &json!(false)));
    }

    #[test]
    fn the_reply_hint_names_commands_shortcut() {
        let settings = json!({"hotkeys": {"command": {"primary_keycode": 0xA5, "primary_is_modifier": true, "activation": "hold"},
                                          "persistent_command": {"primary_keycode": 0xA5, "primary_is_modifier": true, "activation": "double_tap_toggle"}}});
        assert_eq!(reply_key_hint(&settings), Some(json!({"keys": ["Right Alt"], "doubleTap": false, "press": false})));
        let hands_free = json!({"hotkeys": {"command": null, "persistent_command": {"primary_keycode": 0xA5, "primary_is_modifier": true, "activation": "double_tap_toggle"}}});
        assert_eq!(reply_key_hint(&hands_free), Some(json!({"keys": ["Right Alt"], "doubleTap": true, "press": true})));
    }
}
