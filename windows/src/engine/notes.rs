//! Notes contract: docs/NOTES.md. Uses History's AES key, whose master is protected by Windows DPAPI.
use super::{
    credentials::{open_bytes, seal_bytes, CredentialStore},
    error::{CommandError, CommandResult},
    Engine, Surface,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::{
    path::PathBuf,
    sync::{Arc, Mutex},
};
use unicode_normalization::{char::is_combining_mark, UnicodeNormalization};
use unicode_segmentation::UnicodeSegmentation;
pub mod chat;
#[cfg(test)]
mod tests;
const CONTEXT: &[u8] = b"sayzen-notes-v1";
pub fn error(code: &'static str, message: &str) -> CommandError {
    CommandError {
        message: message.into(),
        kind: "notes",
        code,
        retryable: false,
    }
}
fn unreadable() -> CommandError {
    error(
        "notes_unreadable",
        "Your notes couldn't be opened. The file was kept as it is.",
    )
}
fn unavailable() -> CommandError {
    error(
        "notes_unavailable",
        "Notes are unavailable: Sayzen couldn't get its saved key. Try again.",
    )
}
pub fn invalid(message: &str) -> CommandError {
    error("invalid", message)
}
#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Turn {
    pub said: String,
    pub reply: String,
    pub edited: bool,
    pub failed: bool,
    pub at: i64,
}
#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Version {
    pub before_title: String,
    pub before_body: String,
    pub after_title: String,
    pub after_body: String,
    pub at: i64,
}
#[derive(Clone, Serialize)]
pub struct Note {
    pub id: String,
    pub title: String,
    pub body: String,
    pub kind: String,
    pub created_at: i64,
    pub updated_at: i64,
    pub meeting: Value,
    pub shared: Value,
    pub chat: Vec<Turn>,
    pub versions: Vec<Version>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}
impl Note {
    pub fn decode(mut v: Value) -> Option<Self> {
        let id = v.get("id")?.as_str()?.to_owned();
        let m = v.as_object_mut()?;
        let mut string = |k: &str, default: &str| -> Option<String> {
            match m.remove(k) {
                None | Some(Value::Null) => Some(default.into()),
                Some(Value::String(s)) => Some(s),
                _ => None,
            }
        };
        let title = string("title", "")?;
        let body = string("body", "")?;
        let kind = string("kind", "note")?;
        let created_at = match m.remove("created_at") {
            None | Some(Value::Null) => 0,
            Some(v) => v.as_i64()?,
        };
        let updated_at = match m.remove("updated_at") {
            None | Some(Value::Null) => created_at,
            Some(v) => v.as_i64()?,
        };
        let meeting = m.remove("meeting").unwrap_or(Value::Null);
        let shared = m.remove("shared").unwrap_or(Value::Null);
        let chat = m
            .remove("chat")
            .and_then(|v| v.as_array().cloned())
            .unwrap_or_default()
            .into_iter()
            .filter_map(|mut v| {
                v.as_object_mut()?.retain(|_, v| !v.is_null());
                serde_json::from_value(v).ok()
            })
            .collect();
        let versions = m
            .remove("versions")
            .and_then(|v| v.as_array().cloned())
            .unwrap_or_default()
            .into_iter()
            .filter_map(|mut v| {
                v.as_object_mut()?.retain(|_, v| !v.is_null());
                if v.get("after_title").is_none() {
                    let title = v.get("before_title").cloned().unwrap_or(json!(""));
                    v.as_object_mut()?.insert("after_title".into(), title);
                }
                serde_json::from_value(v).ok()
            })
            .collect();
        m.remove("id");
        Some(Self {
            id,
            title,
            body,
            kind,
            created_at,
            updated_at,
            meeting,
            shared,
            chat,
            versions,
            extra: m.clone(),
        })
    }
    pub fn shown_kind(&self) -> &str {
        if ["note", "meeting", "sayzen"].contains(&self.kind.as_str()) {
            &self.kind
        } else {
            "note"
        }
    }
    pub fn can_undo(&self) -> bool {
        self.versions
            .last()
            .is_some_and(|v| v.after_title == self.title && v.after_body == self.body)
    }
    pub fn list_item(&self) -> Value {
        json!({"id":self.id,"title":self.title,"kind":self.shown_kind(),"created_at":self.created_at,"updated_at":self.updated_at,"shared":self.shared,"preview":plain(&self.body,160)})
    }
    pub fn payload(&self) -> Value {
        let mut v = self.list_item();
        v["body"] = self.body.clone().into();
        v["annotation"] = self.extra.get("annotation").cloned().unwrap_or(Value::Null);
        v["meeting"] = self.meeting.clone();
        v["shared"] = self.shared.clone();
        v["can_undo"] = self.can_undo().into();
        v
    }
}
pub fn meeting_text(record:&Value)->String {
    record["transcript"].as_array().map(|turns|turns.iter().filter_map(|t|Some(format!("{}: {}",if t["speaker"]=="you"{"You"}else{"Them"},t["text"].as_str()?))).collect::<Vec<_>>().join("\n")).unwrap_or_default()
}
pub fn plain(body: &str, limit: usize) -> String {
    let marker =
        regex::Regex::new(r"^(#{1,6}\s+|>\s*|[-*+]\s+\[[ xX]\]\s+|[-*+]\s+|\d+[.)]\s+)").unwrap();
    let links = regex::Regex::new(r"\[([^\]]*)\]\([^)]*\)").unwrap();
    let mut lines = vec![];
    let mut length = 0;
    for raw in body.lines() {
        let line = raw.trim();
        if line.starts_with("```") || line.chars().all(|c| "-*_=".contains(c)) {
            continue;
        }
        let line = marker.replace(line, "");
        let line = links
            .replace_all(&line, "$1")
            .replace(['*', '_', '`', '~'], "");
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        length += line.graphemes(true).count() + 1;
        lines.push(line.to_owned());
        if length >= limit {
            break;
        }
    }
    let text = lines.join(" ");
    if text.graphemes(true).count() > limit {
        format!(
            "{}…",
            text.graphemes(true).take(limit - 1).collect::<String>()
        )
    } else {
        text
    }
}
fn fold(s: &str) -> String {
    s.nfkd()
        .filter(|c| !is_combining_mark(*c))
        .flat_map(char::to_lowercase)
        .collect()
}
pub type KeySource = Arc<dyn Fn(bool) -> Result<Option<[u8; 32]>, CommandError> + Send + Sync>;
pub struct Store {
    file: PathBuf,
    key: KeySource,
    state: Mutex<Option<Result<Vec<Note>, CommandError>>>,
}
impl Store {
    pub fn new(file: PathBuf, key: KeySource) -> Self {
        Self {
            file,
            key,
            state: Mutex::new(None),
        }
    }
    pub fn live(file: PathBuf, credentials: Arc<CredentialStore>) -> Self {
        Self::new(
            file,
            Arc::new(move |create| credentials.history_key(create)),
        )
    }
    fn load(&self) -> Result<Vec<Note>, CommandError> {
        if !self.file.exists() {
            return Ok(vec![]);
        }
        let key = (self.key)(false)
            .map_err(|_| unavailable())?
            .ok_or_else(unreadable)?;
        let bytes = std::fs::read(&self.file).map_err(|_| unreadable())?;
        let bytes = open_bytes(&bytes, &key, CONTEXT).ok_or_else(unreadable)?;
        let v: Value = serde_json::from_slice(&bytes).map_err(|_| unreadable())?;
        if !v.is_object() {
            return Err(unreadable());
        }
        if v.get("version")
            .is_some_and(|v| !v.is_null() && v.as_i64().is_none())
        {
            return Err(unreadable());
        }
        match v.get("notes") {
            None | Some(Value::Null) => Ok(vec![]),
            Some(v) => v
                .as_array()
                .ok_or_else(unreadable)?
                .iter()
                .cloned()
                .map(|v| Note::decode(v).ok_or_else(unreadable))
                .collect(),
        }
    }
    fn access<T>(
        &self,
        f: impl FnOnce(&mut Vec<Note>) -> Result<(T, bool), CommandError>,
    ) -> Result<T, CommandError> {
        let mut state = self.state.lock().unwrap();
        if state.is_none() {
            let result = self.load();
            if result
                .as_ref()
                .err()
                .is_some_and(|e| e.code == "notes_unavailable")
            {
                return Err(unavailable());
            }
            *state = Some(result)
        }
        let notes = state.as_ref().unwrap().as_ref().map_err(Clone::clone)?;
        let mut next = notes.clone();
        let (result, save) = f(&mut next)?;
        if save {
            let key = (self.key)(true)
                .map_err(|_| unavailable())?
                .ok_or_else(unavailable)?;
            let bytes =
                serde_json::to_vec(&json!({"version":1,"notes":next})).map_err(|_| unreadable())?;
            let sealed = seal_bytes(&bytes, &key, CONTEXT).map_err(|_| unavailable())?;
            super::settings::write_atomic(&self.file, &sealed).map_err(|_| unavailable())?;
            *state = Some(Ok(next));
        }
        Ok(result)
    }
    pub fn note(&self, id: &str) -> Result<Note, CommandError> {
        self.access(|notes| {
            Ok((
                notes
                    .iter()
                    .find(|n| n.id == id)
                    .cloned()
                    .ok_or_else(|| error("not_found", "That note no longer exists."))?,
                false,
            ))
        })
    }
    /// Filter the whole store before limiting, including kinds older than the first search page.
    pub fn list_kind(&self, kind: Option<&str>, limit: usize) -> Result<Vec<Note>, CommandError> {
        self.access(|notes| {
            let mut found = notes.iter().filter(|n| kind.is_none_or(|k| n.shown_kind() == k)).cloned().collect::<Vec<_>>();
            found.sort_by_key(|n| std::cmp::Reverse(n.updated_at));
            found.truncate(limit);
            Ok((found, false))
        })
    }
    pub fn search(&self, query: &str, limit: usize) -> Result<Vec<(Note, String)>, CommandError> {
        self.access(|notes| {
            let words = fold(query)
                .split_whitespace()
                .map(str::to_owned)
                .collect::<Vec<_>>();
            let mut found = notes
                .iter()
                .filter(|n| {
                    words
                        .iter()
                        .all(|w| fold(&n.title).contains(w) || fold(&n.body).contains(w) || fold(&meeting_text(&n.meeting)).contains(w))
                })
                .cloned()
                .collect::<Vec<_>>();
            found.sort_by_key(|n| {
                (
                    !words.iter().all(|w| fold(&n.title).contains(w)),
                    std::cmp::Reverse(n.updated_at),
                )
            });
            Ok((
                found
                    .into_iter()
                    .take(limit)
                    .map(|n| {
                        let p = plain(&format!("{}\n{}",n.body,meeting_text(&n.meeting)), 4000);
                        let folded = fold(&p);
                        let offset = words
                            .iter()
                            .find_map(|w| {
                                folded.find(w).map(|i| folded[..i].graphemes(true).count())
                            })
                            .unwrap_or(0);
                        let start = offset.saturating_sub(80);
                        let snippet = format!(
                            "{}{}{}",
                            if start > 0 { "…" } else { "" },
                            p.graphemes(true).skip(start).take(200).collect::<String>(),
                            if start + 200 < p.graphemes(true).count() {
                                "…"
                            } else {
                                ""
                            }
                        );
                        (n, snippet)
                    })
                    .collect(),
                false,
            ))
        })
    }

    pub fn set_shared(&self,id:&str,link:Value)->Result<Note,CommandError>{
        self.change(id,|n|{if !link.is_null(){n.versions.clear();} n.shared=link;Ok(())},false)
    }
    pub fn apply_shared(&self,link:Value,title:&str,body:&str,kind:&str,meeting:Value)->Result<Note,CommandError>{
        let title=valid_title(&title.chars().take(200).collect::<String>())?;let body=valid_body(body)?;
        self.access(|notes|{
            if let Some(n)=notes.iter_mut().find(|n|n.shared.is_object() && ["id","account","deployment"].iter().all(|k|n.shared[*k]==link[*k])){
                let newer=link["version"].as_i64().unwrap_or(0)>=n.shared["version"].as_i64().unwrap_or(0);
                let details=link["revision"].as_i64().unwrap_or(0)>=n.shared["revision"].as_i64().unwrap_or(0);
                let mut next=link.clone();
                next["version"]=json!(link["version"].as_i64().unwrap_or(0).max(n.shared["version"].as_i64().unwrap_or(0)));
                next["revision"]=json!(link["revision"].as_i64().unwrap_or(0).max(n.shared["revision"].as_i64().unwrap_or(0)));
                next["linked_at"]=n.shared["linked_at"].clone();
                if n.title!=title || (newer && n.body!=body){n.updated_at=now().max(n.updated_at+1);}
                n.title=title;if newer{n.body=body;}
                if details && link["role"]!="owner" && !meeting.is_null() && n.kind=="meeting"{n.meeting=meeting;}
                n.shared=next;return Ok((n.clone(),true))
            }
            if notes.len()>=5000{return Err(error("limit","There are too many notes."))}
            let at=now();
            let n=Note{id:uuid::Uuid::new_v4().to_string(),title,body,kind:if ["note","sayzen","meeting"].contains(&kind){kind.into()}else{"note".into()},
                created_at:at,updated_at:at,shared:link.clone(),meeting:if kind=="meeting" && link["role"]!="owner"{meeting}else{Value::Null},chat:vec![],versions:vec![],extra:Map::new()};
            notes.push(n.clone());Ok((n,true))
        })
    }
    pub fn create(
        &self,
        title: Option<&str>,
        body: Option<&str>,
        kind: Option<&str>,
    ) -> Result<Note, CommandError> {
        self.access(|notes| {
            if notes.len() >= 5000 {
                return Err(error(
                    "limit",
                    "There are too many notes. Delete some first.",
                ));
            }
            let kind = kind.unwrap_or("note");
            if !["note", "meeting", "sayzen"].contains(&kind) {
                return Err(invalid("A note is a note, a meeting or one Sayzen took."));
            }
            let at = now();
            let n = Note {
                id: uuid::Uuid::new_v4().to_string(),
                title: valid_title(title.unwrap_or(""))?,
                body: valid_body(body.unwrap_or(""))?,
                kind: kind.into(),
                created_at: at,
                updated_at: at,
                meeting: Value::Null,
                shared: Value::Null,
                chat: vec![],
                versions: vec![],
                extra: Map::new(),
            };
            notes.push(n.clone());
            Ok((n, true))
        })
    }
    pub fn create_annotation(&self,title:&str,body:&str,annotation:Value)->Result<Note,CommandError>{
        self.access(|notes|{if notes.len()>=5000{return Err(error("limit","There are too many notes."))}let at=now();let mut extra=Map::new();extra.insert("annotation".into(),annotation);let n=Note{id:uuid::Uuid::new_v4().to_string(),title:valid_title(title)?,body:valid_body(body)?,kind:"note".into(),created_at:at,updated_at:at,meeting:Value::Null,shared:Value::Null,chat:vec![],versions:vec![],extra};notes.push(n.clone());Ok((n,true))})
    }
    /// Replace the temporary body, preserving words the person wrote during summarization.
    pub fn complete_meeting(&self, id: &str, placeholder: &str, body: &str, record: Value) -> Result<Note, CommandError> {
        self.change(id, |n| {
            if n.kind != "meeting" { return Err(invalid("That note isn't a meeting's.")); }
            n.meeting = record;
            let text = if n.body.trim() == placeholder.trim() || n.body.trim().is_empty() {
                body.to_owned()
            } else { format!("{}\n\n{}", n.body, body) };
            n.body = text.graphemes(true).take(400000).collect();
            Ok(())
        }, true)
    }
    pub fn create_meeting(&self, title:&str, body:&str, record:Value)->Result<Note,CommandError>{
        self.access(|notes| { if notes.len()>=5000{return Err(error("limit","There are too many notes."))}
            let at=now();let n=Note{id:uuid::Uuid::new_v4().to_string(), title:valid_title(title)?,body:valid_body(body)?,kind:"meeting".into(),created_at:at,updated_at:at,meeting:record,shared:Value::Null,chat:vec![],versions:vec![],extra:Map::new()};notes.push(n.clone());Ok((n,true)) })
    }
    pub fn change(
        &self,
        id: &str,
        f: impl FnOnce(&mut Note) -> Result<(), CommandError>,
        touch: bool,
    ) -> Result<Note, CommandError> {
        self.access(|notes| {
            let n = notes
                .iter_mut()
                .find(|n| n.id == id)
                .ok_or_else(|| error("not_found", "That note no longer exists."))?;
            let before = n.updated_at;
            f(n)?;
            if touch && n.updated_at == before {
                n.updated_at = now().max(before + 1)
            }
            Ok((n.clone(), true))
        })
    }
    pub fn update(
        &self,
        id: &str,
        title: Option<&str>,
        body: Option<&str>,
        base: Option<i64>,
    ) -> Result<Note, CommandError> {
        self.change(
            id,
            |n| {
                if base.is_some_and(|b| b != n.updated_at)
                    && n.versions.last().is_some_and(|v| v.at == n.updated_at)
                {
                    return Err(error(
                        "conflict",
                        "Sayzen changed this note while you were typing.",
                    ));
                }
                if let Some(t) = title {
                    n.title = valid_title(t)?
                }
                if let Some(b) = body {
                    n.body = valid_body(b)?
                }
                Ok(())
            },
            true,
        )
    }
    pub fn edit(&self, id: &str, body: &str, title: Option<&str>) -> Result<Note, CommandError> {
        self.change(
            id,
            |n| {
                let body = valid_body(body)?;
                let title = title
                    .map(valid_title)
                    .transpose()?
                    .filter(|s| !s.is_empty())
                    .unwrap_or(n.title.clone());
                let at = now().max(n.updated_at + 1);
                n.versions.push(Version {
                    before_title: n.title.clone(),
                    before_body: n.body.clone(),
                    after_title: title.clone(),
                    after_body: body.clone(),
                    at,
                });
                if n.versions.len() > 20 {
                    n.versions.drain(..n.versions.len() - 20);
                }
                n.title = title;
                n.body = body;
                n.updated_at = at;
                Ok(())
            },
            true,
        )
    }
    pub fn append(&self, id: &str, text: &str) -> Result<Note, CommandError> {
        let text = text.trim();
        if text.is_empty() {
            return Err(invalid("There's nothing to add."));
        }
        self.change(
            id,
            |n| {
                let old = n.body.trim_end();
                let body = valid_body(&if old.is_empty() {
                    text.into()
                } else {
                    format!("{old}\n\n{text}")
                })?;
                let at = now().max(n.updated_at + 1);
                n.versions.push(Version {
                    before_title: n.title.clone(),
                    before_body: n.body.clone(),
                    after_title: n.title.clone(),
                    after_body: body.clone(),
                    at,
                });
                if n.versions.len() > 20 {
                    n.versions.drain(..n.versions.len() - 20);
                }
                n.body = body;
                n.updated_at = at;
                Ok(())
            },
            true,
        )
    }
    pub fn undo(&self, id: &str) -> Result<Note, CommandError> {
        self.change(
            id,
            |n| {
                if !n.can_undo() {
                    return Err(invalid("There's no change of Sayzen's to undo."));
                }
                let v = n.versions.pop().unwrap();
                n.title = v.before_title;
                n.body = v.before_body;
                Ok(())
            },
            true,
        )
    }
    pub fn delete(&self, id: &str) -> CommandResult {
        let annotation=self.note(id).ok().and_then(|n|n.extra.get("annotation").and_then(|a|a["frames"].as_str()).map(str::to_owned));
        let audio = self.note(id).ok().and_then(|n|n.meeting["audio"]["file"].as_str().map(str::to_owned));
        let result = self.access(|notes| {
            if !notes.iter().any(|n| n.id == id) {
                return Err(error("not_found", "That note no longer exists."));
            }
            notes.retain(|n| n.id != id);
            Ok((Value::Null, true))
        });
        if result.is_ok() { if let Some(name)=audio.filter(|s| s.strip_suffix(".enc").is_some_and(|s|uuid::Uuid::parse_str(s).is_ok())) { if let Some(parent)=self.file.parent(){let _=std::fs::remove_file(parent.join("Meetings").join(name));} } }
        if result.is_ok(){if let Some(name)=annotation.filter(|f|super::annotate::valid_file(f)){if let Some(parent)=self.file.parent(){let _=std::fs::remove_file(parent.join("Annotations").join(name));}}}
        result
    }
    pub fn record(&self, id: &str, turn: Turn) -> Result<(), CommandError> {
        self.change(
            id,
            |n| {
                n.chat.push(turn);
                if n.chat.len() > 60 {
                    n.chat.drain(..n.chat.len() - 60);
                }
                Ok(())
            },
            false,
        )
        .map(|_| ())
    }
}
pub fn now() -> i64 {
    chrono::Utc::now().timestamp_millis()
}
pub(crate) fn valid_title(s: &str) -> Result<String, CommandError> {
    let s = s.split_whitespace().collect::<Vec<_>>().join(" ");
    if s.graphemes(true).count() > 200 {
        return Err(invalid("A title has at most 200 characters."));
    }
    Ok(s)
}
pub(crate) fn valid_body(s: &str) -> Result<String, CommandError> {
    if s.graphemes(true).count() > 400000 {
        return Err(invalid("A note holds at most 400000 characters."));
    }
    Ok(s.into())
}
pub fn optional<'a>(args: &'a Value, key: &str) -> Result<Option<&'a str>, CommandError> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s)),
        _ => Err(invalid(&format!("{key} must be text."))),
    }
}
pub fn id(args: &Value) -> Result<&str, CommandError> {
    optional(args, "id")?
        .filter(|s| !s.trim().is_empty() && s.graphemes(true).count() <= 100)
        .ok_or_else(|| invalid("Choose a note."))
}
pub fn notify(engine: &Engine, id: &str, source: &str) {
    engine.platform.emit(
        Some(Surface::Main),
        "notes-changed",
        json!({"id":id,"source":source}),
    );
}
pub async fn invoke(
    engine: &Arc<Engine>,
    name: &str,
    args: &Value,
    surface: Surface,
) -> Option<CommandResult> {
    if ![
        "notes_list",
        "notes_get",
        "notes_create",
        "notes_update",
        "notes_delete",
        "notes_ask",
        "notes_stop",
        "notes_undo",
        "dictation_toggle",
    ]
    .contains(&name)
    {
        return None;
    }
    if surface != Surface::Main {
        return Some(Err(CommandError::forbidden(
            "Notes are available only from the main window.",
        )));
    }
    Some(
        async {
            match name {
                "dictation_toggle" => {
                    super::recording::dictation_toggle(engine).await;
                    Ok(Value::Null)
                }
                "notes_ask" => {
                    let id = id(args)?;
                    chat::ask(engine, id, optional(args, "text")?.unwrap_or(""))?;
                    chat::payload(engine, id)
                }
                "notes_stop" => {
                    let id = id(args)?;
                    chat::stop(engine, id).await;
                    chat::payload(engine, id)
                }
                "notes_list" => {
                    let q = optional(args, "query")?.unwrap_or("");
                    if q.graphemes(true).count() > 500 {
                        return Err(invalid("That search is too long."));
                    }
                    // No query lists every note, as the Mac does; a search finds at most 200.
                    let limit = if q.trim().is_empty() { usize::MAX } else { 200 };
                    Ok(json!(engine
                        .notes
                        .search(q, limit)?
                        .iter()
                        .map(|(n, _)| n.list_item())
                        .collect::<Vec<_>>()))
                }
                "notes_get" => {
                    let id = id(args)?;
                    let mut v = engine.notes.note(id)?.payload();
                    v.as_object_mut()
                        .unwrap()
                        .extend(chat::payload(engine, id)?.as_object().unwrap().clone());
                    Ok(v)
                }
                "notes_create" => {
                    let n = engine.notes.create(
                        optional(args, "title")?,
                        optional(args, "body")?,
                        optional(args, "kind")?,
                    )?;
                    notify(engine, &n.id, "person");
                    let mut v = n.payload();
                    v.as_object_mut()
                        .unwrap()
                        .extend(chat::payload(engine, &n.id)?.as_object().unwrap().clone());
                    Ok(v)
                }
                "notes_delete" => {
                    let id = id(args)?;
                    engine.notes.delete(id)?;
                    chat::stop(engine, id).await;
                    chat::remove(engine, id);
                    notify(engine, id, "person");
                    Ok(Value::Null)
                }
                "notes_undo" => {
                    let id = id(args)?;
                    let mut v = engine.notes.undo(id)?.payload();
                    notify(engine, id, "person");
                    v.as_object_mut()
                        .unwrap()
                        .extend(chat::payload(engine, id)?.as_object().unwrap().clone());
                    Ok(v)
                }
                _ => {
                    let base = match args.get("base_updated_at") {
                        None | Some(Value::Null) => None,
                        Some(v) => Some(
                            v.as_i64()
                                .or_else(|| v.as_f64().map(|n| n as i64))
                                .ok_or_else(|| invalid("base_updated_at must be a number."))?,
                        ),
                    };
                    let id = id(args)?;
                    let n = engine.notes.update(
                        id,
                        optional(args, "title")?,
                        optional(args, "body")?,
                        base,
                    )?;
                    notify(engine, id, "person");
                    Ok(n.payload())
                }
            }
        }
        .await,
    )
}
pub fn personal(name: &str) -> bool {
    [
        "mcp__sayzen__notes_search",
        "mcp__sayzen__notes_read",
        "mcp__sayzen__notes_edit",
    ]
    .contains(&name)
}
pub fn tool(engine: &Engine, name: &str, args: &Value) -> Result<String, CommandError> {
    let s = &engine.notes;
    let text = |k: &str| args[k].as_str().unwrap_or("");
    let iso = |n: &Note| {
        chrono::DateTime::from_timestamp_millis(n.updated_at)
            .unwrap_or_default()
            .to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
    };
    let value = match name {
        "notes_search" => {
            json!({"notes":s.search(text("query"),20)?.iter().map(|(n,snippet)|json!({"id":n.id,"title":n.title,"kind":n.shown_kind(),"updated":iso(n),"snippet":snippet})).collect::<Vec<_>>()})
        }
        "notes_read" => {
            let n = s.note(id(args)?)?;
            let mut value = json!({"id":n.id,"title":n.title,"kind":n.shown_kind(),"body":n.body,"updated":iso(&n)});
            if n.meeting.is_object() {
                let offset = args["transcript_offset"].as_u64().unwrap_or(0) as usize;
                let (details, text, next) = meeting_page(&n.meeting, offset);
                value["meeting"] = details;
                value["transcript"] = text.into();
                value["transcript_offset"] = offset.into();
                if let Some(next) = next { value["transcript_next_offset"] = next.into(); }
            }
            value
        }
        "notes_create" => {
            if text("title").trim().is_empty() && text("body").is_empty() {
                return Err(invalid("A note needs a title or some text."));
            }
            let n = s.create(Some(text("title")), Some(text("body")), Some("sayzen"))?;
            notify(engine, &n.id, "sayzen");
            json!({"id":n.id,"title":n.title,"created":true})
        }
        _ => {
            let id = id(args)?;
            let n = if name == "notes_append" {
                s.append(id, text("text"))?
            } else {
                if !args["body"].is_string() {
                    return Err(invalid("Give the note's complete new text as body."));
                }
                s.edit(id, text("body"), args["title"].as_str())?
            };
            notify(engine, id, "sayzen");
            let mut v = json!({"id":n.id,"title":n.title,"undoable":true});
            v[if name == "notes_append" {
                "appended"
            } else {
                "edited"
            }] = true.into();
            v
        }
    };
    Ok(value.to_string())
}

/// Offset is a turn index, matching MeetingNoteAccess.page on macOS.
pub fn meeting_page(record: &Value, offset: usize) -> (Value, String, Option<usize>) {
    let mut details = record.clone();
    if let Some(object) = details.as_object_mut() { object.remove("transcript"); }
    let turns: Vec<super::meetings::model::Turn> = serde_json::from_value(record["transcript"].clone()).unwrap_or_default();
    let start = offset.min(turns.len());
    let mut end = start;
    let mut used = 0;
    while end < turns.len() {
        let size = turns[end].text.chars().count() + 40;
        if end > start && used + size > 60_000 { break; }
        used += size;
        end += 1;
    }
    (details, super::meetings::model::transcript(&turns[start..end]), (end < turns.len()).then_some(end))
}
