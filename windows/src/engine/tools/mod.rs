//! Tools for the model: Sayzen's own, the person's MCP servers and their connections (MCPRuntime.swift). This
//! holds `mcp.json`, lists and calls tools, and asks before a tool runs: approvals go to the island as
//! `command-tool-approval-requested` and are answered only from there (`respond_mcp_tool_approval`); tool and MCP
//! configuration, which can start programs, is accepted only from the main window.

pub mod builtin;
pub mod config;
pub mod rpc;
pub mod web;
#[cfg(test)]
mod tests;

use super::connections::{self, oauth::OAuthError};
use super::error::{CommandError, CommandResult};
use super::process;
use super::providers::client::{ToolCard, ToolExecutor};
use super::settings::write_atomic;
use super::{Engine, Surface};
use builtin::{Builtin, Kind};
use config::{Configuration, ServerConfig};
use rpc::{Connection, Transport};
use serde_json::{json, Map, Value};
use futures_util::{stream, StreamExt};
use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, SystemTime};
use tokio::sync::oneshot;
use uuid::Uuid;

pub type BoxFuture<T> = Pin<Box<dyn Future<Output = T> + Send>>;

/// Why a tool, a server or a sign-in failed, worded as the Mac words it (`MCPRuntimeError`, `OAuthError`).
#[derive(Debug, Clone, PartialEq)]
pub enum McpError {
    InvalidConfiguration(String),
    MissingRuntime,
    ProtocolFailure,
    ServerError(i64),
    Timeout,
    OutputLimit,
    Unavailable,
    Denied,
    Unattended,
    Changed,
    Http(u16),
    SearchLimit(i64),
    Io(std::io::ErrorKind),
    /// The server couldn't be reached. The transport's own text isn't kept: it can name hosts and addresses.
    Network,
    Cancelled,
    OAuth(OAuthError),
    GoogleSignIn,
    /// A failure a tool reports in words of its own (`LocalCommandError`).
    Local { message: String, code: &'static str },
}

impl McpError {
    pub fn message(&self) -> String {
        match self {
            McpError::InvalidConfiguration(detail) => format!("MCP configuration: {detail}"),
            McpError::MissingRuntime => "The configured MCP executable is unavailable.".into(),
            McpError::ProtocolFailure => "The MCP server returned an invalid response.".into(),
            McpError::ServerError(code) => format!("The MCP server rejected the request ({code})."),
            McpError::Timeout => "The MCP request timed out.".into(),
            McpError::OutputLimit => "The MCP server exceeded the response size limit.".into(),
            McpError::Unavailable => "This MCP tool is disabled or unavailable.".into(),
            McpError::Denied => "Tool execution was declined.".into(),
            McpError::Unattended => "This tool asks before it runs, and nobody is there to approve it: work Sayzen does on its own (a schedule, the pulse) uses only tools set to run without asking. Say so in your answer, so the user can run it themselves or change the tool in Settings › AI.".into(),
            McpError::Changed => "MCP settings changed. Try the request again.".into(),
            McpError::Http(status) => format!("The MCP endpoint returned HTTP {status}."),
            McpError::SearchLimit(count) => format!("This answer has used its {}. Answer from the results so far; the limit is in Settings › AI.",
                if *count == 1 { "one web search".to_owned() } else { format!("{count} web searches") }),
            McpError::Io(kind) if *kind == std::io::ErrorKind::NotFound => "The MCP configuration file doesn't exist.".into(),
            McpError::Io(_) => "The MCP configuration file couldn't be read.".into(),
            McpError::Network => "Sayzen couldn't reach the server. Check the connection and try again.".into(),
            McpError::Cancelled => "The request was cancelled.".into(),
            McpError::OAuth(error) => error.message(),
            McpError::GoogleSignIn => "Google asks you to sign in again: Settings › Connections.".into(),
            McpError::Local { message, .. } => message.clone(),
        }
    }

    /// As a page receives it: the Mac sends errors that aren't its own `LocalCommandError` as system failures.
    pub fn command_error(&self) -> CommandError {
        match self {
            McpError::Local { message, code } => CommandError { message: message.clone(), kind: "validation", code, retryable: false },
            other => CommandError { message: other.message(), kind: "system", code: "sayzen_command_failed", retryable: false },
        }
    }

    /// A sign-in that ended: Settings › Connections asks to sign in again.
    pub fn asks_to_sign_in(&self) -> bool { matches!(self, McpError::OAuth(OAuthError::SignInNeeded) | McpError::GoogleSignIn) }

    /// The `connection_*` code the page words in the person's language (`ConnectionCatalog.failureCode`).
    pub fn failure_code(&self) -> &'static str {
        match self {
            McpError::Local { code, .. } if code.starts_with("connection_") => code,
            McpError::OAuth(error) => match error {
                OAuthError::Discovery => "connection_discovery", OAuthError::Insecure => "connection_insecure",
                OAuthError::Registration(_) => "connection_registration", OAuthError::Denied(detail) if detail == "access_denied" => "connection_declined",
                OAuthError::Denied(_) => "connection_denied", OAuthError::State => "connection_state", OAuthError::Timeout => "connection_timeout",
                OAuthError::Exchange(_) => "connection_exchange", OAuthError::SignInNeeded => "connection_sign_in_needed", OAuthError::Cancelled => "connection_cancelled",
            },
            McpError::GoogleSignIn => "connection_sign_in_needed",
            McpError::Cancelled => "connection_cancelled",
            McpError::Http(_) => "connection_http",
            McpError::Network | McpError::Timeout => "connection_network",
            _ => "connection_failed",
        }
    }
}

impl From<CommandError> for McpError {
    fn from(error: CommandError) -> Self { McpError::Local { message: error.message, code: error.code } }
}

struct PendingApproval {
    answer: oneshot::Sender<Result<bool, McpError>>,
    server: String,
    tool: String,
    operation: Option<Uuid>,
    allows_always: bool,
}

#[derive(Default)]
struct State {
    configuration: Configuration,
    tools: HashMap<String, Vec<Value>>,
    /// Each failure's words and its `connection_*` code.
    failures: HashMap<String, (String, String)>,
    instructions: HashMap<String, String>,
    sign_in_needed: HashSet<String>,
    configuration_error: Option<McpError>,
    /// Ids taken by connections still being saved, so two sign-ins finishing together never pick the same one.
    reserved: HashSet<String>,
    /// The latest listing of each server's tools; an older one finishing late changes nothing.
    refresh_generations: HashMap<String, u64>,
    /// Changes whenever a server's sign-in is being replaced; a call approved under an earlier one doesn't run.
    sign_in_generations: HashMap<String, u64>,
    counter: u64,
    digest: Option<String>,
    /// When and how big mcp.json was when last read or written, so the watcher reads it only after a change.
    stamp: Option<(SystemTime, u64)>,
}

impl State {
    fn next(&mut self) -> u64 { self.counter += 1; self.counter }
    fn server(&self, id: &str) -> Option<&ServerConfig> { self.configuration.servers.iter().find(|s| s.id == id) }
}

/// The tools' share of the engine.
pub struct Tools {
    directory: PathBuf,
    config_path: PathBuf,
    /// How long a server may take to answer, and an approval to be answered (milliseconds).
    request_timeout: AtomicU64,
    approval_timeout: AtomicU64,
    state: Mutex<State>,
    connections: Mutex<HashMap<String, Arc<Connection>>>,
    approvals: Mutex<HashMap<String, PendingApproval>>,
    /// Operations Sayzen runs on its own (a schedule, the pulse): nobody is there to answer an approval, so a tool
    /// that would ask is refused instead.
    pub unattended: Mutex<HashSet<Uuid>>,
    /// Web searches each answer (operation) has run, for `searches_per_answer`.
    searches: Mutex<HashMap<Uuid, i64>>,
    builtins: Vec<Builtin>,
    watching: AtomicBool,
    /// Reads public pages; tests give their own.
    reader: Mutex<web::Reader>,
}

fn missing(name: &str) -> McpError { McpError::InvalidConfiguration(format!("Missing {name}.")) }

fn required(args: &Value, name: &str) -> Result<String, McpError> {
    args.get(name).and_then(Value::as_str).filter(|v| !v.is_empty()).map(str::to_owned).ok_or_else(|| missing(name))
}

fn known_connection(id: &str) -> bool { connections::catalog::entry(id).is_some() }

fn read_only(tool: &Value) -> bool { tool.get("annotations").and_then(|a| a.get("readOnlyHint")).and_then(Value::as_bool) == Some(true) }

fn tool_name(tool: &Value) -> &str { tool.get("name").and_then(Value::as_str).unwrap_or("") }

/// A tool's policy: the person's choice, else a connection's tool that says it only reads runs at once and
/// everything else asks first.
fn policy(server: &ServerConfig, tool: &Value) -> String {
    if let Some(saved) = server.tool_approval.get(tool_name(tool)) { return saved.clone(); }
    if server.connection.is_some() && read_only(tool) { "auto".into() } else { "ask".into() }
}

/// What happens before a tool runs, once it isn't refused: it runs at once, or it asks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decision { Run, Ask }

const AGENT_TASK_TITLE: &str = "Agent task";
/// The tools the Assistant runs itself rather than through `call`, with the titles their cards show.
const OWN_TOOLS: [(&str, &str); 3] = [("agent_task", AGENT_TASK_TITLE), ("assistant_task", "Assistant task"), ("schedule", "Schedules")];

/// The rule every call goes through. "Run tools without asking" and "Approve everything" let Ask first run at
/// once; Never stays Never; a risky tool (a command) always asks; and work nobody watches never waits for an answer.
pub fn decide(policy: &str, without_asking: bool, risky: bool, unattended: bool) -> Result<Decision, McpError> {
    let effective = if risky && policy != "deny" { "ask" } else if without_asking && policy == "ask" { "auto" } else { policy };
    match effective {
        "deny" => Err(McpError::Denied),
        "auto" => Ok(Decision::Run),
        _ if unattended => Err(McpError::Unattended),
        _ => Ok(Decision::Ask),
    }
}

pub(crate) fn unattended_operation(name: &str, input: &Value) -> bool {
    match name {
        "mcp__sayzen__schedule" => input["op"] == "list",
        "mcp__sayzen__agent_task" => input["op"] == "status",
        _ => true,
    }
}

impl Tools {
    pub fn new(storage: &Path) -> Self {
        let directory = storage.join("MCP");
        let tools = Self {
            config_path: directory.join("mcp.json"), directory, request_timeout: AtomicU64::new(30_000), approval_timeout: AtomicU64::new(60_000),
            state: Mutex::new(State::default()), connections: Mutex::new(HashMap::new()), approvals: Mutex::new(HashMap::new()),
            unattended: Mutex::new(HashSet::new()), searches: Mutex::new(HashMap::new()), builtins: builtin::catalog(),
            watching: AtomicBool::new(false), reader: Mutex::new(web::public_reader()),
        };
        let loaded = std::fs::create_dir_all(&tools.directory).map_err(|e| McpError::Io(e.kind())).and_then(|_| tools.read_own());
        let mut state = tools.state.lock().unwrap();
        match loaded {
            Ok((raw, stamp)) => match tools.apply(&mut state, &raw) {
                Ok(()) => state.stamp = stamp,
                Err(error) => state.configuration_error = Some(error),
            },
            Err(error) => state.configuration_error = Some(error),
        }
        drop(state);
        tools
    }

    fn request_timeout(&self) -> Duration { Duration::from_millis(self.request_timeout.load(Ordering::Relaxed)) }
    fn approval_timeout(&self) -> Duration { Duration::from_millis(self.approval_timeout.load(Ordering::Relaxed)) }

    #[cfg(test)]
    pub fn set_timeouts(&self, request: Duration, approval: Duration) {
        self.request_timeout.store(request.as_millis() as u64, Ordering::Relaxed);
        self.approval_timeout.store(approval.as_millis() as u64, Ordering::Relaxed);
    }

    #[cfg(test)]
    pub fn use_reader(&self, reader: web::Reader) { *self.reader.lock().unwrap() = reader; }

    fn stamp(&self) -> Option<(SystemTime, u64)> {
        std::fs::metadata(&self.config_path).ok().map(|m| (m.modified().unwrap_or(SystemTime::UNIX_EPOCH), m.len()))
    }

    /// mcp.json, or an empty configuration when there is none yet.
    fn read_own(&self) -> Result<(Value, Option<(SystemTime, u64)>), McpError> {
        let stamp = self.stamp();
        match config::read_raw(&self.config_path) {
            Ok(raw) => Ok((raw, stamp)),
            Err(McpError::Io(std::io::ErrorKind::NotFound)) => Ok((json!({"mcpServers": {}}), None)),
            Err(error) => Err(error),
        }
    }

    fn apply(&self, state: &mut State, raw: &Value) -> Result<(), McpError> {
        let configuration = config::parse(raw, &self.directory, &known_connection)?;
        state.configuration = configuration;
        state.sign_in_needed.clear();
        state.digest = Some(config::digest(&serde_json::to_vec(&config::sorted(raw)).unwrap_or_default()));
        state.tools.clear();
        state.failures.clear();
        state.instructions.clear();
        Ok(())
    }

    fn persist(&self, engine: &Engine, state: &mut State) -> Result<(), McpError> {
        let data = serde_json::to_vec(&config::serialize(&state.configuration)).map_err(|_| McpError::ProtocolFailure)?;
        write_atomic(&self.config_path, &data).map_err(|e| McpError::Io(e.kind()))?;
        state.digest = Some(config::digest(&data));
        state.stamp = self.stamp();
        engine.platform.emit(None, "mcp-servers-changed", json!({}));
        Ok(())
    }

    fn configuration_error(&self) -> Option<McpError> { self.state.lock().unwrap().configuration_error.clone() }

    fn remove_connection(&self, id: &str) {
        if let Some(connection) = self.connections.lock().unwrap().remove(id) { connection.close(); }
    }

    fn close_all(&self) {
        let all: Vec<_> = self.connections.lock().unwrap().drain().map(|(_, c)| c).collect();
        for connection in all { connection.close(); }
    }

    fn resolve_approval(&self, id: &str, error: McpError) {
        if let Some(pending) = self.approvals.lock().unwrap().remove(id) { let _ = pending.answer.send(Err(error)); }
    }

    /// Refuses every approval a server's tools still wait on (its sign-in was replaced, or it was removed).
    fn cancel_approvals(&self, server: &str) {
        let ids: Vec<String> = self.approvals.lock().unwrap().iter().filter(|(_, a)| a.server == server).map(|(id, _)| id.clone()).collect();
        for id in ids { self.resolve_approval(&id, McpError::Changed); }
    }

    /// Declines what one operation still waits on (it was interrupted).

    pub fn cancel_pending_approvals(&self, operation: Uuid) -> usize {
        let ids: Vec<String> = self.approvals.lock().unwrap().iter().filter(|(_, a)| a.operation == Some(operation)).map(|(id, _)| id.clone()).collect();
        for id in &ids { self.resolve_approval(id, McpError::Cancelled); }
        ids.len()
    }

    pub fn has_pending_approval(&self, operation: Uuid) -> bool { self.approvals.lock().unwrap().values().any(|a| a.operation == Some(operation)) }





    /// Ends everything under way: approvals are refused and servers stopped.
    pub fn shutdown(&self) {
        let pending: Vec<_> = self.approvals.lock().unwrap().drain().map(|(_, a)| a).collect();
        for approval in pending { let _ = approval.answer.send(Err(McpError::Cancelled)); }
        self.close_all();
    }

    /// Watches mcp.json for edits made outside Sayzen and applies them, as the Mac's folder watcher does. A
    /// malformed edit never overwrites the file: Settings shows the error until it is fixed.
    fn watch(&self, engine: &Arc<Engine>) {
        if self.watching.swap(true, Ordering::SeqCst) || tokio::runtime::Handle::try_current().is_err() { return; }
        let weak = Arc::downgrade(engine);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_millis(1_500)).await;
                let Some(engine) = weak.upgrade() else { return };
                engine.tools.reload_external(&engine);
            }
        });
    }

    fn reload_external(&self, engine: &Engine) {
        let stamp = self.stamp();
        if self.state.lock().unwrap().stamp == stamp { return; }
        let outcome = self.read_own().and_then(|(raw, _)| { config::parse(&raw, &self.directory, &known_connection)?; Ok(raw) });
        let mut state = self.state.lock().unwrap();
        state.stamp = stamp;
        match outcome {
            Ok(raw) => {
                let digest = config::digest(&serde_json::to_vec(&config::sorted(&raw)).unwrap_or_default());
                if state.digest.as_deref() == Some(digest.as_str()) {
                    if state.configuration_error.take().is_some() { engine.platform.emit(None, "mcp-servers-changed", json!({})); }
                    return;
                }
                drop(state);
                self.close_all();
                let ids: Vec<String> = self.approvals.lock().unwrap().keys().cloned().collect();
                for id in ids { self.resolve_approval(&id, McpError::Changed); }
                let mut state = self.state.lock().unwrap();
                let error = self.apply(&mut state, &raw).err();
                state.configuration_error = error;
            }
            Err(error) => state.configuration_error = Some(error),
        }
        engine.platform.emit(None, "mcp-servers-changed", json!({}));
    }

    fn builtin_by_exported(&self, name: &str) -> Option<&Builtin> {
        self.builtins.iter().find(|b| config::exported_name(b.server, b.name) == name)
    }

    /// Everything Settings › Tools and Connections list.
    pub fn listing(&self) -> Result<Value, McpError> {
        let state = self.state.lock().unwrap();
        if let Some(error) = &state.configuration_error { return Err(error.clone()); }
        Ok(self.snapshot(&state))
    }

    fn snapshot(&self, state: &State) -> Value {
        let (mut listed, mut listed_tools) = (Vec::new(), Vec::new());
        for server in &state.configuration.servers {
            let failure = state.failures.get(&server.id).map(|(detail, code)| json!({"kind": "unclassified", "detail": detail, "code": code})).unwrap_or(Value::Null);
            let status = if !server.enabled { "disabled" } else if state.sign_in_needed.contains(&server.id) { "sign_in" }
                else if state.failures.contains_key(&server.id) { "error" } else { "enabled" };
            let tools = state.tools.get(&server.id).cloned().unwrap_or_default();
            let mut approval = server.tool_approval.clone();
            // A connection's tools that only read run at once until the person picks otherwise.
            if server.connection.is_some() {
                for tool in &tools { approval.entry(tool_name(tool).to_owned()).or_insert_with(|| policy(server, tool)); }
            }
            let instructions = state.instructions.get(&server.id).cloned().unwrap_or_default();
            listed.push(json!({
                "id": server.id, "name": server.name, "command": server.command, "args": server.args, "env": server.env, "enabled": server.enabled,
                "server_type": if server.is_http() { "streamable_http" } else { "stdio" }, "url": server.url, "headers": server.headers,
                "working_directory": server.working_directory, "read_only": false, "unsupported_reason": null, "tool_approval": approval,
                "tool_enabled": server.tool_enabled, "instructions": instructions, "folder": server.folder, "last_failure": failure, "status": status,
                "connection": server.connection, "oauth": server.oauth,
            }));
            for mut tool in tools {
                let name = tool_name(&tool).to_owned();
                let extra = json!({"read_only": read_only(&tool), "server_id": server.id, "server_name": server.name,
                    "enabled": server.enabled && server.tool_enabled.get(&name) != Some(&false), "available": !state.failures.contains_key(&server.id),
                    "user_toggleable": true, "server_instructions": instructions});
                if let (Some(object), Some(extra)) = (tool.as_object_mut(), extra.as_object()) { object.extend(extra.clone()); }
                listed_tools.push(tool);
            }
        }
        for id in config::RESERVED_IDS {
            let approval: Map<String, Value> = self.builtins.iter().filter(|b| b.server == id && b.listed)
                .map(|b| (b.name.to_owned(), state.configuration.builtin_approval.get(&b.key()).cloned().unwrap_or_else(|| b.default_approval.into()).into())).collect();
            let name = if id == "sayzen" { "Sayzen".to_owned() } else { format!("{}{}", id[..1].to_uppercase(), &id[1..]) };
            listed.push(json!({"id": id, "name": name, "server_type": "builtin", "enabled": true, "read_only": true, "tool_approval": approval}));
        }
        for builtin in self.builtins.iter().filter(|b| b.listed) {
            listed_tools.push(json!({"server_id": builtin.server, "server_name": builtin.server, "name": builtin.name, "title": builtin.title,
                "description": builtin.description, "inputSchema": builtin.schema, "enabled": state.configuration.builtin_enabled.get(&builtin.key()) != Some(&false),
                "available": true, "user_toggleable": true, "connection": null}));
        }
        json!({"servers": listed, "tools": listed_tools, "allow_all_tools": state.configuration.allow_all_tools,
               "tool_options": state.configuration.options.raw(), "connection_order": state.configuration.connection_order})
    }

    fn inventory(&self) -> Value {
        let state = self.state.lock().unwrap();
        Value::Array(builtin::INVENTORY.iter().map(|(server, name, title)| {
            let key = format!("{server}:{name}");
            let found = self.builtins.iter().find(|b| b.key() == key);
            json!({"server": server, "name": name, "title": found.map(|b| b.title).unwrap_or(title), "description": found.map(|b| b.description).unwrap_or(""),
                   "runs_on": "api", "available": found.is_some(), "enabled": found.is_some() && state.configuration.builtin_enabled.get(&key) != Some(&false)})
        }).collect())
    }

    /// `toolMetadata`: which server and tool a model's tool name is, for cards and approvals.
    pub fn metadata(&self, name: &str) -> Value {
        // Sayzen's own tools the Assistant answers itself: handoffs, its task threads and schedules.
        if let Some((tool, title)) = OWN_TOOLS.iter().find(|(tool, _)| config::exported_name("sayzen", tool) == name) {
            return json!({"serverId": "sayzen", "serverName": "Sayzen", "toolName": tool, "toolTitle": title, "name": name});
        }
        if let Some(builtin) = self.builtin_by_exported(name) {
            let server_name = if builtin.server == "sayzen" { "Sayzen".to_owned() } else { format!("{}{}", builtin.server[..1].to_uppercase(), &builtin.server[1..]) };
            return json!({"serverId": builtin.server, "serverName": server_name, "toolName": builtin.name, "toolTitle": builtin.title, "name": name});
        }
        let state = self.state.lock().unwrap();
        for server in &state.configuration.servers {
            if let Some(tool) = state.tools.get(&server.id).into_iter().flatten().find(|t| config::exported_name(&server.id, tool_name(t)) == name) {
                let raw = tool_name(tool);
                return json!({"serverId": server.id, "serverName": server.name, "toolName": raw,
                              "toolTitle": tool.get("title").and_then(Value::as_str).unwrap_or(raw), "name": name});
            }
        }
        json!({"serverId": "unknown", "serverName": "Unknown tool", "toolName": name, "toolTitle": name, "name": name})
    }

    /// A connection's tool that only reads and runs without asking: work Sayzen does on its own (the pulse) may use it.

    pub fn is_quiet_read_tool(&self, name: &str) -> bool {
        if ["mcp__sayzen__notes_search","mcp__sayzen__notes_read"].contains(&name) { let s=self.state.lock().unwrap();let key=name.replace("mcp__sayzen__", "sayzen:");return s.configuration.builtin_enabled.get(&key)!=Some(&false) && s.configuration.builtin_approval.get(&key).map(String::as_str).unwrap_or("auto")=="auto"; }
        let state = self.state.lock().unwrap();
        for server in state.configuration.servers.iter().filter(|s| s.enabled && s.connection.is_some()) {
            if let Some(tool) = state.tools.get(&server.id).into_iter().flatten().find(|t| config::exported_name(&server.id, tool_name(t)) == name) {
                return server.tool_enabled.get(tool_name(tool)) != Some(&false) && read_only(tool) && policy(server, tool) == "auto";
            }
        }
        false
    }

    fn without_asking(&self, engine: &Engine) -> bool {
        self.state.lock().unwrap().configuration.allow_all_tools || engine.settings().get("approve_everything").and_then(Value::as_bool) == Some(true)
    }

    /// Counts a web search against its answer's limit, refusing it before anything is asked or fetched.
    fn count_search(&self, operation: Option<Uuid>) -> Result<(), McpError> {
        let limit = self.state.lock().unwrap().configuration.options.searches_per_answer;
        let Some(operation) = operation.filter(|_| limit > 0) else { return Ok(()) };
        let mut searches = self.searches.lock().unwrap();
        let used = searches.get(&operation).copied().unwrap_or(0);
        if used >= limit { return Err(McpError::SearchLimit(limit)); }
        // Only the current answer matters; older ones are forgotten rather than kept for the whole session.
        if !searches.contains_key(&operation) && searches.len() >= 16 { searches.clear(); }
        searches.insert(operation, used + 1);
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    async fn authorize(&self, engine: &Engine, server: &str, tool: &str, title: &str, arguments: &Value, policy: &str, risky: bool,
                       operation: Option<Uuid>, call_id: Option<&str>) -> Result<(), McpError> {
        self.ask(engine, server, tool, title, arguments, policy, risky, operation, call_id, None).await
    }

    /// A coding handoff of an Assistant task, before it reaches the agent (the `agent_task` builtin's approval context
    /// on the Mac). A start or reply that asks shows what will be sent (`agent_preview`) and always asks, whatever bulk
    /// approval says; a discard asks unless bulk approval lets it run. Neither grants a lasting permission, and work
    /// nobody watches is refused.
    pub async fn authorize_agent_task(&self, engine: &Engine, arguments: &Value, agent_preview: Option<Value>, operation: Uuid, call_id: Option<&str>) -> Result<(), McpError> {
        let risky = agent_preview.is_some();
        self.ask(engine, "sayzen", "agent_task", AGENT_TASK_TITLE, arguments, "ask", risky, Some(operation), call_id, agent_preview).await
    }

    #[allow(clippy::too_many_arguments)]
    async fn ask(&self, engine: &Engine, server: &str, tool: &str, title: &str, arguments: &Value, policy: &str, risky: bool,
                 operation: Option<Uuid>, call_id: Option<&str>, agent_preview: Option<Value>) -> Result<(), McpError> {
        let unattended = operation.is_some_and(|o| self.unattended.lock().unwrap().contains(&o));
        if decide(policy, self.without_asking(engine), risky, unattended)? == Decision::Run { return Ok(()); }
        let id = Uuid::new_v4().to_string().to_uppercase();
        let server_name = self.state.lock().unwrap().server(server).map(|s| s.name.clone()).unwrap_or_else(|| server.to_owned());
        // A handoff's approval is for that one request: "always" could let later handoffs through unseen.
        let allows_always = !risky && agent_preview.is_none() && !(server == "sayzen" && tool == "agent_task");
        let mut payload = json!({"requestId": id, "toolCallId": call_id.unwrap_or(&id), "serverId": server, "serverName": server_name, "toolName": tool,
            "toolTitle": title, "arguments": arguments, "timeoutMs": self.approval_timeout().as_millis() as u64, "allowsAlwaysAllow": allows_always});
        if let Some(preview) = agent_preview { payload["agentPreview"] = preview; }
        let (answer, waiting) = oneshot::channel();
        self.approvals.lock().unwrap().insert(id.clone(), PendingApproval {
            answer, server: server.into(), tool: tool.into(), operation, allows_always,
        });
        // A call given up while it waits takes its approval with it.
        struct Forget<'a>(&'a Tools, String);
        impl Drop for Forget<'_> { fn drop(&mut self) { self.0.approvals.lock().unwrap().remove(&self.1); } }
        let _forget = Forget(self, id.clone());
        engine.platform.emit(None, "command-tool-approval-requested", payload);
        match tokio::time::timeout(self.approval_timeout(), waiting).await {
            Ok(Ok(Ok(true))) => Ok(()),
            Ok(Ok(Ok(false))) => Err(McpError::Denied),
            Ok(Ok(Err(error))) => Err(error),
            Ok(Err(_)) => Err(McpError::Cancelled),
            Err(_) => Err(McpError::Timeout),
        }
    }

    fn set_policy(&self, engine: &Engine, id: &str, name: &str, policy: &str) -> Result<(), McpError> {
        let mut state = self.state.lock().unwrap();
        let key = format!("{id}:{name}");
        if let Some(server) = state.configuration.servers.iter_mut().find(|s| s.id == id) {
            server.tool_approval.insert(name.to_owned(), policy.to_owned());
        } else if self.builtins.iter().any(|b| b.key() == key) {
            state.configuration.builtin_approval.insert(key, policy.to_owned());
        } else {
            return Err(McpError::Unavailable);
        }
        self.persist(engine, &mut state)
    }

    fn connection_for(&self, engine: &Engine, server: &ServerConfig) -> Result<Arc<Connection>, McpError> {
        if let Some(existing) = self.connections.lock().unwrap().get(&server.id) { return Ok(existing.clone()); }
        let local = server.connection.as_deref().and_then(|c| connections::local_server(engine, c, &server.id));
        let transport = if let Some((tools, handler)) = local {
            Transport::Local(rpc::Local::new(&server.name, tools, handler))
        } else if server.is_http() {
            let authorization = server.oauth.then(|| connections::token_source(engine, &server.id, server.url.as_deref().unwrap_or("")));
            Transport::Http(rpc::Http::new(server, self.request_timeout(), authorization)?)
        } else {
            let path = engine.platform.search_path();
            let program = path.resolve(&server.command).ok_or(McpError::MissingRuntime)?;
            // The server's own variables win, and replace an inherited one whatever its case, as Windows reads them.
            let mut environment = process::environment(process::inherited(), &[], &[], &path.joined());
            environment.retain(|(key, _)| !server.env.keys().any(|own| own.eq_ignore_ascii_case(key)));
            environment.extend(server.env.clone());
            let launch = process::Launch { program, arguments: server.args.clone(), directory: server.working_directory.as_ref().map(PathBuf::from), environment };
            let child = engine.platform.spawn(&launch).map_err(|_| McpError::MissingRuntime)?;
            Transport::Stdio(rpc::Stdio::start(child, self.request_timeout()))
        };
        let connection = Connection::new(transport);
        self.connections.lock().unwrap().insert(server.id.clone(), connection.clone());
        Ok(connection)
    }

    fn is_local(server: &ServerConfig) -> bool {
        server.connection.as_deref().and_then(connections::catalog::entry).is_some_and(|e| e.google().is_some())
    }

    /// Lists a server's tools.
    pub async fn refresh(&self, engine: &Engine, id: &str) -> Result<(), McpError> {
        let (server, generation) = {
            let mut state = self.state.lock().unwrap();
            let Some(server) = state.server(id).filter(|s| s.enabled).cloned() else { return Ok(()) };
            let generation = state.next();
            state.refresh_generations.insert(id.to_owned(), generation);
            (server, generation)
        };
        let mut opened: Option<Arc<Connection>> = None;
        let outcome = async {
            let connection = self.connection_for(engine, &server)?;
            opened = Some(connection.clone());
            let listed = connection.list_tools().await?;
            Ok::<_, McpError>((listed, connection.instructions()))
        }.await;
        let current_connection = |opened: &Option<Arc<Connection>>| {
            opened.as_ref().is_some_and(|o| self.connections.lock().unwrap().get(id).is_some_and(|c| Arc::ptr_eq(c, o)))
        };
        let mut state = self.state.lock().unwrap();
        // A newer listing of the same server won: this one closes only the connection it opened.
        if state.refresh_generations.get(id) != Some(&generation) {
            drop(state);
            if !current_connection(&opened) { if let Some(o) = opened { o.close(); } }
            return outcome.map(|_| ());
        }
        let validated = outcome.and_then(|(listed, instructions)| {
            // The same server still: a tool choice changed meanwhile (Never, off) doesn't spoil the listing.
            if !state.server(id).is_some_and(|s| s.enabled && s.execution_matches(&server)) { return Err(McpError::Changed); }
            let mut seen = HashSet::new();
            for tool in &listed {
                let name = tool_name(tool);
                let schema_ok = tool.get("inputSchema").and_then(|s| s.get("type")).and_then(Value::as_str) == Some("object");
                if name.is_empty() || name.chars().count() > 128 || !seen.insert(name.to_owned()) || !schema_ok { return Err(McpError::ProtocolFailure); }
            }
            Ok((listed, instructions))
        });
        match validated {
            Ok((listed, instructions)) => {
                state.tools.insert(id.to_owned(), listed);
                state.failures.remove(id);
                state.instructions.insert(id.to_owned(), instructions);
                // Listing proves a sign-in only where it needs one: Google's tools are listed here without a token.
                if !Self::is_local(&server) { state.sign_in_needed.remove(id); }
                Ok(())
            }
            Err(error) => {
                state.tools.insert(id.to_owned(), vec![]);
                state.failures.insert(id.to_owned(), (error.message(), error.failure_code().to_owned()));
                if error.asks_to_sign_in() { state.sign_in_needed.insert(id.to_owned()); }
                drop(state);
                engine.platform.emit(None, "mcp-servers-changed", json!({}));
                if current_connection(&opened) { self.remove_connection(id); } else if let Some(o) = opened { o.close(); }
                Err(error)
            }
        }
    }

    /// The tools the model is offered: every enabled server's and Sayzen's own, sorted by name.
    pub async fn definitions(&self, engine: &Arc<Engine>) -> Result<Vec<Value>, McpError> {
        self.watch(engine);
        let unlisted: Vec<String> = {
            let state = self.state.lock().unwrap();
            if let Some(error) = &state.configuration_error { return Err(error.clone()); }
            state.configuration.servers.iter().filter(|s| s.enabled && !state.tools.contains_key(&s.id)).map(|s| s.id.clone()).collect()
        };
        self.refresh_servers(engine, unlisted).await;
        let state = self.state.lock().unwrap();
        let mut values = Vec::new();
        for server in state.configuration.servers.iter().filter(|s| s.enabled) {
            for tool in state.tools.get(&server.id).into_iter().flatten() {
                let name = tool_name(tool);
                let Some(schema) = tool.get("inputSchema").filter(|s| s.is_object()) else { continue };
                if server.tool_enabled.get(name) == Some(&false) || server.tool_approval.get(name).map(String::as_str) == Some("deny") { continue; }
                let description = tool.get("description").and_then(Value::as_str).or_else(|| tool.get("title").and_then(Value::as_str)).unwrap_or(name);
                values.push(json!({"name": config::exported_name(&server.id, name), "description": description, "input_schema": schema}));
            }
        }
        for builtin in &self.builtins {
            let key = builtin.key();
            if state.configuration.builtin_enabled.get(&key) == Some(&false) || state.configuration.builtin_approval.get(&key).map(String::as_str) == Some("deny") { continue; }
            values.push(json!({"name": config::exported_name(builtin.server, builtin.name), "description": builtin.description, "input_schema": builtin.schema}));
        }
        values.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
        Ok(values)
    }

    /// Runs a tool the model asked for, after its approval. `operation` is the answer it belongs to; `call_id` the
    /// tool call's id, so the island folds the approval into that call's line.
    pub async fn call(&self, engine: &Arc<Engine>, name: &str, arguments: Value, operation: Option<Uuid>, call_id: Option<&str>) -> Result<String, McpError> {
        let size = |value: &Value| serde_json::to_vec(value).map(|d| d.len()).unwrap_or(usize::MAX);
        if size(&arguments) > 1024 * 1024 { return Err(McpError::OutputLimit); }
        if let Some(builtin) = self.builtin_by_exported(name) {
            // A schedule may write a note or add to one (they run without asking, as on the Mac); a full edit asks, so not.
            if matches!(builtin.kind,Kind::NotesEdit) && operation.is_some_and(|o|self.unattended.lock().unwrap().contains(&o)) { return Err(McpError::Unattended); }
            let key = builtin.key();
            let saved = || {
                let state = self.state.lock().unwrap();
                (state.configuration.builtin_enabled.get(&key) != Some(&false), state.configuration.builtin_approval.get(&key).cloned())
            };
            let (enabled, approval) = saved();
            if !enabled { return Err(McpError::Unavailable); }
            let mut effective = builtin::resolved_arguments(builtin.kind, &arguments)?;
            if builtin.kind == Kind::AnalyzeImage {
                if let Some(preview) = crate::engine::recording::commands::copied_preview(engine, operation) { effective["imageContext"] = preview; }
            }
            if size(&effective) > 1024 * 1024 { return Err(McpError::OutputLimit); }
            if matches!(builtin.kind, Kind::WebSearch | Kind::DeepResearch) { self.count_search(operation)?; }
            // A program's effects depend on scripts, profiles and configuration as well as its text: a command
            // always asks, whatever bulk approval says.
            let risky = builtin.kind == Kind::RunCommand;
            let policy = approval.unwrap_or_else(|| builtin.default_approval.to_owned());
            self.authorize(engine, builtin.server, builtin.name, builtin.title, &effective, &policy, risky, operation, call_id).await?;
            let (enabled, approval) = saved();
            if !enabled || approval.as_deref() == Some("deny") { return Err(McpError::Changed); }
            let options = self.state.lock().unwrap().configuration.options;
            let reader = self.reader.lock().unwrap().clone();
            let result = if builtin.kind == Kind::AnalyzeImage { builtin::json_text(&crate::engine::recording::commands::analyze_copied(engine, operation, &effective).await?) } else { builtin::run(engine, builtin.kind, effective, options, &reader).await? };
            if !saved().0 { return Err(McpError::Changed); }
            return Ok(result.chars().take(128_000).collect());
        }
        let (server, tool, sign_in) = {
            let state = self.state.lock().unwrap();
            let found = state.configuration.servers.iter().find_map(|server| {
                state.tools.get(&server.id)?.iter().find(|t| config::exported_name(&server.id, tool_name(t)) == name).map(|t| (server.clone(), t.clone()))
            });
            let Some((server, tool)) = found.filter(|(s, t)| s.enabled && s.tool_enabled.get(tool_name(t)) != Some(&false)) else { return Err(McpError::Unavailable) };
            let sign_in = state.sign_in_generations.get(&server.id).copied();
            (server, tool, sign_in)
        };
        let raw = tool_name(&tool).to_owned();
        let title = tool.get("title").and_then(Value::as_str).unwrap_or(&raw).to_owned();
        self.authorize(engine, &server.id, &raw, &title, &arguments, &policy(&server, &tool), false, operation, call_id).await?;
        {
            // Approved under the sign-in it was asked for, and for the same server as it is now.
            let state = self.state.lock().unwrap();
            let same_sign_in = state.sign_in_generations.get(&server.id).copied() == sign_in && !state.reserved.contains(&server.id);
            let same = state.server(&server.id).is_some_and(|s| s.execution_matches(&server) && s.enabled
                && s.tool_enabled.get(&raw) != Some(&false) && s.tool_approval.get(&raw).map(String::as_str) != Some("deny"));
            if !same_sign_in || !same { return Err(McpError::Changed); }
        }
        let connection = self.connection_for(engine, &server)?;
        let result = match connection.call(&raw, arguments).await {
            Ok(result) => result,
            Err(error) => {
                // Only while this call's connection is still the server's: a Refresh or a new sign-in meanwhile
                // opened another, which this failure must not close or mark.
                let current = self.connections.lock().unwrap().get(&server.id).is_some_and(|c| Arc::ptr_eq(c, &connection));
                if current {
                    if error.asks_to_sign_in() {
                        self.state.lock().unwrap().sign_in_needed.insert(server.id.clone());
                        engine.platform.emit(None, "mcp-servers-changed", json!({}));
                    }
                    self.remove_connection(&server.id);
                }
                return Err(error);
            }
        };
        let proven = {
            let mut state = self.state.lock().unwrap();
            let same = state.server(&server.id).is_some_and(|s| s.execution_matches(&server) && s.enabled && s.tool_enabled.get(&raw) != Some(&false));
            if !same { return Err(McpError::Changed); }
            // A call that reached the service proves the sign-in again; for Google's, only one without an error.
            (!Self::is_local(&server) || result.get("isError") != Some(&Value::Bool(true))) && state.sign_in_needed.remove(&server.id)
        };
        if proven { engine.platform.emit(None, "mcp-servers-changed", json!({})); }
        // The MCP result envelope stays whole for the cards and the provider's error reading, so an oversized one
        // fails rather than being cut.
        let text = serde_json::to_string(&config::sorted(&result)).map_err(|_| McpError::ProtocolFailure)?;
        if text.len() > 512_000 || text.chars().count() > 128_000 { return Err(McpError::OutputLimit); }
        Ok(text)
    }

    // Connections (Settings › Connections).

    /// The server a connection key names: a catalog id, or "server:<id>" for one of the person's own.
    pub fn connection_server_id(&self, key: &str) -> Option<String> {
        let state = self.state.lock().unwrap();
        if let Some(id) = key.strip_prefix("server:") {
            return state.configuration.servers.iter().find(|s| s.id == id && !Self::catalog_server(&state, s)).map(|s| s.id.clone());
        }
        state.configuration.servers.iter().find(|s| s.connection.as_deref() == Some(key)).map(|s| s.id.clone())
    }

    /// The server a catalog connection uses: the first that names it. Another naming it too (a hand-edited
    /// mcp.json) is listed and managed as one of the person's own.
    fn catalog_server(state: &State, server: &ServerConfig) -> bool {
        let Some(connection) = server.connection.as_deref().filter(|c| *c != "custom") else { return false };
        state.configuration.servers.iter().find(|s| s.connection.as_deref() == Some(connection)).is_some_and(|s| s.id == server.id)
    }

    pub fn is_catalog_server(&self, id: &str) -> bool {
        let state = self.state.lock().unwrap();
        state.server(id).is_some_and(|s| Self::catalog_server(&state, s))
    }

    /// Adds or replaces a connection's server and lists its tools; the failure to show when listing failed. `key` is
    /// the catalog id, or for the person's own connector its name (a new one) or server id (`replacing`). `save`
    /// stores the sign-in under the server's id before anything is asked of it; `abandon` removes it again.
    #[allow(clippy::too_many_arguments)]
    pub async fn save_connection<S, A>(&self, engine: &Engine, key: &str, name: &str, url: &str, oauth: bool, catalog: bool, replacing: bool, save: S, abandon: A)
        -> Result<(String, Option<String>), McpError>
    where S: FnOnce(String) -> BoxFuture<Result<(), McpError>>, A: FnOnce(String) -> BoxFuture<()> {
        let (id, existing) = {
            let mut state = self.state.lock().unwrap();
            if let Some(error) = &state.configuration_error { return Err(error.clone()); }
            let existing = if catalog { state.configuration.servers.iter().find(|s| s.connection.as_deref() == Some(key)).cloned() }
                else if replacing { state.server(key).cloned() } else { None };
            if replacing && existing.is_none() { return Err(McpError::Unavailable); }
            let mut id = existing.as_ref().map(|e| e.id.clone()).unwrap_or_else(|| config::slug(key));
            if existing.is_none() {
                let base = id.clone();
                let mut number = 2;
                while state.server(&id).is_some() || state.reserved.contains(&id) || config::RESERVED_IDS.contains(&id.as_str()) { id = format!("{base}-{number}"); number += 1; }
            }
            if state.reserved.contains(&id) { return Err(McpError::Changed); }
            state.reserved.insert(id.clone());
            // Before anything waits: approvals asked under the sign-in being replaced are refused, and calls already
            // past theirs see a new generation and stop rather than run under the new sign-in.
            let generation = state.next();
            state.sign_in_generations.insert(id.clone(), generation);
            (id, existing)
        };
        struct Release<'a>(&'a Tools, String);
        impl Drop for Release<'_> {
            fn drop(&mut self) {
                let mut state = self.0.state.lock().unwrap();
                state.reserved.remove(&self.1);
                let generation = state.next();
                state.sign_in_generations.insert(self.1.clone(), generation);
            }
        }
        let _release = Release(self, id.clone());
        self.cancel_approvals(&id);
        let value = ServerConfig {
            id: id.clone(), name: existing.as_ref().map(|e| e.name.clone()).unwrap_or_else(|| name.to_owned()), url: Some(url.to_owned()),
            headers: existing.as_ref().map(|e| e.headers.clone()).unwrap_or_default(), enabled: true,
            tool_approval: existing.as_ref().map(|e| e.tool_approval.clone()).unwrap_or_default(),
            tool_enabled: existing.as_ref().map(|e| e.tool_enabled.clone()).unwrap_or_default(),
            connection: Some(if catalog { key.to_owned() } else { "custom".into() }), oauth, ..Default::default()
        };
        self.remove_connection(&id);
        save(id.clone()).await?;
        let kept = {
            let mut state = self.state.lock().unwrap();
            // Still ours after the waits: a new connection's id is free, a replaced one still names the same server.
            let kept = match state.configuration.servers.iter().position(|s| s.id == id) {
                Some(index) => {
                    let current = state.configuration.servers[index].clone();
                    let same = existing.as_ref().is_some_and(|e| e.connection == current.connection);
                    // The person's latest choices win over those read before the waits.
                    if same {
                        state.configuration.servers[index] = ServerConfig { name: current.name, headers: current.headers, tool_approval: current.tool_approval,
                            tool_enabled: current.tool_enabled, enabled: current.enabled, ..value };
                    }
                    same
                }
                // Disconnected while it was saving: the disconnect wins, and the sign-in just stored goes too.
                None if existing.is_some() => false,
                None => { state.configuration.servers.push(value); true }
            };
            if kept {
                state.sign_in_needed.remove(&id);
                state.failures.remove(&id);
                let order_key = if catalog { key.to_owned() } else { format!("server:{id}") };
                if !state.configuration.connection_order.contains(&order_key) { state.configuration.connection_order.push(order_key); }
                self.persist(engine, &mut state)?;
            }
            kept
        };
        if !kept { abandon(id).await; return Err(McpError::Changed); }
        match self.refresh(engine, &id).await {
            Ok(()) => Ok((id, None)),
            Err(error) => { engine.platform.emit(None, "mcp-servers-changed", json!({})); Ok((id, Some(error.message()))) }
        }
    }

    /// Lists a server's tools again on a fresh connection (`refresh_mcp_server_tools`).
    pub async fn refresh_server(&self, engine: &Engine, id: &str) -> Result<(), McpError> {
        self.remove_connection(id);
        self.refresh(engine, id).await
    }

    /// Lists the tools of every enabled server not yet listed this launch (Settings › Connections opened), once each.
    pub async fn load_missing_tools(&self, engine: &Engine) -> bool {
        let missing: Vec<String> = {
            let state = self.state.lock().unwrap();
            state.configuration.servers.iter().filter(|s| s.enabled && !state.tools.contains_key(&s.id)).map(|s| s.id.clone()).collect()
        };
        let changed = !missing.is_empty();
        self.refresh_servers(engine, missing).await;
        changed
    }

    async fn refresh_servers(&self, engine: &Engine, ids: Vec<String>) {
        stream::iter(ids).for_each_concurrent(4, |id| async move { let _ = self.refresh(engine, &id).await; }).await;
    }

    pub async fn set_server_enabled(&self, engine: &Engine, id: &str, enabled: bool) -> Result<(), McpError> {
        {
            let mut state = self.state.lock().unwrap();
            if let Some(error) = &state.configuration_error { return Err(error.clone()); }
            let index = state.configuration.servers.iter().position(|s| s.id == id).ok_or(McpError::Unavailable)?;
            // Settled before anything waits: no approved call can pass its checks and open a new connection meanwhile.
            let generation = state.next();
            state.sign_in_generations.insert(id.to_owned(), generation);
            state.configuration.servers[index].enabled = enabled;
            self.persist(engine, &mut state)?;
        }
        self.cancel_approvals(id);
        self.remove_connection(id);
        if enabled { let _ = self.refresh(engine, id).await; }
        Ok(())
    }

    /// Removes a connection's server; its id, so its sign-in can be deleted too.
    pub fn remove_connection_server(&self, engine: &Engine, key: &str) -> Result<Option<String>, McpError> {
        if let Some(error) = self.configuration_error() { return Err(error); }
        let id = self.connection_server_id(key);
        {
            let mut state = self.state.lock().unwrap();
            state.configuration.connection_order.retain(|k| k != key);
            if let Some(id) = &id {
                let generation = state.next();
                state.sign_in_generations.insert(id.clone(), generation);
                state.configuration.servers.retain(|s| &s.id != id);
                state.tools.remove(id);
                state.failures.remove(id);
                state.sign_in_needed.remove(id);
            }
            self.persist(engine, &mut state)?;
        }
        if let Some(id) = &id { self.cancel_approvals(id); self.remove_connection(id); }
        Ok(id)
    }

    pub fn set_connection_order(&self, engine: &Engine, keys: Vec<String>) -> Result<(), McpError> {
        let mut state = self.state.lock().unwrap();
        if let Some(error) = &state.configuration_error { return Err(error.clone()); }
        if keys.len() > 200 || keys.iter().collect::<HashSet<_>>().len() != keys.len() { return Err(McpError::InvalidConfiguration("Invalid order.".into())); }
        state.configuration.connection_order = keys;
        self.persist(engine, &mut state)
    }

    fn server_root(&self) -> Result<PathBuf, McpError> {
        let root = self.directory.join("servers");
        std::fs::create_dir_all(&root).map_err(|e| McpError::Io(e.kind()))?;
        Ok(root)
    }

    fn probe(engine: &Engine, runtime: &str) -> Value {
        let install = match runtime {
            "uv" => "winget install --id astral-sh.uv -e",
            "bun" => "winget install --id Oven-sh.Bun -e",
            "node" => "winget install --id OpenJS.NodeJS.LTS -e",
            "python3" => "winget install --id Python.Python.3.13 -e",
            _ => return json!({"installations": [], "install_command": ""}),
        };
        let path = engine.platform.search_path();
        let mut found: Vec<String> = path.folders.iter().filter_map(|folder| {
            SearchPathOne(&path).resolve_in(folder, runtime).map(|p| p.to_string_lossy().into_owned())
        }).collect();
        found.sort();
        found.dedup();
        json!({"runtime": runtime, "installations": found.iter().map(|p| json!({"path": p, "version": "Installed", "source": "PATH"})).collect::<Vec<_>>(), "install_command": install})
    }

    async fn scaffold(&self, engine: &Engine, args: &Value) -> Result<Value, McpError> {
        let name = required(args, "name")?;
        let runtime = required(args, "runtime")?;
        let executable = required(args, "executable")?;
        let found = engine.platform.search_path().resolve(&executable);
        let (true, Some(found)) = (["uv", "bun"].contains(&runtime.as_str()), found) else { return Err(McpError::MissingRuntime) };
        let root = match args.get("root").and_then(Value::as_str) { Some(root) => PathBuf::from(root), None => self.server_root()? };
        let (mut id, mut suffix) = (config::slug(&name), 2);
        let mut folder = root.join(&id);
        loop {
            let taken = self.state.lock().unwrap().server(&id).is_some();
            if !folder.exists() && !taken { break; }
            id = format!("{}-{suffix}", config::slug(&name));
            suffix += 1;
            folder = root.join(&id);
        }
        std::fs::create_dir(&folder).map_err(|e| McpError::Io(e.kind()))?;
        let (filename, source) = if runtime == "uv" { ("server.py", PYTHON_SCAFFOLD) } else { ("index.ts", TYPESCRIPT_SCAFFOLD) };
        let file = folder.join(filename);
        std::fs::write(&file, source).map_err(|e| McpError::Io(e.kind()))?;
        let file_text = file.to_string_lossy().into_owned();
        let argv: Vec<String> = if runtime == "uv" { vec!["run".into(), "--no-project".into(), file_text] } else { vec!["run".into(), file_text] };
        let folder_text = folder.to_string_lossy().into_owned();
        let server = ServerConfig { id: id.clone(), name: name.clone(), command: found.to_string_lossy().into_owned(), args: argv.clone(),
            working_directory: Some(folder_text.clone()), enabled: true, folder: Some(folder_text.clone()), ..Default::default() };
        {
            let mut state = self.state.lock().unwrap();
            state.configuration.servers.push(server);
            self.persist(engine, &mut state)?;
        }
        // No package manager or install runs here. Discovery happens on an explicit refresh.
        let own = json!({"mcpServers": {id.clone(): {"command": found.to_string_lossy(), "args": argv, "cwd": folder_text}}});
        write_atomic(&folder.join("mcp.json"), &serde_json::to_vec(&config::sorted(&own)).unwrap_or_default()).map_err(|e| McpError::Io(e.kind()))?;
        Ok(json!({"id": id, "name": name, "folder": folder_text, "runtime": runtime,
            "handoff_prompt": format!("Add MCP tools to {filename} in {folder_text}. Keep stdout exclusively newline-delimited JSON-RPC. Implement each tool in tools/list and tools/call. Then refresh tools in Sayzen.")}))
    }

    async fn command(&self, engine: &Arc<Engine>, command: &str, args: &Value) -> Result<Value, McpError> {
        const NEEDS_CONFIGURATION: [&str; 7] = ["save_mcp_server", "delete_mcp_server", "import_mcp_config_folder", "update_mcp_tool_approval_policy",
                                               "update_mcp_tool_enabled", "update_mcp_tool_settings", "scaffold_mcp_server"];
        if NEEDS_CONFIGURATION.contains(&command) { if let Some(error) = self.configuration_error() { return Err(error); } }
        let snapshot = || self.snapshot(&self.state.lock().unwrap());
        match command {
            "list_mcp_servers" => self.listing(),
            "get_mcp_config_path" => Ok(self.config_path.to_string_lossy().into()),
            "mcp_servers_root" => Ok(self.server_root()?.to_string_lossy().into()),
            "pick_mcp_servers_root" => {
                let (platform, root) = (engine.platform.clone(), self.server_root()?);
                let picked = tokio::task::spawn_blocking(move || platform.pick_folder(Some(&root))).await.ok().flatten();
                Ok(picked.map(|p| Value::String(p.to_string_lossy().into_owned())).unwrap_or(Value::Null))
            }
            "save_mcp_server" => {
                let raw = args.get("server").filter(|s| s.is_object()).ok_or_else(|| McpError::InvalidConfiguration("Missing server.".into()))?;
                let id = raw.get("id").and_then(Value::as_str).map(str::to_owned)
                    .unwrap_or_else(|| config::slug(raw.get("name").and_then(Value::as_str).unwrap_or("server")));
                let value = config::parse_server(raw, &id, &self.directory, known_connection)?;
                self.remove_connection(&value.id);
                {
                    let mut state = self.state.lock().unwrap();
                    match state.configuration.servers.iter_mut().find(|s| s.id == value.id) { Some(slot) => *slot = value.clone(), None => state.configuration.servers.push(value.clone()) }
                    self.persist(engine, &mut state)?;
                }
                self.refresh(engine, &value.id).await?;
                Ok(snapshot())
            }
            "delete_mcp_server" => {
                let id = required(args, "id")?;
                self.remove_connection(&id);
                self.cancel_approvals(&id);
                {
                    let mut state = self.state.lock().unwrap();
                    state.configuration.servers.retain(|s| s.id != id);
                    state.tools.remove(&id);
                    state.failures.remove(&id);
                    self.persist(engine, &mut state)?;
                }
                // A server removed here takes its sign-in with it.
                connections::forget_sign_in(engine, &id);
                Ok(snapshot())
            }
            "refresh_mcp_server_tools" => {
                self.refresh_server(engine, &required(args, "id")?).await?;
                Ok(snapshot())
            }
            "reload_mcp_config" => {
                self.shutdown();
                let (raw, stamp) = self.read_own()?;
                let enabled: Vec<String> = {
                    let mut state = self.state.lock().unwrap();
                    self.apply(&mut state, &raw)?;
                    state.stamp = stamp;
                    state.configuration_error = None;
                    state.configuration.servers.iter().filter(|s| s.enabled).map(|s| s.id.clone()).collect()
                };
                self.refresh_servers(engine, enabled).await;
                Ok(snapshot())
            }
            "open_mcp_config_file" => {
                if !self.config_path.exists() { let mut state = self.state.lock().unwrap(); self.persist(engine, &mut state)?; }
                engine.platform.open_path(&self.config_path)?;
                Ok(Value::Null)
            }
            "open_mcp_server_folder" => {
                let id = args.get("id").and_then(Value::as_str).unwrap_or("");
                let folder = self.state.lock().unwrap().server(id).and_then(|s| s.folder.clone().or_else(|| s.working_directory.clone())).ok_or(McpError::Unavailable)?;
                engine.platform.open_path(Path::new(&folder))?;
                Ok(Value::Null)
            }
            "import_mcp_config_folder" => {
                let chosen = match args.get("path").and_then(Value::as_str) {
                    Some(path) => PathBuf::from(path),
                    None => {
                        let platform = engine.platform.clone();
                        match tokio::task::spawn_blocking(move || platform.pick_folder(None)).await.ok().flatten() { Some(path) => path, None => return Ok(snapshot()) }
                    }
                };
                let file = if chosen.extension().is_some_and(|e| e.eq_ignore_ascii_case("json")) { chosen } else { chosen.join("mcp.json") };
                let base = file.parent().map(Path::to_path_buf).unwrap_or_default();
                let imported = config::parse_servers(&config::read_raw(&file)?, &base, &known_connection)?;
                let mut ids = Vec::new();
                {
                    let mut state = self.state.lock().unwrap();
                    for mut value in imported {
                        let original = value.id.clone();
                        let mut number = 2;
                        while state.server(&value.id).is_some() { value.id = format!("{original}-{number}"); number += 1; }
                        // A catalog connection already here: the copy is one of the person's own; a second Google one
                        // has no endpoint to fall back to, so it isn't imported.
                        if let Some(connection) = value.connection.clone().filter(|c| c != "custom") {
                            if state.configuration.servers.iter().any(|s| s.connection.as_deref() == Some(connection.as_str())) {
                                if connections::catalog::entry(&connection).is_some_and(|e| e.google().is_some()) { continue; }
                                value.connection = Some("custom".into());
                            }
                        }
                        ids.push(value.id.clone());
                        state.configuration.servers.push(value);
                    }
                    self.persist(engine, &mut state)?;
                }
                self.refresh_servers(engine, ids).await;
                Ok(snapshot())
            }
            "update_mcp_tool_approval_policy" => {
                let (id, name, policy) = (required(args, "serverId")?, required(args, "toolName")?, required(args, "policy")?);
                if !["ask", "auto", "deny"].contains(&policy.as_str()) { return Err(McpError::InvalidConfiguration("Unknown approval policy.".into())); }
                self.set_policy(engine, &id, &name, &policy)?;
                Ok(snapshot())
            }
            "update_mcp_tool_enabled" => {
                let (id, name) = (required(args, "serverId")?, required(args, "toolName")?);
                let enabled = args.get("enabled").and_then(Value::as_bool).ok_or_else(|| McpError::InvalidConfiguration("Missing enabled value.".into()))?;
                let key = format!("{id}:{name}");
                let mut state = self.state.lock().unwrap();
                if let Some(server) = state.configuration.servers.iter_mut().find(|s| s.id == id) { server.tool_enabled.insert(name, enabled); }
                else if self.builtins.iter().any(|b| b.key() == key) { state.configuration.builtin_enabled.insert(key, enabled); }
                else { return Err(McpError::Unavailable); }
                self.persist(engine, &mut state)?;
                Ok(self.snapshot(&state))
            }
            "update_mcp_tool_settings" => {
                if args.get("allowAllTools").is_some_and(|v| !v.is_boolean()) { return Err(McpError::InvalidConfiguration("Missing allow value.".into())); }
                if args.get("options").is_some_and(|v| !v.is_object()) { return Err(McpError::InvalidConfiguration("Unknown tool option.".into())); }
                let mut state = self.state.lock().unwrap();
                let empty = Map::new();
                let options = state.configuration.options.updated(args.get("options").and_then(Value::as_object).unwrap_or(&empty))?;
                if let Some(allow) = args.get("allowAllTools").and_then(Value::as_bool) { state.configuration.allow_all_tools = allow; }
                state.configuration.options = options;
                self.persist(engine, &mut state)?;
                Ok(self.snapshot(&state))
            }
            "respond_mcp_tool_approval" => {
                let (id, decision) = (required(args, "requestId")?, required(args, "decision")?);
                let pending = {
                    let mut approvals = self.approvals.lock().unwrap();
                    let valid = ["allow_once", "always_allow", "deny"].contains(&decision.as_str())
                        && approvals.get(&id).is_some_and(|a| decision != "always_allow" || a.allows_always);
                    if !valid { return Err(McpError::Unavailable); }
                    approvals.remove(&id).ok_or(McpError::Unavailable)?
                };
                if decision == "always_allow" {
                    if let Err(error) = self.set_policy(engine, &pending.server, &pending.tool, "auto") {
                        let _ = pending.answer.send(Err(error.clone()));
                        return Err(error);
                    }
                }
                let _ = pending.answer.send(Ok(decision != "deny"));
                Ok(Value::Null)
            }
            "probe_server_runtime" => Ok(Self::probe(engine, &required(args, "runtime")?)),
            "scaffold_mcp_server" => self.scaffold(engine, args).await,
            "get_api_builtin_inventory" => Ok(json!({"builtins": self.inventory()})),
            _ => Err(McpError::Unavailable),
        }
    }
}

/// Looks a program up in one folder of a search path.
struct SearchPathOne<'a>(&'a process::SearchPath);

impl SearchPathOne<'_> {
    fn resolve_in(&self, folder: &Path, name: &str) -> Option<PathBuf> {
        process::SearchPath { folders: vec![folder.to_path_buf()], extensions: self.0.extensions.clone() }.resolve(name)
    }
}

const COMMANDS: [&str; 18] = ["list_mcp_servers", "save_mcp_server", "delete_mcp_server", "reload_mcp_config", "refresh_mcp_server_tools", "probe_server_runtime",
    "scaffold_mcp_server", "get_mcp_config_path", "open_mcp_config_file", "open_mcp_server_folder", "mcp_servers_root", "pick_mcp_servers_root",
    "import_mcp_config_folder", "get_api_builtin_inventory", "update_mcp_tool_enabled", "update_mcp_tool_settings", "update_mcp_tool_approval_policy",
    "respond_mcp_tool_approval"];
/// Answered only by the island that shows them.
const APPROVAL_COMMANDS: [&str; 1] = ["respond_mcp_tool_approval"];
/// They can start programs: accepted only from the main window.
const CONFIGURATION_COMMANDS: [&str; 11] = ["pick_mcp_servers_root", "save_mcp_server", "delete_mcp_server", "refresh_mcp_server_tools", "reload_mcp_config",
    "import_mcp_config_folder", "update_mcp_tool_approval_policy", "update_mcp_tool_enabled", "update_mcp_tool_settings", "scaffold_mcp_server", "probe_server_runtime"];

/// The tool and MCP commands. `None` leaves the command to the rest of the engine.
pub async fn invoke(engine: &Arc<Engine>, command: &str, args: &Value, surface: Surface) -> Option<CommandResult> {
    if !COMMANDS.contains(&command) { return None; }
    if APPROVAL_COMMANDS.contains(&command) && surface != Surface::Command {
        return Some(Err(CommandError::forbidden("Approvals are answered in the island.")));
    }
    if CONFIGURATION_COMMANDS.contains(&command) && surface != Surface::Main {
        return Some(Err(CommandError::forbidden("Tools are configured in the main window.")));
    }
    engine.tools.watch(engine);
    Some(engine.tools.command(engine, command, args).await.map_err(|e| e.command_error()))
}

impl Engine {
    /// The tools a model may call in this answer, Anthropic-shaped (`name`, `description`, `input_schema`).
    pub async fn tool_definitions(self: &Arc<Self>) -> Result<Vec<Value>, CommandError> {
        self.tools.definitions(self).await.map_err(|e| e.command_error())
    }

    /// Runs the tools the model asks for in one answer (`operation`), each after its approval. A failure becomes
    /// the tool's result, `Error: …`, for the model to read.
    pub fn tool_executor(self: &Arc<Self>, operation: Uuid) -> ToolExecutor {
        let engine: Weak<Engine> = Arc::downgrade(self);
        Arc::new(move |call_id: String, name: String, input: Value| {
            let engine = engine.clone();
            Box::pin(async move {
                let Some(engine) = engine.upgrade() else { return "Error: Request cancelled.".to_owned() };
                match engine.tools.call(&engine, &name, input, Some(operation), Some(&call_id)).await {
                    Ok(result) => result,
                    Err(error) => format!("Error: {}", error.message()),
                }
            })
        })
    }

    /// Tells the pages about a tool call's card, as the Mac's `toolEvent` does: started, then finished or failed.
    pub fn tool_event(&self, card: &ToolCard, duration: Option<Duration>) {
        let mut payload = self.tools.metadata(&card.name);
        let failed = card.status == "error";
        payload["id"] = card.id.clone().into();
        payload["arguments"] = if card.input.is_object() { card.input.clone() } else { json!({}) };
        payload["status"] = match card.status { "completed" => "success", "error" => "failed", _ => "running" }.into();
        let server = payload["serverId"].as_str().unwrap_or("").to_owned();
        let tool = payload["toolName"].as_str().unwrap_or(&card.name).to_owned();
        payload["payload"] = super::library::toolcard::make(&server, &tool, &card.result, failed);
        if let Some(duration) = duration { payload["durationMs"] = (duration.as_millis() as u64).into(); }
        if card.status == "running" {
            self.platform.emit(None, "command-tool-call", payload.clone());
            self.platform.emit(None, "command-tool-call-started", payload);
        } else {
            self.platform.emit(None, if failed { "command-tool-call-failed" } else { "command-tool-call-finished" }, payload);
        }
    }
}

const PYTHON_SCAFFOLD: &str = r#"#!/usr/bin/env python3
"""An empty, dependency-free MCP stdio server. Add your own tools below."""
import json, sys
for line in sys.stdin:
    try:
        request = json.loads(line)
        if 'id' not in request: continue
        method = request.get('method')
        if method == 'initialize': result = {'protocolVersion': '2025-11-25', 'capabilities': {'tools': {}}, 'serverInfo': {'name': 'Your server', 'version': '1.0.0'}}
        elif method == 'tools/list': result = {'tools': []}
        elif method == 'ping': result = {}
        else:
            print(json.dumps({'jsonrpc':'2.0','id':request['id'],'error':{'code':-32601,'message':'Method not implemented'}}), flush=True)
            continue
        print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':result}), flush=True)
    except Exception:
        print('Invalid MCP request', file=sys.stderr)
"#;

const TYPESCRIPT_SCAFFOLD: &str = r#"// Empty, dependency-free Bun MCP stdio server. Add your own tools below.
let buffer = '';
for await (const bytes of Bun.stdin.stream()) {
  buffer += new TextDecoder().decode(bytes);
  let newline;
  while ((newline = buffer.indexOf('\n')) >= 0) {
    const line = buffer.slice(0,newline); buffer = buffer.slice(newline+1);
    try {
      const request = JSON.parse(line);
      if (request.id === undefined) continue;
      const result = request.method === 'initialize' ? {protocolVersion:'2025-11-25',capabilities:{tools:{}},serverInfo:{name:'Your server',version:'1.0.0'}} : request.method === 'tools/list' ? {tools:[]} : request.method === 'ping' ? {} : null;
      console.log(JSON.stringify(result === null ? {jsonrpc:'2.0',id:request.id,error:{code:-32601,message:'Method not implemented'}} : {jsonrpc:'2.0',id:request.id,result}));
    } catch { console.error('Invalid MCP request'); }
  }
}
"#;

#[cfg(test)]
mod unattended_tests {
 use super::*;
 #[test] fn only_read_operations_run_unattended() {
  for (name, allowed) in [("mcp__sayzen__schedule","list"),("mcp__sayzen__agent_task","status")] {
   assert!(unattended_operation(name,&json!({"op":allowed})));
   for op in ["start","reply","stop","save","delete",""] { assert!(!unattended_operation(name,&json!({"op":op}))); }
  }
 }
}
