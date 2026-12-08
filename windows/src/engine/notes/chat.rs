//! Each note's attended chat, driven by the same model driver and task orchestrator as Home.
use super::*;
use crate::engine::{
    assistant,
    providers::client::{ChatEvent, ToolExecutor},
};
use assistant::Events;
use std::collections::{HashMap, HashSet, VecDeque};
use uuid::Uuid;
#[derive(Default)]
pub struct Chats {
    pub(super) state: Mutex<HashMap<String, Chat>>,
    emits: Mutex<HashSet<String>>,
    owner: Mutex<std::sync::Weak<Engine>>,
}
pub(super) struct Chat {
    created: i64,
    pub(super) operation: Uuid,
    pending: Value,
    thinking: bool,
    error: Option<String>,
    handle: Option<tokio::task::AbortHandle>,
    queue: VecDeque<String>,
    turns: Vec<Turn>,
    earlier: String,
    tasks: Vec<Uuid>,
    edited: bool,
    /// Replies that used the person's own data, shown until Sayzen quits; the note keeps only a notice. Turn time → reply.
    shown: HashMap<i64, String>,
}
pub fn payload(engine: &Engine, id: &str) -> CommandResult {
    let note = engine.notes.note(id).ok();
    let state = engine.note_chats.state.lock().unwrap();
    let c = state.get(id);
    let mut turns = note
        .as_ref()
        .map(|n| n.chat.iter().rev().take(40).cloned().collect::<Vec<_>>())
        .unwrap_or_default();
    turns.reverse();
    let mut turns = turns
        .iter()
        .map(|t| {
            let mut turn = json!(t);
            if let Some(reply) = c.and_then(|c| c.shown.get(&t.at)) { turn["reply"] = json!(reply); }
            turn
        })
        .collect::<Vec<_>>();
    if let Some(c) = c.filter(|c| c.thinking) {
        turns.push(c.pending.clone())
    }
    Ok(
        json!({"id":id,"chat":turns,"thinking":c.is_some_and(|c|c.thinking),"error":c.and_then(|c|c.error.clone()),"tasks":c.map(|c|assistant::note_tasks(engine,&c.tasks)).unwrap_or_default(),"can_undo":note.is_some_and(|n|n.can_undo()),"has_key":assistant::has_key(engine),"approval_waiting":c.is_some_and(|c|engine.tools.has_pending_approval(c.operation))}),
    )
}
pub fn changed(engine: &Arc<Engine>, id: &str) {
    if !engine.note_chats.emits.lock().unwrap().insert(id.into()) {
        return;
    }
    let weak = Arc::downgrade(engine);
    let id = id.to_owned();
    tokio::spawn(async move {
        tokio::time::sleep(std::time::Duration::from_millis(120)).await;
        if let Some(e) = weak.upgrade() {
            e.note_chats.emits.lock().unwrap().remove(&id);
            if let Ok(p) = payload(&e, &id) {
                e.platform
                    .emit(Some(Surface::Main), "notes-chat-changed", p);
            }
            e.publish_island();
        }
    });
}
pub fn install(engine: &Arc<Engine>) {
    *engine.note_chats.owner.lock().unwrap() = Arc::downgrade(engine);
}
pub fn tasks_changed(engine: &Engine) {
    let ids = engine
        .note_chats
        .state
        .lock()
        .unwrap()
        .iter()
        .filter(|(_, c)| !c.tasks.is_empty())
        .map(|(id, _)| id.clone())
        .collect::<Vec<_>>();
    if let Some(e) = engine.note_chats.owner.lock().unwrap().upgrade() {
        for id in ids {
            changed(&e, &id);
        }
    }
}
pub fn awaits_approval(engine: &Engine) -> bool {
    engine
        .note_chats
        .state
        .lock()
        .unwrap()
        .values()
        .any(|c| engine.tools.has_pending_approval(c.operation))
}
pub fn earlier(turns: &[Turn]) -> String {
    if turns.is_empty() {
        return String::new();
    }
    format!(
        "Earlier in this note's chat (oldest first; already done, don't repeat it):\n{}",
        turns
            .iter()
            .skip(turns.len().saturating_sub(8))
            .map(|t| format!(
                "User: {}\nSayzen: {}",
                prefix(&t.said, 600),
                prefix(if t.failed { "(failed)" } else { &t.reply }, 600)
            ))
            .collect::<Vec<_>>()
            .join("\n")
    )
}
fn prefix(s: &str, n: usize) -> String {
    s.graphemes(true).take(n).collect()
}
pub fn ask(engine: &Arc<Engine>, id: &str, text: &str) -> Result<(), CommandError> {
    let text = text.trim();
    if text.is_empty() {
        return Err(invalid("Say what Sayzen should do."));
    }
    if text.graphemes(true).count() > 32000 {
        return Err(invalid("That message is too long."));
    }
    assistant::require_key(engine)?;
    let note = engine.notes.note(id)?;
    assistant::expire_personal_results(engine);
    {
        let mut state = engine.note_chats.state.lock().unwrap();
        if !state.contains_key(id) && state.len() >= 6 {
            if let Some(old) = state
                .iter()
                .filter(|(_, c)| !c.thinking)
                .min_by_key(|(_, c)| c.created)
                .map(|(id, _)| id.clone())
            {
                state.remove(&old);
            } else {
                return Err(error("limit", "Six notes are answering. Stop one first."));
            }
        }
        let c = state.entry(id.into()).or_insert_with(|| Chat {
            created: now(),
            operation: Uuid::new_v4(),
            pending: Value::Null,
            thinking: false,
            error: None,
            handle: None,
            queue: VecDeque::new(),
            turns: vec![],
            earlier: earlier(&note.chat),
            tasks: vec![],
            edited: false,
            shown: HashMap::new(),
        });
        c.queue.push_back(text.into());
    }
    pump(engine, id);
    changed(engine, id);
    Ok(())
}
pub async fn stop(engine: &Arc<Engine>, id: &str) {
    let stopped = {
        let mut state = engine.note_chats.state.lock().unwrap();
        state.get_mut(id).map(|c| {
            if let Some(h) = c.handle.take() {
                h.abort()
            }
            let op = c.operation;
            c.operation = Uuid::new_v4();
            c.thinking = false;
            c.queue.clear();
            (op, c.tasks.clone())
        })
    };
    if let Some((op, tasks)) = stopped {
        engine.tools.cancel_pending_approvals(op);
        for task in tasks {
            let _ = assistant::stop(engine, task).await;
        }
    }
    changed(engine, id);
}
pub fn remove(engine: &Engine, id: &str) {
    engine.note_chats.state.lock().unwrap().remove(id);
}
pub(super) fn executor(engine: &Arc<Engine>, id: &str, op: Uuid) -> ToolExecutor {
    let weak = Arc::downgrade(engine);
    let id = id.to_owned();
    Arc::new(move |call, name, input| {
        let weak = weak.clone();
        let id = id.clone();
        Box::pin(async move {
            let Some(e) = weak.upgrade() else {
                return "Error: The conversation ended.".into();
            };
            if !e
                .note_chats
                .state
                .lock()
                .unwrap()
                .get(&id)
                .is_some_and(|c| c.operation == op && c.thinking)
            {
                return "Error: The conversation ended.".into();
            }
            let mut input = input.as_object().cloned().unwrap_or_default();
            input.retain(|k, _| !k.starts_with('_'));
            let input = Value::Object(input);
            let tools = e.tool_definitions().await.unwrap_or_default();
            if name != "mcp__sayzen__assistant_task" && !tools.iter().any(|t| t["name"] == name) {
                return "Error: That tool is turned off in Settings.".into();
            }
            if !e
                .note_chats
                .state
                .lock()
                .unwrap()
                .get(&id)
                .is_some_and(|c| c.operation == op && c.thinking)
            {
                return "Error: The conversation ended.".into();
            }
            let direct = ["mcp__sayzen__notes_edit", "mcp__sayzen__notes_append"]
                .contains(&name.as_str())
                && input["id"] == id;
            let result = if direct {
                edit_note(&e, &id, &name, &input).await
            } else {
                Ok(assistant::executor(&e, op, None, false, false)(
                    call,
                    name.clone(),
                    input.clone(),
                )
                .await)
            };
            let result = result.unwrap_or_else(|e| format!("Error: {e}"));
            {
                let mut state = e.note_chats.state.lock().unwrap();
                if let Some(c) = state.get_mut(&id).filter(|c| c.operation == op) {
                    if ["mcp__sayzen__notes_edit", "mcp__sayzen__notes_append"]
                        .contains(&name.as_str())
                        && input["id"] == id
                        && !result.starts_with("Error:")
                    {
                        c.edited = true
                    }
                    if name == "mcp__sayzen__assistant_task" {
                        if let Some(task) = serde_json::from_str::<Value>(&result)
                            .ok()
                            .and_then(|v| v["id"].as_str().and_then(|s| Uuid::parse_str(s).ok()))
                        {
                            if !c.tasks.contains(&task) {
                                c.tasks.push(task);
                                if c.tasks.len() > 20 {
                                    c.tasks.remove(0);
                                }
                            }
                        }
                    }
                }
            }
            changed(&e, &id);
            result
        })
    })
}
pub fn messages(turns: &[Turn], context: &str, said: &str) -> Vec<Value> {
    let mut messages = vec![];
    for t in turns.iter().skip(turns.len().saturating_sub(20)) {
        messages.push(json!({"role":"user","content":t.said}));
        messages.push(json!({"role":"assistant","content":if t.failed{"(failed)"}else{&t.reply}}));
    }
    messages.push(json!({"role":"user","content":format!("{context}\n\n{said}")}));
    messages
}
fn pump(engine: &Arc<Engine>, id: &str) {
    let (said, op, turns, earlier) = {
        let mut state = engine.note_chats.state.lock().unwrap();
        let Some(c) = state.get_mut(id) else { return };
        if c.thinking {
            return;
        }
        let Some(said) = c.queue.pop_front() else {
            return;
        };
        c.operation = Uuid::new_v4();
        c.thinking = true;
        c.error = None;
        c.edited = false;
        c.pending = json!({"said":said,"reply":"","pending":true,"steps":[]});
        (said, c.operation, c.turns.clone(), c.earlier.clone())
    };
    let e = engine.clone();
    let id = id.to_owned();
    let task_id = id.clone();
    let handle = tokio::spawn(answer(e, id, said, op, turns, earlier)).abort_handle();
    let mut state = engine.note_chats.state.lock().unwrap();
    if let Some(c) = state
        .get_mut(&task_id)
        .filter(|c| c.operation == op && c.thinking)
    {
        c.handle = Some(handle)
    }
}

async fn answer(
    e: Arc<Engine>,
    id: String,
    said: String,
    op: Uuid,
    turns: Vec<Turn>,
    earlier: String,
) {
    let result=async {let n=e.notes.note(&id)?;let mut body=prefix(&n.body,120000);if body.graphemes(true).count()<n.body.graphemes(true).count(){body.push_str("\n\n(The note continues; read all of it with notes_read.)")}
 let mut context=format!("{}\n\nThe note open with the user: id {}, {}, titled {}. Its text (Markdown), as it is now:\n<note>\n{}\n</note>",earlier,n.id,n.shown_kind(),n.title,body);
 if n.shown_kind()=="meeting" { let (_,text,next)=super::meeting_page(&n.meeting,0); context+=&format!("\n\nThe meeting's transcript (\"You\" is the user, \"Them\" the others on the call):\n<transcript>\n{text}\n</transcript>"); if let Some(next)=next {context+=&format!("\n(The transcript continues: notes_read with transcript_offset {next}.)");} }
 let mut tools=e.tool_definitions().await?;tools.retain(|t|t["name"].as_str().is_some_and(|s|s.starts_with("mcp__sayzen__notes_")));tools.push(assistant::task_definition());
 let weak=Arc::downgrade(&e);let note=id.clone();let events:Events=Arc::new(move |event|{let Some(e)=weak.upgrade()else{return};{let mut state=e.note_chats.state.lock().unwrap();let Some(c)=state.get_mut(&note).filter(|c|c.operation==op)else{return};match event{ChatEvent::Text(fragment)=>c.pending["reply"]=format!("{}{}",c.pending["reply"].as_str().unwrap_or(""),fragment).into(),ChatEvent::Tool(card)=>{let steps=c.pending["steps"].as_array_mut().unwrap();let step=json!({"id":card.id,"name":card.name,"status":card.status,"arguments":card.input});if let Some(old)=steps.iter_mut().find(|v|v["id"]==card.id){*old=step}else{steps.push(step)}},_=>{}}}changed(&e,&note);});
 let agents=e.assistant.agents.lock().unwrap().clone();
 let agent_status=agents.status().await.unwrap_or_else(|_|"[]".into());
 assistant::run(&e,false,format!("You are Sayzen, the user's assistant on their Windows PC, working with them on one note. Keep replies short, never headings.\n{}\nThis note is the exception: read it already; answer from it or edit it directly using notes_edit (complete Markdown preserving everything not asked to change) or notes_append. Then briefly say what changed without repeating it. Other notes use notes_search, notes_read, notes_create. Work beyond the note goes to assistant_task with complete instructions, including the note id if results belong here. Coding: one assistant_task per task, naming the agent, project and full brief.",assistant::prompts::ROUTER),format!("Current time: {}\nTasks: {}\nCoding tasks: {}",chrono::Local::now(),assistant::digest(&e),agent_status),messages(&turns,&context,&said),tools,executor(&e,&id,op),events).await
 }.await;
    {
        let mut state = e.note_chats.state.lock().unwrap();
        let Some(c) = state.get_mut(&id).filter(|c| c.operation == op) else {
            return;
        };
        let now_turn = now();
        let (reply, failed) = match result {
            Ok(s) => (s, false),
            Err(err) => {
                c.error = Some(err.message);
                (String::new(), true)
            }
        };
        // A reply built on the person's own data read beyond this note (another note, a connection) is kept only as a
        // notice, so it never travels again with later turns (PersonalTools, the Mac's noteChatRecord).
        let read_beyond = c.pending["steps"].as_array().is_some_and(|steps| {
            steps.iter().any(|step| {
                let name = step["name"].as_str().unwrap_or("");
                let own = matches!(name, "mcp__sayzen__notes_read" | "mcp__sayzen__notes_edit")
                    && step["arguments"]["id"].as_str() == Some(id.as_str());
                step["status"] == "completed" && !own && crate::engine::recording::commands::personal(&e, name)
            })
        });
        let reply = if read_beyond && !reply.is_empty() {
            let notice = e.platform.menu_text("assistant_tasks.personal_result");
            c.shown.insert(now_turn, reply);
            notice
        } else { reply };
        let turn = Turn {
            said,
            reply,
            edited: c.edited,
            failed,
            at: now_turn,
        };
        if let Err(err) = e.notes.record(&id, turn.clone()) {
            c.error = Some(err.message)
        }
        c.turns.push(turn);
        c.thinking = false;
        c.handle = None;
    }
    changed(&e, &id);
    pump(&e, &id);
}

async fn edit_note(e:&Engine,id:&str,name:&str,input:&Value)->Result<String,String> {
    if e.notes.note(id).is_ok_and(|n|n.shared.is_object()) {
        crate::engine::account::shared_edit(e,name.trim_start_matches("mcp__sayzen__"),input).await.map_err(|e|e.message)
    } else { super::tool(e,name.trim_start_matches("mcp__sayzen__"),input).map_err(|e|e.message) }
}
#[cfg(test)]
mod audit_tests {
 use super::*;
 #[tokio::test] async fn shared_chat_cannot_bypass_account_and_write_locally() {
  let (_,e,dir)=crate::engine::tests::engine();
  let note=e.notes.create(Some("Shared"),Some("Original"),Some("note")).unwrap();
  e.notes.set_shared(&note.id,json!({"id":"shared","account":"other","role":"viewer"})).unwrap();
  let result=edit_note(&e,&note.id,"mcp__sayzen__notes_edit",&json!({"id":note.id,"body":"Changed"})).await;
  assert!(result.is_err());assert_eq!(e.notes.note(&note.id).unwrap().body,"Original");
  std::fs::remove_dir_all(dir).unwrap();
 }
}
