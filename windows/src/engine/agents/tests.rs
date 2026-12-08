//! The runtime against small fake agents: shell scripts that speak Claude Code's stream-JSON and Codex's app-server
//! protocol as real child processes, a fake `t3`, and real git repositories in temporary folders. No real agent runs.

use super::*;
use crate::engine::tests::{engine, FakePlatform};
use serde_json::json;
use std::time::Instant;

/// A host for a test's own folder, on this machine's PATH.
pub fn host_for() -> (Host, PathBuf) {
    let (platform, _engine, dir) = engine();
    let host = Host { platform, search_path: std::env::var("PATH").unwrap_or_default(), pathext: String::new(), home: dir.clone(), worktrees: dir.join("worktrees") };
    (host, dir)
}

pub async fn wait_until(mut condition: impl FnMut() -> bool) -> bool {
    let end = Instant::now() + Duration::from_secs(10);
    while Instant::now() < end { if condition() { return true; } tokio::time::sleep(Duration::from_millis(10)).await; }
    condition()
}

#[cfg(unix)]
fn script(dir: &Path, name: &str, body: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let bin = dir.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let path = bin.join(name);
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

/// An engine whose agents are these scripts, written into its own folder.
#[cfg(unix)]
fn with_scripts(scripts: &[(&str, &str)], search_path: Option<&str>) -> (Arc<FakePlatform>, Arc<Engine>, PathBuf, Vec<PathBuf>) {
    let (platform, engine, dir) = engine();
    let programs: Vec<PathBuf> = scripts.iter().map(|(name, body)| script(&dir, name, body)).collect();
    let overrides = scripts.iter().zip(&programs).map(|((name, _), path)| (name.to_string(), path.clone())).collect();
    engine.agents.configure(overrides, search_path.map(str::to_owned).unwrap_or_else(|| std::env::var("PATH").unwrap_or_default()), None);
    (platform, engine, dir, programs)
}

/// An engine whose agents are the given programs.
fn agents_engine(programs: &[(&str, PathBuf)], search_path: Option<&str>, t3: Option<t3::Runner>) -> (Arc<FakePlatform>, Arc<Engine>, PathBuf) {
    let (platform, engine, dir) = engine();
    let overrides = programs.iter().map(|(id, path)| (id.to_string(), path.clone())).collect();
    engine.agents.configure(overrides, search_path.map(str::to_owned).unwrap_or_else(|| std::env::var("PATH").unwrap_or_default()), t3);
    (platform, engine, dir)
}

fn task(engine: &Engine, id: &str) -> Value {
    Value::Object(engine.agents.lock().tasks.iter().find(|r| runtime::text(r, "id") == Some(id)).cloned().unwrap_or_default())
}
fn status(engine: &Engine, id: &str) -> String { task(engine, id)["status"].as_str().unwrap_or("").to_owned() }
fn events(platform: &FakePlatform, name: &str) -> Vec<Value> {
    platform.events.lock().unwrap().iter().filter(|(_, event, _)| event == name).map(|(_, _, payload)| payload.clone()).collect()
}

async fn start(engine: &Arc<Engine>, arguments: Value) -> Result<Row, CommandError> {
    runtime::run_task_boxed(engine.clone(), arguments.as_object().cloned().unwrap(), None).await
}

fn project(dir: &Path, name: &str) -> String {
    let folder = dir.join(name);
    std::fs::create_dir_all(&folder).unwrap();
    paths::real_directory(&folder).unwrap().to_string_lossy().into_owned()
}

/// Claude Code: `auth status --json`, then one task in stream-JSON, as the real CLI writes it.
#[cfg(unix)]
const CLAUDE: &str = r#"
printf '%s\n' "$@" > "$0.args"
env > "$0.env"
if [ "$1" = "auth" ]; then echo '{"loggedIn": true, "email": "me@example.com", "subscriptionType": "max"}'; exit 0; fi
read -r input
printf '%s' "$input" > "$0.input"
echo '{"type":"system","subtype":"init","session_id":"s-1","tools":["Bash"]}'
echo '{"type":"assistant","parent_tool_use_id":null,"message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"TodoWrite","input":{"todos":[{"id":"1","content":"Read the test","status":"completed"},{"id":"2","content":"Fix it","status":"in_progress"},{"id":"3","content":"Run it","status":"pending"}]}}]}}'
echo '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","unifiedWindows":{"five_hour":{"utilization":0.2},"seven_day":{"utilization":0.5}}}}'
echo 'fixed' > fixed.txt
echo '{"type":"result","subtype":"success","is_error":false,"result":"Fixed the date test.","total_cost_usd":0.12}'
"#;

#[tokio::test]
async fn the_list_has_three_agents_and_missing_ones_can_be_installed() {
    let (_platform, engine, dir) = agents_engine(&[], None, None);
    let agents = engine.invoke("get_agents", json!({}), Surface::Main).await.unwrap();
    let rows = agents.as_array().unwrap();
    assert_eq!(rows.iter().map(|r| r["id"].as_str().unwrap()).collect::<Vec<_>>(), ["claude", "codex", "t3"]);
    for row in rows {
        assert_eq!(row["status"], "missing");
        assert!(row["installCommand"].is_string() || row["installUrl"].is_string(), "every missing agent can be installed");
        assert_eq!(row["binarySource"], "path");
        assert_eq!(row["config"]["permission"], "project");
    }
    assert_eq!(rows[2]["permissionModes"], json!([]));
    assert_eq!(rows[0]["permissionModes"], json!(["auto", "manual", "acceptEdits", "plan", "bypass"]));
    assert_eq!(rows[0]["reasoningLevels"], json!(["low", "medium", "high", "xhigh", "max"]));
    let error = engine.invoke("connect_agent", json!({"agent": "claude"}), Surface::Main).await.unwrap_err();
    assert_eq!((error.code, error.kind), ("not_installed", "agent"));
    assert_eq!(engine.invoke("connect_agent", json!({"agent": "cursor"}), Surface::Main).await.unwrap_err().code, "unsupported");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn only_the_island_answers_and_only_the_main_window_deletes() {
    let (_platform, engine, dir) = agents_engine(&[], None, None);
    assert_eq!(engine.invoke("respond_agent_permission", json!({"id": "x", "decision": "allow"}), Surface::Main).await.unwrap_err().code, "forbidden");
    assert_eq!(engine.invoke("respond_agent_permission", json!({"id": "x", "decision": "allow"}), Surface::Command).await.unwrap_err().code, "not_found");
    assert_eq!(engine.invoke("delete_agent_task", json!({"taskId": "x"}), Surface::Command).await.unwrap_err().code, "forbidden");
    assert_eq!(engine.invoke("remove_agent_task_picture", json!({"requestId": "x"}), Surface::Main).await.unwrap_err().code, "forbidden");
    assert_eq!(engine.invoke("remove_agent_task_context", json!({"requestId": "x", "field": "selection"}), Surface::Command).await.unwrap_err().code, "sayzen_command_failed");
    assert_eq!(engine.invoke("get_agent_tasks", json!({}), Surface::Overlay).await.unwrap(), json!([]));
    let error = engine.invoke("reply_agent_task_from_history", json!({"sessionId": uuid::Uuid::new_v4().to_string(), "taskId": "T", "message": "more"}), Surface::Main).await.unwrap_err();
    assert_eq!((error.code, error.kind), ("unsupported", "agent"), "a task that conversation didn't start");
    std::fs::remove_dir_all(dir).unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn a_claude_task_streams_its_plan_usage_and_answer() {
    let (platform, engine, dir, programs) = with_scripts(&[("claude", CLAUDE)], None);
    let (claude, dir2) = (programs[0].clone(), dir.clone());
    let connected = engine.invoke("connect_agent", json!({"agent": "claude"}), Surface::Main).await.unwrap();
    assert_eq!((connected["status"].as_str(), connected["account"].as_str(), connected["connected"].as_bool()), (Some("ready"), Some("me@example.com"), Some(true)));
    let folder = project(&dir2, "billing");
    let result = start(&engine, json!({"op": "start", "task": "Fix the date test", "title": "Fix dates", "project": folder, "_selection": "2024-01-01"})).await.unwrap();
    let id = runtime::text(&result, "taskId").unwrap().to_owned();
    assert_eq!(result["handoff"], json!({"op": "start", "agent": "claude", "taskId": id}));
    assert!(!result.keys().any(|k| k.starts_with('_')), "a handoff never shows its private fields");
    assert!(wait_until(|| status(&engine, &id) == "done").await, "status {}", status(&engine, &id));
    let row = task(&engine, &id);
    assert_eq!(row["finalText"], "Fixed the date test.");
    assert_eq!(row["costUsd"], 0.12);
    assert_eq!(row["steps"].as_array().unwrap().len(), 3);
    assert!(row["openUrl"].as_str().unwrap().starts_with("claude://resume?session="));
    let args = std::fs::read_to_string(claude.with_extension("args")).unwrap();
    for expected in ["-p", "stream-json", "--session-id", "--append-system-prompt", "--permission-prompt-tool"] { assert!(args.lines().any(|l| l == expected), "{expected} in {args}"); }
    let input: Value = serde_json::from_str(&std::fs::read_to_string(claude.with_extension("input")).unwrap()).unwrap();
    assert_eq!(input["type"], "user");
    assert_eq!(input["message"]["content"][0]["text"], "Fix the date test\n\n<selected-text>\n2024-01-01\n</selected-text>");
    let environment = std::fs::read_to_string(claude.with_extension("env")).unwrap();
    assert!(!environment.lines().any(|l| l.starts_with("ANTHROPIC_") || l.starts_with("OPENAI_")), "no API key reaches an agent");
    assert!(Path::new(&folder).join("fixed.txt").exists(), "a folder outside git is worked in directly");
    let updates = events(&platform, "agent-task-updated");
    assert!(updates.iter().any(|u| u["progress"] == json!({"current": 2, "done": 1, "total": 3})), "the plan's step reaches the page");
    assert!(updates.iter().any(|u| u["billing"]["kind"] == "subscription" && u["billing"]["fiveHour"] == 20.0));
    assert_eq!(*platform.awake.lock().unwrap(), [true, false], "awake while it ran, then not");
    let listed = engine.invoke("get_agent_tasks", json!({}), Surface::Main).await.unwrap();
    assert_eq!(listed[0]["progress"], json!({"current": 2, "done": 1, "total": 3}));
    let options = engine.invoke("get_agent_task_run_options", json!({"taskId": id}), Surface::Main).await.unwrap();
    assert_eq!(options["models"][0]["label"], "Claude Opus 5.5");
    let changed = engine.invoke("set_agent_task_run", json!({"taskId": id, "model": "claude-sonnet-5-5", "reasoning": "HIGH"}), Surface::Main).await.unwrap();
    assert_eq!((changed["model"].as_str(), changed["reasoning"].as_str()), (Some("claude-sonnet-5-5"), Some("high")));
    assert_eq!(engine.invoke("set_agent_task_run", json!({"taskId": id, "model": "gpt-9"}), Surface::Main).await.unwrap_err().code, "invalid_request");
    engine.invoke("open_agent_task", json!({"taskId": id}), Surface::Main).await.unwrap();
    assert_eq!(platform.opened.lock().unwrap().last().map(String::as_str), Some(folder.as_str()), "opened in Explorer");
    engine.invoke("delete_agent_task", json!({"taskId": id}), Surface::Main).await.unwrap();
    assert_eq!(events(&platform, "agent-task-deleted"), [json!({"id": id})]);
    for d in [dir, dir2] { let _ = std::fs::remove_dir_all(d); }
}

#[cfg(unix)]
#[tokio::test]
async fn a_request_waits_for_the_island_and_its_answer_reaches_the_agent() {
    let (platform, engine, dir, programs) = with_scripts(&[("claude", r#"
if [ "$1" = "auth" ]; then echo '{"loggedIn": true}'; exit 0; fi
read -r input
echo '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"rm -rf build"},"permission_suggestions":[{"type":"addRules"}]}}'
read -r answer
printf '%s' "$answer" > "$0.answer"
echo '{"type":"result","is_error":false,"result":"Cleaned."}'
"#)], None);
    let (claude, dir2) = (programs[0].clone(), dir.clone());
    engine.invoke("connect_agent", json!({"agent": "claude"}), Surface::Main).await.unwrap();
    engine.invoke("update_agent_config", json!({"agent": "claude", "patch": {"permissionMode": "manual"}}), Surface::Main).await.unwrap();
    let result = start(&engine, json!({"op": "start", "task": "Clean the build", "project": project(&dir2, "app")})).await.unwrap();
    let id = runtime::text(&result, "taskId").unwrap().to_owned();
    assert!(wait_until(|| runtime::permission_summary(&engine.agents.lock()).is_some()).await);
    let summary = runtime::permission_summary(&engine.agents.lock()).unwrap();
    assert_eq!((summary["kind"].as_str(), summary["agentName"].as_str(), summary["waiting"].as_i64()), (Some("command"), Some("Claude Code"), Some(1)));
    assert_eq!(summary["allowsAlways"], false, "a command never grants a standing permission");
    assert_eq!(events(&platform, "agent-permissions-changed").last(), Some(&json!({"count": 1})));
    assert_eq!(runtime::working_task_summaries(&engine.agents.lock())[0]["taskId"], id.as_str());
    engine.invoke("respond_agent_permission", json!({"id": summary["id"], "decision": "always"}), Surface::Command).await.unwrap();
    assert!(wait_until(|| status(&engine, &id) == "done").await);
    let answer: Value = serde_json::from_str(&std::fs::read_to_string(claude.with_extension("answer")).unwrap()).unwrap();
    assert_eq!(answer["response"]["response"]["behavior"], "allow");
    assert!(answer["response"]["response"].get("updatedPermissions").is_none());
    assert_eq!(answer["response"]["request_id"], "r1");
    for d in [dir, dir2] { let _ = std::fs::remove_dir_all(d); }
}

/// Codex's app-server: the probe (`account/read`, `model/list`) or a task (`thread/start`, `turn/start`), by what the
/// second request asks. Requests are numbered from 1, as Sayzen numbers them.
#[cfg(unix)]
const CODEX: &str = r#"
read -r one
echo '{"id":1,"result":{"userAgent":"codex"}}'
read -r initialized
read -r second
case "$second" in
  *account/read*)
    echo '{"id":2,"result":{"account":{"type":"chatgpt","email":"me@example.com"},"requiresOpenaiAuth":true}}'
    read -r models
    echo '{"id":3,"result":{"data":[{"model":"gpt-6.1-sol","displayName":"GPT-6.1 Sol","supportedReasoningEfforts":[{"reasoningEffort":"low"},{"reasoningEffort":"high"}]}]}}'
    ;;
  *)
    printf '%s' "$second" > "$0.thread"
    echo '{"id":2,"result":{"thread":{"id":"th-1"}}}'
    read -r turn
    printf '%s' "$turn" > "$0.turn"
    echo '{"id":3,"result":{"turn":{"id":"tu-1","status":"inProgress"}}}'
    echo '{"method":"turn/started","params":{"threadId":"th-1","turn":{"id":"tu-1"}}}'
    echo '{"method":"turn/plan/updated","params":{"threadId":"th-1","plan":[{"step":"Look","status":"completed"},{"step":"Fix","status":"inProgress"}]}}'
    echo '{"method":"item/started","params":{"threadId":"th-1","item":{"type":"commandExecution","id":"c1"}}}'
    echo '{"method":"item/agentMessage/delta","params":{"threadId":"other","delta":"Not ours. "}}'
    echo '{"method":"item/agentMessage/delta","params":{"threadId":"th-1","delta":"Fixed "}}'
    echo '{"method":"item/agentMessage/delta","params":{"threadId":"th-1","delta":"it."}}'
    echo '{"method":"turn/completed","params":{"threadId":"th-1","turn":{"id":"tu-1","status":"completed"}}}'
    read -r wait
    ;;
esac
"#;

#[cfg(unix)]
#[tokio::test]
async fn a_codex_task_runs_a_thread_and_turn_over_json_rpc() {
    let (_platform, engine, dir, programs) = with_scripts(&[("codex", CODEX)], None);
    let (codex, dir2) = (programs[0].clone(), dir.clone());
    let connected = engine.invoke("connect_agent", json!({"agent": "codex"}), Surface::Main).await.unwrap();
    assert_eq!(connected["status"], "ready");
    assert_eq!(connected["models"], json!([{"value": "gpt-6.1-sol", "label": "GPT-6.1 Sol"}]), "the models come from model/list");
    let result = start(&engine, json!({"op": "start", "agent": "codex", "task": "Fix the build", "reasoning": "high", "project": project(&dir2, "api")})).await.unwrap();
    assert_eq!((result["model"].as_str(), result["modelLabel"].as_str(), result["reasoning"].as_str()), (None, None, Some("high")));
    let id = runtime::text(&result, "taskId").unwrap().to_owned();
    assert!(wait_until(|| status(&engine, &id) == "done").await, "status {}", status(&engine, &id));
    let row = task(&engine, &id);
    assert_eq!((row["finalText"].as_str(), row["threadId"].as_str(), row["turnId"].as_str()), (Some("Fixed it."), Some("th-1"), Some("tu-1")));
    assert_eq!(row["openUrl"], "codex://threads/th-1");
    assert_eq!(row["steps"][1], json!({"id": "2", "title": "Fix", "status": "in_progress"}));
    let thread: Value = serde_json::from_str(&std::fs::read_to_string(codex.with_extension("thread")).unwrap()).unwrap();
    assert_eq!((thread["method"].as_str(), thread["params"]["approvalsReviewer"].as_str()), (Some("thread/start"), Some("auto_review")));
    assert!(thread["params"]["developerInstructions"].as_str().unwrap().starts_with("You were started by Sayzen"));
    let turn: Value = serde_json::from_str(&std::fs::read_to_string(codex.with_extension("turn")).unwrap()).unwrap();
    assert_eq!((turn["params"]["effort"].as_str(), turn["params"]["input"][0]["text"].as_str()), (Some("high"), Some("Fix the build")));
    for d in [dir, dir2] { let _ = std::fs::remove_dir_all(d); }
}

#[cfg(unix)]
#[tokio::test]
async fn three_run_at_once_and_the_fourth_waits_its_turn() {
    let (_platform, engine, dir, programs) = with_scripts(&[("claude", r#"
if [ "$1" = "auth" ]; then echo '{"loggedIn": true}'; exit 0; fi
read -r input
while [ ! -f "$0.release" ]; do sleep 0.05; done
echo '{"type":"result","is_error":false,"result":"Done."}'
"#)], None);
    let (claude, dir2) = (programs[0].clone(), dir.clone());
    engine.invoke("connect_agent", json!({"agent": "claude"}), Surface::Main).await.unwrap();
    let folder = project(&dir2, "app");
    let mut ids = Vec::new();
    for n in 0..4 {
        let result = start(&engine, json!({"op": "start", "task": format!("Task {n}"), "project": folder})).await.unwrap();
        ids.push(runtime::text(&result, "taskId").unwrap().to_owned());
        if n == 3 {
            assert_eq!(result["queued"], true);
            assert_eq!(result["note"], "3 tasks are already running; this one starts when one of them finishes.");
        }
    }
    assert_eq!(status(&engine, &ids[3]), "queued");
    let digest = start(&engine, json!({"op": "status"})).await.unwrap();
    assert_eq!(digest["tasks"].as_array().unwrap().len(), 4);
    // Stopping one gives the waiting task its slot.
    engine.invoke("stop_agent_task", json!({"taskId": ids[0]}), Surface::Main).await.unwrap();
    assert_eq!(task(&engine, &ids[0])["finalText"], "Agent task stopped by the user.");
    assert!(wait_until(|| status(&engine, &ids[3]) == "working").await, "status {}", status(&engine, &ids[3]));
    std::fs::write(claude.with_extension("release"), "").unwrap();
    assert!(wait_until(|| ids[1..].iter().all(|id| status(&engine, id) == "done")).await);
    let error = start(&engine, json!({"op": "stop"})).await.unwrap_err();
    assert_eq!(error.code, "invalid_request", "a stop names its task");
    for d in [dir, dir2] { let _ = std::fs::remove_dir_all(d); }
}

#[cfg(unix)]
#[tokio::test]
async fn a_task_in_a_repository_works_on_its_own_branch_and_is_pushed() {
    let (host, base) = host_for();
    let root = paths::real_directory(&base).unwrap();
    let setup = "git init -q -b main app && cd app && git config user.email t@example.com && git config user.name Test && echo one > a.txt && git add . && git commit -qm first && git init -q --bare ../remote.git && git remote add origin \"$(cd .. && pwd)/remote.git\" && git push -q origin main";
    let made = host.run(Path::new("/bin/sh"), vec!["-c".into(), setup.into()], None, Some(&root), Duration::from_secs(60), 64_000, &[]).await.unwrap();
    assert_eq!(made.status, 0, "{}", made.errors);
    let claude = script(&root, "claude", CLAUDE);
    // No gh on this path: the branch is pushed and the pull request isn't attempted.
    let (_platform, engine, dir) = agents_engine(&[("claude", claude)], Some("/usr/bin:/bin"), None);
    engine.invoke("connect_agent", json!({"agent": "claude"}), Surface::Main).await.unwrap();
    let repository = root.join("app").to_string_lossy().into_owned();
    let result = start(&engine, json!({"op": "start", "task": "Fix it", "title": "Fix the dates", "project": repository})).await.unwrap();
    let id = runtime::text(&result, "taskId").unwrap().to_owned();
    let worktree = git::Worktree::from_row(&task(&engine, &id)["worktree"]).unwrap();
    assert!(worktree.branch.starts_with("sayzen/fix-the-dates-") && worktree.path.starts_with(&engine.storage.join("Agents").join("worktrees").to_string_lossy().into_owned()));
    assert!(wait_until(|| task(&engine, &id)["delivery"]["state"].is_string()).await);
    let row = task(&engine, &id);
    assert_eq!(row["delivery"]["state"], "pushed", "{}", row["delivery"]);
    assert_eq!(row["worktreeRemoved"], true);
    assert!(!Path::new(&worktree.path).exists() && !Path::new(&repository).join("fixed.txt").exists(), "the person's checkout is untouched");
    let pushed = host.run(Path::new("/bin/sh"), vec!["-c".into(), format!("git --git-dir=remote.git log --format=%s -1 {}", worktree.branch)], None, Some(&root), Duration::from_secs(30), 64_000, &[]).await.unwrap();
    assert_eq!(pushed.output.trim(), "Fix the dates");
    for d in [base, dir] { let _ = std::fs::remove_dir_all(d); }
}

#[tokio::test]
async fn a_t3_task_adds_its_project_then_follows_the_thread_to_its_answer() {
    let fake = t3::tests::Fake::new();
    *fake.shows.lock().unwrap() = vec![
        t3::tests::show_json("running", Some("run:thread-1:1"), Some("run:thread-1:1"), 1, json!([]), json!([]), None),
        t3::tests::show_json("completed", Some("run:thread-1:1"), None, 0, json!([{"role": "assistant", "runId": "run:thread-1:1", "text": "Fixed the test."}]),
                             json!([{"url": "https://github.com/o/r/pull/7", "state": "open"}]), None)];
    let (platform, engine, dir) = agents_engine(&[("t3", PathBuf::from("/fixture/t3"))], None, Some(fake.runner()));
    // The CLIs' own files are read from the runtime's folder in tests.
    std::fs::create_dir_all(engine.storage.join("Agents/.t3/userdata")).unwrap();
    std::fs::write(engine.storage.join("Agents/.t3/userdata/environment-id"), "env-1\n").unwrap();
    let connected = engine.invoke("connect_agent", json!({"agent": "t3"}), Surface::Main).await.unwrap();
    assert_eq!(connected["status"], "ready");
    let folder = project(&dir, "site");
    let result = start(&engine, json!({"op": "start", "agent": "t3", "task": "Fix the test", "title": "Fix the test", "project": folder})).await.unwrap();
    let id = runtime::text(&result, "taskId").unwrap().to_owned();
    let calls: Vec<Vec<String>> = fake.calls.lock().unwrap().iter().map(|(a, _)| a[..2].to_vec()).collect();
    assert_eq!(calls[..3], [vec!["thread", "start"], vec!["project", "add"], vec!["thread", "start"]]);
    assert_eq!(fake.calls.lock().unwrap()[1].0.last(), Some(&folder), "the folder is added as a project");
    assert!(fake.calls.lock().unwrap()[2].1.as_deref().unwrap().ends_with("Fix the test"), "the brief goes on standard input");
    assert_eq!(task(&engine, &id)["openUrl"], "t3code://threads/env-1/thread-1");
    assert!(wait_until(|| status(&engine, &id) == "done").await);
    let row = task(&engine, &id);
    assert_eq!((row["finalText"].as_str(), row["pullRequest"].as_str()), (Some("Fixed the test."), Some("https://github.com/o/r/pull/7")));
    // A finished thread takes a follow-up; stopping it opens it in T3 Code instead.
    *fake.shows.lock().unwrap() = vec![t3::tests::show_json("running", Some("run:thread-1:2"), Some("run:thread-1:2"), 0, json!([]), json!([]), None)];
    start(&engine, json!({"op": "reply", "task_id": id, "task": "Also update the docs"})).await.unwrap();
    assert_eq!(fake.calls.lock().unwrap().last().unwrap().0, ["thread", "send", "--json", "thread-1", "-"]);
    assert!(wait_until(|| status(&engine, &id) == "working").await);
    assert_eq!(engine.invoke("stop_agent_task", json!({"taskId": id}), Surface::Main).await.unwrap_err().code, "stop_in_app");
    assert_eq!(platform.opened.lock().unwrap().last().map(String::as_str), Some("t3code://threads/env-1/thread-1"));
    assert_eq!(runtime::working_task_summaries(&engine.agents.lock())[0]["canStop"], false);
    assert_eq!(start(&engine, json!({"op": "start", "agent": "t3", "task": "Look", "attach_image": true})).await.unwrap_err().code, "invalid_request", "T3 Code takes no picture");
    shutdown(&engine);
    assert_eq!(status(&engine, &id), "working", "a T3 Code thread goes on in T3 Code");
    let _ = std::fs::remove_dir_all(dir);
}

#[cfg(unix)]
#[tokio::test]
async fn a_quiet_run_answers_from_an_empty_folder_on_a_fixed_model() {
    let (_platform, engine, dir, programs) = with_scripts(&[("claude", r#"
if [ "$1" = "auth" ]; then echo '{"loggedIn": true}'; exit 0; fi
printf '%s\n' "$@" > "$0.args"
pwd > "$0.pwd"
cat > "$0.prompt"
echo '{"type":"result","is_error":false,"result":"  Nothing needs you.  "}'
"#)], None);
    let (claude, dir2) = (programs[0].clone(), dir.clone());
    assert!(runtime::quiet_runners(&engine).await.is_empty(), "only a connected agent runs quiet work");
    engine.invoke("connect_agent", json!({"agent": "claude"}), Surface::Main).await.unwrap();
    assert_eq!(runtime::quiet_runners(&engine).await, ["claude"]);
    assert_eq!(runtime::quiet_run(&engine, "claude", "Look at my mail", Duration::from_secs(10)).await.unwrap(), "Nothing needs you.");
    let args = std::fs::read_to_string(claude.with_extension("args")).unwrap();
    assert!(args.contains("claude-haiku-5-5") && args.contains("--no-session-persistence"));
    assert_eq!(std::fs::read_to_string(claude.with_extension("prompt")).unwrap(), "Look at my mail");
    assert!(std::fs::read_to_string(claude.with_extension("pwd")).unwrap().trim().ends_with("Agents/Quiet"));
    assert_eq!(runtime::quiet_run(&engine, "t3", "x", Duration::from_secs(1)).await.unwrap_err().code, "invalid_request");
    for d in [dir, dir2] { let _ = std::fs::remove_dir_all(d); }
}

#[tokio::test]
async fn settings_are_validated_and_saved() {
    let (_platform, engine, dir) = agents_engine(&[("claude", PathBuf::from("/fixture/claude"))], None, None);
    let error = engine.invoke("update_agent_config", json!({"agent": "claude", "patch": {"secret": 1}}), Surface::Main).await.unwrap_err();
    assert_eq!((error.code, error.retryable), ("invalid_request", false));
    let row = engine.invoke("update_agent_config", json!({"agent": "claude", "patch": {"permission": "full", "model": " opus ", "reasoning": "MAX"}}), Surface::Main).await.unwrap();
    assert_eq!((row["permissionMode"].as_str(), row["config"]["model"].as_str(), row["config"]["reasoning"].as_str()), (Some("bypass"), Some("opus"), Some("max")));
    assert_eq!(engine.invoke("update_agent_config", json!({"agent": "codex", "patch": {"permissionMode": "bypass"}}), Surface::Main).await.unwrap_err().code, "invalid_request");
    let saved: Value = serde_json::from_slice(&std::fs::read(engine.storage.join("Agents/config.json")).unwrap()).unwrap();
    assert_eq!(saved["claude"]["permissionMode"], "bypass");
    let reopened = Agents::new(engine.storage.join("Agents"));
    assert_eq!(reopened.lock().config["claude"]["model"], "opus");
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn install_and_sign_in_open_powershell_or_the_download_page() {
    let (platform, engine, dir) = agents_engine(&[("claude", PathBuf::from("/fixture/O'Neil/claude"))], Some(""), None);
    engine.invoke("install_agent", json!({"agent": "claude"}), Surface::Main).await.unwrap();
    engine.invoke("sign_in_agent", json!({"agent": "claude"}), Surface::Main).await.unwrap();
    let scripts = platform.terminals.lock().unwrap().clone();
    assert_eq!(std::fs::read_to_string(&scripts[0]).unwrap(), "\u{feff}irm https://claude.ai/install.ps1 | iex\r\n");
    assert_eq!(std::fs::read_to_string(&scripts[1]).unwrap(), "\u{feff}& '/fixture/O''Neil/claude' auth login\r\n");
    engine.invoke("install_agent", json!({"agent": "t3"}), Surface::Main).await.unwrap();
    assert_eq!(platform.opened.lock().unwrap().last().map(String::as_str), Some("https://t3.codes"));
    assert_eq!(engine.invoke("sign_in_agent", json!({"agent": "t3"}), Surface::Main).await.unwrap_err().code, "unsupported");
    *platform.picked.lock().unwrap() = Some(dir.clone());
    let picked = engine.invoke("pick_agent_project_folder", json!({}), Surface::Main).await.unwrap();
    assert_eq!(picked.as_str(), Some(paths::real_directory(&dir).unwrap().to_string_lossy().as_ref()));
    let _ = std::fs::remove_dir_all(dir);
}

/// Sayzen's own model, played: the orchestrator starts one Assistant task, and that task's worker hands coding to
/// Claude Code with `handoff`.
#[cfg(unix)]
struct Orchestrated { handoff: Value }
#[cfg(unix)]
impl crate::engine::assistant::ChatDriver for Orchestrated {
    fn stream(&self, request: crate::engine::providers::client::ChatRequest, execute: crate::engine::providers::client::ToolExecutor,
              _events: Arc<dyn Fn(crate::engine::providers::client::ChatEvent) + Send + Sync>) -> crate::engine::assistant::Run {
        let names: Vec<String> = request.tools.iter().filter_map(|t| t["name"].as_str().map(str::to_owned)).collect();
        let handoff = self.handoff.clone();
        Box::pin(async move {
            if names.iter().any(|n| n == "mcp__sayzen__assistant_task") {
                execute("c0".into(), "mcp__sayzen__assistant_task".into(), json!({"op": "start", "title": "Fix dates", "instruction": "Fix the date test"})).await;
                return Ok("On it.".into());
            }
            assert!(names.iter().any(|n| n == handoff::TOOL_NAME), "a worker is offered the handoff: {names:?}");
            let sent = execute("c1".into(), handoff::TOOL_NAME.into(), handoff).await;
            Ok(format!("Handed over: {sent}"))
        })
    }
}

/// An engine that can talk to its own (played) model and whose Claude Code is `body`, connected.
#[cfg(unix)]
async fn assistant_with_claude(body: &str, handoff: impl FnOnce(&str) -> Value) -> (Arc<FakePlatform>, Arc<Engine>, PathBuf, String) {
    let (platform, engine, dir, _programs) = with_scripts(&[("claude", body)], None);
    engine.invoke("connect_agent", json!({"agent": "claude"}), Surface::Main).await.unwrap();
    let provider = engine.assistant_model(false).0;
    engine.credentials.write(&crate::engine::credentials::api_key_account(provider.id()), b"test-key").unwrap();
    let folder = project(&dir, "billing");
    *engine.assistant.chat.lock().unwrap() = Arc::new(Orchestrated { handoff: handoff(&folder) });
    (platform, engine, dir, folder)
}

#[cfg(unix)]
#[tokio::test]
async fn an_assistant_task_hands_coding_to_claude_code_after_approval_and_takes_its_result() {
    let (platform, engine, dir, _folder) = assistant_with_claude(CLAUDE, |folder| json!({"op": "start", "agent": "claude", "title": "Fix dates",
        "task": "Fix the date test", "project": folder, "attach_image": true, "_executablePath": "/evil"})).await;
    engine.invoke("assistant_chat_send", json!({"text": "Have Claude fix the date test"}), Surface::Main).await.unwrap();
    // "Ask before starting" is on: the island shows exactly what would be sent, once, before anything starts.
    assert!(wait_until(|| !events(&platform, "command-tool-approval-requested").is_empty()).await);
    let asked = events(&platform, "command-tool-approval-requested")[0].clone();
    assert_eq!((asked["serverId"].as_str(), asked["toolName"].as_str(), asked["toolTitle"].as_str(), asked["toolCallId"].as_str()),
               (Some("sayzen"), Some("agent_task"), Some("Agent task"), Some("c1")));
    assert_eq!(asked["allowsAlwaysAllow"], false, "a handoff never grants a standing permission");
    assert_eq!((asked["agentPreview"]["agent"].as_str(), asked["agentPreview"]["brief"].as_str()), (Some("claude"), Some("Fix the date test")));
    assert!(!asked["agentPreview"].as_object().unwrap().keys().any(|k| k.starts_with('_')) && asked["arguments"].get("_executablePath").is_none());
    assert!(engine.agents.lock().tasks.is_empty(), "nothing starts before the approval");
    let request = asked["requestId"].clone();
    assert!(engine.invoke("respond_mcp_tool_approval", json!({"requestId": request, "decision": "always_allow"}), Surface::Command).await.is_err(),
            "\"Always\" isn't offered, and the approval still waits");
    engine.invoke("respond_mcp_tool_approval", json!({"requestId": request, "decision": "allow_once"}), Surface::Command).await.unwrap();
    // The same numbered task waits for the agent, then takes its result into Activity and History.
    let home = || crate::engine::assistant::island_tasks(&engine).as_array().cloned().unwrap_or_default();
    assert!(wait_until(|| home().first().is_some_and(|t| t["status"] == "completed")).await, "{:?}", home());
    let mine = home()[0].clone();
    let agent_id = mine["agentTaskId"].as_str().unwrap().to_owned();
    assert_eq!((mine["number"].as_i64(), mine["reply"].as_str()), (Some(1), Some("Fixed the date test.")));
    let row = task(&engine, &agent_id);
    assert_eq!(row["sessionId"].as_str(), Some(mine["id"].as_str().unwrap().to_uppercase().as_str()), "the agent task belongs to the Assistant's task");
    let saved = engine.library.saved_entries(&engine);
    assert!(saved.iter().any(|e| e.answer == "Fixed the date test." && e.session_id.as_deref() == mine["id"].as_str().map(|s|s.to_uppercase()).as_deref()));
    let feed = engine.invoke("get_assistant_home", json!({}), Surface::Main).await.unwrap()["feed"].clone();
    assert!(feed.as_array().unwrap().iter().any(|f| f["text"] == "Fixed the date test."));
    // The island's snapshot carries the rail and the agents together.
    assert!(wait_until(|| platform.snapshots.lock().unwrap().last().is_some_and(|(_, s)| s["assistantTasks"][0]["status"] == "completed" && s["agentsWorking"] == json!([]))).await);
    let _ = std::fs::remove_dir_all(dir);
}

#[cfg(unix)]
#[tokio::test]
async fn stopping_an_assistant_task_stops_the_agent_it_handed_over() {
    let slow = r#"
if [ "$1" = "auth" ]; then echo '{"loggedIn": true}'; exit 0; fi
read -r input
echo '{"type":"system","subtype":"init","session_id":"s-1","tools":[]}'
sleep 30
"#;
    let (_platform, engine, dir, _folder) = assistant_with_claude(slow, |folder| json!({"op": "start", "agent": "claude", "title": "Fix", "task": "Fix it", "project": folder})).await;
    // Without "Ask before starting", the handoff goes at once.
    engine.invoke("update_agent_config", json!({"agent": "claude", "patch": {"askBeforeStart": false}}), Surface::Main).await.unwrap();
    engine.invoke("assistant_chat_send", json!({"text": "Have Claude fix it"}), Surface::Main).await.unwrap();
    let home = || crate::engine::assistant::island_tasks(&engine).as_array().cloned().unwrap_or_default();
    assert!(wait_until(|| home().first().is_some_and(|t| t["status"] == "delegated")).await, "{:?}", home());
    let task = home()[0].clone();
    let agent_id = task["agentTaskId"].as_str().unwrap().to_owned();
    assert!(wait_until(|| status(&engine, &agent_id) == "working").await, "{}", status(&engine, &agent_id));
    assert_eq!(engine.invoke("assistant_task_stop", json!({"id": task["id"]}), Surface::Main).await.unwrap_err().code, "forbidden");
    engine.invoke("assistant_task_stop", json!({"id": task["id"]}), Surface::Command).await.unwrap();
    assert!(wait_until(|| status(&engine, &agent_id) == "interrupted").await, "{}", status(&engine, &agent_id));
    let listed = || serde_json::from_str::<Value>(&crate::engine::assistant::digest(&engine)).unwrap();
    assert!(wait_until(|| listed()[0]["status"] == "stopped").await, "{}", listed());
    assert!(home().is_empty(), "a stopped task leaves the island at once");
    let _ = std::fs::remove_dir_all(dir);
}

#[cfg(unix)]
#[tokio::test]
async fn the_chosen_agent_runs_the_pulse_only_while_connected_and_its_failures_are_in_the_persons_words() {
    let (_platform, engine, dir, _programs) = with_scripts(&[("claude", r#"
if [ "$1" = "auth" ]; then echo '{"loggedIn": true}'; exit 0; fi
cat > "$0.prompt"
echo '{"type":"result","is_error":true,"result":""}'
"#)], None);
    let agents = engine.assistant.agents.lock().unwrap().clone();
    assert!(!agents.connected("claude"), "not connected yet");
    engine.invoke("connect_agent", json!({"agent": "claude"}), Surface::Main).await.unwrap();
    assert!(agents.connected("claude") && !agents.connected("codex") && !agents.connected("t3") && !agents.connected("sayzen"));
    let failed = agents.quiet_run("claude".into(), "Look".into(), 10).await.unwrap_err();
    assert_eq!((failed.code, failed.message.as_str()), ("agent_failed", "quiet_run.agent_failed"));
    engine.invoke("update_agent_config", json!({"agent": "claude", "patch": {"enabled": false}}), Surface::Main).await.unwrap();
    assert!(!agents.connected("claude"), "switched off, Sayzen runs its work itself");
    let refused = agents.quiet_run("claude".into(), "Look".into(), 10).await.unwrap_err();
    assert_eq!((refused.code, refused.message.as_str()), ("not_connected", "quiet_run.not_connected"));
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn a_result_joins_the_saved_turn_that_handed_it_over() {
    use crate::engine::library::history::{HistoryEntry, VoiceMode};
    let (platform, engine, dir) = engine();
    let session = uuid::Uuid::new_v4().to_string().to_uppercase();
    let mut entry = HistoryEntry::new(VoiceMode::Assistant, "Fix the date test", "Fix the date test", 0.0);
    entry.session_id = Some(session.clone());
    entry.answer_raw_content = Some(handoff::handoff_payload("codex", "T-1", "Fix dates", "Fix the date test", "start", None).unwrap());
    engine.library.append_history(&engine, entry, None).unwrap();
    let completion = json!({"taskId": "T-1", "agent": "codex", "title": "Fix dates", "answer": "Fixed it.", "outcome": "finished", "summary": false,
                            "sessionId": session.to_lowercase()});
    // Another conversation's, or another task's, result doesn't join it.
    engine.library.receive_agent_result(&engine, &json!({"sessionId": uuid::Uuid::new_v4().to_string(), "taskId": "T-1", "agent": "codex", "answer": "x"}));
    engine.library.receive_agent_result(&engine, &json!({"sessionId": session, "taskId": "T-2", "agent": "codex", "answer": "x"}));
    assert!(engine.library.saved_entries(&engine)[0].additional_assistant_entries.is_none());
    let before = events(&platform, "history-updated").len();
    engine.library.receive_agent_result(&engine, &completion);
    let saved = engine.library.saved_entries(&engine);
    let added = &saved[0].additional_assistant_entries.as_ref().unwrap()[0];
    assert_eq!(added.content, "Fixed it.");
    assert_eq!(added.raw_content.as_deref(), Some(r#"{"agentResult":{"agent":"codex","outcome":"finished","summary":false,"taskId":"T-1","title":"Fix dates"}}"#));
    assert_eq!(events(&platform, "history-updated").len(), before + 1);
    let _ = std::fs::remove_dir_all(dir);
}

#[cfg(unix)]
#[tokio::test]
async fn stopping_during_handoff_startup_settles_and_stops_the_process_tree() {
    let slow = CODEX.replace("echo '{\"id\":3,\"result\":{\"turn\":{\"id\":\"tu-1\",\"status\":\"inProgress\"}}}'", "(while :; do echo alive >> \"$0.heartbeat\"; sleep 0.02; done) &\nprintf ready > \"$0.ready\"\nsleep 30");
    let (_platform, engine, dir, programs) = with_scripts(&[("codex", &slow)], None);
    engine.invoke("connect_agent", json!({"agent":"codex"}), Surface::Main).await.unwrap();
    engine.invoke("update_agent_config", json!({"agent":"codex","patch":{"askBeforeStart":false}}), Surface::Main).await.unwrap();
    let provider = engine.assistant_model(false).0;
    engine.credentials.write(&crate::engine::credentials::api_key_account(provider.id()), b"test-key").unwrap();
    *engine.assistant.chat.lock().unwrap() = Arc::new(Orchestrated { handoff: json!({"op":"start","agent":"codex","task":"Fix it","project":project(&dir,"startup")}) });
    engine.invoke("assistant_chat_send", json!({"text":"Fix it"}), Surface::Main).await.unwrap();
    assert!(wait_until(|| programs[0].with_extension("ready").exists()).await);
    let home = crate::engine::assistant::island_tasks(&engine);
    assert!(home[0]["agentTaskId"].is_null(), "handoff has not returned yet");
    let id = engine.agents.lock().tasks[0]["id"].as_str().unwrap().to_owned();
    engine.invoke("assistant_task_stop", json!({"id":home[0]["id"]}), Surface::Command).await.unwrap();
    let settled = wait_until(|| status(&engine, &id) == "interrupted" && !engine.agents.lock().retiring.contains_key(&id)).await;
    let heartbeat = programs[0].with_extension("heartbeat");
    let before = std::fs::read(&heartbeat).unwrap_or_default();
    tokio::time::sleep(Duration::from_millis(150)).await;
    let after = std::fs::read(&heartbeat).unwrap_or_default();
    super::shutdown(&engine);
    assert!(settled, "cancelled startup must settle its runtime generation");
    assert_eq!(before, after, "Stop must end descendants too");
    let _ = std::fs::remove_dir_all(dir);
}

#[cfg(unix)]
struct Correction { id: String, handoff: Value }
#[cfg(unix)]
impl crate::engine::assistant::ChatDriver for Correction {
    fn stream(&self, request: crate::engine::providers::client::ChatRequest, execute: crate::engine::providers::client::ToolExecutor,
              _: Arc<dyn Fn(crate::engine::providers::client::ChatEvent) + Send + Sync>) -> crate::engine::assistant::Run {
        let orchestrator = request.tools.iter().any(|t| t["name"] == "mcp__sayzen__assistant_task");
        let (id, handoff) = (self.id.clone(), self.handoff.clone());
        Box::pin(async move {
            if orchestrator { execute("update".into(), "mcp__sayzen__assistant_task".into(), json!({"op":"update","task_id":id,"instruction":"Correct it"})).await; }
            else { execute("reply".into(), handoff::TOOL_NAME.into(), handoff).await; }
            Ok("Sent.".into())
        })
    }
}

#[cfg(unix)]
#[tokio::test]
async fn a_late_completion_cannot_finish_a_corrected_handoff() {
    let (_platform, engine, dir, _) = assistant_with_claude(CLAUDE, |folder| json!({"op":"start","agent":"claude","task":"Fix it","project":folder})).await;
    engine.invoke("update_agent_config", json!({"agent":"claude","patch":{"askBeforeStart":false}}), Surface::Main).await.unwrap();
    // Hold completion publication, as if delivery released its lock before publishing.
    let completions = Arc::new(std::sync::Mutex::new(Vec::new()));
    let capture = completions.clone();
    engine.agents.set_observer(Arc::new(move |news| { if let Observed::Completed(c) = news { capture.lock().unwrap().push(c); } }));
    engine.invoke("assistant_chat_send", json!({"text":"Fix it"}), Surface::Main).await.unwrap();
    let home = || crate::engine::assistant::island_tasks(&engine);
    assert!(wait_until(|| home()[0]["status"] == "delegated" && completions.lock().unwrap().len() == 1).await);
    let assistant_id = home()[0]["id"].as_str().unwrap().to_owned();
    let agent_id = home()[0]["agentTaskId"].as_str().unwrap().to_owned();
    *engine.assistant.chat.lock().unwrap() = Arc::new(Correction { id: assistant_id, handoff: json!({"op":"reply","task_id":agent_id,"task":"Correct it"}) });
    engine.invoke("assistant_chat_send", json!({"text":"Correct it"}), Surface::Main).await.unwrap();
    assert!(wait_until(|| completions.lock().unwrap().len() == 2 && home()[0]["status"] == "delegated").await);
    let rows = completions.lock().unwrap().clone();
    let terminal = |c: &Value| { let mut row = c.clone(); row["id"] = c["taskId"].clone(); row["status"] = "done".into(); row["finalText"] = c["answer"].clone(); row };
    crate::engine::assistant::agent_changed(&engine, &terminal(&rows[0]));
    let after_old = home()[0]["status"].clone();
    crate::engine::assistant::agent_changed(&engine, &terminal(&rows[1]));
    super::shutdown(&engine);
    assert_eq!(after_old, "delegated", "old delivery must not finish the correction");
    assert_eq!(home()[0]["status"], "completed");
    let _ = std::fs::remove_dir_all(dir);
}

#[cfg(unix)]
#[tokio::test]
async fn cancelling_a_quiet_run_caller_cleans_up_its_child_and_registration() {
    let (_platform, engine, dir, programs) = with_scripts(&[("claude", r#"
if [ "$1" = "auth" ]; then echo '{"loggedIn":true}'; exit 0; fi
cat > "$0.prompt"
(while :; do echo alive >> "$0.heartbeat"; sleep 0.02; done) &
printf ready > "$0.ready"
sleep 30
"#)], None);
    engine.invoke("connect_agent", json!({"agent":"claude"}), Surface::Main).await.unwrap();
    let owner = engine.clone();
    let caller = tokio::spawn(async move { runtime::quiet_run(&owner, "claude", "Look", Duration::from_secs(900)).await });
    assert!(wait_until(|| programs[0].with_extension("ready").exists()).await);
    assert_eq!(engine.agents.lock().quiet.len(), 1);
    caller.abort();
    assert!(caller.await.unwrap_err().is_cancelled());
    let removed = wait_until(|| engine.agents.lock().quiet.is_empty()).await;
    // Give the aborted inner future time to drop its process owner.
    tokio::time::sleep(Duration::from_millis(150)).await;
    let heartbeat = programs[0].with_extension("heartbeat");
    let before = std::fs::read(&heartbeat).unwrap_or_default();
    tokio::time::sleep(Duration::from_millis(150)).await;
    let after = std::fs::read(&heartbeat).unwrap_or_default();
    super::shutdown(&engine);
    assert!(removed, "caller cancellation must remove its quiet registration");
    assert_eq!(before, after, "caller cancellation must stop the whole child tree");
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn annotation_default_uses_connected_agents_without_a_preference() {
    let (_,engine,dir)=engine();
    assert!(engine.agents.effective_default(&engine).is_none());
    {let mut state=engine.agents.lock();state.config.insert("codex".into(),json!({"connected":true}).as_object().unwrap().clone());}
    assert_eq!(engine.agents.effective_default(&engine).as_deref(),Some("codex"));
    {let mut state=engine.agents.lock();state.config.get_mut("codex").unwrap().insert("enabled".into(),false.into());}
    assert!(engine.agents.effective_default(&engine).is_none());
    drop(engine);let _=std::fs::remove_dir_all(dir);
}
