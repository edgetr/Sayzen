//! The coding agents as the rest of Sayzen sees them (the Mac's `WebCoordinator` glue around `AgentRuntime`): the
//! Assistant's [`AgentHost`] (the pulse and schedules run in a connected agent, and its tasks hand coding over), and
//! what a task's progress and end become: the Assistant's task state and Activity, History, the island's snapshot and
//! its notices.

use super::{handoff, kind, runtime, Observed, Row};
use crate::engine::assistant::{self, AgentHost, Run};
use crate::engine::error::CommandError;
use crate::engine::Engine;
use serde_json::{json, Value};
use std::sync::{Arc, Weak};
use std::time::Duration;
use uuid::Uuid;

/// The Assistant's way to the agents runtime.
pub struct RuntimeAgents(Weak<Engine>);

fn closing() -> CommandError { super::failure("unavailable", "Agent services are closed.") }

impl AgentHost for RuntimeAgents {
    /// The agent picked in Settings › Assistant › Runs with, while it's connected, on and signed in: the same test
    /// decides whether Sayzen's own work can run at all and where it runs, so a schedule is never taken by a runner
    /// that then can't run it (`quietAgent`).
    fn connected(&self, runner: &str) -> bool { self.0.upgrade().is_some_and(|engine| runtime::quiet_ready(&engine, runner)) }

    fn quiet_run(&self, runner: String, prompt: String, timeout_seconds: u64) -> Run {
        let weak = self.0.clone();
        Box::pin(async move {
            let engine = weak.upgrade().ok_or_else(closing)?;
            runtime::quiet_run(&engine, &runner, &prompt, Duration::from_secs(timeout_seconds)).await
                .map_err(|error| quiet_failure(&engine, error, &runner))
        })
    }

    fn handoff(&self, task: Uuid, operation: Uuid, call: String, input: Value) -> Run {
        let weak = self.0.clone();
        Box::pin(async move { hand_off(weak.upgrade().ok_or_else(closing)?, task, operation, call, input).await })
    }

    fn stop(&self, agent_task: String) -> Run {
        let weak = self.0.clone();
        Box::pin(async move {
            let engine = weak.upgrade().ok_or_else(closing)?;
            let row = runtime::run_task_boxed(engine, object(json!({"op": "stop", "task_id": agent_task})), None).await?;
            Ok(Value::Object(row).to_string())
        })
    }

    fn status(&self) -> Run {
        let weak = self.0.clone();
        Box::pin(async move {
            let engine = weak.upgrade().ok_or_else(closing)?;
            let row = runtime::run_task_boxed(engine, object(json!({"op": "status"})), None).await?;
            Ok(row.get("tasks").cloned().unwrap_or_else(|| json!([])).to_string())
        })
    }
}

fn object(value: Value) -> Row { value.as_object().cloned().unwrap_or_default() }

/// An agent run's failure in words (menu.json `quiet_run.*`), keeping its code.
fn quiet_failure(engine: &Engine, mut error: CommandError, agent: &str) -> CommandError {
    let key = if ["not_connected", "timeout"].contains(&error.code) { error.code } else { "agent_failed" };
    error.message = engine.platform.menu_text(&format!("quiet_run.{key}")).replace("{agent}", kind::name(agent));
    error
}

/// One `agent_task` call of an Assistant task (the `agent_task` builtin's approval context on the Mac, for a call that
/// belongs to a conversation). Looking at and stopping tasks never asks; a discard names its one task and asks like
/// any tool; a start or reply is prepared first, shown in its approval when the agent's "Ask before starting" says so,
/// and then sent exactly as prepared. Whatever it starts belongs to `task`.
async fn hand_off(engine: Arc<Engine>, task: Uuid, operation: Uuid, call: String, input: Value) -> Result<String, CommandError> {
    if engine.settings()["beta_features_enabled"].as_bool() != Some(true) {
        return Err(super::failure("unsupported", "Enable beta features in Settings to use agents."));
    }
    let mut arguments = object(input);
    arguments.retain(|key, _| !key.starts_with('_'));
    let session = Some(task.to_string().to_uppercase());
    let answer = |row: Row| Value::Object(row).to_string();
    let op = arguments.get("op").and_then(Value::as_str).unwrap_or("").to_owned();
    if runtime::LOOKUP_OPS.contains(&op.as_str()) {
        if op == "discard" {
            let (id, title) = runtime::discard_target(&engine, &arguments)?;
            arguments.insert("task_id".into(), id.into());
            arguments.insert("title".into(), title.into());
            engine.tools.authorize_agent_task(&engine, &Value::Object(arguments.clone()), None, operation, Some(&call)).await.map_err(|e| e.command_error())?;
        }
        return runtime::run_task_boxed(engine, arguments, session).await.map(answer);
    }
    runtime::refresh_catalog_if_needed(&engine, &arguments).await?;
    let preview = runtime::prepare(&engine, &arguments)?;
    // A task's worker has no selection, page, words or picture of its own: nothing rides along but the brief.
    let attachment = handoff::Attachment::new(None, "", "", None);
    if runtime::requires_approval(&engine, &preview) {
        let shown = Value::Object(attachment.preview(&preview, None));
        engine.tools.authorize_agent_task(&engine, &Value::Object(arguments.clone()), Some(shown), operation, Some(&call)).await.map_err(|e| e.command_error())?;
    }
    let mut captured = arguments;
    captured.insert("_prepared".into(), Value::Object(preview));
    runtime::run_task_boxed(engine, attachment.applying(&captured), session).await.map(answer)
}

/// Connects the runtime to the Assistant, History and the island. The runtime's news is handled in order, outside
/// its lock.
pub fn install(engine: &Arc<Engine>) {
    *engine.assistant.agents.lock().unwrap() = Arc::new(RuntimeAgents(Arc::downgrade(engine)));
    if tokio::runtime::Handle::try_current().is_err() { return; }
    let (sender, mut receiver) = tokio::sync::mpsc::unbounded_channel::<Observed>();
    engine.agents.set_observer(Arc::new(move |news| { let _ = sender.send(news); }));
    let weak = Arc::downgrade(engine);
    tokio::spawn(async move {
        while let Some(news) = receiver.recv().await {
            let Some(engine) = weak.upgrade() else { return };
            observed(&engine, news);
        }
    });
    // The agents' sign-in status, so a chosen agent can run the pulse and schedules from launch.
    let weak = Arc::downgrade(engine);
    tokio::spawn(async move { if let Some(engine) = weak.upgrade() { let _ = runtime::quiet_runners(&engine).await; } });
}

fn observed(engine: &Arc<Engine>, news: Observed) {
    match news {
        Observed::Task(row) => { assistant::agent_changed(engine, &row); engine.publish_island(); }
        Observed::Permissions => engine.publish_island(),
        Observed::Completed(completion) => completed(engine, &completion),
    }
}

/// The island's view of the agents (`agentsWorking`, `agentPermission` in `WebCoordinator.snapshot()`).
pub fn island(engine: &Engine) -> (Value, Value) {
    let state = engine.agents.lock();
    (Value::Array(runtime::working_task_summaries(&state)), runtime::permission_summary(&state).unwrap_or(Value::Null))
}

/// A task finished and its work was delivered (`agentCompleted`): History adds the result to the conversation that
/// asked, the Assistant's task that handed it over takes it, and otherwise the island says so.
fn completed(engine: &Arc<Engine>, completion: &Value) {
    if engine.agents.lock().closed { return; }
    super::super::conversation::task_completed(engine);
    engine.library.receive_agent_result(engine, completion);
    let mut finished = completion.clone();
    finished["id"] = completion["taskId"].clone();
    finished["status"] = (if completion["outcome"] == "finished" { "done" } else { "failed" }).into();
    finished["finalText"] = completion["answer"].clone();
    let owned = assistant::agent_changed(engine, &finished);
    engine.publish_island();
    if owned { assistant::linger(engine); }
    if owned || completion["showNotices"] == false { return; }
    let Some(agent) = completion["agent"].as_str().filter(|a| kind::IDS.contains(a)) else { return };
    let mut notice = completion.clone();
    let answer = completion["answer"].as_str().unwrap_or("");
    let first = answer.split(['\n', '\r', '\u{0B}', '\u{0C}', '\u{85}', '\u{2028}', '\u{2029}']).find(|line| !line.is_empty());
    notice["line"] = first.map(str::to_owned).unwrap_or_else(|| {
        (if completion["outcome"] == "error" { "The agent could not finish this task." } else { "Task finished." }).to_owned()
    }).into();
    notice["taskTitle"] = completion.get("title").cloned().unwrap_or_else(|| "".into());
    notice["agentName"] = kind::name(agent).into();
    notice["appName"] = kind::app_name(agent).into();
    if let Some(model) = completion["model"].as_str().filter(|m| !m.is_empty()) {
        notice["modelLabel"] = crate::engine::providers::agent_catalog::display(model, agent).into();
    }
    assistant::present_notice(engine, notice);
}
