use super::*;
use crate::engine::tests::engine;
use chrono::TimeZone;
use std::sync::atomic::AtomicUsize;

async fn task_tool(engine: &Arc<Engine>, args: &Value) -> CommandResult {
    run_task_tool(engine, args, Uuid::new_v4()).await
}

fn at(v: &str) -> chrono::DateTime<Utc> {
    date(&json!(v)).unwrap()
}
fn daily(kind: &str, time: &str, days: Value) -> Repeat {
    Repeat::parse(&json!({"kind":kind,"time":time,"weekdays":days})).unwrap()
}
#[test]
fn daily_weekdays_weekly_and_zones() {
    for (zone, expected) in [
        (chrono_tz::UTC, "2026-10-31T10:00:00Z"),
        (chrono_tz::Europe::Istanbul, "2026-10-31T07:00:00Z"),
        (chrono_tz::Asia::Tokyo, "2026-10-31T01:00:00Z"),
    ] {
        assert_eq!(
            daily("daily", "10:00", json!([])).next(at("2026-10-31T00:00:00Z"), zone),
            Some(at(expected))
        );
    }
    assert_eq!(
        daily("weekdays", "10:00", json!([])).next(at("2026-10-30T10:00:00Z"), chrono_tz::UTC),
        Some(at("2026-11-02T10:00:00Z"))
    );
    assert_eq!(
        daily("weekly", "10:00", json!([2])).next(at("2026-11-02T10:00:00Z"), chrono_tz::UTC),
        Some(at("2026-11-09T10:00:00Z"))
    );
}
#[test]
fn dst_gap_uses_next_time_and_fold_uses_first_occurrence() {
    let tz = chrono_tz::America::New_York;
    assert_eq!(
        daily("daily", "02:30", json!([])).next(at("2026-03-08T05:00:00Z"), tz),
        Some(at("2026-03-08T07:00:00Z"))
    );
    let repeat = daily("daily", "01:30", json!([]));
    assert_eq!(
        repeat.next(at("2026-11-01T04:00:00Z"), tz),
        Some(at("2026-11-01T05:30:00Z"))
    );
    assert_eq!(
        repeat.next(at("2026-11-01T05:30:00Z"), tz),
        Some(at("2026-11-02T06:30:00Z"))
    );
}
#[test]
fn interval_once_and_catch_up_math() {
    let mut s=Schedule::parse(&json!({"prompt":"Read","repeat":{"kind":"interval","minutes":15},"createdAt":"2026-10-30T00:00:00Z"})).unwrap();
    let now = at("2026-10-31T12:07:00Z");
    assert_eq!(s.due(now, chrono_tz::UTC), Some(at("2026-10-31T12:00:00Z")));
    assert_eq!(s.upcoming(now, chrono_tz::UTC), Some(now));
    s.repeats = Repeat::Once(at("2026-10-30T01:00:00Z"));
    assert_eq!(s.upcoming(now, chrono_tz::UTC), None);
    s.enabled = false;
    assert_eq!(s.due(now, chrono_tz::UTC), None);
    assert_eq!(Repeat::Once(now).next(now, chrono_tz::UTC), None);
}
#[test]
fn schedule_validation_matches_swift_codes() {
    for repeat in [
        json!({"kind":"interval","minutes":14}),
        json!({"kind":"interval","minutes":10081}),
        json!({"kind":"daily","time":"25:00"}),
        json!({"kind":"weekly","time":"10:00","weekdays":[8]}),
        json!({"kind":"once","at":"wrong"}),
    ] {
        assert_eq!(Repeat::parse(&repeat).unwrap_err().code, "invalid_request");
    }
}
#[tokio::test]
async fn every_command_has_the_expected_shape_and_surface() {
    let (_, e, dir) = engine();
    let home = e
        .invoke("get_assistant_home", json!({}), Surface::Overlay)
        .await
        .unwrap();
    assert_eq!(
        home.as_object()
            .unwrap()
            .keys()
            .cloned()
            .collect::<std::collections::BTreeSet<_>>(),
        [
            "schedules",
            "feed",
            "pulse",
            "running",
            "storageFailure",
            "chat",
            "voice",
            "speaking",
            "hasKey",
            "canRunAlone",
            "approvalWaiting"
        ]
        .map(str::to_owned)
        .into_iter()
        .collect()
    );
    // The spoken conversation and speech answer through the voice (`conversation`): without a speech model nothing
    // starts, and there is nothing to say or stop.
    for command in [
        "assistant_voice_toggle",
        "assistant_speak_test",
        "assistant_speak_stop",
    ] {
        assert_eq!(
            e.invoke(command, json!({}), Surface::Main).await.unwrap(),
            Value::Null
        );
    }
    assert!(!e.voice.on_screen());
    for command in COMMANDS.iter().filter(|c| {
        !c.starts_with("conversation_")
            && **c != "get_assistant_home"
            && **c != "assistant_task_stop"
            && !c.starts_with("assistant_speak")
            && **c != "assistant_voice_toggle"
    }) {
        assert_eq!(
            e.invoke(command, json!({}), Surface::Overlay)
                .await
                .unwrap_err()
                .code,
            "forbidden"
        );
    }
    for command in [
        "assistant_task_stop",
        "conversation_end",
        "conversation_close",
    ] {
        assert_eq!(
            e.invoke(command, json!({}), Surface::Main)
                .await
                .unwrap_err()
                .code,
            "forbidden"
        );
    }
    for command in ["conversation_end", "conversation_close"] {
        assert_eq!(
            e.invoke(command, json!({}), Surface::Command)
                .await
                .unwrap(),
            Value::Null
        );
    }
    for command in ["assistant_feed_read", "assistant_feed_remove"] {
        assert_eq!(
            e.invoke(command, json!({}), Surface::Main).await.unwrap(),
            Value::Null
        );
    }
    assert!(e
        .invoke("assistant_chat_new", json!({}), Surface::Main)
        .await
        .unwrap()["chat"]
        .is_null());
    assert_eq!(
        e.invoke("assistant_chat_send", json!({"text":"hey"}), Surface::Main)
            .await
            .unwrap_err()
            .code,
        "missing_key"
    );
    for command in ["assistant_pulse_now", "run_assistant_schedule"] {
        assert_eq!(
            e.invoke(command, json!({}), Surface::Main)
                .await
                .unwrap_err()
                .code,
            "missing_key"
        );
    }
    let saved = e
        .invoke(
            "save_assistant_schedule",
            json!({"schedule":{"prompt":"Read","repeat":{"kind":"daily","time":"10:00"}}}),
            Surface::Main,
        )
        .await
        .unwrap();
    assert_eq!(saved.as_object().unwrap().len(), 10);
    assert_eq!(
        saved["repeat"],
        json!({"kind":"daily","time":"10:00","weekdays":[]})
    );
    assert_eq!(
        e.invoke(
            "set_assistant_schedule_enabled",
            json!({"id":saved["id"],"enabled":false}),
            Surface::Main
        )
        .await
        .unwrap(),
        Value::Null
    );
    assert_eq!(
        e.invoke(
            "delete_assistant_schedule",
            json!({"id":saved["id"]}),
            Surface::Main
        )
        .await
        .unwrap(),
        Value::Null
    );
    assert_eq!(
        e.invoke("assistant_task_stop", json!({"id":"bad"}), Surface::Command)
            .await
            .unwrap_err()
            .code,
        "forbidden"
    );
    std::fs::remove_dir_all(dir).unwrap();
}
#[tokio::test]
async fn persistence_reopen_and_corruption_refusal() {
    let (p, e, dir) = engine();
    let saved = save(
        &e,
        &json!({"prompt":"Read","repeat":{"kind":"interval","minutes":60}}),
    )
    .unwrap();
    {
        let mut s = e.assistant.state.lock().unwrap();
        s.feed
            .push(json!({"id":"item","text":"result","read":false}));
        e.assistant.persist(&s).unwrap();
    }
    let reopened = Engine::new(p.clone(), dir.clone());
    assert_eq!(payload(&reopened)["feed"][0]["text"], "result");
    assert_eq!(payload(&reopened)["schedules"][0]["id"], saved["id"]);
    reopened
        .invoke("assistant_feed_read", json!({}), Surface::Main)
        .await
        .unwrap();
    let again = Engine::new(p.clone(), dir.clone());
    assert_eq!(payload(&again)["feed"][0]["read"], true);
    std::fs::write(dir.join("assistant.json"), b"bad").unwrap();
    let bad = Engine::new(p, dir.clone());
    assert_eq!(payload(&bad)["storageFailure"], true);
    assert_eq!(save(&bad, &saved).unwrap_err().code, "storage");
    assert_eq!(std::fs::read(dir.join("assistant.json")).unwrap(), b"bad");
    std::fs::remove_dir_all(dir).unwrap();
}
struct FakeChat {
    calls: Mutex<Vec<ChatRequest>>,
    count: AtomicUsize,
    hold: bool,
}
impl ChatDriver for FakeChat {
    fn stream(&self, request: ChatRequest, execute: ToolExecutor, events: Events) -> Run {
        let index = self.count.fetch_add(1, Ordering::SeqCst);
        let router = request
            .tools
            .iter()
            .any(|v| text(v, "name") == "mcp__sayzen__assistant_task");
        self.calls.lock().unwrap().push(request);
        let hold = self.hold;
        Box::pin(async move {
            if hold {
                std::future::pending::<()>().await;
            }
            if router {
                execute(
                    "call".into(),
                    "mcp__sayzen__assistant_task".into(),
                    json!({"op":"start","title":"Research","instruction":"Find it"}),
                )
                .await;
            }
            let reply = format!("answer {index}");
            events(ChatEvent::Text(reply.clone()));
            Ok(reply)
        })
    }
}
fn fake(e: &Engine, hold: bool) -> Arc<FakeChat> {
    let fake = Arc::new(FakeChat {
        calls: Mutex::new(vec![]),
        count: AtomicUsize::new(0),
        hold,
    });
    *e.assistant.chat.lock().unwrap() = fake.clone();
    fake
}
async fn until(mut predicate: impl FnMut() -> bool) {
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        while !predicate() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
}
#[tokio::test]
async fn orchestrator_routes_to_worker_without_a_real_api_call() {
    let (_, e, dir) = engine();
    let driver = fake(&e, false);
    // Use the selected provider's credential name.
    let provider = e.assistant_model(false).0;
    e.credentials
        .write(
            &crate::engine::credentials::api_key_account(provider.id()),
            b"test-key",
        )
        .unwrap();
    send(&e, "Find it").unwrap();
    until(|| {
        e.assistant
            .state
            .lock()
            .unwrap()
            .tasks
            .first()
            .is_some_and(|v| v.status == "completed")
    })
    .await;
    assert!(driver.calls.lock().unwrap().len() >= 2);
    assert_eq!(e.assistant.state.lock().unwrap().tasks[0].number, 1);
    std::fs::remove_dir_all(dir).unwrap();
}
#[tokio::test]
async fn worker_limit_correction_identity_and_stale_executor() {
    let (_, e, dir) = engine();
    fake(&e, true);
    for _ in 0..5 {
        task_tool(&e, &json!({"op":"start","instruction":"Work"})).await.unwrap();
    }
    assert_eq!(e.assistant.state.lock().unwrap().workers.len(), 3);
    let before = e.assistant.state.lock().unwrap().tasks[0].clone();
    let stale = executor(
        &e,
        before.operation,
        Some((before.id, before.revision)),
        false,
        false,
    );
    let updated = task_tool(
        &e,
        &json!({"op":"update","task_id":before.id.to_string(),"instruction":"Correct it"}),
    )
    .await
    .unwrap();
    assert_eq!(updated["number"], before.number);
    assert_eq!(updated["id"], before.id.to_string());
    assert_eq!(
        stale("old".into(), "run_command".into(), json!({})).await,
        "Error: This instruction was superseded."
    );
    let ids = e
        .assistant
        .state
        .lock()
        .unwrap()
        .tasks
        .iter()
        .map(|t| t.id)
        .collect::<Vec<_>>();
    for id in ids {
        stop(&e, id).await.unwrap();
    }
    std::fs::remove_dir_all(dir).unwrap();
}
#[tokio::test]
async fn explicit_checkpoint_replaces_long_history() {
    let (_, e, dir) = engine();
    let driver = fake(&e, true);
    let task = task_tool(&e, &json!({"op":"start","instruction":"Work"})).await.unwrap();
    let id = Uuid::parse_str(text(&task, "id")).unwrap();
    stop(&e, id).await.unwrap();
    {
        let mut s = e.assistant.state.lock().unwrap();
        s.tasks[0].history = vec![json!({"role":"user","content":"x".repeat(160001)})];
    }
    driver.calls.lock().unwrap().clear();
    let driver = fake(&e, false);
    task_tool(
        &e,
        &json!({"op":"update","task_id":id.to_string(),"instruction":"Continue"}),
    )
    .await
    .unwrap();
    until(|| e.assistant.state.lock().unwrap().tasks[0].status == "completed").await;
    let calls = driver.calls.lock().unwrap();
    assert_eq!(calls.len(), 2);
    assert!(calls[0].tools.is_empty());
    assert!(text(&calls[1].messages[0], "content").starts_with("Task checkpoint:\n"));
    std::fs::remove_dir_all(dir).unwrap();
}
#[tokio::test]
async fn unattended_refuses_ask_without_creating_an_approval() {
    let (_, e, dir) = engine();
    let op = Uuid::new_v4();
    let run = executor(&e, op, None, true, false);
    let result = run(
        "call".into(),
        "mcp__system__run_command".into(),
        json!({"command":"echo never"}),
    )
    .await;
    assert!(
        result
            .starts_with("Error: This tool asks before it runs, and nobody is there to approve it"),
        "{result}"
    );
    assert!(!e.tools.has_pending_approval(op));
    assert!(!e.tools.unattended.lock().unwrap().contains(&op));
    std::fs::remove_dir_all(dir).unwrap();
}
#[tokio::test]
async fn pulse_filters_and_claim_is_atomic() {
    let (_, e, dir) = engine();
    claim(&e, "pulse").unwrap();
    assert_eq!(claim(&e, "pulse").unwrap_err().code, "busy");
    let result = executor(&e, Uuid::new_v4(), None, true, true)(
        "call".into(),
        "mcp__system__run_command".into(),
        json!({}),
    )
    .await;
    assert!(result.contains("pulse only looks"));
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn fractional_once_dates_are_normalized_to_utc() {
    assert_eq!(
        Repeat::parse(&json!({"kind":"once","at":"2026-10-31T10:00:00.123+03:00"}))
            .unwrap()
            .payload()["at"],
        "2026-10-31T07:00:00Z"
    );
    assert_eq!(Utc.timestamp_opt(0, 0).unwrap().timestamp(), 0);
}

#[test]
fn notices_hold_and_reject_stale_callbacks() {
    let mut n = notice::Notices::default();
    let id = n
        .submit(json!({"agent":"sayzen","taskId":"task","line":"Answer","outcome":"finished"}))
        .unwrap();
    assert!(n.availability(false, true).is_none());
    assert_eq!(n.availability(true, false).unwrap()["notice"]["id"], id);
    assert!(!n.ready(id, f64::NAN));
    assert!(n.ready(id, 200.0));
    assert!(n.leave(id).is_some());
    n.ended(id);
    assert!(!n.ready(id, 200.0));
    n.invalidate();
    assert!(n.submit(json!({})).is_none());
}
#[test]
fn retained_command_context_and_cancelled_refinement() {
    use context::*;
    let prior = (0..5)
        .map(|i| Turn {
            question: format!("q{i}"),
            answer: format!("a{i}"),
            tools: vec![json!({"role":"assistant","content":format!("tool{i}")})],
            context_present: i == 0,
        })
        .collect::<Vec<_>>();
    let messages = messages(&prior, json!("new"));
    assert_eq!(messages.len(), 14);
    assert!(messages.iter().any(|v| v["content"] == "tool0"));
    assert!(!messages.iter().any(|v| v["content"] == "tool1"));
    let prior = append(prior, Turn::default());
    assert!(prior[1].tools.is_empty());
    assert!(!prior[0].tools.is_empty());
    assert!(cancelled(Some(" next "), "", Some("next")).is_none());
    assert_eq!(
        cancelled(None, " next ", None).unwrap().answer,
        CANCELLATION
    );
    assert!(request("Do it", "selected").contains("<selection>\nselected\n</selection>"));
}
#[tokio::test]
async fn schedules_are_available_to_workers_and_reset_times_on_change() {
    let (_, e, dir) = engine();
    let saved=schedule_tool(&e,&json!({"op":"create","title":"Read","prompt":"Read","repeat":{"kind":"daily","time":"10:00"}})).unwrap()["saved"].clone();
    let updated = schedule_tool(
        &e,
        &json!({"op":"update","id":saved["id"],"title":"Changed"}),
    )
    .unwrap();
    assert_eq!(updated["saved"]["createdAt"], saved["createdAt"]);
    assert_eq!(
        schedule_tool(&e, &json!({"op":"list"})).unwrap()["schedules"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        schedule_tool(&e, &json!({"op":"delete","id":saved["id"]})).unwrap()["deleted"],
        saved["id"]
    );
    std::fs::remove_dir_all(dir).unwrap();
}

/// Coding agents that answer at once: a start hands over `T-1` (or is refused by the agent's app), and every quiet run,
/// stop and status request is remembered.
#[derive(Default)]
struct FakeAgents {
    connected: AtomicBool,
    refuse: AtomicBool,
    quiet: Mutex<Vec<(String, String, u64)>>,
    handoffs: Mutex<Vec<(Uuid, Uuid, Value)>>,
    stopped: Mutex<Vec<String>>,
}
impl AgentHost for FakeAgents {
    fn connected(&self, runner: &str) -> bool {
        runner == "claude" && self.connected.load(Ordering::SeqCst)
    }
    fn quiet_run(&self, runner: String, prompt: String, timeout_seconds: u64) -> Run {
        self.quiet.lock().unwrap().push((runner, prompt, timeout_seconds));
        Box::pin(async { Ok("From Claude Code.".into()) })
    }
    fn handoff(&self, task: Uuid, operation: Uuid, _call: String, input: Value) -> Run {
        self.handoffs.lock().unwrap().push((task, operation, input));
        let refused = self.refuse.load(Ordering::SeqCst);
        Box::pin(async move {
            let mut handoff = json!({"op":"start","agent":"claude","taskId":"T-1"});
            if refused {
                handoff["refused"] = "openInApp".into();
            }
            Ok(json!({"taskId":"T-1","agent":"claude","handoff":handoff}).to_string())
        })
    }
    fn stop(&self, agent_task: String) -> Run {
        self.stopped.lock().unwrap().push(agent_task);
        Box::pin(async { Ok(String::new()) })
    }
    fn status(&self) -> Run {
        Box::pin(async { Ok(r#"[{"title":"Fix dates","status":"working"}]"#.into()) })
    }
}
/// A worker that hands its task to a coding agent, then says so.
struct HandingChat;
impl ChatDriver for HandingChat {
    fn stream(&self, request: ChatRequest, execute: ToolExecutor, _events: Events) -> Run {
        let hands = request.tools.iter().any(|v| text(v, "name") == "mcp__sayzen__agent_task");
        let instruction = request.messages.last().map(|m| text(m, "content").to_owned()).unwrap_or_default();
        Box::pin(async move {
            assert!(hands, "a worker can hand coding over");
            execute(
                "call-1".into(),
                "mcp__sayzen__agent_task".into(),
                json!({"op":"start","agent":"claude","task":instruction,"_private":"dropped"}),
            )
            .await;
            Ok("Sent to Claude Code.".into())
        })
    }
}
fn agents(e: &Engine) -> Arc<FakeAgents> {
    let agents = Arc::new(FakeAgents::default());
    *e.assistant.agents.lock().unwrap() = agents.clone();
    agents
}
fn first(e: &Engine) -> Task {
    e.assistant.state.lock().unwrap().tasks[0].clone()
}
fn history(e: &Arc<Engine>) -> Vec<crate::engine::library::history::HistoryEntry> {
    e.library.saved_entries(e)
}

#[tokio::test]
async fn a_handoff_waits_for_its_agent_and_takes_its_result() {
    let (p, e, dir) = engine();
    let fakes = agents(&e);
    *e.assistant.chat.lock().unwrap() = Arc::new(HandingChat);
    let started = task_tool(&e, &json!({"op":"start","title":"Fix dates","instruction":"Fix the date test"})).await.unwrap();
    until(|| first(&e).status == "delegated").await;
    let task = first(&e);
    assert_eq!((task.agent.as_deref(), task.handoff, task.reply.as_str()), (Some("T-1"), Some(0), "Sent to Claude Code."));
    assert!(task.finished.is_none() && history(&e).is_empty(), "accepting the work is not finishing it");
    let (owner, operation, input) = fakes.handoffs.lock().unwrap()[0].clone();
    assert_eq!((owner, operation), (task.id, task.operation), "the handoff belongs to its task and its approvals to the task's operation");
    assert!(input.get("_private").is_none(), "a model can't pass Sayzen's private fields");
    assert_eq!(started["number"], 1);
    // Progress and a finished process whose work is still being delivered change nothing.
    assert!(agent_changed(&e, &json!({"id":"T-1","status":"working"})));
    assert!(agent_changed(&e, &json!({"id":"T-1","status":"done","finalText":"Fixed."})));
    assert_eq!(first(&e).status, "delegated");
    assert!(!agent_changed(&e, &json!({"id":"T-9","status":"done","outcome":"finished"})), "another agent task isn't this session's");
    // The delivered result completes the same numbered task, reaches History and Activity, and the island's rail.
    assert!(agent_changed(&e, &json!({"id":"T-1","taskId":"T-1","status":"done","outcome":"finished","finalText":"Fixed the date test.\n\nPull request opened."})));
    let task = first(&e);
    assert_eq!((task.status.as_str(), task.number, task.reply.as_str()), ("completed", 1, "Fixed the date test.\n\nPull request opened."));
    assert!(task.finished.is_some());
    let saved = history(&e);
    assert_eq!((saved.len(), saved[0].answer.as_str()), (1, "Fixed the date test.\n\nPull request opened."));
    assert_eq!(saved[0].session_id.as_deref(), Some(super::super::recording::session::id(task.id).as_str()));
    assert_eq!(payload(&e)["feed"][0]["outcome"], "done");
    let island = p.snapshots.lock().unwrap().last().cloned().unwrap();
    assert_eq!((island.0, &island.1["assistantTasks"][0]["status"], &island.1["assistantTasks"][0]["agentTaskId"]), (Surface::Command, &json!("completed"), &json!("T-1")));
    assert!(island.1.get("agentsWorking").is_some() && island.1.get("phase").is_some(), "the island gets its whole snapshot");
    // A correction keeps the task and its coding task: the agent is replied to, not started again.
    task_tool(&e, &json!({"op":"update","task_id":task.id.to_string(),"instruction":"Also fix the time test"})).await.unwrap();
    until(|| fakes.handoffs.lock().unwrap().len() == 2).await;
    let brief = fakes.handoffs.lock().unwrap()[1].2["task"].as_str().unwrap().to_owned();
    assert!(brief.ends_with("This task already owns coding task T-1. Continue that task rather than starting another."), "{brief}");
    std::fs::remove_dir_all(dir).unwrap();
}

/// A worker whose agent has already failed by the time the worker itself returns.
struct OvertakenChat(std::sync::Weak<Engine>);
impl ChatDriver for OvertakenChat {
    fn stream(&self, _request: ChatRequest, execute: ToolExecutor, _events: Events) -> Run {
        let engine = self.0.clone();
        Box::pin(async move {
            execute("call-1".into(), "mcp__sayzen__agent_task".into(), json!({"op":"start","task":"Fix it"})).await;
            agent_changed(&engine.upgrade().unwrap(), &json!({"id":"T-1","status":"failed","finalText":"Tests still fail."}));
            Ok("Sent to Claude Code.".into())
        })
    }
}

#[tokio::test]
async fn an_agent_that_ends_first_failed_or_was_stopped_settles_its_task() {
    let (_, e, dir) = engine();
    let fakes = agents(&e);
    // What an agent task said before a handoff is about earlier work.
    agent_changed(&e, &json!({"id":"T-1","status":"done","outcome":"finished","finalText":"Old work."}));
    // The agent fails before its worker has returned: the worker's end takes that result at once.
    *e.assistant.chat.lock().unwrap() = Arc::new(OvertakenChat(Arc::downgrade(&e)));
    task_tool(&e, &json!({"op":"start","title":"Fix","instruction":"Fix it"})).await.unwrap();
    until(|| first(&e).status == "failed").await;
    assert_eq!(first(&e).reply, "Tests still fail.");
    // A correction hands the same agent task over again: its earlier failure doesn't end the new instruction.
    *e.assistant.chat.lock().unwrap() = Arc::new(HandingChat);
    let id = first(&e).id;
    task_tool(&e, &json!({"op":"update","task_id":id.to_string(),"instruction":"Try again"})).await.unwrap();
    until(|| first(&e).status == "delegated").await;
    // An interrupted agent task stops its task.
    agent_changed(&e, &json!({"id":"T-1","status":"interrupted"}));
    assert_eq!(first(&e).status, "stopped");
    // Stopping a task stops the coding task it handed over.
    stop(&e, id).await.unwrap();
    assert_eq!(*fakes.stopped.lock().unwrap(), ["T-1"]);
    // A handoff the agent's app refused hands nothing over: the task completes with its worker.
    let (_, e2, dir2) = engine();
    let fakes = agents(&e2);
    fakes.refuse.store(true, Ordering::SeqCst);
    *e2.assistant.chat.lock().unwrap() = Arc::new(HandingChat);
    task_tool(&e2, &json!({"op":"start","title":"Fix","instruction":"Fix it"})).await.unwrap();
    until(|| first(&e2).status == "completed").await;
    assert!(first(&e2).agent.is_none());
    for d in [dir, dir2] {
        std::fs::remove_dir_all(d).unwrap();
    }
}

#[tokio::test]
async fn the_pulse_runs_in_the_chosen_agent_or_falls_back_to_sayzen() {
    let (_, e, dir) = engine();
    let fakes = agents(&e);
    let chat = fake(&e, false);
    let provider = e.assistant_model(false).0;
    e.credentials.write(&crate::engine::credentials::api_key_account(provider.id()), b"test-key").unwrap();
    e.invoke("update_settings_intent", json!({"intent":{"type":"set_pulse_runner","runner":"claude"}}), Surface::Main).await.unwrap();
    // Chosen but not connected: Sayzen runs it itself.
    e.invoke("assistant_pulse_now", json!({}), Surface::Main).await.unwrap();
    until(|| payload(&e)["feed"].as_array().is_some_and(|f| f.len() == 1)).await;
    assert_eq!((chat.calls.lock().unwrap().len(), fakes.quiet.lock().unwrap().len()), (1, 0));
    // Connected: one headless run in the agent, told it runs headless, with the coding tasks in its context.
    fakes.connected.store(true, Ordering::SeqCst);
    until(|| e.assistant.state.lock().unwrap().running.is_none()).await;
    e.invoke("assistant_pulse_now", json!({}), Surface::Main).await.unwrap();
    until(|| payload(&e)["feed"].as_array().is_some_and(|f| f.len() == 2)).await;
    assert_eq!(payload(&e)["feed"][0]["text"], "From Claude Code.");
    assert_eq!(chat.calls.lock().unwrap().len(), 1, "Sayzen's own model isn't asked");
    let (runner, prompt, timeout) = fakes.quiet.lock().unwrap()[0].clone();
    assert_eq!((runner.as_str(), timeout), ("claude", 300));
    assert!(prompt.starts_with(prompts::PULSE));
    assert!(prompt.contains(&crate::engine::agents::quiet_instructions("claude")));
    assert!(prompt.contains(r#"Coding tasks (running, then the latest finished): [{"title":"Fix dates","status":"working"}]"#));
    assert!(prompt.ends_with("The user asked: anything I should know right now?"));
    // A schedule gets 15 minutes, and Sayzen's own key isn't needed once an agent runs it.
    e.credentials.remove(&crate::engine::credentials::api_key_account(provider.id())).unwrap();
    let saved = save(&e, &json!({"prompt":"Summarize my mail","repeat":{"kind":"daily","time":"10:00"}})).unwrap();
    until(|| e.assistant.state.lock().unwrap().running.is_none()).await;
    e.invoke("run_assistant_schedule", json!({"id":saved["id"]}), Surface::Main).await.unwrap();
    until(|| fakes.quiet.lock().unwrap().len() == 2).await;
    assert_eq!(fakes.quiet.lock().unwrap()[1].2, 900);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn notice_preemption_continuation_and_close_events() {
    let (platform, engine, dir) = crate::engine::tests::engine();
    let mut n = engine.assistant.notices.lock().unwrap();
    let card = json!({"agent":"codex","taskId":"owned-task","line":"Done","answer":"Result","outcome":"finished"});
    let id = n.submit(card.clone()).unwrap();
    n.availability(true, false);
    assert!(n.ready(id, 200.));
    let continuation = n.continue_current(id, vec![json!({"answer":"old", "card":{"id":id,"taskId":"forged"}})]).unwrap();
    assert_eq!(continuation["turns"][0]["card"]["taskId"], "owned-task");
    assert_eq!(continuation["id"], id);
    assert!(!n.ready(id, 200.));
    drop(n);
    super::flush_notice_events(&engine);
    assert!(platform.events.lock().unwrap().iter().any(|(_, name, value)| name == "island-notice-continue" && value == &continuation));
    let mut n = engine.assistant.notices.lock().unwrap();
    let id = n.submit(card.clone()).unwrap();
    n.availability(true, false); n.ready(id, 200.);
    n.availability(false, false);
    drop(n); super::flush_notice_events(&engine);
    assert!(platform.events.lock().unwrap().iter().any(|(_, name, value)| name == "island-notice-dismiss" && value == &json!({"id":id})));
    let mut n = engine.assistant.notices.lock().unwrap();
    let id = n.submit(card).unwrap();
    n.availability(true, false); n.ready(id, 200.);
    drop(n);
    assert!(super::leave_notice(&engine));
    assert!(!super::leave_notice(&engine));
    assert!(platform.events.lock().unwrap().iter().any(|(_, name, value)| name == "island-notice-leave" && value == &json!({"id":id})));
    engine.assistant.notices.lock().unwrap().ended(id);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_new_session_starts_a_clean_island_and_numbers_from_one() {
    let (_, e, dir) = engine();
    fake(&e, true);
    begin_session(&e);
    let mut ids = vec![];
    for title in ["Done", "Stopped", "Still working"] {
        let started = task_tool(&e, &json!({"op":"start","title":title,"instruction":title})).await.unwrap();
        ids.push(started["id"].as_str().unwrap().to_owned());
    }
    task_tool(&e, &json!({"op":"stop","task_id":ids[1]})).await.unwrap();
    {
        let mut s = e.assistant.state.lock().unwrap();
        s.tasks[0].status = "completed".into();
        s.tasks[0].finished = Some(Utc::now());
    }
    let shown = || island_tasks(&e).as_array().unwrap().iter().map(|t| t["id"].as_str().unwrap().to_owned()).collect::<Vec<_>>();
    // No conversation on screen: work under way, and a finished task for a moment; a stopped one leaves at once.
    assert_eq!(shown(), [ids[0].clone(), ids[2].clone()]);
    e.assistant.state.lock().unwrap().tasks[0].finished = Some(Utc::now() - Duration::seconds(13));
    assert_eq!(shown(), [ids[2].clone()]);
    // The next session numbers after the task still at work, and from 1 once nothing is.
    begin_session(&e);
    assert_eq!(task_tool(&e, &json!({"op":"start","title":"Next","instruction":"next"})).await.unwrap()["number"], 4);
    for t in &mut e.assistant.state.lock().unwrap().tasks { t.status = "completed".into(); }
    begin_session(&e);
    assert_eq!(task_tool(&e, &json!({"op":"start","title":"Fresh","instruction":"fresh"})).await.unwrap()["number"], 1);
    let listed: Value = serde_json::from_str(&digest(&e)).unwrap();
    assert_eq!(listed.as_array().unwrap().iter().map(|t| t["title"].as_str().unwrap()).collect::<Vec<_>>(), ["Fresh"], "the orchestrator lists this session's tasks");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn the_pulse_follows_the_chosen_interval_and_off() {
    let (_, e, dir) = engine();
    assert_eq!(minutes(&e), 60, "an hour by default");
    for (chosen, expected) in [(30, 30), (0, 0), (240, 240)] {
        e.invoke("update_settings_intent", json!({"intent":{"type":"set_pulse_minutes","minutes":chosen}}), Surface::Main).await.unwrap();
        assert_eq!(minutes(&e), expected);
    }
    std::fs::remove_dir_all(dir).ok();
}

#[tokio::test]
async fn old_finished_tasks_make_room_and_stopped_tasks_reach_history() {
 let (_,e,dir)=engine();
 let task=task_tool(&e,&json!({"op":"start","title":"Seed","instruction":"Keep this"})).await.unwrap();
 let id=Uuid::parse_str(task["id"].as_str().unwrap()).unwrap();
 stop(&e,id).await.unwrap();
 assert!(history(&e).iter().any(|v|v.session_id.as_deref()==Some(super::super::recording::session::id(id).as_str())));
 {let mut s=e.assistant.state.lock().unwrap(); let seed=s.tasks[0].clone(); s.tasks=(0..200).map(|_|{let mut t=seed.clone();t.id=Uuid::new_v4();t}).collect();s.session+=1;}
 task_tool(&e,&json!({"op":"start","title":"New","instruction":"New task"})).await.unwrap();
 assert_eq!(e.assistant.state.lock().unwrap().tasks.len(),200);
 {let mut s=e.assistant.state.lock().unwrap();let session=s.session; for t in &mut s.tasks {t.session=session;}}
 assert!(task_tool(&e,&json!({"op":"start","title":"Full","instruction":"No space"})).await.is_err());
 std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn personal_task_answer_is_shown_but_not_retained() {
    let (_, e, dir) = engine();
    let operation = Uuid::new_v4();
    e.assistant.state.lock().unwrap().chat = Some(Chat {
        id: Uuid::new_v4(),
        turns: vec![json!({"said":"Read note","reply":"Looking it up."})],
        pending: VecDeque::new(),
        thinking: false,
        error: None,
        operation,
        handle: None,
    });
    let args = json!({"op":"start","title":"Private","instruction":"Read note"});
    let item = run_task_tool(&e, &args, operation).await.unwrap();
    let id = Uuid::parse_str(item["id"].as_str().unwrap()).unwrap();
    stop(&e, id).await.unwrap();
    let revision = {
        let mut s = e.assistant.state.lock().unwrap();
        let t = s.tasks.iter_mut().find(|t| t.id == id).unwrap();
        t.status = "completed".into();
        t.reply = "Private answer".into();
        t.personal = true;
        t.revision
    };
    record_task(&e, id, revision);
    assert_eq!(first(&e).reply, "Private answer");
    let home = payload(&e);
    assert_eq!(home["chat"]["turns"][0]["results"][0]["reply"], "Private answer");
    assert!(!home["feed"].to_string().contains("Private answer"));
    assert!(history(&e).iter().any(|entry| entry.answer == word(&e, "personal_result")));
    assert!(!digest(&e).contains("Private answer"));
    assert!(!super::super::recording::commands::personal(&e, "mcp__unknown__tool"));
    {
        let mut s = e.assistant.state.lock().unwrap();
        let chat = s.chat.as_mut().unwrap();
        assert!(chat.turns[0].get("results").is_none());
        chat.operation = Uuid::new_v4();
    }
    assert!(!payload(&e).to_string().contains("Private answer"));
    expire_personal_results(&e);
    assert_eq!(first(&e).reply, word(&e, "personal_result"));
    std::fs::remove_dir_all(dir).unwrap();
}
