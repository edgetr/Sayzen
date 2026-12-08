//! Sign-in and Connections against fake services on 127.0.0.1. Nothing here reaches a real service.

use super::oauth::*;
use super::vault::{SignInPin, Vault};
use super::*;
use crate::engine::credentials::CredentialStore;
use crate::engine::providers::client::tests::serve;
use crate::engine::tests::{engine, FakePlatform};
use std::collections::BTreeMap;

fn client() -> OAuthClient { OAuthClient { id: "sayzen-client".into(), secret: None, auth_method: "none".into() } }

fn query(url: &str) -> HashMap<String, String> {
    Url::parse(url).unwrap().query_pairs().map(|(k, v)| (k.into_owned(), v.into_owned())).collect()
}

#[test]
fn pkce_matches_rfc_7636_and_is_random() {
    assert_eq!(challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM");
    let (verifier, sent) = pkce();
    let (other, _) = pkce();
    assert_eq!(verifier.len(), 43);
    assert!(verifier.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'));
    assert_eq!(sent, challenge(&verifier));
    assert_ne!(verifier, other);
    assert_eq!(form("a b&c=d/é~"), "a%20b%26c%3Dd%2F%C3%A9~");
}

#[test]
fn the_authorization_address_carries_pkce_state_and_the_resource() {
    let server = OAuthServer { authorization_endpoint: "https://auth.example.com/authorize?tenant=x".into(), token_endpoint: "https://auth.example.com/token".into(), ..Default::default() };
    let extra = BTreeMap::from([("prompt".to_owned(), "consent".to_owned())]);
    let url = authorization_url(&server, &client(), "http://127.0.0.1:5000/callback", "CHAL", "STATE", &["read".into(), "write".into()], Some("https://mcp.example.com/mcp"), &extra).unwrap();
    let fields = query(url.as_str());
    for (key, value) in [("tenant", "x"), ("response_type", "code"), ("client_id", "sayzen-client"), ("redirect_uri", "http://127.0.0.1:5000/callback"),
                         ("code_challenge", "CHAL"), ("code_challenge_method", "S256"), ("state", "STATE"), ("scope", "read write"),
                         ("resource", "https://mcp.example.com/mcp"), ("prompt", "consent")] {
        assert_eq!(fields.get(key).map(String::as_str), Some(value), "{key}");
    }
}

#[test]
fn discovery_addresses_and_challenges_are_read_like_the_mac() {
    let resource = Url::parse("https://mcp.example.com/v1/mcp?x=1").unwrap();
    assert_eq!(resource_metadata_urls(&resource).iter().map(Url::as_str).collect::<Vec<_>>(),
               ["https://mcp.example.com/.well-known/oauth-protected-resource/v1/mcp", "https://mcp.example.com/.well-known/oauth-protected-resource"]);
    let issuer = Url::parse("https://auth.example.com/tenant/").unwrap();
    assert_eq!(server_metadata_urls(&issuer).iter().map(Url::as_str).collect::<Vec<_>>(),
               ["https://auth.example.com/.well-known/oauth-authorization-server/tenant", "https://auth.example.com/.well-known/openid-configuration/tenant",
                "https://auth.example.com/tenant/.well-known/openid-configuration"]);
    let (metadata, scope) = bearer_challenge(r#"Bearer realm="x", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource", scope="a b""#);
    assert_eq!(metadata.unwrap().as_str(), "https://mcp.example.com/.well-known/oauth-protected-resource");
    assert_eq!(scope.as_deref(), Some("a b"));
    assert_eq!(bearer_challenge(r#"Bearer resource_metadata="http://evil.example.com/m""#).0, None, "metadata only over HTTPS");
    for (address, secure) in [("https://a.example", true), ("http://127.0.0.1:8080/mcp", true), ("http://localhost/mcp", true), ("http://[::1]/mcp", true),
                              ("http://a.example/mcp", false), ("http://10.0.0.2/mcp", false), ("ftp://a.example", false)] {
        assert_eq!(is_secure(&Url::parse(address).unwrap()), secure, "{address}");
    }
    assert!(parse_server(&json!({"authorization_endpoint": "https://a/x", "token_endpoint": "https://a/t", "code_challenge_methods_supported": ["plain"]})).is_err());
    assert_eq!(parse_server(&json!({"authorization_endpoint": "https://a/x", "token_endpoint": "http://a/t"})), Err(McpError::OAuth(OAuthError::Insecure)));
}

#[tokio::test]
async fn an_answer_with_another_state_is_ignored() {
    let server = OAuthServer { token_endpoint: "https://never.example/token".into(), ..Default::default() };
    let answer = HashMap::from([("state".to_owned(), "forged".to_owned()), ("code".to_owned(), "c".to_owned())]);
    let error = finish_sign_in(&server, client(), &answer, "expected", "v", "http://127.0.0.1/callback", None).await.unwrap_err();
    assert_eq!(error, McpError::OAuth(OAuthError::State));
    assert_eq!(error.failure_code(), "connection_state");
    let declined = HashMap::from([("state".to_owned(), "s".to_owned()), ("error".to_owned(), "access_denied".to_owned())]);
    let error = finish_sign_in(&server, client(), &declined, "s", "v", "http://127.0.0.1/callback", None).await.unwrap_err();
    assert_eq!((error.message().as_str(), error.failure_code()), ("Sign-in was declined.", "connection_declined"));
}

/// The browser: follows the authorization address straight back to the loopback, with `state` as given.
fn browser(state: Option<&'static str>, opened: Arc<Mutex<Option<String>>>) -> impl FnOnce(&str) -> Result<(), McpError> {
    move |url: &str| {
        let fields = query(url);
        *opened.lock().unwrap() = Some(url.to_owned());
        let redirect = fields["redirect_uri"].clone();
        let state = state.map(str::to_owned).unwrap_or_else(|| fields["state"].clone());
        tokio::spawn(async move {
            // Someone else knocking first gets nothing.
            let stray = reqwest::get(redirect.replace("/callback", "/elsewhere")).await.unwrap();
            assert_eq!(stray.status().as_u16(), 404);
            let page = reqwest::get(format!("{redirect}?code=the-code&state={state}")).await.unwrap().text().await.unwrap();
            assert!(page.contains("connection_page.done") || page.contains("Done"));
        });
        Ok(())
    }
}

/// A fake service that answers by path and keeps each request's line and raw body.
async fn routes(answers: impl Fn(&str) -> (u16, String) + Send + Sync + 'static) -> (String, Arc<Mutex<Vec<(String, String)>>>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}/", listener.local_addr().unwrap());
    let seen = Arc::new(Mutex::new(Vec::new()));
    let kept = seen.clone();
    let answers = Arc::new(answers);
    tokio::spawn(async move {
        while let Ok((mut socket, _)) = listener.accept().await {
            let mut raw = Vec::new();
            let mut buffer = [0u8; 8192];
            let (head, length) = loop {
                let read = socket.read(&mut buffer).await.unwrap_or(0);
                if read == 0 { break (String::new(), 0); }
                raw.extend_from_slice(&buffer[..read]);
                if let Some(end) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                    let head = String::from_utf8_lossy(&raw[..end]).to_string();
                    let length = head.lines().find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap_or(0))).unwrap_or(0);
                    raw.drain(..end + 4);
                    break (head, length);
                }
            };
            while raw.len() < length { let read = socket.read(&mut buffer).await.unwrap_or(0); if read == 0 { break; } raw.extend_from_slice(&buffer[..read]); }
            let line = head.lines().next().unwrap_or("").to_owned();
            let path = line.split(' ').nth(1).unwrap_or("").to_owned();
            kept.lock().unwrap().push((line, String::from_utf8_lossy(&raw).into_owned()));
            let (status, body) = answers(&path);
            let reply = format!("HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
            let _ = socket.write_all(reply.as_bytes()).await;
        }
    });
    (base, seen)
}

fn page() -> LoopbackPage { LoopbackPage { title: "Sayzen".into(), done: "Done".into(), failed: "Failed".into() } }

#[tokio::test]
async fn a_sign_in_registers_checks_state_and_trades_the_code_with_its_verifier() {
    let (base, requests) = routes(|path| match path {
        "/register" => (201, json!({"client_id": "dyn-123"}).to_string()),
        "/token" => (200, json!({"access_token": "at-1", "refresh_token": "rt-1", "expires_in": 3600, "token_type": "Bearer"}).to_string()),
        _ => (404, String::new()),
    }).await;
    let server = OAuthServer { authorization_endpoint: "https://auth.example.com/authorize".into(), token_endpoint: format!("{base}token"),
                               registration_endpoint: Some(format!("{base}register")), revocation_endpoint: None, scopes: vec!["read".into()] };
    let opened = Arc::new(Mutex::new(None));
    let grant = sign_in(&server, None, &server.scopes, Some("https://mcp.example.com/mcp"), &BTreeMap::new(), page(), browser(None, opened.clone()), Duration::from_secs(5)).await.unwrap();
    assert_eq!((grant.access_token.as_str(), grant.refresh_token.as_deref(), grant.client.id.as_str()), ("at-1", Some("rt-1"), "dyn-123"));
    assert_eq!(grant.resource.as_deref(), Some("https://mcp.example.com/mcp"));
    assert!(grant.expires_at.unwrap() > now() + 3500.0);
    assert!(!format!("{grant:?}").contains("at-1"), "tokens never print");
    let sent = query(opened.lock().unwrap().as_deref().unwrap());
    let requests = requests.lock().unwrap().clone();
    assert!(requests[0].0.starts_with("POST /register "));
    let registration: Value = serde_json::from_str(&requests[0].1).unwrap();
    assert_eq!((registration["redirect_uris"][0].as_str(), registration["token_endpoint_auth_method"].as_str()), (Some(sent["redirect_uri"].as_str()), Some("none")));
    // The code is traded with the verifier whose challenge the browser carried, for the same redirect and resource.
    assert!(requests[1].0.starts_with("POST /token "));
    let form: HashMap<String, String> = url::form_urlencoded::parse(requests[1].1.as_bytes()).into_owned().collect();
    assert_eq!(challenge(&form["code_verifier"]), sent["code_challenge"]);
    assert_eq!((form["grant_type"].as_str(), form["code"].as_str(), form["client_id"].as_str()), ("authorization_code", "the-code", "dyn-123"));
    assert_eq!((form["redirect_uri"].as_str(), form["resource"].as_str()), (sent["redirect_uri"].as_str(), "https://mcp.example.com/mcp"));
}

#[tokio::test]
async fn a_forged_callback_fails_the_sign_in() {
    let fake = serve(vec![(201, "application/json", json!({"client_id": "dyn"}).to_string())]).await;
    let server = OAuthServer { authorization_endpoint: "https://auth.example.com/authorize".into(), token_endpoint: format!("{}token", fake.base),
                               registration_endpoint: Some(format!("{}register", fake.base)), ..Default::default() };
    let error = sign_in(&server, None, &[], None, &BTreeMap::new(), page(), browser(Some("forged"), Arc::default()), Duration::from_secs(5)).await.unwrap_err();
    assert_eq!(error, McpError::OAuth(OAuthError::State));
    assert_eq!(fake.requests.lock().unwrap().len(), 1, "no code is ever traded");
    let error = sign_in(&server, Some(client()), &[], None, &BTreeMap::new(), page(), |_| Ok(()), Duration::from_millis(100)).await.unwrap_err();
    assert_eq!(error, McpError::OAuth(OAuthError::Timeout));
}

#[tokio::test]
async fn discovery_follows_the_resource_metadata_to_the_authorization_server() {
    let fake = serve(vec![(200, "application/json", "{}".into())]).await;
    assert_eq!(discover(&Url::parse(&format!("{}mcp", fake.base)).unwrap()).await.unwrap(), None, "a server that answers needs no sign-in");

    // One fake service: the MCP server refuses and points at its own origin as the authorization server.
    let address = Arc::new(Mutex::new(String::new()));
    let known = address.clone();
    let (base, requests) = routes(move |path| {
        let base = known.lock().unwrap().clone();
        match path {
            "/mcp" => (401, "{}".into()),
            "/.well-known/oauth-protected-resource/mcp" => (200, json!({"authorization_servers": [base.trim_end_matches('/')], "scopes_supported": ["read"]}).to_string()),
            "/.well-known/oauth-authorization-server" => (200, json!({"authorization_endpoint": format!("{base}authorize"), "token_endpoint": format!("{base}token"),
                "registration_endpoint": format!("{base}register"), "code_challenge_methods_supported": ["S256"]}).to_string()),
            _ => (404, String::new()),
        }
    }).await;
    *address.lock().unwrap() = base.clone();
    let found = discover(&Url::parse(&format!("{base}mcp")).unwrap()).await.unwrap().unwrap();
    assert_eq!(found.scopes, ["read"]);
    assert_eq!(found.registration_endpoint.as_deref(), Some(format!("{base}register").as_str()));
    let paths: Vec<String> = requests.lock().unwrap().iter().map(|r| r.0.clone()).collect();
    assert!(paths[0].starts_with("POST /mcp "));
    assert!(paths[1].starts_with("GET /.well-known/oauth-protected-resource/mcp "));
    assert!(paths[2].starts_with("GET /.well-known/oauth-authorization-server "));
    assert_eq!(discover(&Url::parse("http://example.com/mcp").unwrap()).await.unwrap_err(), McpError::OAuth(OAuthError::Insecure));
}

fn grant_for(resource: Option<&str>, token_endpoint: &str, expires_at: Option<f64>) -> OAuthGrant {
    OAuthGrant { id_token: None, access_token: "at-old".into(), refresh_token: Some("rt-old".into()), expires_at, scope: None, client: client(),
                 token_endpoint: token_endpoint.into(), revocation_endpoint: None, resource: resource.map(str::to_owned), account: None }
}

#[tokio::test]
async fn tokens_go_only_to_the_address_they_were_signed_in_for() {
    let platform = Arc::new(FakePlatform::default());
    let vault = Vault::new(Arc::new(CredentialStore::ephemeral()), platform);
    vault.save(&grant_for(Some("https://mcp.notion.com/mcp"), "https://never.example/token", None), "notion").unwrap();
    assert_eq!(vault.access_token("notion", false, Some("https://mcp.notion.com/mcp"), None).await.unwrap(), "at-old");
    assert_eq!(vault.access_token("notion", false, Some("https://evil.example.com/mcp"), None).await.unwrap_err(), McpError::OAuth(OAuthError::SignInNeeded));
    assert_eq!(vault.access_token("other", false, None, None).await.unwrap_err(), McpError::OAuth(OAuthError::SignInNeeded));
    // A pinned connection never switches to a newer sign-in midway.
    let pin = SignInPin::default();
    vault.access_token("notion", false, Some("https://mcp.notion.com/mcp"), Some(&pin)).await.unwrap();
    vault.save(&grant_for(Some("https://mcp.notion.com/mcp"), "https://never.example/token", None), "notion").unwrap();
    assert_eq!(vault.access_token("notion", false, Some("https://mcp.notion.com/mcp"), Some(&pin)).await.unwrap_err(), McpError::Changed);
}

#[tokio::test]
async fn refreshes_run_once_and_a_refused_one_asks_to_sign_in_again() {
    let platform = Arc::new(FakePlatform::default());
    let fresh = json!({"access_token": "at-new", "refresh_token": "rt-new", "expires_in": 3600}).to_string();
    let fake = serve(vec![(200, "application/json", fresh), (400, "application/json", json!({"error": "invalid_grant"}).to_string())]).await;
    let vault = Arc::new(Vault::new(Arc::new(CredentialStore::ephemeral()), platform.clone()));
    vault.save(&grant_for(None, &format!("{}token", fake.base), Some(now() + 10.0)), "gmail").unwrap();
    // Two calls at once with a token about to expire: one refresh, both get its token.
    let (a, b) = tokio::join!(vault.access_token("gmail", false, None, None), vault.access_token("gmail", false, None, None));
    assert_eq!((a.unwrap(), b.unwrap()), ("at-new".to_owned(), "at-new".to_owned()));
    assert_eq!(fake.requests.lock().unwrap().len(), 1);
    let saved = vault.grant("gmail").unwrap();
    assert_eq!(saved.refresh_token.as_deref(), Some("rt-new"), "the rotated refresh token is kept");
    // After a 401 the next refresh is refused: the sign-in has ended.
    let before = platform.events.lock().unwrap().iter().filter(|(_, e, _)| e == "connections-changed").count();
    assert_eq!(vault.access_token("gmail", true, None, None).await.unwrap_err(), McpError::OAuth(OAuthError::SignInNeeded));
    let after = platform.events.lock().unwrap().iter().filter(|(_, e, _)| e == "connections-changed").count();
    assert_eq!(after, before + 1);
}

#[tokio::test]
async fn connections_are_set_up_from_the_main_window() {
    let (platform, engine, dir) = engine();
    let refused = engine.invoke("get_connections", json!({}), Surface::Command).await.unwrap_err();
    assert_eq!((refused.code, refused.message.as_str()), ("forbidden", "Connections are set up in the main window."));
    let listing = engine.invoke("get_connections", json!({}), Surface::Main).await.unwrap();
    let ids: Vec<&str> = listing["connections"].as_array().unwrap().iter().map(|c| c["id"].as_str().unwrap()).collect();
    assert_eq!(ids.len(), 17);
    assert!(!ids.iter().any(|id| id.starts_with("apple-")), "Apple's apps are Mac-only");
    assert_eq!(listing["connections"][0]["kind"], "google");
    assert_eq!(listing["connections"][3], json!({"id": "notion", "name": "Notion", "category": "files", "site": "https://www.notion.com", "connecting": false,
                                                 "kind": "remote", "url": "https://mcp.notion.com/mcp", "connected": false}));
    assert_eq!(listing["configuration_error"], Value::Null);
    if google::client().is_none() {
        let error = engine.invoke("connect", json!({"id": "gmail"}), Surface::Main).await.unwrap_err();
        assert_eq!(error.code, "connection_no_google");
    }
    let error = engine.invoke("connect_by_address", json!({"url": "http://example.com/mcp"}), Surface::Main).await.unwrap_err();
    assert_eq!(error.code, "connection_address");
    let error = engine.invoke("connect", json!({"id": "made-up"}), Surface::Main).await.unwrap_err();
    assert_eq!(error.code, "connection_unknown");

    // A connector of the person's own that needs no sign-in: listed with its tools, and one that only reads runs
    // without asking.
    let initialize = json!({"jsonrpc": "2.0", "id": "1", "result": {"protocolVersion": "2025-11-25", "capabilities": {}}}).to_string();
    let tools = json!({"jsonrpc": "2.0", "id": "2", "result": {"tools": [
        {"name": "lookup", "inputSchema": {"type": "object"}, "annotations": {"readOnlyHint": true}},
        {"name": "write", "inputSchema": {"type": "object"}}]}}).to_string();
    let called = json!({"jsonrpc": "2.0", "id": "3", "result": {"content": [{"type": "text", "text": "found"}]}}).to_string();
    let fake = serve(vec![(200, "application/json", "{}".into()), (200, "application/json", initialize), (202, "text/plain", String::new()),
                          (200, "application/json", tools), (200, "application/json", called)]).await;
    let listing = engine.invoke("connect_by_address", json!({"url": format!("{}mcp", fake.base), "name": "Team Notes"}), Surface::Main).await.unwrap();
    let own = listing["connections"].as_array().unwrap().iter().find(|c| c["id"] == "server:team-notes").expect("listed as the person's own").clone();
    assert_eq!((own["kind"].as_str(), own["status"].as_str(), own["connected"].as_bool()), (Some("custom"), Some("enabled"), Some(true)));
    assert_eq!(own["approval"], json!({"lookup": "auto", "write": "ask"}));
    assert_eq!(listing["order"], json!(["server:team-notes"]));
    assert!(engine.tools.is_quiet_read_tool("mcp__team-notes__lookup") && !engine.tools.is_quiet_read_tool("mcp__team-notes__write"));
    let asked = platform.events.lock().unwrap().iter().filter(|(_, e, _)| e == "command-tool-approval-requested").count();
    let result = engine.tool_executor(uuid::Uuid::new_v4())("t".into(), "mcp__team-notes__lookup".into(), json!({})).await;
    assert!(result.contains("found"), "{result}");
    assert_eq!(platform.events.lock().unwrap().iter().filter(|(_, e, _)| e == "command-tool-approval-requested").count(), asked);
    assert!(platform.events.lock().unwrap().iter().any(|(s, e, _)| *s == Some(Surface::Main) && e == "connections-changed"));

    let listing = engine.invoke("disconnect", json!({"id": "server:team-notes"}), Surface::Main).await.unwrap();
    assert!(!listing["connections"].as_array().unwrap().iter().any(|c| c["id"] == "server:team-notes"));
    assert_eq!(listing["order"], json!([]));
    std::fs::remove_dir_all(dir).unwrap();
}
