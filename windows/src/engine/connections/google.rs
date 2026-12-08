//! Gmail, Google Calendar and Google Drive through Google's own REST APIs with Sayzen's Google client
//! (Sources/Sayzen/GoogleConnections.swift). Each answers MCP's tools/list and tools/call in-process.

use super::oauth::{OAuthClient, OAuthServer};
use crate::engine::tools::rpc::TokenSource;
use crate::engine::tools::McpError;
use base64::Engine as _;
use chrono::{DateTime, Local, NaiveDate, NaiveDateTime, TimeZone};
use reqwest::Url;
use serde_json::{json, Value};
use std::time::Duration;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Service { Gmail, Calendar, Drive }

impl Service {
    /// Scopes asked for at sign-in; `openid` and `email` let Settings show which account is connected.
    pub fn scopes(self) -> Vec<String> {
        let own: &[&str] = match self {
            Service::Gmail => &["https://www.googleapis.com/auth/gmail.readonly", "https://www.googleapis.com/auth/gmail.compose"],
            Service::Calendar => &["https://www.googleapis.com/auth/calendar.readonly", "https://www.googleapis.com/auth/calendar.events"],
            Service::Drive => &["https://www.googleapis.com/auth/drive.readonly"],
        };
        own.iter().chain(&["openid", "email"]).map(|s| (*s).to_owned()).collect()
    }

    /// What Settings shows as the connection's address.
    pub fn address(self) -> &'static str {
        match self { Service::Gmail => "https://gmail.googleapis.com", Service::Calendar => "https://www.googleapis.com/calendar/v3", Service::Drive => "https://www.googleapis.com/drive/v3" }
    }

    /// MCP tool definitions, as tools/list returns them.
    pub fn tools(self) -> Vec<Value> {
        match self {
            Service::Gmail => vec![
                tool("search_mail", "Search Gmail", "Search the user's Gmail with Gmail search syntax (from:, to:, subject:, is:unread, newer_than:2d, label:, has:attachment). Returns one line per message: id, thread, date, sender, subject, snippet and whether it is unread. Read a message in full with read_mail.",
                     json!({"query": {"type": "string", "description": "Gmail search, e.g. \"is:unread newer_than:1d\". Empty lists the newest messages."},
                            "max": {"type": "integer", "minimum": 1, "maximum": 25, "description": "Messages to return, 1–25 (default 10)."}}), &[], true),
                tool("read_mail", "Read a Gmail message", "Read one Gmail message in full: its headers and text body.",
                     json!({"id": {"type": "string", "description": "The message id from search_mail."}}), &["id"], true),
                tool("create_draft", "Draft an email in Gmail", "Save a plain-text email as a draft in the user's Gmail. Nothing is sent: the user reviews and sends it from Gmail. To reply, pass the thread_id and the original message's Message-ID as in_reply_to.",
                     json!({"to": {"type": "string", "description": "Recipients, comma separated."}, "subject": {"type": "string"}, "body": {"type": "string", "description": "Plain text."},
                            "cc": {"type": "string", "description": "Copy recipients, comma separated."}, "thread_id": {"type": "string", "description": "The thread to add the draft to, for a reply."},
                            "in_reply_to": {"type": "string", "description": "The Message-ID header of the message being answered."}}), &["to", "subject", "body"], false),
            ],
            Service::Calendar => vec![
                tool("list_events", "Read Google Calendar", "List events from the user's Google calendars (every calendar they show) in a time range, soonest first: title, start, end, location, calendar, attendees, Meet link and id. Defaults to the next 24 hours.",
                     json!({"from": {"type": "string", "description": "Start of the range, ISO 8601 (default now)."}, "to": {"type": "string", "description": "End of the range, ISO 8601."},
                            "hours": {"type": "integer", "minimum": 1, "maximum": 744, "description": "Length of the range when `to` is not given (default 24, at most 744)."},
                            "query": {"type": "string", "description": "Only events matching these words."}}), &[], true),
                tool("create_event", "Add a Google Calendar event", "Add an event to the user's Google Calendar. Use ISO 8601 date-times for a timed event, or YYYY-MM-DD dates for an all-day one (the end date is exclusive).",
                     json!({"title": {"type": "string"}, "start": {"type": "string", "description": "ISO 8601 date-time, or YYYY-MM-DD for all day."}, "end": {"type": "string", "description": "ISO 8601 date-time, or YYYY-MM-DD for all day."},
                            "description": {"type": "string"}, "location": {"type": "string"}, "attendees": {"type": "array", "items": {"type": "string"}, "description": "Guests' email addresses; Google invites them."},
                            "calendar_id": {"type": "string", "description": "The calendar to add it to (default \"primary\")."}}), &["title", "start", "end"], false),
            ],
            Service::Drive => vec![
                tool("search_files", "Search Google Drive", "Search the user's Google Drive by words in a file's name or content. Returns one line per file: id, name, type, when it changed, owner and link. Read one with read_file.",
                     json!({"query": {"type": "string", "description": "Words to look for."}, "max": {"type": "integer", "minimum": 1, "maximum": 25, "description": "Files to return, 1–25 (default 10)."}}), &["query"], true),
                tool("read_file", "Read a Google Drive file", "Read a file from Google Drive as text: Docs and Slides as plain text, Sheets as CSV, and plain text files as they are. Other files return their details only.",
                     json!({"id": {"type": "string", "description": "The file id from search_files."}}), &["id"], true),
            ],
        }
    }
}

fn tool(name: &str, title: &str, description: &str, properties: Value, required: &[&str], read_only: bool) -> Value {
    json!({"name": name, "title": title, "description": description,
           "inputSchema": {"type": "object", "properties": properties, "required": required, "additionalProperties": false},
           "annotations": {"readOnlyHint": read_only, "destructiveHint": false, "openWorldHint": true}})
}

pub fn server() -> OAuthServer {
    OAuthServer { authorization_endpoint: "https://accounts.google.com/o/oauth2/v2/auth".into(), token_endpoint: "https://oauth2.googleapis.com/token".into(),
                  registration_endpoint: None, revocation_endpoint: Some("https://oauth2.googleapis.com/revoke".into()), scopes: vec![] }
}

/// Sayzen's Google client: `SAYZEN_GOOGLE_CLIENT_ID` and `SAYZEN_GOOGLE_CLIENT_SECRET`, or the JSON Google's console
/// downloads at `%APPDATA%\sayzen\google-oauth.json` (`SAYZEN_GOOGLE_OAUTH_FILE` elsewhere), overriding the build-time client.
/// Cargo embeds the two values when supplied to the build. Google documents a desktop client's secret as not confidential; it stays out of the repository all
/// the same.
pub fn client() -> Option<OAuthClient> {
    let variable = |name: &str| std::env::var(name).ok().filter(|v| !v.is_empty());
    let (id, secret) = match variable("SAYZEN_GOOGLE_CLIENT_ID") {
        Some(id) => (Some(id), variable("SAYZEN_GOOGLE_CLIENT_SECRET")),
        None => {
            let file = variable("SAYZEN_GOOGLE_OAUTH_FILE").map(std::path::PathBuf::from)
                .or_else(|| std::env::var_os("APPDATA").map(|d| std::path::PathBuf::from(d).join("sayzen").join("google-oauth.json")));
            file.and_then(|p| std::fs::read(p).ok()).and_then(|b|client_from_json(&b)).unwrap_or_else(|| (
                option_env!("SAYZEN_GOOGLE_CLIENT_ID").map(str::to_owned),
                option_env!("SAYZEN_GOOGLE_CLIENT_SECRET").map(str::to_owned)))
        }
    };
    let id = id.filter(|i| !i.is_empty())?;
    let secret = secret.filter(|s| !s.is_empty());
    let method = if secret.is_some() { "client_secret_post" } else { "none" };
    Some(OAuthClient { id, secret, auth_method: method.into() })
}

/// `client_id` and `client_secret` from Google's file, under `installed` or at the top.
pub fn client_from_json(data: &[u8]) -> Option<(Option<String>, Option<String>)> {
    let value: Value = serde_json::from_slice(data).ok()?;
    let fields = value.get("installed").unwrap_or(&value);
    let text = |key: &str| fields.get(key).and_then(Value::as_str).map(str::to_owned);
    Some((text("client_id"), text("client_secret")))
}

/// The account's address from the ID token Google's token endpoint returned (straight over TLS, so not re-verified).
pub fn account_email(token: &str) -> Option<String> {
    let payload = token.split('.').nth(1)?;
    let data = base64_url_decode(payload)?;
    let claims: Value = serde_json::from_slice(&data).ok()?;
    claims.get("email").and_then(Value::as_str).filter(|e| !e.is_empty()).map(str::to_owned)
}

pub fn base64_url_decode(text: &str) -> Option<Vec<u8>> {
    let clean: String = text.chars().filter(|c| !c.is_whitespace()).collect::<String>().trim_end_matches('=').to_owned();
    base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(clean).ok()
}

/// A tool-level failure: told to the model as an `isError` result.
struct Failure(String);

impl From<McpError> for Failure { fn from(error: McpError) -> Self { Failure(error.message()) } }

enum Outcome { Text(String), Failed(Failure), Stop(McpError) }

pub struct Api {
    pub service: Service,
    pub token: TokenSource,
    client: reqwest::Client,
}

fn envelope(text: &str, error: bool) -> Value {
    let mut value = json!({"content": [{"type": "text", "text": text}]});
    if error { value["isError"] = true.into(); }
    value
}

impl Api {
    pub fn new(service: Service, token: TokenSource) -> Self {
        let client = reqwest::Client::builder().timeout(Duration::from_secs(30)).redirect(reqwest::redirect::Policy::none())
            .build().expect("fixed client settings");
        Self { service, token, client }
    }

    /// An MCP tools/call result envelope. A tool-level failure (bad arguments, Google refusing the request) comes
    /// back as `isError`; only a lost sign-in or a cancellation is an error.
    pub async fn call(&self, name: &str, arguments: &Value) -> Result<Value, McpError> {
        match self.run(name, arguments).await {
            Outcome::Text(text) => Ok(envelope(&text, false)),
            Outcome::Failed(Failure(message)) => Ok(envelope(&message, true)),
            Outcome::Stop(error) => Err(error),
        }
    }

    async fn run(&self, name: &str, arguments: &Value) -> Outcome {
        let result = match (self.service, name) {
            (Service::Gmail, "search_mail") => self.search_mail(arguments).await,
            (Service::Gmail, "read_mail") => self.read_mail(arguments).await,
            (Service::Gmail, "create_draft") => self.create_draft(arguments).await,
            (Service::Calendar, "list_events") => self.list_events(arguments).await,
            (Service::Calendar, "create_event") => self.create_event(arguments).await,
            (Service::Drive, "search_files") => self.search_files(arguments).await,
            (Service::Drive, "read_file") => self.read_file(arguments).await,
            _ => Err(Step::Fail(Failure(format!("There is no tool {name} in this Google connection.")))),
        };
        match result { Ok(text) => Outcome::Text(text), Err(Step::Fail(failure)) => Outcome::Failed(failure), Err(Step::Stop(error)) => Outcome::Stop(error) }
    }

    // Gmail.

    async fn search_mail(&self, args: &Value) -> Result<String, Step> {
        let query = string(args, "query")?.unwrap_or_default();
        let max = integer(args, "max", 1, 25)?.unwrap_or(10);
        let mut items = vec![("maxResults".to_owned(), max.to_string())];
        if !query.is_empty() { items.push(("q".into(), query.clone())); }
        let list = self.json(&url(&format!("{GMAIL}/messages"), &items)?, "GET", None).await?;
        let ids: Vec<String> = list.get("messages").and_then(Value::as_array).into_iter().flatten().filter_map(|m| m.get("id").and_then(Value::as_str)).map(str::to_owned).collect();
        if ids.is_empty() { return Ok(if query.is_empty() { "No messages.".into() } else { format!("No messages match \"{query}\".") }); }
        let mut lines = vec![if query.is_empty() { format!("{} newest messages:", ids.len()) } else { format!("{} messages for \"{query}\":", ids.len()) }];
        let messages = crate::engine::async_work::try_map_ordered(ids, 4, |id| async move {
            let mut query = vec![("format".to_owned(), "metadata".to_owned())];
            for header in ["From", "To", "Subject", "Date"] { query.push(("metadataHeaders".into(), header.into())); }
            let message = self.json(&url(&format!("{GMAIL}/messages/{}", segment(&id)?), &query)?, "GET", None).await?;
            let header = headers(message.get("payload"));
            let unread = labels(&message).contains(&"UNREAD");
            let mut line = format!("- id: {id}; thread: {}", message.get("threadId").and_then(Value::as_str).unwrap_or(""));
            if let Some(date) = header.get("date") { line += &format!("; date: {date}"); }
            let subject = header.get("subject").map(|s| if s.is_empty() { "(none)".to_owned() } else { s.clone() }).unwrap_or_else(|| "(none)".into());
            line += &format!("; from: {}; subject: {subject}", header.get("from").map(String::as_str).unwrap_or("unknown"));
            if unread { line += "; unread"; }
            let snippet = entities(message.get("snippet").and_then(Value::as_str).unwrap_or(""));
            if !snippet.is_empty() { line += &format!("; snippet: {snippet}"); }
            Ok::<_, Step>(line)
        }).await?;
        lines.extend(messages);
        Ok(lines.join("\n"))
    }

    async fn read_mail(&self, args: &Value) -> Result<String, Step> {
        let id = required(args, "id")?;
        let path = format!("{GMAIL}/messages/{}", segment(&id)?);
        let message = self.json(&url(&path, &[("format".into(), "full".into())])?, "GET", None).await?;
        let payload = message.get("payload");
        let header = headers(payload);
        let mut body = self.body_text(&path, payload, "text/plain").await?.unwrap_or_default();
        if body.is_empty() { if let Some(html) = self.body_text(&path, payload, "text/html").await? { body = strip_html(&html); } }
        if body.is_empty() {
            body = entities(message.get("snippet").and_then(Value::as_str).unwrap_or(""));
            if !body.is_empty() { body += "\n[Only the start of this message could be read.]"; }
        }
        if body.chars().count() > 20_000 { body = body.chars().take(20_000).collect::<String>() + "\n[The rest of the message is cut off.]"; }
        let mut lines = vec![format!("id: {id}"), format!("thread: {}", message.get("threadId").and_then(Value::as_str).unwrap_or(""))];
        for (key, label) in [("from", "From"), ("to", "To"), ("cc", "Cc"), ("date", "Date"), ("subject", "Subject"), ("message-id", "Message-ID")] {
            if let Some(value) = header.get(key).filter(|v| !v.is_empty()) { lines.push(format!("{label}: {value}")); }
        }
        if labels(&message).contains(&"UNREAD") { lines.push("Unread".into()); }
        lines.push(String::new());
        lines.push(body);
        Ok(lines.join("\n"))
    }

    /// A body of this type, inline or as the attachment Gmail keeps a long one in (fetched up to 2 MB).
    async fn body_text(&self, path: &str, payload: Option<&Value>, mime: &str) -> Result<Option<String>, Step> {
        match part(payload, mime) {
            Some(Body::Inline(data, charset)) => Ok(base64_url_decode(&data).map(|bytes| decode(&bytes, charset.as_deref()))),
            Some(Body::Attachment(id, size, charset)) => {
                if size > 2_000_000 { return Ok(None); }
                let fetched = self.json(&url(&format!("{path}/attachments/{}", segment(&id)?), &[])?, "GET", None).await?;
                Ok(fetched.get("data").and_then(Value::as_str).and_then(base64_url_decode).map(|bytes| decode(&bytes, charset.as_deref())))
            }
            None => Ok(None),
        }
    }

    async fn create_draft(&self, args: &Value) -> Result<String, Step> {
        let to = required(args, "to")?;
        let subject = string(args, "subject")?.unwrap_or_default();
        let body = string(args, "body")?.unwrap_or_default();
        let (cc, thread, reply_to) = (string(args, "cc")?, string(args, "thread_id")?, string(args, "in_reply_to")?);
        for value in [&to, &subject, cc.as_ref().unwrap_or(&String::new()), reply_to.as_ref().unwrap_or(&String::new())] {
            if value.contains(['\n', '\r']) { return Err(fail("Recipients, subject and in_reply_to must be on one line.")); }
        }
        let mut lines = vec![format!("To: {to}")];
        if let Some(cc) = cc.as_ref().filter(|c| !c.is_empty()) { lines.push(format!("Cc: {cc}")); }
        lines.push(format!("Subject: {}", header_word(&subject)));
        if let Some(reply) = reply_to.as_ref().filter(|r| !r.is_empty()) { lines.push(format!("In-Reply-To: {reply}")); lines.push(format!("References: {reply}")); }
        lines.extend(["MIME-Version: 1.0".into(), "Content-Type: text/plain; charset=\"UTF-8\"".into(), "Content-Transfer-Encoding: base64".into(), String::new()]);
        let crlf = body.replace("\r\n", "\n").replace('\n', "\r\n");
        let encoded = base64::engine::general_purpose::STANDARD.encode(crlf.as_bytes());
        let wrapped: Vec<String> = encoded.as_bytes().chunks(76).map(|c| String::from_utf8_lossy(c).into_owned()).collect();
        let raw = format!("{}\r\n{}", lines.join("\r\n"), wrapped.join("\r\n"));
        let mut message = json!({"raw": base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(raw.as_bytes())});
        if let Some(thread) = thread.filter(|t| !t.is_empty()) { message["threadId"] = thread.into(); }
        let draft = self.json(&url(&format!("{GMAIL}/drafts"), &[])?, "POST", Some(json!({"message": message}))).await?;
        Ok(format!("Draft saved in Gmail (draft id {}) to {to}, subject \"{subject}\". Nothing was sent: it waits in Gmail's Drafts.",
            draft.get("id").and_then(Value::as_str).unwrap_or("unknown")))
    }

    // Calendar.

    async fn list_events(&self, args: &Value) -> Result<String, Step> {
        let from = match string(args, "from")? { Some(text) => date(&text, "from")?, None => Local::now() };
        let hours = integer(args, "hours", 1, 744)?.unwrap_or(24);
        let to = match string(args, "to")? { Some(text) => date(&text, "to")?, None => from + chrono::Duration::hours(hours) };
        if to <= from { return Err(fail("`to` must be after `from`.")); }
        if (to - from).num_seconds() > 744 * 3600 { return Err(fail("Ask for at most 31 days at a time.")); }
        let query = string(args, "query")?.unwrap_or_default();

        // Every calendar the person shows, across the list's pages.
        let (mut listed, mut token) = (Vec::<Value>::new(), None::<String>);
        loop {
            let mut items = vec![("minAccessRole".to_owned(), "reader".to_owned()), ("maxResults".into(), "250".into())];
            if let Some(token) = &token { items.push(("pageToken".into(), token.clone())); }
            let list = self.json(&url(&format!("{CALENDAR}/users/me/calendarList"), &items)?, "GET", None).await?;
            listed.extend(list.get("items").and_then(Value::as_array).cloned().unwrap_or_default());
            token = list.get("nextPageToken").and_then(Value::as_str).map(str::to_owned);
            if token.is_none() || listed.len() >= 1000 { break; }
        }
        let mut calendars: Vec<(String, String)> = listed.iter()
            .filter(|c| c.get("selected").and_then(Value::as_bool) == Some(true) || c.get("primary").and_then(Value::as_bool) == Some(true))
            .filter_map(|c| {
                let id = c.get("id").and_then(Value::as_str)?.to_owned();
                let name = c.get("summaryOverride").or_else(|| c.get("summary")).and_then(Value::as_str).unwrap_or(&id).to_owned();
                Some((id, name))
            }).collect();
        if calendars.is_empty() { calendars.push(("primary".into(), "Calendar".into())); }
        const LIMIT: usize = 30;
        let skipped: Vec<String> = calendars.iter().skip(LIMIT).map(|c| c.1.clone()).collect();
        calendars.truncate(LIMIT);

        let mut base = vec![("timeMin".to_owned(), rfc3339(&from)), ("timeMax".into(), rfc3339(&to)), ("singleEvents".into(), "true".into()),
                            ("orderBy".into(), "startTime".into()), ("maxResults".into(), "250".into())];
        if !query.is_empty() { base.push(("q".into(), query.clone())); }
        let (mut events, mut failures, mut cut) = (Vec::<(DateTime<Local>, usize, String)>::new(), Vec::<String>::new(), Vec::<String>::new());
        let batches = crate::engine::async_work::try_map_ordered(calendars.clone(), 4, |(calendar_id, calendar_name)| {
            let base = &base;
            async move {
                let (mut found, mut token) = (Vec::<Value>::new(), None::<String>);
                loop {
                    let mut items = base.clone();
                    if let Some(token) = &token { items.push(("pageToken".into(), token.clone())); }
                    match self.json(&url(&format!("{CALENDAR}/calendars/{}/events", segment(&calendar_id)?), &items)?, "GET", None).await {
                        Ok(page) => {
                            found.extend(page.get("items").and_then(Value::as_array).cloned().unwrap_or_default());
                            token = page.get("nextPageToken").and_then(Value::as_str).map(str::to_owned);
                        }
                        Err(Step::Fail(Failure(message))) => return Ok((vec![], Some(format!("{calendar_name}: {message}")), None)),
                        Err(stop) => return Err(stop),
                    }
                    if token.is_none() || found.len() >= 1000 { break; }
                }
                let truncated = token.is_some().then(|| calendar_name.clone());
                let mut events = Vec::new();
                for event in found.iter().filter(|e| e.get("status").and_then(Value::as_str) != Some("cancelled")) {
                    let moment = |key: &str| event.get(key).and_then(|m| m.get("dateTime").or_else(|| m.get("date"))).and_then(Value::as_str).unwrap_or("").to_owned();
                    let all_day = event.get("start").and_then(|s| s.get("dateTime")).is_none();
                    let start = moment("start");
                    let mut line = format!("- {}; start: {start}; end: {}", event.get("summary").and_then(Value::as_str).unwrap_or("(no title)"), moment("end"));
                    if all_day { line += "; all day"; }
                    if let Some(location) = event.get("location").and_then(Value::as_str).filter(|l| !l.is_empty()) { line += &format!("; location: {location}"); }
                    line += &format!("; calendar: {calendar_name}");
                    if let Some(count) = event.get("attendees").and_then(Value::as_array).map(Vec::len).filter(|c| *c > 0) { line += &format!("; attendees: {count}"); }
                    if let Some(meet) = event.get("hangoutLink").and_then(Value::as_str) { line += &format!("; meet: {meet}"); }
                    line += &format!("; id: {}", event.get("id").and_then(Value::as_str).unwrap_or(""));
                    if let Some(link) = event.get("htmlLink").and_then(Value::as_str) { line += &format!("; link: {link}"); }
                    let when = date(&start, "start").unwrap_or_else(|_| Local.with_ymd_and_hms(9999, 1, 1, 0, 0, 0).unwrap());
                    events.push((when, events.len(), line));
                }
                Ok::<_, Step>((events, None, truncated))
            }
        }).await?;
        for (batch, failure, truncated) in batches {
            for (when, _, line) in batch { events.push((when, events.len(), line)); }
            failures.extend(failure);
            cut.extend(truncated);
        }
        if events.is_empty() && failures.len() == calendars.len() { if let Some(first) = failures.first() { return Err(fail(first)); } }
        let range = format!("{} to {}", rfc3339(&from), rfc3339(&to));
        events.sort_by(|a, b| a.0.cmp(&b.0).then(a.1.cmp(&b.1)));
        let (mut shown, mut size) = (Vec::new(), 0usize);
        for (_, _, line) in &events { if size + line.chars().count() > 90_000 { break; } shown.push(line.clone()); size += line.chars().count() + 1; }
        let mut lines = if events.is_empty() {
            vec![format!("No events from {range}{}.", if query.is_empty() { String::new() } else { format!(" matching \"{query}\"") })]
        } else {
            let mut list = vec![format!("{} events from {range}:", events.len())];
            list.extend(shown.iter().cloned());
            list
        };
        if shown.len() < events.len() { lines.push(format!("{} later events not shown. Ask for a shorter range to see them.", events.len() - shown.len())); }
        if !failures.is_empty() { lines.push(format!("Couldn't read: {}", failures.join("; "))); }
        if !cut.is_empty() { lines.push(format!("More events than shown in: {}. Ask for a shorter range to see them all.", cut.join("; "))); }
        if !skipped.is_empty() { lines.push(format!("Not read (more than {LIMIT} calendars shown): {}.", skipped.join("; "))); }
        Ok(lines.join("\n"))
    }

    async fn create_event(&self, args: &Value) -> Result<String, Step> {
        let (title, start_text, end_text) = (required(args, "title")?, required(args, "start")?, required(args, "end")?);
        let calendar = string(args, "calendar_id")?.filter(|c| !c.is_empty()).unwrap_or_else(|| "primary".into());
        let all_day = is_day(&start_text);
        if all_day != is_day(&end_text) { return Err(fail("Give both start and end as dates (all day) or both as date-times.")); }
        let (start, end) = (date(&start_text, "start")?, date(&end_text, "end")?);
        if end <= start { return Err(fail("The end must be after the start.")); }
        let moment = |text: &str, at: &DateTime<Local>| if all_day { json!({"date": text}) } else { json!({"dateTime": rfc3339(at)}) };
        let mut event = json!({"summary": title, "start": moment(&start_text, &start), "end": moment(&end_text, &end)});
        if let Some(description) = string(args, "description")?.filter(|d| !d.is_empty()) { event["description"] = description.into(); }
        if let Some(location) = string(args, "location")?.filter(|l| !l.is_empty()) { event["location"] = location.into(); }
        let attendees = strings(args, "attendees")?.unwrap_or_default();
        if !attendees.is_empty() {
            if !attendees.iter().all(|a| a.contains('@') && !a.contains(' ')) { return Err(fail("Attendees must be email addresses.")); }
            event["attendees"] = attendees.iter().map(|a| json!({"email": a})).collect();
        }
        // Guests get Google's invitation: without sendUpdates Google adds them silently.
        let query: Vec<(String, String)> = if attendees.is_empty() { vec![] } else { vec![("sendUpdates".into(), "all".into())] };
        let created = self.json(&url(&format!("{CALENDAR}/calendars/{}/events", segment(&calendar)?), &query)?, "POST", Some(event)).await?;
        let mut text = format!("Event added: {title}, {start_text} to {end_text} (id {}).", created.get("id").and_then(Value::as_str).unwrap_or("unknown"));
        if let Some(link) = created.get("htmlLink").and_then(Value::as_str) { text += &format!(" Link: {link}"); }
        Ok(text)
    }

    // Drive.

    async fn search_files(&self, args: &Value) -> Result<String, Step> {
        let query = required(args, "query")?;
        let max = integer(args, "max", 1, 25)?.unwrap_or(10);
        let escaped = query.replace('\\', "\\\\").replace('\'', "\\'");
        let items = vec![("q".to_owned(), format!("fullText contains '{escaped}' and trashed = false")), ("pageSize".into(), max.to_string()),
                         ("fields".into(), "files(id,name,mimeType,modifiedTime,webViewLink,owners(displayName))".into())];
        let list = self.json(&url(&format!("{DRIVE}/files"), &items)?, "GET", None).await?;
        let files = list.get("files").and_then(Value::as_array).cloned().unwrap_or_default();
        if files.is_empty() { return Ok(format!("No files in Google Drive match \"{query}\".")); }
        let mut lines = vec![format!("{} files for \"{query}\":", files.len())];
        for file in &files {
            let text = |key: &str| file.get(key).and_then(Value::as_str);
            let mut line = format!("- id: {}; name: {}; type: {}", text("id").unwrap_or(""), text("name").unwrap_or(""), kind(text("mimeType").unwrap_or("")));
            if let Some(modified) = text("modifiedTime") { line += &format!("; modified: {modified}"); }
            if let Some(owner) = file.get("owners").and_then(|o| o.get(0)).and_then(|o| o.get("displayName")).and_then(Value::as_str) { line += &format!("; owner: {owner}"); }
            if let Some(link) = text("webViewLink") { line += &format!("; link: {link}"); }
            lines.push(line);
        }
        Ok(lines.join("\n"))
    }

    async fn read_file(&self, args: &Value) -> Result<String, Step> {
        const DOWNLOAD_LIMIT: usize = 2 * 1024 * 1024;
        let id = required(args, "id")?;
        let path = format!("{DRIVE}/files/{}", segment(&id)?);
        let file = self.json(&url(&path, &[("fields".into(), "id,name,mimeType,size,modifiedTime,webViewLink".into())])?, "GET", None).await?;
        let text = |key: &str| file.get(key).and_then(Value::as_str);
        let (name, mime) = (text("name").unwrap_or(&id).to_owned(), text("mimeType").unwrap_or("").to_owned());
        let mut details = format!("Name: {name}\nType: {}", kind(&mime));
        if let Some(modified) = text("modifiedTime") { details += &format!("\nModified: {modified}"); }
        if let Some(link) = text("webViewLink") { details += &format!("\nLink: {link}"); }
        let export = match mime.as_str() {
            "application/vnd.google-apps.document" | "application/vnd.google-apps.presentation" => Some("text/plain"),
            "application/vnd.google-apps.spreadsheet" => Some("text/csv"),
            _ => None,
        };
        let too_large = || format!("{details}\n\nThis file is larger than 2 MB, so it wasn't read. Open it from the link.");
        let data = if let Some(export) = export {
            self.send(&url(&format!("{path}/export"), &[("mimeType".into(), export.into())])?, "GET", None).await?
        } else if mime.starts_with("text/") || ["application/json", "application/xml", "application/x-yaml", "application/yaml", "application/csv"].contains(&mime.as_str()) {
            if text("size").and_then(|s| s.parse::<usize>().ok()).is_some_and(|s| s > DOWNLOAD_LIMIT) { return Ok(too_large()); }
            self.send(&url(&path, &[("alt".into(), "media".into())])?, "GET", None).await?
        } else {
            return Ok(format!("{details}\n\nThis kind of file can't be read as text. Open it from the link."));
        };
        if data.len() > DOWNLOAD_LIMIT { return Ok(too_large()); }
        let mut content = String::from_utf8_lossy(&data).into_owned();
        if content.starts_with('\u{FEFF}') { content.remove(0); }
        if content.chars().count() > 40_000 { content = content.chars().take(40_000).collect::<String>() + "\n[The rest of the file is cut off.]"; }
        Ok(format!("{details}\n\n{content}"))
    }

    // Requests.

    async fn json(&self, url: &Url, method: &str, body: Option<Value>) -> Result<Value, Step> {
        let data = self.send(url, method, body).await?;
        serde_json::from_slice::<Value>(&data).ok().filter(Value::is_object).ok_or_else(|| fail("Google sent an answer Sayzen couldn't read."))
    }

    /// One request with the access token; a 401 refreshes the token and tries once more, a second one means signing
    /// in again.
    async fn send(&self, url: &Url, method: &str, body: Option<Value>) -> Result<Vec<u8>, Step> {
        let mut refreshed = false;
        loop {
            let token = (self.token)(refreshed).await.map_err(Step::Stop)?;
            let mut request = if method == "POST" { self.client.post(url.clone()) } else { self.client.get(url.clone()) };
            let mut authorization = reqwest::header::HeaderValue::from_str(&format!("Bearer {token}")).map_err(|_| Step::Stop(McpError::GoogleSignIn))?;
            authorization.set_sensitive(true);
            request = request.header(reqwest::header::AUTHORIZATION, authorization).header("Accept", "application/json");
            if let Some(body) = &body { request = request.header("Content-Type", "application/json; charset=utf-8").body(body.to_string()); }
            let response = request.send().await.map_err(|_| fail("Google couldn't be reached. Check the connection and try again."))?;
            let status = response.status().as_u16();
            if status == 401 {
                if refreshed { return Err(Step::Stop(McpError::GoogleSignIn)); }
                refreshed = true;
                continue;
            }
            let data = response.bytes().await.map_err(|_| fail("Google couldn't be reached. Check the connection and try again."))?.to_vec();
            if !(200..300).contains(&status) { return Err(fail(&failure_text(&data, status))); }
            return Ok(data);
        }
    }
}

enum Step { Fail(Failure), Stop(McpError) }

fn fail(message: &str) -> Step { Step::Fail(Failure(message.to_owned())) }

const GMAIL: &str = "https://gmail.googleapis.com/gmail/v1/users/me";
const CALENDAR: &str = "https://www.googleapis.com/calendar/v3";
const DRIVE: &str = "https://www.googleapis.com/drive/v3";

fn failure_text(data: &[u8], status: u16) -> String {
    let error = serde_json::from_slice::<Value>(data).ok().and_then(|v| v.get("error").cloned());
    let message = error.as_ref().and_then(|e| e.get("message").and_then(Value::as_str).or_else(|| e.as_str())).map(str::to_owned);
    match status {
        403 => format!("Google refused this (HTTP 403){}. The connection may lack this permission; connecting it again in Settings › Connections asks for it.",
            message.map(|m| format!(": {m}")).unwrap_or_else(|| ".".into())),
        404 => "Google found nothing with that id (HTTP 404).".into(),
        429 => "Google is limiting requests right now (HTTP 429). Try again in a minute.".into(),
        _ => format!("Google refused the request (HTTP {status}){}", message.map(|m| format!(": {m}")).unwrap_or_else(|| ".".into())),
    }
}

/// A path segment for an id from the model: anything outside the unreserved characters is percent-encoded, so an
/// id can't climb out of its path.
fn segment(value: &str) -> Result<String, Step> {
    if value.is_empty() || value.chars().count() > 1024 { return Err(fail("That id isn't valid.")); }
    Ok(super::oauth::form(value))
}

fn url(base: &str, items: &[(String, String)]) -> Result<Url, Step> {
    let mut url = Url::parse(base).map_err(|_| fail("That request isn't valid."))?;
    if !items.is_empty() {
        url.set_query(Some(&items.iter().map(|(k, v)| format!("{}={}", super::oauth::form(k), super::oauth::form(v))).collect::<Vec<_>>().join("&")));
    }
    Ok(url)
}

fn string(args: &Value, key: &str) -> Result<Option<String>, Step> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(text)) => Ok(Some(text.trim().to_owned())),
        Some(_) => Err(fail(&format!("`{key}` must be text."))),
    }
}

fn required(args: &Value, key: &str) -> Result<String, Step> {
    string(args, key)?.filter(|t| !t.is_empty()).ok_or_else(|| fail(&format!("`{key}` is required.")))
}

fn integer(args: &Value, key: &str, low: i64, high: i64) -> Result<Option<i64>, Step> {
    let Some(value) = args.get(key).filter(|v| !v.is_null()) else { return Ok(None) };
    let number = value.as_i64().or_else(|| value.as_f64().filter(|f| f.fract() == 0.0).map(|f| f as i64));
    number.filter(|n| (low..=high).contains(n)).map(Some).ok_or_else(|| fail(&format!("`{key}` must be a whole number from {low} to {high}.")))
}

fn strings(args: &Value, key: &str) -> Result<Option<Vec<String>>, Step> {
    let Some(value) = args.get(key).filter(|v| !v.is_null()) else { return Ok(None) };
    let list = value.as_array().filter(|l| l.len() <= 100 && l.iter().all(Value::is_string)).ok_or_else(|| fail(&format!("`{key}` must be a list of text.")))?;
    Ok(Some(list.iter().filter_map(Value::as_str).map(|s| s.trim().to_owned()).filter(|s| !s.is_empty()).collect()))
}

fn labels(message: &Value) -> Vec<&str> { message.get("labelIds").and_then(Value::as_array).map(|l| l.iter().filter_map(Value::as_str).collect()).unwrap_or_default() }

fn headers(payload: Option<&Value>) -> std::collections::HashMap<String, String> {
    let mut result = std::collections::HashMap::new();
    for header in payload.and_then(|p| p.get("headers")).and_then(Value::as_array).into_iter().flatten() {
        if let (Some(name), Some(value)) = (header.get("name").and_then(Value::as_str), header.get("value").and_then(Value::as_str)) {
            result.entry(name.to_lowercase()).or_insert_with(|| value.to_owned());
        }
    }
    result
}

enum Body { Inline(String, Option<String>), Attachment(String, usize, Option<String>) }

/// The first part of this MIME type with a body, depth first. A file attached to the mail is never its body.
fn part(payload: Option<&Value>, mime: &str) -> Option<Body> {
    let payload = payload?;
    let disposition = headers(Some(payload)).get("content-disposition").map(|d| d.to_lowercase()).unwrap_or_default();
    if payload.get("filename").and_then(Value::as_str).is_some_and(|f| !f.is_empty()) || disposition.starts_with("attachment") { return None; }
    if payload.get("mimeType").and_then(Value::as_str).map(str::to_lowercase).as_deref() == Some(mime) {
        if let Some(body) = payload.get("body") {
            let charset = charset(headers(Some(payload)).get("content-type").map(String::as_str));
            if let Some(data) = body.get("data").and_then(Value::as_str).filter(|d| !d.is_empty()) { return Some(Body::Inline(data.to_owned(), charset)); }
            if let Some(id) = body.get("attachmentId").and_then(Value::as_str).filter(|d| !d.is_empty()) {
                return Some(Body::Attachment(id.to_owned(), body.get("size").and_then(Value::as_u64).unwrap_or(0) as usize, charset));
            }
        }
    }
    payload.get("parts").and_then(Value::as_array).into_iter().flatten().find_map(|child| part(Some(child), mime))
}

/// The charset parameter of a Content-Type value.
pub fn charset(content_type: Option<&str>) -> Option<String> {
    content_type?.split(';').skip(1).find_map(|parameter| {
        let (key, value) = parameter.split_once('=')?;
        key.trim().eq_ignore_ascii_case("charset").then(|| value.trim().trim_matches(['"', '\'']).to_owned())
    })
}

/// Body bytes in the charset their part declares (ISO-8859-9, Windows-1254…), UTF-8 when none or unknown.
pub fn decode(data: &[u8], charset: Option<&str>) -> String {
    if let Some(encoding) = charset.and_then(|c| encoding_rs::Encoding::for_label(c.as_bytes())) { return encoding.decode(data).0.into_owned(); }
    String::from_utf8_lossy(data).into_owned()
}

/// A header value as is when it is plain ASCII, else an RFC 2047 encoded word.
pub fn header_word(text: &str) -> String {
    if text.is_ascii() { text.to_owned() } else { format!("=?UTF-8?B?{}?=", base64::engine::general_purpose::STANDARD.encode(text.as_bytes())) }
}

pub fn entities(text: &str) -> String {
    let mut value = text.to_owned();
    for (entity, character) in [("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&amp;", "&")] {
        value = value.replace(entity, character);
    }
    value
}

pub fn strip_html(html: &str) -> String {
    let hidden = regex::Regex::new(r"(?is)<script\b.*?</script\s*>|<style\b.*?</style\s*>|<head\b.*?</head\s*>").expect("valid pattern");
    let breaks = regex::Regex::new(r"(?i)<br\s*/?>|</(p|div|li|tr|h[1-6])\s*>").expect("valid pattern");
    let tags = regex::Regex::new(r"<[^>]+>").expect("valid pattern");
    let spaces = regex::Regex::new(r"[ \t]+").expect("valid pattern");
    let blank = regex::Regex::new(r"\s*\n\s*(\n\s*)+").expect("valid pattern");
    let value = hidden.replace_all(html, "");
    let value = breaks.replace_all(&value, "\n");
    let value = tags.replace_all(&value, "");
    let value = entities(&value);
    let value = spaces.replace_all(&value, " ");
    blank.replace_all(&value, "\n\n").trim().to_owned()
}

fn kind(mime: &str) -> String {
    match mime {
        "application/vnd.google-apps.document" => "Google Doc", "application/vnd.google-apps.spreadsheet" => "Google Sheet",
        "application/vnd.google-apps.presentation" => "Google Slides", "application/vnd.google-apps.folder" => "folder",
        "application/vnd.google-apps.form" => "Google Form", "application/pdf" => "PDF", other => other,
    }.to_owned()
}

fn is_day(text: &str) -> bool { NaiveDate::parse_from_str(text, "%Y-%m-%d").is_ok() && text.len() == 10 }

/// ISO 8601 with or without fractional seconds or an offset (a missing offset is this PC's own zone), or a bare date.
fn date(text: &str, field: &str) -> Result<DateTime<Local>, Step> {
    let value = text.trim();
    if let Ok(date) = DateTime::parse_from_rfc3339(value) { return Ok(date.with_timezone(&Local)); }
    for format in ["%Y-%m-%dT%H:%M:%S", "%Y-%m-%dT%H:%M", "%Y-%m-%dT%H:%M:%S%.f"] {
        if let Ok(naive) = NaiveDateTime::parse_from_str(value, format) { if let Some(local) = Local.from_local_datetime(&naive).earliest() { return Ok(local); } }
    }
    if let Ok(day) = NaiveDate::parse_from_str(value, "%Y-%m-%d") {
        if let Some(local) = day.and_hms_opt(0, 0, 0).and_then(|n| Local.from_local_datetime(&n).earliest()) { return Ok(local); }
    }
    Err(fail(&format!("`{field}` isn't an ISO 8601 date or date-time: {text}")))
}

fn rfc3339(date: &DateTime<Local>) -> String { date.to_rfc3339_opts(chrono::SecondsFormat::Secs, false) }

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tools_carry_their_read_only_hints() {
        let gmail = Service::Gmail.tools();
        let names: Vec<_> = gmail.iter().map(|t| t["name"].as_str().unwrap()).collect();
        assert_eq!(names, ["search_mail", "read_mail", "create_draft"]);
        assert_eq!(gmail[0]["annotations"]["readOnlyHint"], true);
        assert_eq!(gmail[2]["annotations"]["readOnlyHint"], false);
        assert!(Service::Drive.scopes().contains(&"email".to_owned()));
    }

    #[test]
    fn the_client_file_and_id_token_are_read() {
        let file = br#"{"installed": {"client_id": "123.apps.googleusercontent.com", "client_secret": "s"}}"#;
        assert_eq!(client_from_json(file), Some((Some("123.apps.googleusercontent.com".into()), Some("s".into()))));
        let claims = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(br#"{"email":"you@gmail.com"}"#);
        assert_eq!(account_email(&format!("h.{claims}.sig")).as_deref(), Some("you@gmail.com"));
        assert_eq!(account_email("nonsense"), None);
    }

    #[test]
    fn mail_text_is_decoded_like_the_mac() {
        assert_eq!(charset(Some("text/plain; charset=\"windows-1254\"")).as_deref(), Some("windows-1254"));
        assert_eq!(decode(&[0xDE, 0x6B, 0xFE], Some("windows-1254")), "Şkş");
        assert_eq!(header_word("Toplantı"), "=?UTF-8?B?VG9wbGFudMSx?=");
        assert_eq!(strip_html("<head><title>x</title></head><p>Hi&amp;bye</p><p>Two</p>"), "Hi&bye\nTwo");
        assert!(segment("a/../b").is_ok_and(|s| s == "a%2F..%2Fb"));
    }
}
