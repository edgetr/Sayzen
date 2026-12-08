use super::*;
use crate::engine::tests::FakePlatform;
use std::sync::atomic::{AtomicBool, Ordering};
struct Fixture {
    dir: PathBuf,
    store: Store,
    key: [u8; 32],
}
impl Fixture {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!("notes-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let key = rand::random();
        let store = Store::new(dir.join("notes.sealed"), Arc::new(move |_| Ok(Some(key))));
        Self { dir, store, key }
    }
    fn create(&self) -> Note {
        self.store.create(Some("Plan"), Some("A"), None).unwrap()
    }
    fn write(&self, v: Value) {
        std::fs::write(
            &self.store.file,
            seal_bytes(&serde_json::to_vec(&v).unwrap(), &self.key, CONTEXT).unwrap(),
        )
        .unwrap();
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}
#[test]
fn sealed_round_trip() {
    let f = Fixture::new();
    let n = f.create();
    let raw = std::fs::read(&f.store.file).unwrap();
    assert!(!raw.windows(4).any(|w| w == b"Plan"));
    let s = Store::new(f.store.file.clone(), Arc::new(move |_| Ok(Some(f.key))));
    assert_eq!(s.note(&n.id).unwrap().body, "A");
}
#[test]
fn lost_key_never_replaced() {
    let f = Fixture::new();
    f.create();
    let before = std::fs::read(&f.store.file).unwrap();
    let s = Store::new(
        f.store.file.clone(),
        Arc::new(|create| {
            assert!(!create);
            Ok(None)
        }),
    );
    assert_eq!(
        s.create(None, None, None).err().unwrap().code,
        "notes_unreadable"
    );
    assert_eq!(before, std::fs::read(&f.store.file).unwrap());
}
#[test]
fn wrong_key_never_replaced() {
    let f = Fixture::new();
    f.create();
    let before = std::fs::read(&f.store.file).unwrap();
    let s = Store::new(f.store.file.clone(), Arc::new(|_| Ok(Some([5; 32]))));
    assert_eq!(
        s.create(None, None, None).err().unwrap().code,
        "notes_unreadable"
    );
    assert_eq!(before, std::fs::read(&f.store.file).unwrap());
}
#[test]
fn transient_key_retried() {
    let f = Fixture::new();
    let n = f.create();
    let fail = Arc::new(AtomicBool::new(true));
    let copy = fail.clone();
    let key = f.key;
    let s = Store::new(
        f.store.file.clone(),
        Arc::new(move |_| {
            if copy.load(Ordering::SeqCst) {
                Err(unavailable())
            } else {
                Ok(Some(key))
            }
        }),
    );
    assert_eq!(s.note(&n.id).err().unwrap().code, "notes_unavailable");
    fail.store(false, Ordering::SeqCst);
    assert!(s.note(&n.id).is_ok());
}
#[test]
fn empty_read_creates_no_key() {
    let f = Fixture::new();
    let called = Arc::new(AtomicBool::new(false));
    let c = called.clone();
    let s = Store::new(
        f.store.file.clone(),
        Arc::new(move |create| {
            assert!(create);
            c.store(true, Ordering::SeqCst);
            Ok(Some([2; 32]))
        }),
    );
    assert!(s.search("", 20).unwrap().is_empty());
    assert!(!called.load(Ordering::SeqCst));
    s.create(None, None, None).unwrap();
    assert!(called.load(Ordering::SeqCst));
}
#[test]
fn undo_chain_and_person_edits() {
    let f = Fixture::new();
    let n = f.create();
    assert!(!n.can_undo());
    f.store.edit(&n.id, "B", Some("Trip")).unwrap();
    f.store.append(&n.id, " C ").unwrap();
    assert_eq!(f.store.note(&n.id).unwrap().body, "B\n\nC");
    assert_eq!(f.store.undo(&n.id).unwrap().body, "B");
    assert_eq!(f.store.undo(&n.id).unwrap().title, "Plan");
    assert!(f.store.undo(&n.id).is_err());
    f.store.edit(&n.id, "D", None).unwrap();
    f.store.update(&n.id, None, Some("mine"), None).unwrap();
    assert!(f.store.undo(&n.id).is_err());
}
#[test]
fn twenty_versions() {
    let oversized = Fixture::new();
    oversized.write(json!({"notes":[{"id":"old","versions":(0..40).map(|_|json!({})).collect::<Vec<_>>(),"chat":(0..80).map(|_|json!({})).collect::<Vec<_>>()}]}));
    assert_eq!(
        oversized
            .store
            .edit("old", "body", None)
            .unwrap()
            .versions
            .len(),
        20
    );
    oversized.store.record("old", Turn::default()).unwrap();
    assert_eq!(oversized.store.note("old").unwrap().chat.len(), 60);
    let f = Fixture::new();
    let n = f.create();
    for i in 1..=25 {
        f.store.edit(&n.id, &i.to_string(), None).unwrap();
    }
    let n = f.store.note(&n.id).unwrap();
    assert_eq!(n.versions.len(), 20);
    assert_eq!(n.versions[0].before_body, "5");
}
#[test]
fn stale_page_conflict() {
    let f = Fixture::new();
    let n = f.create();
    let saved = f
        .store
        .update(&n.id, None, Some("AB"), Some(n.updated_at))
        .unwrap();
    f.store.append(&n.id, "C").unwrap();
    assert_eq!(
        f.store
            .update(&n.id, None, Some("lost"), Some(saved.updated_at))
            .err()
            .unwrap()
            .code,
        "conflict"
    );
    assert_eq!(f.store.note(&n.id).unwrap().body, "AB\n\nC");
}
#[test]
fn chat_quiet_bounded() {
    let f = Fixture::new();
    let n = f.create();
    for i in 0..70 {
        f.store
            .record(
                &n.id,
                Turn {
                    said: format!("q{i}"),
                    ..Default::default()
                },
            )
            .unwrap();
    }
    let kept = f.store.note(&n.id).unwrap();
    assert_eq!(kept.chat.len(), 60);
    assert_eq!(kept.chat[0].said, "q10");
    assert_eq!(kept.updated_at, n.updated_at);
}
#[test]
fn tolerant_decode_preserves_future() {
    let nullable=Note::decode(json!({"id":"nulls","chat":[{"said":null,"reply":null,"at":null}],"versions":[{"before_title":"Plan","after_title":null}]})).unwrap();
    assert_eq!(nullable.chat.len(), 1);
    assert_eq!(nullable.versions[0].after_title, "Plan");
    let v = json!({"id":"n","body":"Hello","kind":"whiteboard","created_at":1000,"meeting":{"transcript":[1]},"shared":{"with":["mert"]},"chat":[{"said":"hi"},{"said":5},"bad"],"versions":[{"before_body":"a","after_body":"Hello"},42],"color":"iris"});
    let n = Note::decode(v).unwrap();
    assert_eq!(n.updated_at, 1000);
    assert_eq!(n.shown_kind(), "note");
    assert_eq!(n.chat.len(), 1);
    assert_eq!(n.versions.len(), 1);
    assert!(n.can_undo());
    assert_eq!(serde_json::to_value(n).unwrap()["color"], "iris");
}
#[test]
fn future_file_fields_survive_save() {
    let f = Fixture::new();
    f.write(json!({"version":4,"notes":[{"id":"x","kind":"meeting","future":true}],"index":{}}));
    f.store.update("x", Some("Renamed"), None, None).unwrap();
    let key = f.key;
    let reopened = Store::new(f.store.file.clone(), Arc::new(move |_| Ok(Some(key))));
    let n = reopened.note("x").unwrap();
    assert_eq!(n.extra["future"], true);
    assert_eq!(n.title, "Renamed");
}
#[test]
fn previews_and_list_shape() {
    let f = Fixture::new();
    let old = f
        .store
        .create(
            Some("Older"),
            Some("## Plan\n\n- [x] **Write** the [spec](https://example.com)\n- `code`"),
            None,
        )
        .unwrap();
    f.store.create(Some("Newer"), None, Some("sayzen")).unwrap();
    f.store.update(&old.id, None, None, None).unwrap();
    let list = f.store.search("", 200).unwrap();
    let item = list[0].0.list_item();
    assert_eq!(item["title"], "Older");
    assert_eq!(item["preview"], "Plan Write the spec code");
    assert_eq!(item.as_object().unwrap().len(), 7);
    assert_eq!(item["shared"], Value::Null);
}
#[test]
fn accent_search_title_first() {
    let f = Fixture::new();
    f.store
        .create(
            Some("Weekly"),
            Some("Talk to the CAFÉ about groceries."),
            None,
        )
        .unwrap();
    f.store
        .create(Some("Groceries"), Some("Milk"), None)
        .unwrap();
    let found = f.store.search("cafe grocer", 20).unwrap();
    assert_eq!(found.len(), 1);
    assert!(found[0].1.contains("CAFÉ"));
    assert_eq!(
        f.store.search("groceries", 20).unwrap()[0].0.title,
        "Groceries"
    );
}
#[test]
fn input_validation() {
    let f = Fixture::new();
    assert!(f.store.create(Some(&"t".repeat(201)), None, None).is_err());
    assert!(f
        .store
        .create(None, Some(&"b".repeat(400001)), None)
        .is_err());
    assert!(f.store.create(None, None, Some("diary")).is_err());
    assert_eq!(
        f.store
            .create(Some("  Ideas \n for Q4 "), None, None)
            .unwrap()
            .title,
        "Ideas for Q4"
    );
    assert!(optional(&json!({"title":3}), "title").is_err());
    assert!(id(&json!({"id":5})).is_err());
}
#[test]
fn earlier_chat_last_eight() {
    let turns = (0..10)
        .map(|i| Turn {
            said: format!("q{i}"),
            reply: format!("a{i}"),
            failed: i == 9,
            ..Default::default()
        })
        .collect::<Vec<_>>();
    let text = chat::earlier(&turns);
    assert!(!text.contains("q1\n"));
    assert!(text.contains("User: q2\nSayzen: a2"));
    assert!(text.ends_with("User: q9\nSayzen: (failed)"));
}
#[test]
fn context_only_newest_message() {
    let turns = vec![Turn {
        said: "Summarise".into(),
        reply: "Done".into(),
        ..Default::default()
    }];
    let messages = chat::messages(&turns, "Note v2", "Shorter");
    assert_eq!(messages[0]["content"], "Summarise");
    assert_eq!(messages[2]["content"], "Note v2\n\nShorter");
}
#[test]
fn tools_policy_and_personal() {
    let catalog = crate::engine::tools::builtin::catalog();
    let notes = catalog
        .iter()
        .filter(|t| t.name.starts_with("notes_"))
        .collect::<Vec<_>>();
    assert_eq!(notes.len(), 5);
    for t in notes {
        assert_eq!(
            t.default_approval,
            if t.name == "notes_edit" {
                "ask"
            } else {
                "auto"
            }
        );
        assert_eq!(t.schema["type"], "object");
    }
    assert!(personal("mcp__sayzen__notes_edit"));
    assert!(personal("mcp__sayzen__notes_read"));
    assert!(!personal("mcp__sayzen__notes_create"));
}
fn engine() -> (Arc<Engine>, PathBuf) {
    let dir = std::env::temp_dir().join(format!("notes-engine-{}", uuid::Uuid::new_v4()));
    let e = Engine::new(Arc::new(FakePlatform::default()), dir.clone());
    (e, dir)
}
#[tokio::test]
async fn commands_surface_and_shapes() {
    let (e, dir) = engine();
    for cmd in [
        "notes_list",
        "notes_get",
        "notes_create",
        "notes_update",
        "notes_delete",
        "notes_ask",
        "notes_stop",
        "notes_undo",
        "dictation_toggle",
    ] {
        assert_eq!(
            e.invoke(cmd, json!({}), Surface::Toast)
                .await
                .err()
                .unwrap()
                .code,
            "forbidden"
        );
    }
    let n = e
        .invoke("notes_create", json!({"body":null}), Surface::Main)
        .await
        .unwrap();
    assert!(n["chat"].is_array());
    let id = n["id"].as_str().unwrap();
    let v = e
        .invoke(
            "notes_update",
            json!({"id":id,"body":"Ship it","base_updated_at":n["updated_at"]}),
            Surface::Main,
        )
        .await
        .unwrap();
    assert_eq!(v["body"], "Ship it");
    assert_eq!(
        e.invoke(
            "notes_update",
            json!({"id":id,"base_updated_at":"now"}),
            Surface::Main
        )
        .await
        .err()
        .unwrap()
        .code,
        "invalid"
    );
    assert_eq!(
        e.invoke("notes_ask", json!({"id":id,"text":"Hi"}), Surface::Main)
            .await
            .err()
            .unwrap()
            .kind,
        "provider"
    );
    e.invoke("notes_delete", json!({"id":id}), Surface::Main)
        .await
        .unwrap();
    assert_eq!(
        e.invoke("notes_get", json!({"id":id}), Surface::Main)
            .await
            .err()
            .unwrap()
            .code,
        "not_found"
    );
    let _ = std::fs::remove_dir_all(dir);
}
#[tokio::test]
async fn tools_create_search_append_edit() {
    let (e, dir) = engine();
    let n: Value = serde_json::from_str(
        &tool(
            &e,
            "notes_create",
            &json!({"title":"Groceries","body":"milk"}),
        )
        .unwrap(),
    )
    .unwrap();
    let id = n["id"].as_str().unwrap();
    assert_eq!(e.notes.note(id).unwrap().kind, "sayzen");
    tool(&e, "notes_append", &json!({"id":id,"text":"eggs"})).unwrap();
    assert_eq!(e.notes.note(id).unwrap().body, "milk\n\neggs");
    assert!(tool(&e, "notes_edit", &json!({"id":id})).is_err());
    tool(&e, "notes_edit", &json!({"id":id,"body":"done","title":""})).unwrap();
    assert_eq!(e.notes.note(id).unwrap().title, "Groceries");
    assert!(e.notes.note(id).unwrap().can_undo());
    assert!(tool(&e, "notes_search", &json!({"query":"done"}))
        .unwrap()
        .contains(id));
    let _ = std::fs::remove_dir_all(dir);
}
#[tokio::test]
async fn unattended_edit_refused() {
    let (e, dir) = engine();
    let n = e.notes.create(None, Some("A"), None).unwrap();
    let op = uuid::Uuid::new_v4();
    e.tools.unattended.lock().unwrap().insert(op);
    // A schedule may add to a note, as on the Mac; it may not replace one.
    assert!(e
        .tools
        .call(
            &e,
            "mcp__sayzen__notes_append",
            json!({"id":n.id,"text":"B"}),
            Some(op),
            None
        )
        .await
        .is_ok());
    assert!(e
        .tools
        .call(
            &e,
            "mcp__sayzen__notes_edit",
            json!({"id":n.id,"body":"gone"}),
            Some(op),
            None
        )
        .await
        .is_err());
    assert_eq!(e.notes.note(&n.id).unwrap().body, "A\n\nB", "appended, not replaced");
    assert!(e.tools.is_quiet_read_tool("mcp__sayzen__notes_read"));
    assert!(!e.tools.is_quiet_read_tool("mcp__sayzen__notes_append"));
    let _ = std::fs::remove_dir_all(dir);
}
struct NoteDriver {
    calls: Mutex<Vec<crate::engine::providers::client::ChatRequest>>,
}
impl crate::engine::assistant::ChatDriver for NoteDriver {
    fn stream(
        &self,
        request: crate::engine::providers::client::ChatRequest,
        execute: crate::engine::providers::client::ToolExecutor,
        events: crate::engine::assistant::Events,
    ) -> crate::engine::assistant::Run {
        let content = request.messages.last().unwrap()["content"]
            .as_str()
            .unwrap()
            .to_owned();
        let id = content
            .split("id ")
            .nth(1)
            .unwrap()
            .split(',')
            .next()
            .unwrap()
            .to_owned();
        self.calls.lock().unwrap().push(request);
        Box::pin(async move {
            let result = execute(
                "edit".into(),
                "mcp__sayzen__notes_edit".into(),
                json!({"id":id,"body":"Edited"}),
            )
            .await;
            assert!(!result.starts_with("Error:"), "{result}");
            events(crate::engine::providers::client::ChatEvent::Text(
                "Done".into(),
            ));
            Ok("Done".into())
        })
    }
}
#[tokio::test]
async fn live_chat_edits_without_approval_and_sends_fresh_context() {
    let (e, dir) = engine();
    let provider = e.assistant_model(false).0;
    e.credentials
        .write(
            &crate::engine::credentials::api_key_account(provider.id()),
            b"test-key",
        )
        .unwrap();
    let driver = Arc::new(NoteDriver {
        calls: Mutex::new(vec![]),
    });
    *e.assistant.chat.lock().unwrap() = driver.clone();
    let n = e
        .notes
        .create(Some("Plan"), Some("Original"), None)
        .unwrap();
    for said in ["Edit this", "Again"] {
        e.invoke("notes_ask", json!({"id":n.id,"text":said}), Surface::Main)
            .await
            .unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(3), async {
            while chat::payload(&e, &n.id).unwrap()["thinking"] == true {
                tokio::time::sleep(std::time::Duration::from_millis(5)).await;
            }
        })
        .await
        .unwrap();
    }
    {
        let calls = driver.calls.lock().unwrap();
        assert_eq!(calls.len(), 2);
        assert_eq!(calls[1].messages[0]["content"], "Edit this");
        assert!(calls[1].messages.last().unwrap()["content"]
            .as_str()
            .unwrap()
            .contains("<note>\nEdited\n</note>"));
    }
    let n = e.notes.note(&n.id).unwrap();
    assert_eq!(n.chat.len(), 2);
    assert!(n.chat.iter().all(|t| t.edited && !t.failed));
    assert!(!e.tools.has_pending_approval(uuid::Uuid::nil()));
    let _ = std::fs::remove_dir_all(dir);
}
#[tokio::test]
async fn direct_edit_respects_never() {
    let (e, dir) = engine();
    let provider = e.assistant_model(false).0;
    e.credentials
        .write(
            &crate::engine::credentials::api_key_account(provider.id()),
            b"test-key",
        )
        .unwrap();
    let n = e.notes.create(None, Some("Original"), None).unwrap();
    chat::ask(&e, &n.id, "Edit").unwrap();
    // Set Never while a live chat exists. Its executor rechecks settings on each call.
    e.invoke(
        "update_mcp_tool_approval_policy",
        json!({"serverId":"sayzen","toolName":"notes_edit","policy":"deny"}),
        Surface::Main,
    )
    .await
    .unwrap();
    let op = e
        .note_chats
        .state
        .lock()
        .unwrap()
        .get(&n.id)
        .unwrap()
        .operation;
    let result = chat::executor(&e, &n.id, op)(
        "edit".into(),
        "mcp__sayzen__notes_edit".into(),
        json!({"id":n.id,"body":"Gone"}),
    )
    .await;
    assert!(result.starts_with("Error:"));
    assert_eq!(e.notes.note(&n.id).unwrap().body, "Original");
    chat::stop(&e, &n.id).await;
    let _ = std::fs::remove_dir_all(dir);
}
#[tokio::test]
async fn stop_cancels_owned_tasks_and_keeps_their_circles() {
    let (e, dir) = engine();
    let provider = e.assistant_model(false).0;
    e.credentials
        .write(
            &crate::engine::credentials::api_key_account(provider.id()),
            b"test-key",
        )
        .unwrap();
    let n = e.notes.create(None, Some("A"), None).unwrap();
    chat::ask(&e, &n.id, "work").unwrap();
    let op = e
        .note_chats
        .state
        .lock()
        .unwrap()
        .get(&n.id)
        .unwrap()
        .operation;
    let result = chat::executor(&e, &n.id, op)(
        "task".into(),
        "mcp__sayzen__assistant_task".into(),
        json!({"op":"start","title":"Work","instruction":"Do work"}),
    )
    .await;
    assert!(!result.starts_with("Error:"));
    chat::stop(&e, &n.id).await;
    let p = chat::payload(&e, &n.id).unwrap();
    assert_eq!(p["thinking"], false);
    assert_eq!(p["tasks"].as_array().unwrap().len(), 1);
    assert_eq!(p["tasks"][0]["status"], "stopped");
    let _ = std::fs::remove_dir_all(dir);
}
#[tokio::test]
async fn streaming_and_task_updates_share_a_throttle() {
    let (platform, e, dir) = crate::engine::tests::engine();
    let n = e.notes.create(None, None, None).unwrap();
    for _ in 0..20 {
        chat::changed(&e, &n.id);
    }
    tokio::time::sleep(std::time::Duration::from_millis(160)).await;
    assert_eq!(
        platform
            .events
            .lock()
            .unwrap()
            .iter()
            .filter(|(_, event, _)| event == "notes-chat-changed")
            .count(),
        1
    );
    let _ = std::fs::remove_dir_all(dir);
}
#[test]
fn character_limits_count_composed_characters_like_swift() {
    let f = Fixture::new();
    let title = "e\u{301}".repeat(200);
    assert!(f.store.create(Some(&title), None, None).is_ok());
    assert!(f
        .store
        .create(Some(&(title + "e\u{301}")), None, None)
        .is_err());
}
#[tokio::test]
async fn the_list_holds_every_note() {
    let (e, dir) = engine();
    for index in 0..201 {
        e.notes.create(Some(&format!("Note {index}")), Some("text"), None).unwrap();
    }
    let all = e.invoke("notes_list", json!({}), Surface::Main).await.unwrap();
    assert_eq!(all.as_array().unwrap().len(), 201, "no query lists every note, as the Mac does");
    let found = e.invoke("notes_list", json!({"query": "text"}), Surface::Main).await.unwrap();
    assert_eq!(found.as_array().unwrap().len(), 200, "a search finds at most 200");
    let _ = std::fs::remove_dir_all(dir);
}
