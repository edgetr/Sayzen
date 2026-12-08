//! OAuth 2.1 sign-in for Connections, the way MCP clients sign in to remote servers (Sources/Sayzen/OAuth.swift):
//! discovery (RFC 9728 protected resource metadata, RFC 8414 server metadata), dynamic client registration
//! (RFC 7591), PKCE (RFC 7636), resource indicators (RFC 8707) and a loopback redirect in the person's own browser
//! (RFC 8252). Tokens leave this file only into the credential store (the vault); never a page, a log or an event.

use crate::engine::tools::McpError;
use base64::Engine as _;
use reqwest::Url;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap};
use std::fmt;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::oneshot;

#[derive(Debug, Clone, PartialEq)]
pub enum OAuthError { Discovery, Insecure, Registration(String), Denied(String), State, Timeout, Exchange(String), SignInNeeded, Cancelled }

impl OAuthError {
    pub fn message(&self) -> String {
        match self {
            OAuthError::Discovery => "This service didn't say how to sign in to it.".into(),
            OAuthError::Insecure => "This service's sign-in isn't on a secure (HTTPS) address, so Sayzen won't use it.".into(),
            OAuthError::Registration(detail) => format!("This service didn't let Sayzen register for sign-in{}.", if detail.is_empty() { String::new() } else { format!(": {detail}") }),
            OAuthError::Denied(detail) if detail == "access_denied" => "Sign-in was declined.".into(),
            OAuthError::Denied(detail) => format!("Sign-in failed: {detail}."),
            OAuthError::State => "The sign-in answer didn't match the request, so Sayzen ignored it. Try again.".into(),
            OAuthError::Timeout => "Sign-in took too long. Try again.".into(),
            OAuthError::Exchange(detail) => format!("The service didn't finish the sign-in{}.", if detail.is_empty() { String::new() } else { format!(": {detail}") }),
            OAuthError::SignInNeeded => "This connection asks you to sign in again: Settings › Connections.".into(),
            OAuthError::Cancelled => "Sign-in was cancelled.".into(),
        }
    }
}

fn oauth(error: OAuthError) -> McpError { McpError::OAuth(error) }

/// Where an authorization server signs people in and hands out tokens.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct OAuthServer {
    pub authorization_endpoint: String,
    pub token_endpoint: String,
    pub registration_endpoint: Option<String>,
    pub revocation_endpoint: Option<String>,
    /// Scopes to ask for: the resource's own list, else the server's.
    #[serde(default)]
    pub scopes: Vec<String>,
}

/// A client Sayzen is known by at a server: registered on the spot, or built in (Google).
#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OAuthClient {
    pub id: String,
    pub secret: Option<String>,
    /// "none", "client_secret_post" or "client_secret_basic".
    pub auth_method: String,
}

impl fmt::Debug for OAuthClient {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { write!(f, "OAuthClient({}, {})", self.id, self.auth_method) }
}

/// What a sign-in leaves behind, sealed in the credential store.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OAuthGrant {
    pub access_token: String,
    #[serde(default)]
    pub id_token: Option<String>,
    pub refresh_token: Option<String>,
    /// Seconds since 1970.
    pub expires_at: Option<f64>,
    pub scope: Option<String>,
    pub client: OAuthClient,
    pub token_endpoint: String,
    pub revocation_endpoint: Option<String>,
    /// The RFC 8707 resource the tokens are for (a remote MCP server); none for Google's own APIs.
    pub resource: Option<String>,
    /// Which account signed in, when the service says (Google's email), for Settings to show.
    pub account: Option<String>,
}

impl fmt::Debug for OAuthGrant {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { write!(f, "OAuthGrant(for {:?})", self.resource) }
}

pub fn now() -> f64 { std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0) }

impl OAuthGrant {
    pub fn needs_refresh(&self, at: f64) -> bool { self.expires_at.is_some_and(|expires| expires - at < 60.0) }
}

/// Metadata reads follow a redirect only to HTTPS; requests that carry a code, a token or a client secret follow
/// none, so a 307 can't carry them to another host.
struct Clients { metadata: reqwest::Client, credentials: reqwest::Client }

static CLIENTS: LazyLock<Clients> = LazyLock::new(|| {
    let build = |policy| reqwest::Client::builder().redirect(policy).connect_timeout(Duration::from_secs(20)).timeout(Duration::from_secs(30))
        .user_agent(concat!("Sayzen/", env!("CARGO_PKG_VERSION"), " (Windows)")).build().expect("fixed client settings");
    Clients {
        metadata: build(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.url().scheme() == "https" && attempt.previous().len() < 10 { attempt.follow() } else { attempt.stop() }
        })),
        credentials: build(reqwest::redirect::Policy::none()),
    }
});

fn network(error: reqwest::Error) -> McpError { if error.is_timeout() { McpError::Timeout } else { McpError::Network } }

/// HTTPS, or plain HTTP to this PC itself (a server the person runs locally).
pub fn is_secure(url: &Url) -> bool {
    match url.scheme() {
        "https" => url.host_str().is_some_and(|h| !h.is_empty()),
        "http" => matches!(url.host_str().map(str::to_ascii_lowercase).as_deref(), Some("127.0.0.1" | "localhost" | "[::1]")),
        _ => false,
    }
}

fn parse_secure(raw: &str) -> Option<Url> { Url::parse(raw).ok().filter(is_secure) }

/// The resource's own metadata addresses (RFC 9728 §3.1): with its path inserted, then at the root.
pub fn resource_metadata_urls(resource: &Url) -> Vec<Url> {
    let mut base = resource.clone();
    base.set_query(None);
    base.set_fragment(None);
    let path = if resource.path() == "/" { String::new() } else { resource.path().to_owned() };
    let mut urls = Vec::new();
    if !path.is_empty() { let mut u = base.clone(); u.set_path(&format!("/.well-known/oauth-protected-resource{path}")); urls.push(u); }
    let mut root = base;
    root.set_path("/.well-known/oauth-protected-resource");
    urls.push(root);
    urls
}

/// The authorization server's metadata addresses (RFC 8414 §3.1 and OpenID Connect discovery).
pub fn server_metadata_urls(issuer: &Url) -> Vec<Url> {
    let mut base = issuer.clone();
    base.set_query(None);
    base.set_fragment(None);
    let path = issuer.path().trim_end_matches('/').to_owned();
    let paths = if path.is_empty() {
        vec!["/.well-known/oauth-authorization-server".to_owned(), "/.well-known/openid-configuration".to_owned()]
    } else {
        vec![format!("/.well-known/oauth-authorization-server{path}"), format!("/.well-known/openid-configuration{path}"), format!("{path}/.well-known/openid-configuration")]
    };
    paths.into_iter().map(|p| { let mut u = base.clone(); u.set_path(&p); u }).collect()
}

/// `resource_metadata` and `scope` from a 401's `WWW-Authenticate: Bearer …` header.
pub fn bearer_challenge(header: &str) -> (Option<Url>, Option<String>) {
    let pattern = regex::Regex::new(r#"([A-Za-z_]+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^\s,]+))"#).expect("valid pattern");
    let mut values = HashMap::new();
    for captures in pattern.captures_iter(header) {
        let value = captures.get(2).map(|m| m.as_str().replace("\\\"", "\"")).or_else(|| captures.get(3).map(|m| m.as_str().to_owned())).unwrap_or_default();
        values.insert(captures[1].to_lowercase(), value);
    }
    (values.get("resource_metadata").and_then(|v| parse_secure(v)), values.remove("scope"))
}

async fn json_at(url: &Url) -> Option<Value> {
    let response = CLIENTS.metadata.get(url.clone()).header("Accept", "application/json").send().await.ok()?;
    if response.status().as_u16() != 200 { return None; }
    let data = response.bytes().await.ok()?;
    if data.len() > 256 * 1024 { return None; }
    serde_json::from_slice::<Value>(&data).ok().filter(Value::is_object)
}

/// How to sign in to a remote MCP server, or `None` when it answers without a sign-in.
pub async fn discover(resource: &Url) -> Result<Option<OAuthServer>, McpError> {
    if !is_secure(resource) { return Err(oauth(OAuthError::Insecure)); }
    // Ask the server itself first: a 401 says sign-in is needed and may point at its metadata.
    let probe = r#"{"jsonrpc":"2.0","id":"probe","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"Sayzen","version":"1"}}}"#;
    let response = CLIENTS.metadata.post(resource.clone()).header("Content-Type", "application/json")
        .header("Accept", "application/json, text/event-stream").body(probe).send().await.map_err(network)?;
    let status = response.status().as_u16();
    if (200..300).contains(&status) { return Ok(None); }
    let refused = [401, 403].contains(&status);
    let header = response.headers().get("www-authenticate").and_then(|v| v.to_str().ok()).unwrap_or("").to_owned();
    let (metadata, scope) = bearer_challenge(&header);
    let (mut issuer, mut scopes) = (None, Vec::new());
    for url in metadata.into_iter().chain(resource_metadata_urls(resource)) {
        let Some(found) = json_at(&url).await else { continue };
        let Some(server) = found.get("authorization_servers").and_then(Value::as_array).and_then(|a| a.first()).and_then(Value::as_str).and_then(|s| Url::parse(s).ok()) else { continue };
        issuer = Some(server);
        scopes = strings(found.get("scopes_supported"));
        break;
    }
    // Older servers (MCP 2025-03-26) are their own authorization server, at the resource's origin.
    let legacy = issuer.is_none();
    // Any other answer without metadata is the server failing, not a sign-in.
    if legacy && !refused { return Err(McpError::Http(status)); }
    if legacy { let mut origin = resource.clone(); origin.set_path(""); origin.set_query(None); origin.set_fragment(None); issuer = Some(origin); }
    let issuer = issuer.filter(is_secure).ok_or(oauth(OAuthError::Insecure))?;
    let mut server = None;
    for url in server_metadata_urls(&issuer) {
        let Some(metadata) = json_at(&url).await else { continue };
        server = Some(parse_server(&metadata)?);
        break;
    }
    if server.is_none() && legacy {
        let at = |path: &str| issuer.join(path).map(|u| u.to_string()).unwrap_or_default();
        server = Some(OAuthServer { authorization_endpoint: at("authorize"), token_endpoint: at("token"), registration_endpoint: Some(at("register")), ..Default::default() });
    }
    let mut found = server.ok_or(oauth(OAuthError::Discovery))?;
    if let Some(scope) = scope { found.scopes = scope.split(' ').filter(|s| !s.is_empty()).map(str::to_owned).collect(); }
    else if !scopes.is_empty() { found.scopes = scopes; }
    Ok(Some(found))
}

fn strings(value: Option<&Value>) -> Vec<String> {
    value.and_then(Value::as_array).map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect()).unwrap_or_default()
}

pub fn parse_server(metadata: &Value) -> Result<OAuthServer, McpError> {
    let text = |key: &str| metadata.get(key).and_then(Value::as_str).map(str::to_owned);
    let (Some(authorize), Some(token)) = (text("authorization_endpoint"), text("token_endpoint")) else { return Err(oauth(OAuthError::Discovery)) };
    let secure = |raw: &str| parse_secure(raw).is_some();
    let registration = text("registration_endpoint");
    if !secure(&authorize) || !secure(&token) || registration.as_deref().is_some_and(|r| !secure(r)) { return Err(oauth(OAuthError::Insecure)); }
    // PKCE with S256 is required; a server that lists its methods must list S256.
    if let Some(methods) = metadata.get("code_challenge_methods_supported").and_then(Value::as_array) {
        if !methods.iter().any(|m| m.as_str() == Some("S256")) { return Err(oauth(OAuthError::Discovery)); }
    }
    Ok(OAuthServer { authorization_endpoint: authorize, token_endpoint: token, registration_endpoint: registration,
        revocation_endpoint: text("revocation_endpoint").filter(|r| secure(r)), scopes: strings(metadata.get("scopes_supported")) })
}

/// Registers Sayzen as a public client for this redirect (RFC 7591).
pub async fn register(endpoint: &str, redirect: &str) -> Result<OAuthClient, McpError> {
    let body = json!({"client_name": "Sayzen", "client_uri": "https://sayzen-app.vercel.app", "redirect_uris": [redirect],
        "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"], "token_endpoint_auth_method": "none", "application_type": "native"});
    let response = CLIENTS.credentials.post(endpoint).header("Content-Type", "application/json").header("Accept", "application/json")
        .body(body.to_string()).send().await.map_err(network)?;
    let status = response.status().as_u16();
    let value: Value = response.bytes().await.ok().and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or(Value::Null);
    let id = value.get("client_id").and_then(Value::as_str).filter(|id| !id.is_empty());
    let Some(id) = id.filter(|_| (200..300).contains(&status)) else {
        return Err(oauth(OAuthError::Registration(oauth_error_detail(&value, status))));
    };
    let secret = value.get("client_secret").and_then(Value::as_str).map(str::to_owned);
    let method = value.get("token_endpoint_auth_method").and_then(Value::as_str).map(str::to_owned)
        .unwrap_or_else(|| if secret.is_none() { "none".into() } else { "client_secret_basic".into() });
    let method = if ["none", "client_secret_post", "client_secret_basic"].contains(&method.as_str()) { method } else { "none".into() };
    Ok(OAuthClient { id: id.to_owned(), secret, auth_method: method })
}

pub fn base64_url(data: &[u8]) -> String { base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(data) }

pub fn random_token(bytes: usize) -> String { base64_url(&(0..bytes).map(|_| rand::random::<u8>()).collect::<Vec<_>>()) }

/// The S256 challenge for a verifier.
pub fn challenge(verifier: &str) -> String { base64_url(&Sha256::digest(verifier.as_bytes())) }

/// A PKCE pair: the verifier kept here, the S256 challenge sent with the request.
pub fn pkce() -> (String, String) {
    let verifier = random_token(32);
    let challenge = challenge(&verifier);
    (verifier, challenge)
}

/// application/x-www-form-urlencoded, keeping only unreserved characters (RFC 3986 §2.3).
pub fn form(value: &str) -> String {
    value.bytes().map(|b| if b.is_ascii_alphanumeric() || b"-._~".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect()
}

#[allow(clippy::too_many_arguments)]
pub fn authorization_url(server: &OAuthServer, client: &OAuthClient, redirect: &str, challenge: &str, state: &str, scopes: &[String],
                         resource: Option<&str>, extra: &BTreeMap<String, String>) -> Option<Url> {
    let mut url = Url::parse(&server.authorization_endpoint).ok()?;
    let mut items: Vec<(String, String)> = url.query_pairs().map(|(k, v)| (k.into_owned(), v.into_owned())).collect();
    for (key, value) in [("response_type", "code"), ("client_id", &client.id), ("redirect_uri", redirect), ("code_challenge", challenge),
                         ("code_challenge_method", "S256"), ("state", state)] { items.push((key.into(), value.into())); }
    if !scopes.is_empty() { items.push(("scope".into(), scopes.join(" "))); }
    if let Some(resource) = resource { items.push(("resource".into(), resource.into())); }
    for (key, value) in extra { items.push((key.clone(), value.clone())); }
    url.set_query(Some(&items.iter().map(|(k, v)| format!("{}={}", form(k), form(v))).collect::<Vec<_>>().join("&")));
    Some(url)
}

/// The words of the page the browser shows when it comes back to Sayzen.
#[derive(Debug, Clone)]
pub struct LoopbackPage { pub title: String, pub done: String, pub failed: String }

/// A calm page: the result in a few words, nothing to click.
pub fn loopback_html(title: &str, text: &str) -> String {
    let escape = |v: &str| v.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;");
    format!("<!doctype html><html><head><meta charset=\"utf-8\"><title>{}</title><style>\n:root{{color-scheme:light dark}}body{{margin:0;height:100vh;display:grid;place-items:center;font:15px/1.5 \"Segoe UI\",sans-serif;background:#f4f3f9;color:#2d2a3a}}\n@media(prefers-color-scheme:dark){{body{{background:#17161f;color:#e4e1ec}}}}h1{{margin:0 0 6px;font-size:13px;font-weight:600;letter-spacing:.14em;text-transform:uppercase;opacity:.7}}\n</style></head><body><main><h1>{}</h1><p>{}</p></main></body></html>",
        escape(title), escape(title), escape(text))
}

/// A one-time HTTP listener on 127.0.0.1 for the browser's redirect back (RFC 8252 §7.3). It answers only
/// `/callback`, once; the answer carries the state the request was sent with, which the caller checks.
pub struct Loopback {
    port: u16,
    answer: Option<oneshot::Receiver<HashMap<String, String>>>,
    task: tokio::task::JoinHandle<()>,
}

impl Loopback {
    pub async fn start(page: LoopbackPage) -> Result<Self, McpError> {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.map_err(|_| oauth(OAuthError::Cancelled))?;
        let port = listener.local_addr().map_err(|_| oauth(OAuthError::Cancelled))?.port();
        let (sender, answer) = oneshot::channel();
        let sender = Arc::new(Mutex::new(Some(sender)));
        let page = Arc::new(page);
        let task = tokio::spawn(async move {
            while let Ok((socket, _)) = listener.accept().await {
                let (sender, page) = (sender.clone(), page.clone());
                tokio::spawn(async move { let _ = tokio::time::timeout(Duration::from_secs(10), serve(socket, sender, page)).await; });
            }
        });
        Ok(Self { port, answer: Some(answer), task })
    }

    pub fn redirect(&self) -> String { format!("http://127.0.0.1:{}/callback", self.port) }

    /// The callback's query, once the browser comes back.
    pub async fn wait(&mut self, timeout: Duration) -> Result<HashMap<String, String>, McpError> {
        let answer = self.answer.take().ok_or(oauth(OAuthError::Cancelled))?;
        match tokio::time::timeout(timeout, answer).await {
            Ok(Ok(query)) => Ok(query),
            Ok(Err(_)) => Err(oauth(OAuthError::Cancelled)),
            Err(_) => Err(oauth(OAuthError::Timeout)),
        }
    }
}

impl Drop for Loopback {
    fn drop(&mut self) { self.task.abort(); }
}

type Answer = Arc<Mutex<Option<oneshot::Sender<HashMap<String, String>>>>>;

/// Reads until the whole request line has arrived, at most 16 KB, and answers it.
async fn serve(mut socket: tokio::net::TcpStream, sender: Answer, page: Arc<LoopbackPage>) {
    let mut buffer = Vec::new();
    let mut chunk = [0u8; 4096];
    let line = loop {
        if let Some(end) = buffer.windows(2).position(|w| w == b"\r\n") { break Some(String::from_utf8_lossy(&buffer[..end]).into_owned()); }
        if buffer.len() >= 16 * 1024 { break None; }
        match socket.read(&mut chunk).await { Ok(0) | Err(_) => break None, Ok(n) => buffer.extend_from_slice(&chunk[..n]) }
    };
    let Some(line) = line else { respond(&mut socket, "400 Bad Request", "").await; return };
    let parts: Vec<&str> = line.split(' ').collect();
    let target = (parts.len() >= 2 && parts[0] == "GET").then(|| Url::parse(&format!("http://127.0.0.1{}", parts[1])).ok()).flatten();
    let waiting = sender.lock().unwrap().is_some();
    let Some(target) = target.filter(|t| t.path() == "/callback" && waiting) else { respond(&mut socket, "404 Not Found", "").await; return };
    let mut query = HashMap::new();
    for (key, value) in target.query_pairs() { query.entry(key.into_owned()).or_insert_with(|| value.into_owned()); }
    let ok = query.contains_key("code") && !query.contains_key("error");
    respond(&mut socket, "200 OK", &loopback_html(&page.title, if ok { &page.done } else { &page.failed })).await;
    if let Some(sender) = sender.lock().unwrap().take() { let _ = sender.send(query); }
}

async fn respond(socket: &mut tokio::net::TcpStream, status: &str, body: &str) {
    let head = format!("HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nCache-Control: no-store\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'\r\nConnection: close\r\n\r\n", body.len());
    let _ = socket.write_all(format!("{head}{body}").as_bytes()).await;
    let _ = socket.shutdown().await;
}

/// Signs in through the person's browser: the server's page opens, they approve, and the browser comes back to the
/// one-time listener. `fixed` is the built-in client (Google); without it Sayzen registers itself.
#[allow(clippy::too_many_arguments)]
pub async fn sign_in(server: &OAuthServer, fixed: Option<OAuthClient>, scopes: &[String], resource: Option<&str>, extra: &BTreeMap<String, String>,
                     page: LoopbackPage, open: impl FnOnce(&str) -> Result<(), McpError>, timeout: Duration) -> Result<OAuthGrant, McpError> {
    let mut loopback = Loopback::start(page).await?;
    let redirect = loopback.redirect();
    let client = match fixed {
        Some(client) => client,
        None => register(server.registration_endpoint.as_deref().ok_or(oauth(OAuthError::Registration(String::new())))?, &redirect).await?,
    };
    let (verifier, challenge) = pkce();
    let state = random_token(16);
    let url = authorization_url(server, &client, &redirect, &challenge, &state, scopes, resource, extra).ok_or(oauth(OAuthError::Discovery))?;
    open(url.as_str())?;
    let answer = loopback.wait(timeout).await?;
    finish_sign_in(server, client, &answer, &state, &verifier, &redirect, resource).await
}

/// Checks the browser's answer against the request's state, then trades the code for tokens.
pub async fn finish_sign_in(server: &OAuthServer, client: OAuthClient, answer: &HashMap<String, String>, state: &str, verifier: &str, redirect: &str,
                            resource: Option<&str>) -> Result<OAuthGrant, McpError> {
    if answer.get("state").map(String::as_str) != Some(state) { return Err(oauth(OAuthError::State)); }
    if let Some(error) = answer.get("error") { return Err(oauth(OAuthError::Denied(error.chars().take(80).collect()))); }
    let code = answer.get("code").filter(|c| !c.is_empty()).ok_or(oauth(OAuthError::Denied("no code".into())))?;
    let mut fields = BTreeMap::from([("grant_type", "authorization_code".to_owned()), ("code", code.clone()), ("redirect_uri", redirect.to_owned()), ("code_verifier", verifier.to_owned())]);
    if let Some(resource) = resource { fields.insert("resource", resource.to_owned()); }
    let reply = token(&server.token_endpoint, &client, fields).await?;
    grant(&reply, client, &server.token_endpoint, server.revocation_endpoint.clone(), resource.map(str::to_owned), None)
}

/// A fresh access token from the refresh token; `SignInNeeded` when the server no longer accepts it.
pub async fn refresh(current: &OAuthGrant) -> Result<OAuthGrant, McpError> {
    let refresh_token = current.refresh_token.clone().ok_or(oauth(OAuthError::SignInNeeded))?;
    let mut fields = BTreeMap::from([("grant_type", "refresh_token".to_owned()), ("refresh_token", refresh_token)]);
    if let Some(resource) = &current.resource { fields.insert("resource", resource.clone()); }
    let reply = match token(&current.token_endpoint, &current.client, fields).await {
        Err(McpError::OAuth(OAuthError::Exchange(detail))) if ["invalid_grant", "invalid_client", "unauthorized_client"].contains(&detail.as_str()) => {
            return Err(oauth(OAuthError::SignInNeeded));
        }
        other => other?,
    };
    grant(&reply, current.client.clone(), &current.token_endpoint, current.revocation_endpoint.clone(), current.resource.clone(), Some(current))
}

/// Tells the server to forget a grant (RFC 7009) when it can. Failures are ignored: the tokens are deleted here
/// either way.
pub async fn revoke(grant: &OAuthGrant) {
    let Some(endpoint) = &grant.revocation_endpoint else { return };
    let (value, hint) = match &grant.refresh_token { Some(t) => (t.clone(), "refresh_token"), None => (grant.access_token.clone(), "access_token") };
    let _ = token(endpoint, &grant.client, BTreeMap::from([("token", value), ("token_type_hint", hint.to_owned())])).await;
}

/// What a failed token or registration request says, in fixed words: the standard OAuth error codes (RFC 6749
/// §5.2, RFC 7591 §3.2.2) by name, anything else by its HTTP status. A server's own text can carry the very token or
/// secret that was sent, so it never reaches a page.
pub(crate) fn oauth_error_detail(reply: &Value, status: u16) -> String {
    const CODES: &[&str] = &[
        "invalid_request", "invalid_client", "invalid_grant", "unauthorized_client", "unsupported_grant_type", "invalid_scope",
        "invalid_redirect_uri", "invalid_client_metadata", "invalid_software_statement", "unapproved_software_statement",
        "access_denied", "server_error", "temporarily_unavailable",
    ];
    match reply.get("error").and_then(Value::as_str) {
        Some(code) if CODES.contains(&code) => code.to_owned(),
        _ => format!("HTTP {status}"),
    }
}

async fn token(endpoint: &str, client: &OAuthClient, mut fields: BTreeMap<&str, String>) -> Result<Value, McpError> {
    let mut request = CLIENTS.credentials.post(endpoint).header("Content-Type", "application/x-www-form-urlencoded").header("Accept", "application/json");
    match (client.auth_method.as_str(), &client.secret) {
        ("client_secret_basic", Some(secret)) => {
            let basic = base64::engine::general_purpose::STANDARD.encode(format!("{}:{}", form(&client.id), form(secret)));
            let mut value = reqwest::header::HeaderValue::from_str(&format!("Basic {basic}")).map_err(|_| oauth(OAuthError::Exchange(String::new())))?;
            value.set_sensitive(true);
            request = request.header(reqwest::header::AUTHORIZATION, value);
        }
        (_, Some(secret)) => { fields.insert("client_id", client.id.clone()); fields.insert("client_secret", secret.clone()); }
        _ => { fields.insert("client_id", client.id.clone()); }
    }
    let body = fields.iter().map(|(k, v)| format!("{}={}", form(k), form(v))).collect::<Vec<_>>().join("&");
    let response = request.body(body).send().await.map_err(network)?;
    let status = response.status().as_u16();
    let value: Value = response.bytes().await.ok().and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or(Value::Null);
    if !(200..300).contains(&status) {
        return Err(oauth(OAuthError::Exchange(oauth_error_detail(&value, status))));
    }
    Ok(value)
}

fn grant(reply: &Value, client: OAuthClient, token_endpoint: &str, revocation: Option<String>, resource: Option<String>, previous: Option<&OAuthGrant>) -> Result<OAuthGrant, McpError> {
    let access = reply.get("access_token").and_then(Value::as_str).filter(|a| !a.is_empty());
    let bearer = reply.get("token_type").and_then(Value::as_str).is_none_or(|t| t.eq_ignore_ascii_case("bearer"));
    let (Some(access), true) = (access, bearer) else { return Err(oauth(OAuthError::Exchange(String::new()))) };
    let seconds = reply.get("expires_in").and_then(|v| v.as_f64().or_else(|| v.as_str().and_then(|s| s.parse().ok())));
    let account = reply.get("id_token").and_then(Value::as_str).and_then(super::google::account_email).or_else(|| previous.and_then(|p| p.account.clone()));
    Ok(OAuthGrant {
        access_token: access.to_owned(),
        id_token: reply.get("id_token").and_then(Value::as_str).map(str::to_owned).or_else(|| previous.and_then(|p| p.id_token.clone())),
        refresh_token: reply.get("refresh_token").and_then(Value::as_str).map(str::to_owned).or_else(|| previous.and_then(|p| p.refresh_token.clone())),
        expires_at: seconds.map(|s| now() + s.max(0.0)),
        scope: reply.get("scope").and_then(Value::as_str).map(str::to_owned).or_else(|| previous.and_then(|p| p.scope.clone())),
        client, token_endpoint: token_endpoint.to_owned(), revocation_endpoint: revocation.or_else(|| previous.and_then(|p| p.revocation_endpoint.clone())),
        resource, account,
    })
}

#[cfg(test)]
mod error_wording_tests {
    use super::oauth_error_detail;
    use serde_json::json;

    #[test]
    fn a_servers_own_words_never_reach_a_page() {
        let echoed = json!({"error": "invalid refresh token refresh-secret-marker", "error_description": "refresh-secret-marker"});
        assert_eq!(oauth_error_detail(&echoed, 400), "HTTP 400");
        assert_eq!(oauth_error_detail(&json!({"error": "invalid_grant", "error_description": "token refresh-secret-marker"}), 400), "invalid_grant");
        assert_eq!(oauth_error_detail(&serde_json::Value::Null, 502), "HTTP 502");
    }
}
