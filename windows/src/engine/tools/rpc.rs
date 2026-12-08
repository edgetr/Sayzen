//! MCP's JSON-RPC over three transports (MCPRuntime.swift): a program's standard streams (one JSON message per
//! line), a remote server's streamable HTTP (JSON or server-sent events), and a connection Sayzen answers itself
//! (Google's APIs). A program's error output is read and dropped, never logged or returned: servers may print
//! credentials there.

use super::config::{sorted, ServerConfig};
use crate::engine::process::OwnedChild;
use super::{BoxFuture, McpError};
use reqwest::Url;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{mpsc, oneshot, watch};

const MESSAGE_LIMIT: usize = 4 * 1024 * 1024;
const RECEIVED_LIMIT: usize = 32 * 1024 * 1024;
pub const PROTOCOL_VERSIONS: [&str; 4] = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

/// A connection's access token; `true` asks for a refreshed one (after a 401).
pub type TokenSource = Arc<dyn Fn(bool) -> BoxFuture<Result<String, McpError>> + Send + Sync>;
/// Answers tools/call for a connection Sayzen runs itself: an MCP result envelope.
pub type LocalHandler = Arc<dyn Fn(String, Value) -> BoxFuture<Result<Value, McpError>> + Send + Sync>;

fn encode(message: &Value) -> Result<Vec<u8>, McpError> { serde_json::to_vec(&sorted(message)).map_err(|_| McpError::ProtocolFailure) }

fn result_of(message: &Value) -> Result<Value, McpError> {
    if let Some(error) = message.get("error").filter(|e| e.is_object()) {
        return Err(McpError::ServerError(error.get("code").and_then(Value::as_i64).unwrap_or(-32603)));
    }
    message.get("result").filter(|r| r.is_object()).cloned().ok_or(McpError::ProtocolFailure)
}

/// The id as the Mac compares it: a string as is, a number as written.
fn id_text(id: &Value) -> String { id.as_str().map(str::to_owned).unwrap_or_else(|| id.to_string()) }

/// The reply to a request a server sends: `ping` is answered, anything else is declined.
fn reply_to(method: &str, id: &Value) -> Value {
    if method == "ping" { json!({"jsonrpc": "2.0", "id": id, "result": {}}) }
    else { json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32601, "message": "Client capability not supported"}}) }
}

// Standard streams.

type Waiter = oneshot::Sender<Result<Value, McpError>>;

struct StdioState {
    pending: HashMap<String, Waiter>,
    next: u64,
    closed: bool,
    received: usize,
    child: Option<OwnedChild>,
}

pub struct Stdio {
    state: Mutex<StdioState>,
    writer: mpsc::UnboundedSender<Vec<u8>>,
    timeout: Duration,
}

impl Stdio {
    /// Starts talking to a program Sayzen has just started; it is stopped when the transport closes.
    pub fn start(mut child: OwnedChild, timeout: Duration) -> Arc<Self> {
        let stdin = child.child.stdin.take();
        let stdout = child.child.stdout.take();
        let stderr = child.child.stderr.take();
        let (writer, mut lines) = mpsc::unbounded_channel::<Vec<u8>>();
        let transport = Arc::new(Self {
            state: Mutex::new(StdioState { pending: HashMap::new(), next: 1, closed: false, received: 0, child: Some(child) }),
            writer, timeout,
        });
        let weak = Arc::downgrade(&transport);
        tokio::spawn(async move {
            let Some(mut stdin) = stdin else { return };
            while let Some(line) = lines.recv().await {
                if stdin.write_all(&line).await.is_err() || stdin.flush().await.is_err() {
                    if let Some(transport) = weak.upgrade() { transport.finish(McpError::Unavailable); }
                    return;
                }
            }
        });
        let weak = Arc::downgrade(&transport);
        tokio::spawn(async move {
            let Some(stdout) = stdout else { return };
            read_lines(stdout, weak).await;
        });
        tokio::spawn(async move {
            let Some(mut stderr) = stderr else { return };
            let mut sink = [0u8; 8192];
            while matches!(stderr.read(&mut sink).await, Ok(n) if n > 0) {}
        });
        transport
    }

    fn write(&self, message: &Value) -> Result<(), McpError> {
        let mut data = encode(message)?;
        data.push(b'\n');
        if data.len() > MESSAGE_LIMIT { return Err(McpError::OutputLimit); }
        if self.state.lock().unwrap().closed { return Err(McpError::Unavailable); }
        self.writer.send(data).map_err(|_| McpError::Unavailable)
    }

    pub async fn request(self: &Arc<Self>, method: &str, params: Value) -> Result<Value, McpError> {
        let (id, answer) = {
            let mut state = self.state.lock().unwrap();
            if state.closed { return Err(McpError::Unavailable); }
            if state.pending.is_empty() { state.received = 0; }
            let id = state.next.to_string();
            state.next += 1;
            let (sender, answer) = oneshot::channel();
            state.pending.insert(id.clone(), sender);
            (id, answer)
        };
        if let Err(error) = self.write(&json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params})) {
            self.complete(&id, Err(error.clone()));
            return Err(error);
        }
        let mut guard = CancelOnDrop { transport: Arc::downgrade(self), id: id.clone(), armed: true };
        let outcome = tokio::time::timeout(self.timeout, answer).await;
        guard.armed = false;
        match outcome {
            Ok(Ok(result)) => result,
            Ok(Err(_)) => Err(McpError::Unavailable),
            Err(_) => { self.cancel(&id, McpError::Timeout); Err(McpError::Timeout) }
        }
    }

    pub fn notify(&self, method: &str, params: Value) -> Result<(), McpError> {
        self.write(&json!({"jsonrpc": "2.0", "method": method, "params": params}))
    }

    fn complete(&self, id: &str, result: Result<Value, McpError>) {
        let waiter = self.state.lock().unwrap().pending.remove(id);
        if let Some(waiter) = waiter { let _ = waiter.send(result); }
    }

    /// Tells the server, fails the request, and stops the program: a cancelled one isn't left running.
    fn cancel(&self, id: &str, reason: McpError) {
        if !self.state.lock().unwrap().pending.contains_key(id) { return; }
        let _ = self.notify("notifications/cancelled", json!({"requestId": id, "reason": "Request cancelled"}));
        self.complete(id, Err(reason.clone()));
        self.finish(reason);
    }

    pub fn finish(&self, error: McpError) {
        let (waiting, child) = {
            let mut state = self.state.lock().unwrap();
            if state.closed { return; }
            state.closed = true;
            (std::mem::take(&mut state.pending), state.child.take())
        };
        for (_, waiter) in waiting { let _ = waiter.send(Err(error.clone())); }
        drop(child);
    }

    fn receive(&self, line: &[u8]) -> Result<(), McpError> {
        let message: Value = serde_json::from_slice(line).map_err(|_| McpError::ProtocolFailure)?;
        if message.get("jsonrpc").and_then(Value::as_str) != Some("2.0") { return Err(McpError::ProtocolFailure); }
        if let Some(method) = message.get("method").and_then(Value::as_str) {
            if let Some(id) = message.get("id") { let _ = self.write(&reply_to(method, id)); }
        } else if let Some(id) = message.get("id") {
            self.complete(&id_text(id), result_of(&message));
        }
        Ok(())
    }
}

struct CancelOnDrop { transport: Weak<Stdio>, id: String, armed: bool }

impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        if self.armed { if let Some(transport) = self.transport.upgrade() { transport.cancel(&self.id, McpError::Cancelled); } }
    }
}

async fn read_lines(mut stdout: impl tokio::io::AsyncRead + Unpin, transport: Weak<Stdio>) {
    let mut buffer: Vec<u8> = Vec::new();
    let mut chunk = vec![0u8; 65_536];
    loop {
        let read = match stdout.read(&mut chunk).await { Ok(0) | Err(_) => 0, Ok(n) => n };
        let Some(owner) = transport.upgrade() else { return };
        if read == 0 { owner.finish(McpError::Unavailable); return; }
        let over = {
            let mut state = owner.state.lock().unwrap();
            if state.closed { return; }
            state.received += read;
            state.received > RECEIVED_LIMIT
        };
        let start = buffer.len();
        buffer.extend_from_slice(&chunk[..read]);
        let mut scanned = start;
        while let Some(offset) = buffer[scanned..].iter().position(|b| *b == b'\n') {
            let end = scanned + offset;
            let line: Vec<u8> = buffer.drain(..=end).collect();
            scanned = 0;
            let line = line.strip_suffix(b"\n").unwrap_or(&line);
            let line = line.strip_suffix(b"\r").unwrap_or(line);
            if line.is_empty() { continue; }
            if let Err(error) = owner.receive(line) { owner.finish(error); return; }
        }
        if over || buffer.len() > MESSAGE_LIMIT { owner.finish(McpError::OutputLimit); return; }
    }
}

// Streamable HTTP.

#[derive(Default)]
struct HttpState { session: Option<String>, version: Option<String>, next: u64, closed: bool }

pub struct Http {
    endpoint: Url,
    headers: Vec<(String, String)>,
    client: reqwest::Client,
    state: Mutex<HttpState>,
    closed: watch::Sender<bool>,
    authorization: Option<TokenSource>,
}

impl Http {
    pub fn new(server: &ServerConfig, timeout: Duration, authorization: Option<TokenSource>) -> Result<Arc<Self>, McpError> {
        let invalid = || McpError::InvalidConfiguration("Use an HTTP(S) MCP endpoint without credentials in its URL.".into());
        let url = server.url.as_deref().and_then(|raw| Url::parse(raw).ok()).ok_or_else(invalid)?;
        if !["https", "http"].contains(&url.scheme()) || url.host_str().is_none_or(str::is_empty) || !url.username().is_empty() || url.password().is_some() {
            return Err(invalid());
        }
        // A token goes only to HTTPS (or this PC itself), never in the clear across the network.
        if authorization.is_some() && !crate::engine::connections::oauth::is_secure(&url) { return Err(McpError::OAuth(crate::engine::connections::oauth::OAuthError::Insecure)); }
        let client = reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).timeout(timeout).build().map_err(|_| McpError::Unavailable)?;
        let (closed, _) = watch::channel(false);
        Ok(Arc::new(Self {
            endpoint: url, headers: server.headers.iter().map(|(k, v)| (k.clone(), v.clone())).collect(), client,
            state: Mutex::new(HttpState { next: 1, ..Default::default() }), closed, authorization,
        }))
    }

    pub async fn request(self: &Arc<Self>, method: &str, params: Value) -> Result<Value, McpError> {
        let id = {
            let mut state = self.state.lock().unwrap();
            if state.closed { return Err(McpError::Unavailable); }
            let id = state.next.to_string();
            state.next += 1;
            id
        };
        let mut closed = self.closed.subscribe();
        let mut guard = NotifyCancelOnDrop { transport: Arc::downgrade(self), id: id.clone(), armed: true };
        let outcome = tokio::select! {
            outcome = self.send(json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}), Some(&id)) => outcome,
            _ = closed.wait_for(|closed| *closed) => Err(McpError::Unavailable),
        };
        guard.armed = false;
        result_of(&outcome?.ok_or(McpError::ProtocolFailure)?)
    }

    pub async fn notify(self: &Arc<Self>, method: &str, params: Value) -> Result<(), McpError> {
        self.send(json!({"jsonrpc": "2.0", "method": method, "params": params}), None).await.map(|_| ())
    }

    pub fn negotiated(&self, version: &str) { self.state.lock().unwrap().version = Some(version.to_owned()); }

    pub fn close(&self) {
        let session = {
            let mut state = self.state.lock().unwrap();
            if state.closed { return; }
            state.closed = true;
            state.session.clone()
        };
        let _ = self.closed.send(true);
        // Ending the session is a courtesy: it must not delay closing.
        if let (Some(session), Ok(runtime)) = (session, tokio::runtime::Handle::try_current()) {
            let request = self.client.delete(self.endpoint.clone()).header("Mcp-Session-Id", session).timeout(Duration::from_secs(1));
            runtime.spawn(async move { let _ = request.send().await; });
        }
    }

    async fn send(self: &Arc<Self>, message: Value, expected: Option<&str>) -> Result<Option<Value>, McpError> {
        let body = encode(&message)?;
        let mut refreshed = false;
        let response = loop {
            if self.state.lock().unwrap().closed { return Err(McpError::Unavailable); }
            let mut request = self.client.post(self.endpoint.clone())
                .header("Content-Type", "application/json").header("Accept", "application/json, text/event-stream");
            for (key, value) in &self.headers {
                let name = reqwest::header::HeaderName::from_bytes(key.as_bytes());
                let value = reqwest::header::HeaderValue::from_str(value);
                let (Ok(name), Ok(value)) = (name, value) else { return Err(McpError::InvalidConfiguration("Invalid command arguments or headers.".into())) };
                request = request.header(name, value);
            }
            let (session, version) = { let state = self.state.lock().unwrap(); (state.session.clone(), state.version.clone()) };
            if let Some(session) = session { request = request.header("Mcp-Session-Id", session); }
            if let Some(version) = version { request = request.header("MCP-Protocol-Version", version); }
            if let Some(token) = &self.authorization {
                let mut value = reqwest::header::HeaderValue::from_str(&format!("Bearer {}", token(refreshed).await?)).map_err(|_| McpError::OAuth(crate::engine::connections::oauth::OAuthError::SignInNeeded))?;
                value.set_sensitive(true);
                request = request.header(reqwest::header::AUTHORIZATION, value);
            }
            let response = request.body(body.clone()).send().await.map_err(|error| if error.is_timeout() { McpError::Timeout } else { McpError::Network })?;
            // A 401 with a token: refresh it once and try again; a second one means signing in again.
            if response.status().as_u16() == 401 && self.authorization.is_some() {
                if refreshed { return Err(McpError::OAuth(crate::engine::connections::oauth::OAuthError::SignInNeeded)); }
                refreshed = true;
                continue;
            }
            break response;
        };
        let status = response.status().as_u16();
        if !(200..300).contains(&status) { return Err(McpError::Http(status)); }
        if let Some(session) = response.headers().get("mcp-session-id").and_then(|v| v.to_str().ok()) {
            self.state.lock().unwrap().session = Some(session.to_owned());
        }
        let Some(expected) = expected else { return Ok(None) };
        let mime = response.headers().get(reqwest::header::CONTENT_TYPE).and_then(|v| v.to_str().ok()).unwrap_or("")
            .split(';').next().unwrap_or("").trim().to_ascii_lowercase();
        let events = mime == "text/event-stream";
        if !events && mime != "application/json" { return Err(McpError::ProtocolFailure); }
        let mut response = response;
        let (mut content, mut line, mut data_lines, mut count) = (Vec::new(), Vec::new(), Vec::<String>::new(), 0usize);
        while let Some(chunk) = response.chunk().await.map_err(|e| if e.is_timeout() { McpError::Timeout } else { McpError::Network })? {
            count += chunk.len();
            if count > MESSAGE_LIMIT { return Err(McpError::OutputLimit); }
            if !events { content.extend_from_slice(&chunk); continue; }
            for byte in chunk {
                if byte != b'\n' { line.push(byte); continue; }
                let mut text = String::from_utf8(std::mem::take(&mut line)).map_err(|_| McpError::ProtocolFailure)?;
                if text.ends_with('\r') { text.pop(); }
                if text.is_empty() {
                    if !data_lines.is_empty() {
                        let data = std::mem::take(&mut data_lines).join("\n");
                        if let Some(found) = self.decode(data.as_bytes(), expected)? { return Ok(Some(found)); }
                    }
                } else if let Some(value) = text.strip_prefix("data:") {
                    data_lines.push(value.strip_prefix(' ').unwrap_or(value).to_owned());
                }
            }
        }
        if !events { return self.decode(&content, expected); }
        if let Ok(text) = String::from_utf8(line) { if let Some(value) = text.strip_prefix("data:") { data_lines.push(value.trim().to_owned()); } }
        if !data_lines.is_empty() { return self.decode(data_lines.join("\n").as_bytes(), expected); }
        Err(McpError::ProtocolFailure)
    }

    /// The response with `id`, or `None` for anything else in the stream. A server's own request is answered.
    fn decode(self: &Arc<Self>, data: &[u8], id: &str) -> Result<Option<Value>, McpError> {
        let message: Value = serde_json::from_slice(data).map_err(|_| McpError::ProtocolFailure)?;
        if message.get("jsonrpc").and_then(Value::as_str) != Some("2.0") { return Err(McpError::ProtocolFailure); }
        if let Some(method) = message.get("method").and_then(Value::as_str) {
            if let Some(request) = message.get("id") {
                let reply = reply_to(method, request);
                let transport = self.clone();
                tokio::spawn(async move { let _ = transport.send(reply, None).await; });
            }
            return Ok(None);
        }
        Ok(message.get("id").filter(|found| id_text(found) == id).map(|_| message.clone()))
    }
}

struct NotifyCancelOnDrop { transport: Weak<Http>, id: String, armed: bool }

impl Drop for NotifyCancelOnDrop {
    fn drop(&mut self) {
        if !self.armed { return; }
        let (Some(transport), Ok(runtime)) = (self.transport.upgrade(), tokio::runtime::Handle::try_current()) else { return };
        let id = self.id.clone();
        runtime.spawn(async move { let _ = transport.notify("notifications/cancelled", json!({"requestId": id, "reason": "Request cancelled"})).await; });
    }
}

// In-process.

pub struct Local {
    name: String,
    tools: Vec<Value>,
    handler: LocalHandler,
    closed: watch::Sender<bool>,
}

impl Local {
    pub fn new(name: &str, tools: Vec<Value>, handler: LocalHandler) -> Arc<Self> {
        Arc::new(Self { name: name.to_owned(), tools, handler, closed: watch::channel(false).0 })
    }

    pub async fn request(&self, method: &str, params: Value) -> Result<Value, McpError> {
        match method {
            "initialize" => Ok(json!({"protocolVersion": "2025-11-25", "capabilities": {"tools": {}}, "serverInfo": {"name": self.name, "version": "1"}})),
            "tools/list" => Ok(json!({"tools": self.tools})),
            "tools/call" => {
                let tool = params.get("name").and_then(Value::as_str).ok_or(McpError::ProtocolFailure)?.to_owned();
                if *self.closed.borrow() { return Err(McpError::Unavailable); }
                let arguments = params.get("arguments").filter(|a| a.is_object()).cloned().unwrap_or_else(|| json!({}));
                let mut closed = self.closed.subscribe();
                // Closing (off, Disconnect, a new sign-in) stops a call still under way.
                tokio::select! {
                    result = (self.handler)(tool, arguments) => result,
                    _ = closed.wait_for(|closed| *closed) => Err(McpError::Cancelled),
                }
            }
            _ => Err(McpError::ServerError(-32601)),
        }
    }

    pub fn close(&self) { let _ = self.closed.send(true); }
}

pub enum Transport { Stdio(Arc<Stdio>), Http(Arc<Http>), Local(Arc<Local>) }

impl Transport {
    async fn request(&self, method: &str, params: Value) -> Result<Value, McpError> {
        match self {
            Transport::Stdio(t) => t.request(method, params).await,
            Transport::Http(t) => t.request(method, params).await,
            Transport::Local(t) => t.request(method, params).await,
        }
    }
    async fn notify(&self, method: &str, params: Value) -> Result<(), McpError> {
        match self {
            Transport::Stdio(t) => t.notify(method, params),
            Transport::Http(t) => t.notify(method, params).await,
            Transport::Local(_) => Ok(()),
        }
    }
    fn negotiated(&self, version: &str) { if let Transport::Http(t) = self { t.negotiated(version); } }
    fn close(&self) {
        match self {
            Transport::Stdio(t) => t.finish(McpError::Cancelled),
            Transport::Http(t) => t.close(),
            Transport::Local(t) => t.close(),
        }
    }
}

/// One server's MCP session: initialized once, then listing and calling tools.
pub struct Connection {
    transport: Transport,
    initialized: tokio::sync::Mutex<bool>,
    instructions: Mutex<String>,
}

impl Connection {
    pub fn new(transport: Transport) -> Arc<Self> {
        Arc::new(Self { transport, initialized: tokio::sync::Mutex::new(false), instructions: Mutex::new(String::new()) })
    }

    pub fn instructions(&self) -> String { self.instructions.lock().unwrap().clone() }

    async fn initialize(&self) -> Result<(), McpError> {
        let mut initialized = self.initialized.lock().await;
        if *initialized { return Ok(()); }
        let params = json!({"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "Sayzen", "version": env!("CARGO_PKG_VERSION")}});
        let outcome = async {
            let result = self.transport.request("initialize", params).await?;
            let version = result.get("protocolVersion").and_then(Value::as_str).filter(|v| PROTOCOL_VERSIONS.contains(v)).ok_or(McpError::ProtocolFailure)?;
            self.transport.negotiated(version);
            self.transport.notify("notifications/initialized", json!({})).await?;
            Ok::<Value, McpError>(result)
        }.await;
        match outcome {
            Ok(result) => {
                *self.instructions.lock().unwrap() = result.get("instructions").and_then(Value::as_str).unwrap_or("").to_owned();
                *initialized = true;
                Ok(())
            }
            Err(error) => { self.transport.close(); Err(error) }
        }
    }

    pub async fn list_tools(&self) -> Result<Vec<Value>, McpError> {
        self.initialize().await?;
        let (mut tools, mut cursor, mut cursors, mut pages) = (Vec::new(), None::<String>, std::collections::HashSet::new(), 0);
        loop {
            pages += 1;
            if pages > 100 { return Err(McpError::OutputLimit); }
            let params = cursor.as_ref().map(|c| json!({"cursor": c})).unwrap_or_else(|| json!({}));
            let page = self.transport.request("tools/list", params).await?;
            let values = page.get("tools").and_then(Value::as_array).filter(|t| t.iter().all(Value::is_object)).ok_or(McpError::ProtocolFailure)?;
            tools.extend(values.iter().cloned());
            if tools.len() > 1000 { return Err(McpError::OutputLimit); }
            cursor = page.get("nextCursor").and_then(Value::as_str).map(str::to_owned);
            match &cursor {
                Some(next) => if !cursors.insert(next.clone()) { return Err(McpError::ProtocolFailure); },
                None => return Ok(tools),
            }
        }
    }

    pub async fn call(&self, name: &str, arguments: Value) -> Result<Value, McpError> {
        self.initialize().await?;
        self.transport.request("tools/call", json!({"name": name, "arguments": arguments})).await
    }

    pub fn close(&self) { self.transport.close(); }
}
