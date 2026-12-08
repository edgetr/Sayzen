//! Coding agents: Claude Code and Codex run as child processes speaking their stream-JSON and app-server protocols,
//! T3 Code through its `t3` command, with the Mac's commands, shapes and events (`AgentRuntime.swift`). Processes,
//! the registry's PATH, the folder picker, keep-awake and Explorer are the platform's (`crate::win::agents`); the rest,
//! the protocols, permissions, the queue and git, is here and runs anywhere.

mod catalog;
pub mod environment;
pub mod git;
pub mod handoff;
pub mod host;
mod kind;
pub mod names;
pub mod paths;
mod permissions;
mod plan;
pub mod process;

pub mod risky;
mod runtime;
pub(crate) use runtime::{run_task_boxed, prepare as annotation_prepare};
pub mod t3;
#[cfg(test)]
pub(crate) mod tests;

pub use process::Launch;
pub use runtime::quiet_instructions;

use super::error::{CommandError, CommandResult};
use super::{Engine, Surface};
use crate::engine::providers::agent_catalog::AgentModel;
use process::ProcessResult;
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;
use tokio::task::AbortHandle;

/// An agent failure in the Mac's shape (`AgentRuntimeError.payload`): kind "agent", retryable unless the request
/// itself was wrong.
pub fn failure(code: &'static str, message: impl Into<String>) -> CommandError {
    CommandError { message: message.into(), kind: "agent", code, retryable: !["invalid_request", "unsupported", "folder_refused"].contains(&code) }
}

pub(crate) fn is_control(c: char) -> bool { crate::engine::providers::is_control(c) }
fn new_uuid() -> String { crate::engine::library::new_id() }
fn base64(data: &[u8]) -> String { use base64::Engine as _; base64::engine::general_purpose::STANDARD.encode(data) }

/// The person's home folder: `%USERPROFILE%` on Windows.
pub fn home_directory() -> PathBuf {
    std::env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).map(PathBuf::from).unwrap_or_default()
}

/// What running a program needs: the platform that starts it, the search path it gets and is found on, and the
/// folders Sayzen keeps agents' work in.
#[derive(Clone)]
pub struct Host {
    pub platform: Arc<dyn super::Platform>,
    pub search_path: String,
    pub pathext: String,
    pub home: PathBuf,
    pub worktrees: PathBuf,
}

impl Host {
    pub fn which(&self, name: &str) -> Option<PathBuf> { environment::resolve(name, &self.search_path, &self.pathext, paths::HOST) }

    /// Only the allowlisted environment, the agent's own `prefixes`, and the search path as PATH.
    pub fn launch(&self, program: &Path, arguments: Vec<String>, directory: Option<&Path>, prefixes: &[&str], removed: &[&str]) -> Launch {
        let environment = crate::engine::process::environment(crate::engine::process::inherited(), prefixes, removed, &self.search_path);
        Launch { program: program.to_path_buf(), arguments, directory: directory.map(Path::to_path_buf), environment }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn run(&self, program: &Path, arguments: Vec<String>, input: Option<&str>, directory: Option<&Path>, timeout: Duration, limit: usize,
                     prefixes: &[&str]) -> Result<ProcessResult, CommandError> {
        let launch = self.launch(program, arguments, directory, prefixes, &[]);
        process::run(self.platform.as_ref(), &launch, input, timeout, limit).await
    }
}

type Row = Map<String, Value>;

pub(super) const DEFAULT_CONFIG: [(&str, bool); 4] = [("connected", false), ("enabled", true), ("askBeforeStart", true), ("showNotices", true)];

fn default_config() -> Row {
    let mut row: Row = DEFAULT_CONFIG.iter().map(|(k, v)| ((*k).to_owned(), Value::Bool(*v))).collect();
    row.insert("permission".into(), "project".into());
    row
}

/// A start waiting for one of the three slots.
struct Queued { id: String, arguments: Row, session: Option<String> }

/// Where this runtime finds things: the real ones in the app, a test's own in tests.
#[derive(Clone)]
struct Setup {
    /// The agents' programs, fixed (tests); `None` looks them up.
    overrides: Option<HashMap<String, PathBuf>>,
    /// Where the CLIs' own settings are read from (`.claude`, `.codex`, `.t3`).
    home: PathBuf,
    /// Tasks without a project get a folder under here (`Documents\Claude`, …).
    project_root: PathBuf,
    worktrees: PathBuf,
    search_path: Option<String>,
    t3_runner: Option<t3::Runner>,
    t3_poll: Duration,
}

#[derive(Default)]
struct State {
    config: HashMap<String, Row>,
    tasks: Vec<Row>,
    agents: HashMap<String, Row>,
    models: HashMap<String, Vec<AgentModel>>,
    channels: HashMap<String, Arc<process::Channel>>,
    generations: HashMap<String, u64>,
    stop_revisions: HashMap<String, u64>,
    /// Runs whose result is in but whose process is still draining.
    retiring: HashMap<String, u64>,
    deadlines: HashMap<String, AbortHandle>,
    t3_watchers: HashMap<String, AbortHandle>,
    t3_sending: HashSet<String>,
    starting: HashSet<String>,
    stopping: HashSet<String>,
    startup_messages: HashMap<String, Vec<Value>>,
    closed: bool,
    storage_failure: bool,
    revision: u64,
    execution_revisions: HashMap<String, u64>,
    execution_options: HashMap<String, (Option<String>, Option<String>)>,
    /// Requests from running agents waiting for the person, oldest first; the island shows the first.
    permissions: Vec<permissions::Request>,
    file_changes: HashMap<String, Row>,
    file_details: HashMap<String, Row>,
    file_deletions: HashMap<String, Row>,
    /// The latest subscription usage each agent reported.
    usage: HashMap<String, Row>,
    queued: Vec<Queued>,
    /// Tasks whose finished work is leaving its worktree, or being discarded.
    delivering: HashSet<String>,
    /// Tasks past the three-at-a-time check still making their worktree: they hold their slot.
    reserved: HashSet<String>,
    /// While the launch's recovery and sweep run, no task makes or restores a worktree.
    recovering: bool,
    project_catalog: Option<Vec<Value>>,
    catalog_full: bool,
    catalog_updated: Option<std::time::Instant>,
    refresh_versions: HashMap<String, u64>,
    quiet: HashMap<u64, AbortHandle>,
    counter: u64,
}

impl State {
    fn next(&mut self) -> u64 { self.counter += 1; self.counter }
}

/// What the runtime tells the rest of Sayzen, in order: a task changed (the row the pages get), the requests waiting
/// for the person changed, or a task finished (its completion: History, the island and the Assistant's task take it).
/// It is told while the runtime's state is locked, so it must only hand the news on (`host::install` queues it).
#[derive(Debug, Clone)]
pub enum Observed { Task(Value), Permissions, Completed(Value) }
pub type Observer = Arc<dyn Fn(Observed) + Send + Sync>;

pub struct Agents {
    directory: PathBuf,
    state: Mutex<State>,
    setup: Mutex<Setup>,
    catalog_work: tokio::sync::Mutex<()>,
    observer: Mutex<Option<Observer>>,
    /// Whether the PC is being kept awake for running tasks.
    awake: Mutex<bool>,
}

impl Agents {
    pub fn new(directory: PathBuf) -> Self {
        let home = home_directory();
        let setup = Setup { overrides: None, project_root: home.join("Documents"), worktrees: home.join(".sayzen").join("worktrees"), home,
                            search_path: None, t3_runner: None, t3_poll: t3::POLL_INTERVAL };
        let agents = Self { directory, state: Mutex::new(State::default()), setup: Mutex::new(setup), catalog_work: tokio::sync::Mutex::new(()),
                            observer: Mutex::new(None), awake: Mutex::new(false) };
        agents.load();
        agents
    }

    pub(crate) fn annotation_agents(&self)->Value {let state=self.lock();serde_json::json!(kind::IDS.iter().map(|id|serde_json::json!({"id":id,"name":kind::name(id),"connected":runtime::annotation_connected(&state,id)})).collect::<Vec<_>>())}
    pub(crate) fn effective_default(&self, engine: &Engine) -> Option<String> { runtime::default_agent(engine, &self.lock()).ok() }
    fn lock(&self) -> MutexGuard<'_, State> { self.state.lock().unwrap() }

    /// Where task worktrees go (`GitWorkspace.root`), for Settings › Privacy's storage.
    pub(crate) fn worktrees_root(&self) -> PathBuf { self.setup.lock().unwrap().worktrees.clone() }
    fn setup(&self) -> Setup { self.setup.lock().unwrap().clone() }

    pub fn set_observer(&self, observer: Observer) { *self.observer.lock().unwrap() = Some(observer); }

    fn observe(&self, news: Observed) {
        let observer = self.observer.lock().unwrap().clone();
        if let Some(observer) = observer { observer(news); }
    }

    /// Saved settings and tasks. A task that was running when Sayzen stopped is interrupted, except a T3 Code thread,
    /// which went on in T3 Code and is followed again.
    fn load(&self) {
        let mut state = self.lock();
        let _ = std::fs::create_dir_all(&self.directory);
        let read = |name: &str| -> Result<Option<Value>, ()> {
            let path = self.directory.join(name);
            if !path.exists() { return Ok(None); }
            let bytes = std::fs::read(&path).map_err(|_| ())?;
            if bytes.len() > 16 * 1024 * 1024 { return Err(()); }
            serde_json::from_slice(&bytes).map(Some).map_err(|_| ())
        };
        let loaded = (|| -> Result<(), ()> {
            if let Some(value) = read("config.json")? {
                let value = value.as_object().ok_or(())?;
                for id in kind::IDS {
                    let patch = value.get(id).and_then(Value::as_object).cloned().unwrap_or_default();
                    state.config.insert(id.into(), runtime::validated_patch(&patch, &default_config(), id, true).map_err(|_| ())?);
                }
            }
            if let Some(value) = read("tasks.json")? {
                let rows = value.as_array().filter(|rows| rows.len() <= 1000).ok_or(())?;
                state.tasks = rows.iter().filter_map(|row| row.as_object().cloned())
                    .filter(|row| kind::IDS.contains(&runtime::text(row, "agent").unwrap_or("")) && runtime::valid_task_id(runtime::text(row, "id").unwrap_or(""))).collect();
                let mut recovered = false;
                for row in state.tasks.iter_mut() {
                    if (runtime::is_running(row) || runtime::text(row, "status") == Some("queued")) && !runtime::follows_in_t3(row) {
                        row.insert("status".into(), "interrupted".into());
                        row.insert("activity".into(), Value::Null);
                        recovered = true;
                    }
                }
                if recovered { runtime::write(&self.directory, "tasks.json", &Value::Array(state.tasks.iter().cloned().map(Value::Object).collect())).map_err(|_| ())?; }
            }
            Ok(())
        })();
        if loaded.is_err() { state.storage_failure = true; }
    }

    /// The runtime with the test's programs, folders and fake `t3`; the CLIs' settings are read from `directory`.
    #[cfg(test)]
    fn configure(&self, overrides: HashMap<String, PathBuf>, search_path: String, t3_runner: Option<t3::Runner>) {
        let mut setup = self.setup.lock().unwrap();
        setup.home = self.directory.clone();
        setup.project_root = self.directory.join("Projects");
        setup.worktrees = self.directory.join("worktrees");
        setup.overrides = Some(overrides);
        setup.search_path = Some(search_path);
        setup.t3_runner = t3_runner;
        setup.t3_poll = Duration::from_millis(10);
    }
}

/// Follows T3 Code threads that kept running while Sayzen was closed, and settles worktrees tasks left behind.
pub fn start(engine: &Arc<Engine>) {
    let engine = engine.clone();
    tokio::spawn(async move {
        runtime::resume_t3_tasks(&engine);
        runtime::recover_worktrees(&engine).await;
    });
}

/// Stops every agent; T3 Code threads go on in T3 Code.
pub fn shutdown(engine: &Arc<Engine>) { runtime::shutdown(engine); }

pub(crate) fn refresh_awake(engine: &Engine) { if let Ok(state)=engine.agents.state.try_lock() { runtime::sync_awake(engine,&state); } }

/// Keep awake follows its switch in Settings.
pub fn settings_changed(engine: &Arc<Engine>) {
    let state = engine.agents.lock();
    runtime::sync_awake(engine, &state);
}

const AGENT_COMMANDS: [&str; 16] = ["get_agents", "refresh_agents", "connect_agent", "disconnect_agent", "update_agent_config", "get_agent_projects",
    "pick_agent_project_folder", "get_agent_tasks", "get_agent_task_run_options", "set_agent_task_run", "reply_agent_task_from_history",
    "stop_agent_task", "delete_agent_task", "open_agent_task", "sign_in_agent", "install_agent"];

/// The agents' commands; `None` for any other. As on the Mac, tasks are deleted only from the main window, a request is
/// answered only from the island, and a request's picture or context is removed only by its approval in the island.
pub async fn invoke(engine: &Arc<Engine>, command: &str, args: &Value, surface: Surface) -> Option<CommandResult> {
    let forbidden = |message: &str| Some(Err(CommandError::forbidden(message)));
    match command {
        "respond_agent_permission" => {
            if surface != Surface::Command { return forbidden("Agent requests are answered in the island."); }
            let text = |key: &str| args.get(key).and_then(Value::as_str).unwrap_or("").to_owned();
            return Some(runtime::respond_to_permission(engine, &text("id"), &text("decision")).map(|_| Value::Null));
        }
        "remove_agent_task_picture" | "remove_agent_task_context" => {
            if surface != Surface::Command { return forbidden("Approvals are answered in the island."); }
            // A request's attachments live with its approval, which Commands' tool approvals hold; none waits on
            // Windows yet, so there is never one to remove.
            return Some(Err(CommandError { message: "This MCP tool is disabled or unavailable.".into(), kind: "system", code: "sayzen_command_failed", retryable: false }));
        }
        _ => {}
    }
    if !AGENT_COMMANDS.contains(&command) || surface == Surface::Toast { return None; }
    if command == "delete_agent_task" && surface != Surface::Main { return forbidden("Tasks are deleted in the main window."); }
    if engine.agents.lock().closed { return Some(Err(failure("unavailable", "Agent services are closed."))); }
    let args = args.as_object().cloned().unwrap_or_default();
    Some(runtime::invoke(engine, command, &args).await)
}
