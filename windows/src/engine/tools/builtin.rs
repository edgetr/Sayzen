//! Sayzen's own tools (Sources/Sayzen/BuiltinTools.swift and MacActions.swift), with what each means on Windows.
//! Apple's Calendar, Reminders and Mail, AppleScript and Shortcuts are left out; Google's connections cover mail and
//! calendars. Clipboard tools retain only bounded process-local snapshots.

use super::config::{sorted, ToolOptions};
use crate::engine::process::{self, Launch};
use super::web::{self, Reader};
use crate::engine::error::CommandError;
use crate::engine::Engine;
use chrono::{TimeZone, Utc};
use reqwest::Url;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind { NotesSearch, NotesRead, NotesCreate, NotesAppend, NotesEdit, ClipboardHistory, AnalyzeImage, Utilities, Files, RunCommand, WebSearch, FetchUrl, DeepResearch, Youtube, SearchHistory, SearchDocs }

pub struct Builtin {
    pub server: &'static str,
    pub name: &'static str,
    pub title: &'static str,
    pub description: &'static str,
    pub schema: Value,
    /// Shown in Settings › Tools.
    pub listed: bool,
    /// The policy until the person picks one in Settings.
    pub default_approval: &'static str,
    pub kind: Kind,
}

impl Builtin {
    pub fn key(&self) -> String { format!("{}:{}", self.server, self.name) }
}

fn schema(properties: Value, required: &[&str]) -> Value { json!({"type": "object", "properties": properties, "required": required}) }

/// The tools, as the Mac registers them where Windows has the same thing.
pub fn catalog() -> Vec<Builtin> {
    let string = json!({"type": "string"});
    let tool = |server, name, title, description, schema, kind| Builtin { server, name, title, description, schema, listed: true, default_approval: "ask", kind };
    let mut tools = vec![
        tool("system", "clipboard_history", "Search clipboard history", "Find text, file URLs, and image previews copied earlier today since this app started. History is bounded and remains in memory.", schema(json!({"query":string}), &[]), Kind::ClipboardHistory),
        tool("sayzen", "analyze_image", "Analyze image", "Inspect the picture the user copied to the clipboard. Call it only when the request refers to something they copied. Ask a specific question. The picture stays available for follow-up questions in the same conversation.", schema(json!({"question":string}), &[]), Kind::AnalyzeImage),
        tool("system", "utilities", "Math and dates",
             "List or open installed apps, calculate arithmetic, or get the current date/time in requested IANA timezones. action: list_apps, open_app, calculate, date_time. Optional timezone or timezones selects zones such as Europe/Istanbul.",
             schema(json!({"action": string, "name": string, "expression": string, "timezone": string, "timezones": {"type": "array", "items": string}}), &["action"]), Kind::Utilities),
        tool("system", "find_read_open", "Files and apps",
             "Find files in an explicitly named folder, read a text file, or open a file/folder/URL. action: find, read, open. Supply a path, and query for find.",
             schema(json!({"action": string, "path": string, "query": string}), &["action", "path"]), Kind::Files),
        tool("sayzen", "search_history", "Search your history", "Search this app's saved local transcripts and answers.",
             schema(json!({"query": string}), &["query"]), Kind::SearchHistory),
        tool("web", "fetch_url", "Read a page",
             "Read a public webpage and return its readable text with source URL. Omit url to use the selected link or browser page captured when this command started.",
             schema(json!({"url": string}), &[]), Kind::FetchUrl),
        tool("system", "run_command", "Run a command",
             "Run a PowerShell command on this PC with the user's PATH. Use it for file work (find, move, rename, organize), git, scripts and command-line tools. folder sets the working directory; timeout_seconds defaults to 120. Returns exit_code, output and errors. Prefer one clear command; never use it to delete outside the folder the user named.",
             schema(json!({"command": string, "folder": string, "timeout_seconds": {"type": "number"}}), &["command"]), Kind::RunCommand),
        tool("web", "web_search", "Web search",
             "Search public web pages for a query and return result titles, snippets, URLs, and readable text from the top result pages.",
             schema(json!({"query": string}), &["query"]), Kind::WebSearch),
        tool("sayzen", "search_docs", "Search documentation", "Search Sayzen's public documentation and read the best-matching pages.",
             schema(json!({"query": string}), &["query"]), Kind::SearchDocs),
        tool("web", "deep_research", "Deep research",
             "Investigate a public-web question with several complementary searches and source pages. Results include original URLs.",
             schema(json!({"query": string}), &["query"]), Kind::DeepResearch),
        tool("web", "youtube_summary", "Summarize a YouTube video",
             "Read public YouTube video metadata and available caption tracks. Omit url to use the selected link or browser page captured when this command started. Returns a transcript when public captions can be retrieved; never claims to have heard unprovided audio.",
             schema(json!({"url": string}), &[]), Kind::Youtube),
    ];
    for (name,title,description,props,required,kind) in [
        ("notes_search","Search your notes","Search notes by title or text; empty query lists newest.",json!({"query":string}),vec!["query"],Kind::NotesSearch),
        ("notes_read","Read a note","Read a note in full Markdown by id from notes_search. Meeting details include a transcript page; while transcript_next_offset is present, call again with transcript_offset set to it.",json!({"id":string,"transcript_offset":{"type":"integer","minimum":0}}),vec!["id"],Kind::NotesRead),
        ("notes_create","Take a note","Create a note. title is short; body is Markdown.",json!({"title":string,"body":string}),vec!["title","body"],Kind::NotesCreate),
        ("notes_append","Add to a note","Append Markdown after a blank line; undoable. Find the note first.",json!({"id":string,"text":string}),vec!["id","text"],Kind::NotesAppend),
        ("notes_edit","Edit a note","Replace the whole Markdown body; keep everything not asked to change. Optional title; undoable.",json!({"id":string,"body":string,"title":string}),vec!["id","body"],Kind::NotesEdit),
    ] { let mut t=tool("sayzen",name,title,description,schema(props,&required),kind);t.default_approval=if kind==Kind::NotesEdit{"ask"}else{"auto"};tools.push(t); }
    tools.iter_mut().find(|t| t.kind == Kind::AnalyzeImage).unwrap().default_approval = "auto";
    tools
}

/// What Settings › AI lists as Sayzen's tools for API models, in the Mac's order; those Windows lacks are unavailable.
pub const INVENTORY: [(&str, &str, &str); 21] = [
    ("web", "web_search", "Web search"), ("web", "fetch_url", "Read a page"), ("web", "youtube_summary", "Summarize a YouTube video"),
    ("web", "deep_research", "Deep research"), ("system", "utilities", "Math and dates"), ("system", "find_read_open", "Files and apps"),
    ("system", "run_command", "Run a command"), ("system", "run_script", "Run a script"), ("system", "shortcuts", "Shortcuts"),
    ("system", "clipboard_history", "Search clipboard history"), ("system", "calendar", "Read your calendar"), ("system", "reminders", "Read your reminders"),
    ("system", "mail", "Read your mail"), ("sayzen", "analyze_image", "Analyze image"), ("sayzen", "search_history", "Search your history"),
    ("sayzen", "search_docs", "Search documentation"),
    ("sayzen","notes_search","Search your notes"),("sayzen","notes_read","Read a note"),("sayzen","notes_create","Take a note"),("sayzen","notes_append","Add to a note"),("sayzen","notes_edit","Edit a note"),
];

/// JSON with sorted keys, as the Mac's tools answer.
pub fn json_text(value: &Value) -> String { serde_json::to_string(&sorted(value)).unwrap_or_else(|_| "null".into()) }

fn failure(message: impl Into<String>) -> CommandError { CommandError::invalid(message) }

/// A page link the person gave: HTTP(S), with a host, no credentials, no spaces or control characters.
pub fn valid_url(text: &str) -> Option<Url> {
    if text.is_empty() || text.len() > 8192 || text.chars().any(|c| c.is_whitespace() || c.is_control()) { return None; }
    let url = Url::parse(text).ok()?;
    let ok = ["http", "https"].contains(&url.scheme()) && url.host_str().is_some_and(|h| !h.is_empty()) && url.username().is_empty() && url.password().is_none();
    ok.then_some(url)
}

/// fetch_url and youtube_summary: the page they will read, shown in the approval and the only one read after it.
/// Commands doesn't capture a selected link or browser page on Windows yet, so the model has to name it.
pub fn resolved_arguments(kind: Kind, arguments: &Value) -> Result<Value, CommandError> {
    if !matches!(kind, Kind::FetchUrl | Kind::Youtube) { return Ok(arguments.clone()); }
    let provided = arguments.get("url");
    if provided.is_some_and(|v| !v.is_string() && !v.is_null()) { return Err(failure("The page URL must be a string when provided.")); }
    let explicit = provided.and_then(Value::as_str).map(str::trim).filter(|t| !t.is_empty());
    let url = match explicit {
        Some(text) => valid_url(text).ok_or_else(|| failure("Use a valid HTTP(S) page URL without embedded credentials."))?,
        None => return Err(failure("Open a page in your browser, select a link, or provide its URL.")),
    };
    let mut resolved = arguments.clone();
    if !resolved.is_object() { resolved = json!({}); }
    resolved["url"] = url.to_string().into();
    Ok(resolved)
}

pub async fn run(engine: &Arc<Engine>, kind: Kind, arguments: Value, options: ToolOptions, reader: &Reader) -> Result<String, CommandError> {
    let text = |key: &str| arguments.get(key).and_then(Value::as_str).unwrap_or("").to_owned();
    if matches!(kind,Kind::NotesAppend|Kind::NotesEdit) && engine.notes.note(crate::engine::notes::id(&arguments)?).is_ok_and(|n|n.shared.is_object()) {
        return crate::engine::account::shared_edit(engine,if matches!(kind,Kind::NotesAppend){"notes_append"}else{"notes_edit"},&arguments).await;
    }
    match kind {
        Kind::NotesSearch | Kind::NotesRead | Kind::NotesCreate | Kind::NotesAppend | Kind::NotesEdit => crate::engine::notes::tool(engine,match kind {Kind::NotesSearch=>"notes_search",Kind::NotesRead=>"notes_read",Kind::NotesCreate=>"notes_create",Kind::NotesAppend=>"notes_append",_=>"notes_edit"},&arguments),
        Kind::ClipboardHistory => Ok(json_text(&engine.platform.clipboard_records(&text("query")))),
        Kind::AnalyzeImage => Err(failure("No picture is available for this command.")),
        Kind::Utilities => utilities(engine, &arguments).await,
        Kind::Files => files(engine, &arguments).await,
        Kind::RunCommand => run_command(engine, &arguments).await,
        Kind::WebSearch => web::search(&text("query"), true, options.search_pages as usize, options.page_characters as usize, reader).await,
        Kind::DeepResearch => {
            let query = text("query");
            let mut reports = Vec::new();
            for suffix in ["", " primary source", " evidence limitations"] {
                reports.push(web::search(&format!("{query}{suffix}"), true, options.search_pages as usize, options.page_characters as usize, reader).await?);
            }
            Ok(web::prefix(&reports.join("\n\n"), 60_000))
        }
        Kind::FetchUrl => {
            let url = text("url");
            let html = reader(url.clone()).await?;
            Ok(json_text(&json!({"url": url, "text": web::prefix(&web::text(&html), 40_000)})))
        }
        Kind::Youtube => youtube(&text("url"), reader).await,
        Kind::SearchHistory => Ok(json_text(&Value::Array(crate::engine::library::history::search_records(engine, &text("query"), 15)))),
        Kind::SearchDocs => web::docs::search(&text("query"), web::docs::SITE, reader).await,
    }
}

async fn youtube(value: &str, reader: &Reader) -> Result<String, CommandError> {
    let host = Url::parse(value).ok().and_then(|u| u.host_str().map(str::to_lowercase)).unwrap_or_default();
    if !["youtube.com", "www.youtube.com", "youtu.be", "m.youtube.com"].contains(&host.as_str()) { return Err(failure("Provide a public YouTube video URL.")); }
    let html = reader(value.to_owned()).await?;
    let pattern = regex::Regex::new(r#"(?s)"captionTracks"\s*:\s*(\[.*?\])"#).expect("valid pattern");
    let track = pattern.captures(&html).and_then(|c| serde_json::from_str::<Value>(&c[1]).ok())
        .and_then(|tracks| tracks.get(0).and_then(|t| t.get("baseUrl")).and_then(Value::as_str).map(str::to_owned));
    if let Some(path) = track.filter(|p| Url::parse(p).is_ok()) {
        let captions = reader(path).await?;
        return Ok(json_text(&json!({"url": value, "captions": web::prefix(&web::text(&captions), 50_000)})));
    }
    Ok(json_text(&json!({"url": value, "page_text": web::prefix(&web::text(&html), 15_000),
        "caption_status": "No public caption track was available; do not claim to have heard the video."})))
}

async fn utilities(engine: &Arc<Engine>, args: &Value) -> Result<String, CommandError> {
    match args.get("action").and_then(Value::as_str).unwrap_or("") {
        "list_apps" => {
            let platform = engine.platform.clone();
            let mut apps = tokio::task::spawn_blocking(move || platform.installed_apps()).await.unwrap_or_default();
            apps.sort_by_key(|a| a.name.to_lowercase());
            Ok(json_text(&Value::Array(apps.iter().map(|a| json!({"name": a.name, "exe": a.exe})).collect())))
        }
        "open_app" => {
            let name = args.get("name").and_then(Value::as_str).unwrap_or("").trim().to_owned();
            let platform = engine.platform.clone();
            let opened = tokio::task::spawn_blocking(move || {
                if name.is_empty() { return Err(failure("The requested application was not found.")); }
                let apps = platform.installed_apps();
                let app = apps.iter().find(|a| a.name.eq_ignore_ascii_case(&name) || a.exe.eq_ignore_ascii_case(&name)
                        || a.exe.strip_suffix(".exe").is_some_and(|stem| stem.eq_ignore_ascii_case(&name)))
                    .ok_or_else(|| failure("The requested application was not found."))?;
                platform.open_app(app)?;
                Ok(json!({"opened": app.name, "exe": app.exe}))
            }).await.map_err(|_| failure("The application could not be opened."))??;
            Ok(json_text(&opened))
        }
        "calculate" => {
            let expression = args.get("expression").and_then(Value::as_str).unwrap_or("");
            Ok(json_text(&json!({"expression": expression, "result": arithmetic(expression)?})))
        }
        "date_time" | "timezones" => {
            let mut requested: Vec<String> = args.get("timezones").and_then(Value::as_array).map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect()).unwrap_or_default();
            if let Some(zone) = args.get("timezone").and_then(Value::as_str) { requested.insert(0, zone.to_owned()); }
            Ok(json_text(&date_report(&requested, Utc::now())?))
        }
        _ => Err(failure("Unknown utilities action.")),
    }
}

/// Small arithmetic parser: + − × ÷, parentheses and unary signs; no evaluator of any other kind.
pub fn arithmetic(input: &str) -> Result<f64, CommandError> {
    if input.len() > 1_000 { return Err(failure("Arithmetic expressions must be at most 1,000 bytes.")); }
    struct Parser { chars: Vec<char>, index: usize, depth: usize }
    impl Parser {
        fn skip(&mut self) { while self.chars.get(self.index).is_some_and(|c| c.is_whitespace()) { self.index += 1; } }
        fn take(&mut self, c: char) -> bool { if self.chars.get(self.index) == Some(&c) { self.index += 1; true } else { false } }
        fn expression(&mut self) -> Result<f64, CommandError> {
            let mut value = self.term()?;
            loop { self.skip(); if self.take('+') { value += self.term()?; } else if self.take('-') { value -= self.term()?; } else { return Ok(value); } }
        }
        fn term(&mut self) -> Result<f64, CommandError> {
            let mut value = self.atom()?;
            loop {
                self.skip();
                if self.take('*') { value *= self.atom()?; }
                else if self.take('/') { let divisor = self.atom()?; if divisor == 0.0 { return Err(failure("Division by zero.")); } value /= divisor; }
                else { return Ok(value); }
            }
        }
        fn atom(&mut self) -> Result<f64, CommandError> {
            if self.depth >= 64 { return Err(failure("Arithmetic parentheses or unary operators are nested too deeply.")); }
            self.depth += 1;
            let result = self.atom_inner();
            self.depth -= 1;
            result
        }
        fn atom_inner(&mut self) -> Result<f64, CommandError> {
            self.skip();
            if self.take('-') { return Ok(-self.atom()?); }
            if self.take('+') { return self.atom(); }
            if self.take('(') {
                let value = self.expression()?;
                self.skip();
                if !self.take(')') { return Err(failure("Unclosed parenthesis.")); }
                return Ok(value);
            }
            let start = self.index;
            while self.chars.get(self.index).is_some_and(|c| c.is_ascii_digit() || *c == '.') { self.index += 1; }
            let digits: String = self.chars[start..self.index].iter().collect();
            digits.parse::<f64>().ok().filter(|_| start < self.index).ok_or_else(|| failure("Invalid arithmetic expression."))
        }
    }
    let mut parser = Parser { chars: input.chars().collect(), index: 0, depth: 0 };
    let result = parser.expression()?;
    parser.skip();
    if parser.index != parser.chars.len() || !result.is_finite() { return Err(failure("Invalid arithmetic expression.")); }
    Ok(result)
}

/// The time now in each requested IANA zone (the PC's own when none is named).
pub fn date_report(requested: &[String], now: chrono::DateTime<Utc>) -> Result<Value, CommandError> {
    if requested.len() > 10 { return Err(failure("Request at most ten timezones.")); }
    let names: Vec<String> = if requested.is_empty() { vec![iana_time_zone::get_timezone().unwrap_or_else(|_| "UTC".into())] } else { requested.to_vec() };
    let mut zones: Vec<chrono_tz::Tz> = Vec::new();
    for name in &names {
        let zone: chrono_tz::Tz = name.parse().map_err(|_| failure(format!("Unknown timezone: {name}. Use an IANA timezone such as Europe/Istanbul or America/New_York.")))?;
        if !zones.contains(&zone) { zones.push(zone); }
    }
    let reports: Vec<Value> = zones.iter().map(|zone| {
        let local = zone.from_utc_datetime(&now.naive_utc());
        let offset = chrono::Offset::fix(local.offset()).local_minus_utc();
        let stamp = if offset == 0 { local.format("%Y-%m-%dT%H:%M:%SZ").to_string() } else { local.format("%Y-%m-%dT%H:%M:%S%:z").to_string() };
        let abbreviation = chrono_tz::OffsetName::abbreviation(local.offset()).unwrap_or(zone.name()).to_owned();
        json!({"date_time": stamp, "timezone": zone.name(), "abbreviation": abbreviation, "utc_offset_seconds": offset})
    }).collect();
    let mut result = reports[0].clone();
    result["timezones"] = Value::Array(reports);
    result["unix_timestamp"] = json!(now.timestamp_millis() as f64 / 1000.0);
    Ok(result)
}

async fn files(engine: &Arc<Engine>, args: &Value) -> Result<String, CommandError> {
    let action = args.get("action").and_then(Value::as_str).unwrap_or("").to_owned();
    let raw = args.get("path").and_then(Value::as_str).unwrap_or("").trim().to_owned();
    if raw.is_empty() { return Err(failure("Provide a file or folder path.")); }
    if action == "open" {
        if let Some(url) = Url::parse(&raw).ok().filter(|u| ["http", "https"].contains(&u.scheme())) {
            engine.platform.open_url(url.as_str()).map_err(|_| failure("The selected item could not be opened."))?;
            return Ok(json_text(&json!({"opened": url.as_str()})));
        }
        let path = expand_home(&raw);
        // Opening is for documents and folders. A program, script or shortcut would run without the approval and
        // the job object `run_command` has, so it is refused here.
        if launches_program(&path) { return Err(failure("Sayzen opens documents and folders, not programs or scripts. Ask to run it as a command instead.")); }
        engine.platform.open_path(&path).map_err(|_| failure("The selected item could not be opened."))?;
        return Ok(json_text(&json!({"opened": path.to_string_lossy()})));
    }
    let query = args.get("query").and_then(Value::as_str).unwrap_or("").to_owned();
    let path = expand_home(&raw);
    tokio::task::spawn_blocking(move || file_result(&action, &path, &query)).await.map_err(|_| failure("The selected folder could not be read."))?
}

/// File types Windows runs, or hands to something that runs, when opened: programs, scripts, installers, shortcuts
/// and settings files. Windows ignores trailing dots and spaces in a name, and a colon past the drive letter names an
/// alternate data stream, so both count as programs too.
pub fn launches_program(path: &Path) -> bool {
    const RUNNABLE: &[&str] = &[
        "exe", "com", "bat", "cmd", "ps1", "psm1", "psd1", "ps1xml", "psc1", "vbs", "vbe", "js", "jse", "wsf", "wsh", "ws", "wsc",
        "msi", "msp", "mst", "msc", "msix", "msixbundle", "appx", "appxbundle", "appinstaller", "application", "appref-ms",
        "lnk", "url", "pif", "scr", "cpl", "hta", "reg", "inf", "jar", "gadget", "scf", "settingcontent-ms", "library-ms",
        "search-ms", "searchconnector-ms", "diagcab", "xbap", "ade", "adp", "mde", "mdb", "accde", "chm", "sct", "shb", "shs",
        "py", "pyw", "pl", "rb", "sh", "bash", "command", "app", "pkg", "dmg",
    ];
    let text = path.to_string_lossy();
    let after_drive = if text.len() >= 2 && text.as_bytes()[1] == b':' { &text[2..] } else { &text[..] };
    if after_drive.contains(':') { return true; }
    let name = path.file_name().map(|n| n.to_string_lossy().trim_end_matches(['.', ' ']).to_ascii_lowercase()).unwrap_or_default();
    name.rsplit_once('.').is_some_and(|(_, extension)| RUNNABLE.contains(&extension))
}

fn file_result(action: &str, path: &Path, query: &str) -> Result<String, CommandError> {
    match action {
        "read" => {
            let metadata = std::fs::metadata(path).map_err(|_| failure("Select a regular UTF-8 text file smaller than 1 MB."))?;
            if !metadata.is_file() { return Err(failure("Select a regular UTF-8 text file smaller than 1 MB.")); }
            if metadata.len() > 1_000_000 { return Err(failure("Select a UTF-8 text file smaller than 1 MB.")); }
            let data = std::fs::read(path).map_err(|_| failure("Select a regular UTF-8 text file smaller than 1 MB."))?;
            if data.len() > 1_000_000 { return Err(failure("Select a UTF-8 text file smaller than 1 MB.")); }
            let text = String::from_utf8(data).map_err(|_| failure("The selected file is not UTF-8 text."))?;
            Ok(json_text(&json!({"path": path.to_string_lossy(), "text": text})))
        }
        "find" => {
            if !path.is_dir() { return Err(failure("The selected folder could not be read.")); }
            let needle = query.to_lowercase();
            let (mut found, mut examined, mut pending) = (Vec::<String>::new(), 0usize, vec![path.to_path_buf()]);
            'walk: while let Some(folder) = pending.pop() {
                let Ok(entries) = std::fs::read_dir(&folder) else { continue };
                for entry in entries.flatten() {
                    let name = entry.file_name().to_string_lossy().into_owned();
                    if name.starts_with('.') { continue; }
                    examined += 1;
                    if name.to_lowercase().contains(&needle) { found.push(entry.path().to_string_lossy().into_owned()); }
                    if found.len() >= 50 || examined >= 20_000 { break 'walk; }
                    // Links and junctions aren't followed: they can loop or leave the folder.
                    if entry.file_type().is_ok_and(|t| t.is_dir()) { pending.push(entry.path()); }
                }
            }
            Ok(json_text(&json!({"files": found, "examined": examined, "bounded": examined >= 20_000 || found.len() >= 50})))
        }
        _ => Err(failure("Unknown file action.")),
    }
}

/// `run_command`: one PowerShell command, in its own job, with the user's PATH, a time limit and bounded output.
async fn run_command(engine: &Arc<Engine>, args: &Value) -> Result<String, CommandError> {
    let command = args.get("command").and_then(Value::as_str).unwrap_or("").trim().to_owned();
    if command.is_empty() { return Err(failure("Give the command to run.")); }
    if command.len() > 16_000 { return Err(failure("The command is too long.")); }
    let folder = match args.get("folder").and_then(Value::as_str).map(str::trim).filter(|f| !f.is_empty()) {
        Some(raw) => {
            let path = expand_home(raw);
            if !path.is_absolute() || !path.is_dir() { return Err(failure("That folder doesn't exist.")); }
            Some(path)
        }
        None => None,
    };
    let seconds = args.get("timeout_seconds").and_then(Value::as_f64).unwrap_or(120.0).clamp(1.0, 600.0);
    let shell = engine.platform.command_shell();
    let path = engine.platform.search_path();
    let mut arguments = shell.args.clone();
    arguments.push(format!("{}{}", shell.prefix, command));
    let launch = Launch { program: shell.program, arguments, directory: folder, environment: process::environment(process::inherited(), &[], &[], &path.joined()) };
    let child = engine.platform.spawn(&launch).map_err(|_| process::start_failed())?;
    let result = process::run(child, None, Duration::from_secs_f64(seconds), 64_000).await;
    let mut report = json!({"exit_code": result.status, "output": suffix(&result.output, 32_000)});
    if !result.errors.is_empty() { report["errors"] = suffix(&result.errors, 8_000).into(); }
    if result.timed_out { report["timed_out"] = true.into(); }
    Ok(json_text(&report))
}

/// The home folder: `USERPROFILE` on Windows, `HOME` elsewhere.
fn home() -> Option<PathBuf> {
    std::env::var_os("USERPROFILE").or_else(|| std::env::var_os("HOME")).map(PathBuf::from).filter(|p| !p.as_os_str().is_empty())
}

/// `~` and `~/…` as the home folder.
fn expand_home(value: &str) -> PathBuf {
    if value == "~" { return home().unwrap_or_else(|| PathBuf::from(value)); }
    if let Some(rest) = value.strip_prefix("~/").or_else(|| value.strip_prefix("~\\")) {
        if let Some(home) = home() { return home.join(rest); }
    }
    PathBuf::from(value)
}

fn suffix(text: &str, characters: usize) -> String {
    let count = text.chars().count();
    text.chars().skip(count.saturating_sub(characters)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn arithmetic_is_bounded_and_exact() {
        assert_eq!(arithmetic("2 + 3 * (4 - 1) / 2").unwrap(), 6.5);
        assert_eq!(arithmetic("-(-2) - +1").unwrap(), 1.0);
        assert!(arithmetic("1/0").is_err());
        assert!(arithmetic("2 ** 3").is_err());
        assert!(arithmetic("(1").is_err());
        assert!(arithmetic(&"(".repeat(70)).is_err());
        assert!(arithmetic("os.exit()").is_err());
    }

    #[test]
    fn date_reports_name_each_zone_once() {
        let now = Utc.with_ymd_and_hms(2026, 10, 31, 12, 0, 0).unwrap();
        let report = date_report(&["Europe/Istanbul".into(), "UTC".into(), "Europe/Istanbul".into()], now).unwrap();
        assert_eq!(report["date_time"], "2026-10-31T15:00:00+03:00");
        assert_eq!(report["utc_offset_seconds"], 10_800);
        assert_eq!(report["timezones"].as_array().unwrap().len(), 2);
        assert_eq!(report["timezones"][1]["date_time"], "2026-10-31T12:00:00Z");
        assert_eq!(report["unix_timestamp"], 1_793_448_000.0);
        assert!(date_report(&["Mars/Olympus".into()], now).is_err());
    }

    #[test]
    fn page_links_are_resolved_before_the_approval() {
        let resolved = resolved_arguments(Kind::FetchUrl, &json!({"url": " https://example.com/a "})).unwrap();
        assert_eq!(resolved["url"], "https://example.com/a");
        assert!(resolved_arguments(Kind::FetchUrl, &json!({"url": "https://u:p@example.com"})).is_err());
        assert!(resolved_arguments(Kind::FetchUrl, &json!({"url": 4})).is_err());
        assert!(resolved_arguments(Kind::Youtube, &json!({})).is_err());
        assert_eq!(resolved_arguments(Kind::WebSearch, &json!({"query": "x"})).unwrap(), json!({"query": "x"}));
    }
}

#[cfg(test)]
mod open_tests {
    use super::launches_program;
    use std::path::Path;

    #[test]
    fn programs_scripts_and_shortcuts_are_not_opened() {
        for path in ["C:\\Users\\a\\Downloads\\payload.cmd", "payload.EXE", "x.ps1", "Desktop\\Tool.lnk", "a.cmd.", "a.bat  ",
                     "notes.txt:hidden.exe", "\\\\server\\share\\setup.msi", "run.vbs"] {
            assert!(launches_program(Path::new(path)), "{path}");
        }
        for path in ["C:\\Users\\a\\report.pdf", "notes.txt", "C:\\Users\\a\\Documents", "photo.JPG", "C:\\x\\README"] {
            assert!(!launches_program(Path::new(path)), "{path}");
        }
    }
}
