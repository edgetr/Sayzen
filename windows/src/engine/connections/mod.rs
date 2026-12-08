//! Settings › Connections: apps and services the assistant reaches, the way Claude's connectors and ChatGPT's apps
//! work (Sources/Sayzen/WebCoordinator+Connections.swift). Google goes through its REST APIs; everything else is
//! the service's own remote MCP server, signed in to in the person's browser. Once connected, a connection's tools
//! join every answer straight away. Connecting and its settings are accepted only from the main window.

pub mod catalog;
pub mod google;
pub mod oauth;
#[cfg(test)]
mod tests;
pub mod vault;

use super::error::{CommandError, CommandResult};
use super::tools::rpc::{LocalHandler, TokenSource};
use super::tools::{BoxFuture, McpError};
use super::{Engine, Surface};
use catalog::Kind;
use oauth::{LoopbackPage, OAuthGrant};
use reqwest::Url;
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use vault::{SignInPin, Vault};

/// How long a sign-in waits for the browser to come back.
const SIGN_IN_TIMEOUT: Duration = Duration::from_secs(300);

pub struct Connections {
    pub vault: Arc<Vault>,
    /// Sign-ins waiting on the browser, by connection.
    connecting: Mutex<HashMap<String, tokio::task::AbortHandle>>,
    /// Held while a Google sign-in is being revoked, so a new Google sign-in can't be ended by it.
    google_revoking: Arc<tokio::sync::Mutex<()>>,
}

impl Connections {
    pub fn new(vault: Vault) -> Self {
        Self { vault: Arc::new(vault), connecting: Mutex::new(HashMap::new()), google_revoking: Arc::new(tokio::sync::Mutex::new(())) }
    }

    fn is_connecting(&self, key: &str) -> bool { self.connecting.lock().unwrap().contains_key(key) }
}

const COMMANDS: [&str; 9] = ["get_connections", "connect", "connect_by_address", "cancel_connect", "refresh_connection", "disconnect",
                             "set_connection_enabled", "reorder_connections", "open_connection_site"];

fn local(message: &str, code: &'static str) -> McpError { McpError::Local { message: message.to_owned(), code } }

/// A failure the page can word in the person's language: `code` names it ("connection_declined" →
/// settings.json connections.errors.declined); `message` stays English for anything without words of its own.
fn failure(error: McpError) -> CommandError {
    if let McpError::Local { message, code } = &error { if code.starts_with("connection_") { return CommandError { message: message.clone(), kind: "validation", code, retryable: false }; } }
    CommandError { message: error.message(), kind: "connection", code: error.failure_code(), retryable: false }
}

/// The connection commands, from the main window only. `None` leaves the command to the rest of the engine.
pub async fn invoke(engine: &Arc<Engine>, command: &str, args: &Value, surface: Surface) -> Option<CommandResult> {
    if !COMMANDS.contains(&command) { return None; }
    if surface != Surface::Main { return Some(Err(CommandError::forbidden("Connections are set up in the main window."))); }
    Some(run(engine, command, args).await.map_err(failure))
}

async fn run(engine: &Arc<Engine>, command: &str, args: &Value) -> Result<Value, McpError> {
    let key = || args.get("id").and_then(Value::as_str).filter(|v| !v.is_empty() && v.chars().count() <= 120).map(str::to_owned)
        .ok_or_else(|| local("Which connection?", "invalid"));
    match command {
        "get_connections" => {
            // A connection's tools are listed when first needed; opening the page is such a time.
            let owner = engine.clone();
            tokio::spawn(async move {
                if owner.tools.load_missing_tools(&owner).await { owner.platform.emit(Some(Surface::Main), "connections-changed", Value::Null); }
            });
            Ok(payload(engine))
        }
        "connect" => { connect(engine, &key()?).await?; Ok(payload(engine)) }
        "connect_by_address" => {
            let raw = args.get("url").and_then(Value::as_str).unwrap_or("").trim();
            let url = Url::parse(raw).ok().filter(|u| oauth::is_secure(u) && u.username().is_empty() && u.password().is_none())
                .ok_or_else(|| local("Use the connector's HTTPS address, like https://example.com/mcp.", "connection_address"))?;
            let label = args.get("name").and_then(Value::as_str).map(str::trim).filter(|n| !n.is_empty()).map(|n| n.chars().take(80).collect::<String>())
                .unwrap_or_else(|| url.host_str().unwrap_or("Connector").to_owned());
            // The page names the attempt ("op:…"), so its Cancel reaches this sign-in while the dialog waits.
            let operation = args.get("operation").and_then(Value::as_str).filter(|o| !o.is_empty() && o.chars().count() <= 80).map(|o| format!("op:{o}"));
            let replacing = args.get("replacing").and_then(Value::as_str).and_then(|r| engine.tools.connection_server_id(r));
            connect_address(engine, url, label, replacing, operation).await?;
            Ok(payload(engine))
        }
        "cancel_connect" => {
            if let Some(task) = engine.connections.connecting.lock().unwrap().get(&key()?) { task.abort(); }
            Ok(payload(engine))
        }
        "refresh_connection" => {
            // Trying a failed connection again: its tools are listed anew, and a failure comes back worded.
            let server = engine.tools.connection_server_id(&key()?).ok_or_else(|| local("This connection isn't set up.", "connection_unknown"))?;
            engine.tools.refresh_server(engine, &server).await?;
            Ok(payload(engine))
        }
        "disconnect" => {
            let id = key()?;
            if let Some(task) = engine.connections.connecting.lock().unwrap().get(&id) { task.abort(); }
            if let Some(server) = engine.tools.remove_connection_server(engine, &id)? { forget_sign_in(engine, &server); }
            Ok(payload(engine))
        }
        "set_connection_enabled" => {
            let enabled = args.get("enabled").and_then(Value::as_bool).ok_or_else(|| local("On or off?", "invalid"))?;
            let server = engine.tools.connection_server_id(&key()?).ok_or_else(|| local("This connection isn't set up.", "connection_unknown"))?;
            engine.tools.set_server_enabled(engine, &server, enabled).await?;
            Ok(payload(engine))
        }
        "reorder_connections" => {
            let order = args.get("order").and_then(Value::as_array).filter(|o| o.iter().all(Value::is_string)).ok_or_else(|| local("Missing order.", "invalid"))?;
            engine.tools.set_connection_order(engine, order.iter().filter_map(Value::as_str).map(str::to_owned).collect())?;
            Ok(payload(engine))
        }
        "open_connection_site" => {
            if let Some(entry) = catalog::entry(&key()?) { engine.platform.open_url(entry.site)?; }
            Ok(Value::Null)
        }
        _ => Err(McpError::Unavailable),
    }
}

/// Everything the page shows: the catalog with each entry's state, the person's own servers, and the order.
pub fn payload(engine: &Engine) -> Value {
    let (listing, configuration_error) = match engine.tools.listing() { Ok(listing) => (listing, None), Err(error) => (json!({}), Some(error.message())) };
    let empty = vec![];
    let servers = listing.get("servers").and_then(Value::as_array).unwrap_or(&empty);
    let tools = listing.get("tools").and_then(Value::as_array).unwrap_or(&empty);
    let google_ready = google::client().is_some();
    let tools_of = |id: &str| Value::Array(tools.iter().filter(|t| t.get("server_id").and_then(Value::as_str) == Some(id)).cloned().collect());
    let account = |id: &str| engine.connections.vault.grant(id).and_then(|g| g.account).map(Value::String).unwrap_or(Value::Null);
    let mut items = Vec::new();
    for entry in &catalog::ENTRIES {
        let mut item = json!({"id": entry.id, "name": entry.name, "category": entry.category, "site": entry.site, "connecting": engine.connections.is_connecting(entry.id)});
        match entry.kind {
            Kind::Google(_) => { item["kind"] = "google".into(); item["available"] = google_ready.into(); }
            Kind::Remote(url) => { item["kind"] = "remote".into(); item["url"] = url.into(); }
        }
        let server = servers.iter().find(|s| s.get("connection").and_then(Value::as_str) == Some(entry.id));
        match server.and_then(|s| s.get("id").and_then(Value::as_str).map(|id| (s, id))) {
            Some((server, id)) => {
                item["connected"] = true.into();
                item["server"] = server.clone();
                item["enabled"] = server.get("enabled").cloned().unwrap_or(true.into());
                item["status"] = server.get("status").cloned().unwrap_or("enabled".into());
                item["approval"] = server.get("tool_approval").cloned().unwrap_or(json!({}));
                item["account"] = account(id);
                item["tools"] = tools_of(id);
            }
            None => item["connected"] = false.into(),
        }
        items.push(item);
    }
    // The person's own servers: added by address here, or as programs and config files earlier.
    for server in servers.iter().filter(|s| s.get("server_type").and_then(Value::as_str) != Some("builtin")) {
        let Some(id) = server.get("id").and_then(Value::as_str) else { continue };
        if engine.tools.is_catalog_server(id) { continue; }
        let key = format!("server:{id}");
        items.push(json!({"id": key, "name": server.get("name").cloned().unwrap_or(id.into()), "kind": "custom", "category": "custom", "connected": true,
            "server": server, "enabled": server.get("enabled").cloned().unwrap_or(true.into()), "status": server.get("status").cloned().unwrap_or("enabled".into()),
            "url": server.get("url").cloned().unwrap_or(Value::Null), "approval": server.get("tool_approval").cloned().unwrap_or(json!({})),
            "connecting": engine.connections.is_connecting(&key), "account": account(id), "tools": tools_of(id)}));
    }
    json!({"connections": items, "order": listing.get("connection_order").cloned().unwrap_or(json!([])), "google_ready": google_ready,
           "configuration_error": configuration_error})
}

fn changed(engine: &Engine) { engine.platform.emit(Some(Surface::Main), "connections-changed", Value::Null); }

/// The words of the page the browser shows when it comes back.
fn loopback_page(engine: &Engine) -> LoopbackPage {
    LoopbackPage { title: "Sayzen".into(), done: engine.platform.menu_text("connection_page.done"),
                   failed: engine.platform.menu_text("connection_page.failed") }
}

/// Connects a catalog entry through a sign-in in the browser.
async fn connect(engine: &Arc<Engine>, id: &str) -> Result<(), McpError> {
    let entry = catalog::entry(id).ok_or_else(|| local("Sayzen doesn't know this connection.", "connection_unknown"))?;
    match entry.kind {
        Kind::Google(service) => {
            let client = google::client().ok_or_else(|| local("This build of Sayzen has no Google sign-in yet.", "connection_no_google"))?;
            let (owner, name) = (engine.clone(), entry.name);
            signing_in(engine, id, async move {
                // A revocation of this account's earlier sign-in still under way finishes first, so it can't end this one.
                drop(owner.connections.google_revoking.lock().await);
                let extra = BTreeMap::from([("access_type".to_owned(), "offline".to_owned()), ("prompt".into(), "consent".into()), ("include_granted_scopes".into(), "true".into())]);
                let platform = owner.platform.clone();
                let grant = oauth::sign_in(&google::server(), Some(client), &service.scopes(), None, &extra, loopback_page(&owner),
                                           move |url| platform.open_url(url).map_err(McpError::from), SIGN_IN_TIMEOUT).await?;
                save(&owner, entry.id.to_owned(), name.to_owned(), service.address().to_owned(), Some(grant), true, false).await
            }).await
        }
        Kind::Remote(address) => {
            let owner = engine.clone();
            signing_in(engine, id, async move {
                let url = Url::parse(address).map_err(|_| McpError::OAuth(oauth::OAuthError::Discovery))?;
                // The sign-in is for the address exactly as it is saved (a parsed "https://host" gains a slash): tokens
                // are sent only to the address they were signed in for, compared as text.
                let grant = remote_sign_in(&owner, &url, address).await?;
                save(&owner, entry.id.to_owned(), entry.name.to_owned(), address.to_owned(), grant, true, false).await
            }).await
        }
    }
}

async fn remote_sign_in(engine: &Arc<Engine>, url: &Url, resource: &str) -> Result<Option<OAuthGrant>, McpError> {
    let Some(server) = oauth::discover(url).await? else { return Ok(None) };
    let platform = engine.platform.clone();
    let grant = oauth::sign_in(&server, None, &server.scopes, Some(resource), &BTreeMap::new(), loopback_page(engine),
                               move |link| platform.open_url(link).map_err(McpError::from), SIGN_IN_TIMEOUT).await?;
    Ok(Some(grant))
}

/// A connector of the person's choosing, by its address; `replacing` (a server id) signs one of theirs in again.
async fn connect_address(engine: &Arc<Engine>, url: Url, name: String, replacing: Option<String>, operation: Option<String>) -> Result<(), McpError> {
    let key = operation.or_else(|| replacing.as_ref().map(|r| format!("server:{r}"))).unwrap_or_else(|| format!("address:{url}"));
    let owner = engine.clone();
    signing_in(engine, &key, async move {
        let address = url.to_string();
        let grant = remote_sign_in(&owner, &url, &address).await?;
        let target = replacing.clone().unwrap_or_else(|| name.clone());
        save(&owner, target, name, address, grant, false, replacing.is_some()).await
    }).await
}

/// Saves the connection's server and its sign-in. It runs on its own task: once saving starts it finishes, so a
/// late Cancel never leaves a connection saved but reported as cancelled.
async fn save(engine: &Arc<Engine>, key: String, name: String, url: String, grant: Option<OAuthGrant>, catalog: bool, replacing: bool) -> Result<(), McpError> {
    let owner = engine.clone();
    let saved = tokio::spawn(async move {
        let vault = owner.connections.vault.clone();
        let abandon_vault = vault.clone();
        let oauth = grant.is_some();
        owner.tools.save_connection(&owner, &key, &name, &url, oauth, catalog, replacing,
            move |id| -> BoxFuture<Result<(), McpError>> { Box::pin(async move { match grant { Some(grant) => vault.save(&grant, &id), None => vault.remove(&id) } }) },
            move |id| -> BoxFuture<()> { Box::pin(async move { let _ = abandon_vault.remove(&id); }) }).await
    }).await.map_err(|_| McpError::Cancelled)??;
    if let Some(failure) = saved.1 { return Err(local(&format!("Signed in, but Sayzen couldn't list its tools: {failure}"), "connection_tools")); }
    Ok(())
}

/// Runs one sign-in per connection, cancellable from the page; the page hears when it starts and ends.
async fn signing_in(engine: &Arc<Engine>, key: &str, work: impl std::future::Future<Output = Result<(), McpError>> + Send + 'static) -> Result<(), McpError> {
    let task = {
        let mut connecting = engine.connections.connecting.lock().unwrap();
        if connecting.contains_key(key) { return Err(local("Sayzen is already waiting for this sign-in in your browser.", "connection_busy")); }
        let task = tokio::spawn(work);
        connecting.insert(key.to_owned(), task.abort_handle());
        task
    };
    changed(engine);
    let outcome = task.await;
    engine.connections.connecting.lock().unwrap().remove(key);
    changed(engine);
    outcome.unwrap_or(Err(McpError::OAuth(oauth::OAuthError::Cancelled)))
}

/// Deletes a server's sign-in here and asks the service to forget it too.
pub fn forget_sign_in(engine: &Arc<Engine>, server: &str) {
    let Some(grant) = engine.connections.vault.grant(server) else { return };
    let _ = engine.connections.vault.remove(server);
    let (owner, server) = (engine.clone(), server.to_owned());
    if tokio::runtime::Handle::try_current().is_err() { return; }
    tokio::spawn(async move {
        if grant.token_endpoint != google::server().token_endpoint { oauth::revoke(&grant).await; return; }
        // Google's sign-ins for Gmail, Calendar and Drive grow one authorization for the account
        // (include_granted_scopes): revoking it would end the others too, so it's revoked only with the last, and not
        // while another Google sign-in is still finishing.
        let google: Vec<&str> = catalog::ENTRIES.iter().filter(|e| e.google().is_some()).map(|e| e.id).collect();
        let busy = |owner: &Engine| google.iter().any(|id| owner.connections.is_connecting(id));
        for _ in 0..600 { if !busy(&owner) { break; } tokio::time::sleep(Duration::from_millis(500)).await; }
        let shared = google.iter().filter_map(|id| owner.tools.connection_server_id(id)).filter(|id| *id != server)
            .filter_map(|id| owner.connections.vault.grant(&id)).any(|other| other.client.id == grant.client.id && other.account == grant.account);
        if busy(&owner) || shared { return; }
        let _revoking = owner.connections.google_revoking.lock().await;
        oauth::revoke(&grant).await;
    });
}

/// The access token for a remote server's requests: only for the address it was signed in for, and only from the
/// sign-in this connection first used.
pub fn token_source(engine: &Engine, server: &str, url: &str) -> TokenSource {
    let (vault, server, url, pin) = (engine.connections.vault.clone(), server.to_owned(), url.to_owned(), Arc::new(SignInPin::default()));
    Arc::new(move |refresh| {
        let (vault, server, url, pin) = (vault.clone(), server.clone(), url.clone(), pin.clone());
        Box::pin(async move { vault.access_token(&server, refresh, Some(&url), Some(&pin)).await })
    })
}

/// A connection Sayzen answers itself (Google): its tools and how to call them.
pub fn local_server(engine: &Engine, connection: &str, server: &str) -> Option<(Vec<Value>, LocalHandler)> {
    let service = catalog::entry(connection)?.google()?;
    let (vault, server, pin) = (engine.connections.vault.clone(), server.to_owned(), Arc::new(SignInPin::default()));
    let token: TokenSource = Arc::new(move |refresh| {
        let (vault, server, pin) = (vault.clone(), server.clone(), pin.clone());
        Box::pin(async move { vault.access_token(&server, refresh, None, Some(&pin)).await })
    });
    let api = Arc::new(google::Api::new(service, token));
    let handler: LocalHandler = Arc::new(move |name, arguments| {
        let api = api.clone();
        Box::pin(async move { api.call(&name, &arguments).await })
    });
    Some((service.tools(), handler))
}
