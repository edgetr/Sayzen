//! Optional account. Tokens stay in the native credential store (DPAPI-backed on Windows).
use super::{
    connections::oauth::{self, LoopbackPage, OAuthClient, OAuthGrant, OAuthServer},
    credentials::CredentialStore,
    error::{CommandError, CommandResult},
    Engine, Platform, Surface,
};
use base64::Engine as _;
use reqwest::Url;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
    time::Duration,
};

pub fn error(code: &'static str, message: &str) -> CommandError {
    CommandError {
        kind: "account",
        code,
        message: message.into(),
        retryable: false,
    }
}
fn network() -> CommandError {
    error(
        "account_sign_in_needed",
        "The account service didn't answer. Try again.",
    )
}
#[derive(Clone, PartialEq)]
pub struct Configuration {
    pub issuer: String,
    pub client_id: String,
    pub convex_url: String,
}
impl Configuration {
    pub fn new(issuer: &str, client: &str, convex: &str) -> Option<Self> {
        fn origin(s: &str) -> Option<String> {
            let u = Url::parse(s.trim()).ok()?;
            (oauth::is_secure(&u)
                && u.username().is_empty()
                && u.password().is_none()
                && u.query().is_none()
                && u.fragment().is_none()
                && u.path() == "/")
                .then(|| u.as_str().trim_end_matches('/').into())
        }
        let client = client.trim();
        if client.is_empty()
            || client.len() > 200
            || !client
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
        {
            return None;
        }
        Some(Self {
            issuer: origin(issuer)?,
            client_id: client.into(),
            convex_url: origin(convex)?,
        })
    }
    pub fn current() -> Option<Self> {
        Self::new(
            option_env!("SAYZEN_CLERK_FRONTEND_API")?,
            option_env!("SAYZEN_CLERK_CLIENT_ID")?,
            option_env!("SAYZEN_CONVEX_URL")?,
        )
    }
    pub fn server(&self) -> OAuthServer {
        OAuthServer {
            authorization_endpoint: format!("{}/oauth/authorize", self.issuer),
            token_endpoint: format!("{}/oauth/token", self.issuer),
            revocation_endpoint: Some(format!("{}/oauth/token/revoke", self.issuer)),
            scopes: Self::scopes(),
            ..Default::default()
        }
    }
    pub fn scopes() -> Vec<String> {
        ["openid", "email", "profile", "offline_access"]
            .map(str::to_owned)
            .to_vec()
    }
    pub fn client(&self) -> OAuthClient {
        OAuthClient {
            id: self.client_id.clone(),
            secret: None,
            auth_method: "none".into(),
        }
    }
    pub fn relay_url(&self, raw: &str) -> Option<Url> {
        let u = Url::parse(raw).ok()?;
        let base = Url::parse(&self.convex_url).ok()?;
        (u.host_str() == base.host_str()
            && u.port() == base.port()
            && u.scheme()
                == if base.scheme() == "https" {
                    "wss"
                } else {
                    "ws"
                }
            && u.username().is_empty()
            && u.password().is_none()
            && u.query().is_none()
            && u.fragment().is_none()
            && regex::Regex::new(r"^/api/[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?/sync$")
                .unwrap()
                .is_match(u.path()))
        .then_some(u)
    }
}
#[derive(Clone)]
pub struct IDToken {
    pub raw: String,
    pub claims: Value,
}
impl IDToken {
    pub fn parse(raw: &str) -> Option<Self> {
        let p = raw.split('.').collect::<Vec<_>>();
        if p.len() != 3 {
            return None;
        }
        let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .decode(p[1])
            .ok()?;
        let claims: Value = serde_json::from_slice(&bytes).ok()?;
        if claims["iss"].as_str().is_none()
            || claims["sub"].as_str().is_none_or(str::is_empty)
            || claims["exp"].as_f64().is_none()
        {
            return None;
        }
        Some(Self {
            raw: raw.into(),
            claims,
        })
    }
    pub fn matches(&self, c: &Configuration) -> bool {
        self.claims["iss"]
            .as_str()
            .is_some_and(|s| s.trim_end_matches('/') == c.issuer)
            && (self.claims["aud"] == c.client_id
                || self.claims["aud"]
                    .as_array()
                    .is_some_and(|a| a.iter().any(|v| v == &c.client_id)))
    }
}
#[derive(Clone, Serialize, Deserialize)]
pub struct Session {
    pub grant: OAuthGrant,
    pub issuer: String,
    pub client_id: String,
    pub subject: String,
    pub email: Option<String>,
    pub name: Option<String>,
}
impl Session {
    fn from(grant: OAuthGrant, c: &Configuration) -> Result<Self, CommandError> {
        let t = grant
            .id_token
            .as_deref()
            .and_then(IDToken::parse)
            .filter(|t| t.matches(c))
            .ok_or(error(
                "account_wrong_token",
                "The sign-in didn't come from Sayzen's account service.",
            ))?;
        Ok(Self {
            issuer: c.issuer.clone(),
            client_id: c.client_id.clone(),
            subject: t.claims["sub"].as_str().unwrap().into(),
            email: t.claims["email"].as_str().map(str::to_owned),
            name: t.claims["name"].as_str().map(str::to_owned).or_else(|| {
                let name=[t.claims["given_name"].as_str().unwrap_or(""),t.claims["family_name"].as_str().unwrap_or("")].join(" ").trim().to_owned();
                (!name.is_empty()).then_some(name)
            }),
            grant,
        })
    }
    fn belongs(&self, c: &Configuration) -> bool {
        self.issuer == c.issuer && self.client_id == c.client_id
    }
}
#[derive(Default)]
struct State {
    /// Changes when the saved session does (a sign-in saved, a sign-out): a refresh begun before is stale.
    generation: u64,
    /// Changes when a sign-in starts or is cancelled: tells sign-in attempts apart, without touching `generation`.
    attempt: u64,
    signing: Option<tokio::sync::watch::Sender<bool>>,
    expired: bool,
}
pub struct Account {
    pub configuration: Option<Configuration>,
    store: Arc<CredentialStore>,
    pub platform: Arc<dyn Platform>,
    state: Mutex<State>,
    refresh: tokio::sync::Mutex<()>,
    pub placeholders: Mutex<super::account_relay::Placeholders>,
    pub relay: super::account_relay::Relay,
}
impl Account {
    pub fn new(store: Arc<CredentialStore>, platform: Arc<dyn Platform>) -> Self {
        Self {
            configuration: Configuration::current(),
            store,
            platform,
            state: Mutex::default(),
            refresh: Default::default(),
            placeholders: Mutex::default(),
            relay: Default::default(),
        }
    }
    pub fn session(&self) -> Option<Session> {
        self.store
            .read("account")
            .ok()
            .flatten()
            .and_then(|b| serde_json::from_slice(&b).ok())
    }
    pub fn status(&self) -> Value {
        let s = self.session();
        let current = s
            .as_ref()
            .filter(|s| self.configuration.as_ref().is_some_and(|c| s.belongs(c)));
        let state = self.state.lock().unwrap();
        json!({"configured":self.configuration.is_some(),"signed_in":current.is_some(),"signing_in":state.signing.is_some(),
            "expired":state.expired || (s.is_some() && current.is_none()),"email":current.and_then(|s|s.email.as_ref()),"name":current.and_then(|s|s.name.as_ref()),
            "user_id":current.map(|s|&s.subject),"convex_url":self.configuration.as_ref().map(|c|&c.convex_url)})
    }
    pub fn changed(&self) {
        self.platform
            .emit(Some(Surface::Main), "account-changed", self.status())
    }
    fn save(&self, s: &Session) -> Result<(), CommandError> {
        self.store
            .write("account", &serde_json::to_vec(s).map_err(|_| network())?)
    }
    pub async fn token(&self, force: bool) -> Result<IDToken, CommandError> {
        let _one = self.refresh.lock().await;
        let c = self.configuration.as_ref().ok_or(error(
            "account_not_configured",
            "This build of Sayzen has no account set up.",
        ))?;
        let s = self.session().ok_or(error(
            "account_signed_out",
            "Sign in to Sayzen's account first (Settings › Account).",
        ))?;
        if !s.belongs(c) {
            return Err(error(
                "account_sign_in_needed",
                "Sign in again (Settings › Account).",
            ));
        }
        let generation = self.state.lock().unwrap().generation;
        let current = s
            .grant
            .id_token
            .as_deref()
            .and_then(IDToken::parse)
            .filter(|t| t.matches(c) && t.claims["sub"] == s.subject);
        if let Some(t) = current.clone() {
            if t.claims["exp"].as_f64().unwrap() - oauth::now() > 600.
                && !(force && oauth::now() - t.claims["iat"].as_f64().unwrap_or(0.) > 60.)
            {
                return Ok(t);
            }
        }
        let grant = match oauth::refresh(&s.grant).await {
            Ok(g) => g,
            Err(e) => {
                if e == super::tools::McpError::OAuth(oauth::OAuthError::SignInNeeded) {
                    {
                        let mut state = self.state.lock().unwrap();
                        if state.generation == generation {
                            state.expired = true;
                        }
                    }
                    self.changed();
                } else if let Some(t) = current.filter(|t| t.claims["exp"].as_f64().unwrap_or(0.) - oauth::now() > 30.) {
                    // The network failed, not the account: the token in hand still works for a while (the Mac's placeholder()).
                    return Ok(t);
                }
                return Err(network());
            }
        };
        let mut next = Session::from(grant, c)?;
        if next.email.is_none() { next.email=s.email.clone(); }
        if next.subject != s.subject {
            return Err(error(
                "account_sign_in_needed",
                "Sign in again (Settings › Account).",
            ));
        }
        {
            let state = self.state.lock().unwrap();
            if state.generation != generation {
                return Err(error("account_signed_out", "Signed out."));
            }
            self.save(&next)?;
        }
        self.changed();
        IDToken::parse(next.grant.id_token.as_deref().unwrap()).ok_or_else(network)
    }
    fn end(&self) {
        self.relay.close_all();
        self.placeholders.lock().unwrap().clear();
    }
    pub async fn sign_in(&self) -> CommandResult {
        self.sign_in_with(|url| {
            self.platform
                .open_url(url)
                .map_err(|_| super::tools::McpError::Network)
        })
        .await
    }
    pub async fn sign_in_with(
        &self,
        open: impl FnOnce(&str) -> Result<(), super::tools::McpError>,
    ) -> CommandResult {
        let c = self.configuration.as_ref().ok_or(error(
            "account_not_configured",
            "This build of Sayzen has no account set up.",
        ))?;
        let (tx, mut rx) = tokio::sync::watch::channel(false);
        let attempt = {
            let mut s = self.state.lock().unwrap();
            if s.signing.is_some() {
                return Err(error(
                    "account_busy",
                    "Sayzen is already waiting for this sign-in in your browser.",
                ));
            }
            s.attempt += 1;
            s.signing = Some(tx);
            s.attempt
        };
        self.changed();
        let server = c.server();
        let scopes = Configuration::scopes();
        let extra = BTreeMap::new();
        let result = tokio::select! {
            _=rx.changed()=>Ok(None),
            r=oauth::sign_in(&server,Some(c.client()),&scopes,None,&extra,
                LoopbackPage {title:"Sayzen".into(),done:self.platform.menu_text("account_page.done"),failed:self.platform.menu_text("account_page.failed")},
                open,Duration::from_secs(300)) =>match r {
                    Ok(grant)=>Ok(Some(grant)),
                    Err(super::tools::McpError::OAuth(oauth::OAuthError::Cancelled))=>Ok(None),
                    // The browser or the service didn't finish the sign-in (declined, timed out, a mismatched answer).
                    Err(_)=>Err(error("account_sign_in_failed","The sign-in wasn't finished. Try again.")),
                }
        };
        let previous = self.session();
        let mut replaced = false;
        let result = result.and_then(|g| g.map(|g|Session::from(g,c)).transpose()).and_then(|next| {
            let Some(next)=next else { return Ok(()); };
            let mut state = self.state.lock().unwrap();
            if state.attempt != attempt {
                return Err(network());
            }
            // Another person, or a session of another configuration: their sockets close and their grant is revoked.
            // The same person signing in again keeps the shared note's connection (the Mac's condition).
            replaced = previous.as_ref().is_some_and(|p| p.subject != next.subject || !p.belongs(c));
            if replaced { self.end(); }
            // A refresh begun before this sign-in must not write over it.
            state.generation += 1;
            self.save(&next)?;
            state.expired = false;
            Ok(())
        });
        {
            let mut state = self.state.lock().unwrap();
            if state.attempt == attempt {
                state.signing = None;
            }
        }
        self.changed();
        if result.is_ok() && replaced {
            if let Some(s) = previous {
                oauth::revoke(&s.grant).await;
            }
        }
        result.map_err(|mut e| { e.kind="account";e })?;
        Ok(self.status())
    }
    pub async fn sign_out(&self) -> CommandResult {
        let previous = {
            let mut s = self.state.lock().unwrap();
            s.generation += 1;
            s.attempt += 1;
            if let Some(tx) = s.signing.take() {
                let _ = tx.send(true);
            }
            self.end();
            let old = self.session();
            self.store.remove("account")?;
            s.expired = false;
            old
        };
        self.changed();
        if let Some(s) = previous {
            oauth::revoke(&s.grant).await;
        }
        Ok(self.status())
    }
    pub fn owns(&self, link: &Value) -> bool {
        self.session().is_some_and(|s| {
            self.configuration.as_ref().is_some_and(|c| {
                s.belongs(c) && link["account"] == s.subject && link["deployment"] == c.convex_url
            })
        })
    }
    pub fn link(&self, args: &Value) -> Result<Value, CommandError> {
        let c = self.configuration.as_ref().ok_or(error(
            "account_not_configured",
            "This build has no account set up.",
        ))?;
        let s = self.session().filter(|s| s.belongs(c)).ok_or(error(
            "account_signed_out",
            "Sign in first (Settings › Account).",
        ))?;
        let id = args["shared_id"].as_str().unwrap_or("");
        let role = args["role"].as_str().unwrap_or("");
        if id.is_empty()
            || id.len() > 64
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b))
            || !["owner", "editor", "viewer"].contains(&role)
        {
            return Err(super::notes::invalid("That isn't a shared note or role."));
        }
        Ok(
            json!({"id":id,"role":role,"account":s.subject,"deployment":c.convex_url,"version":args["version"].as_i64().unwrap_or(0).max(0),
            "revision":args["revision"].as_i64().unwrap_or(0).max(0),"owner_name":args["owner_name"].as_str().map(|s|s.chars().take(200).collect::<String>()),
            "owner_email":args["owner_email"].as_str().map(|s|s.chars().take(254).collect::<String>()),"linked_at":super::notes::now()}),
        )
    }
    pub async fn call(&self, kind: &str, path: &str, args: Value) -> CommandResult {
        let c = self.configuration.as_ref().ok_or_else(network)?;
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(40))
            .build()
            .map_err(|_| network())?;
        for attempt in 0..2 {
            let token = self.token(attempt == 1).await?;
            let mut response = client
                .post(format!("{}/api/{}", c.convex_url, kind))
                .header("Authorization", format!("Bearer {}", token.raw))
                .header("Content-Type", "application/json")
                .body(json!({"path":path,"args":args,"format":"json"}).to_string())
                .send()
                .await
                .map_err(|_| network())?;
            let status = response.status();
            let mut data = Vec::new();
            while let Some(chunk) = response.chunk().await.map_err(|_| network())? {
                if data.len() + chunk.len() > 16 * 1024 * 1024 {
                    return Err(network());
                }
                data.extend_from_slice(&chunk);
            }
            let reply: Value = serde_json::from_slice(&data).map_err(|_| network())?;
            if reply["status"] == "success" {
                return Ok(reply["value"].clone());
            }
            if (status.as_u16() == 401 || reply["errorData"]["code"] == "signed_out")
                && attempt == 0
            {
                continue;
            }
            let code = match reply["errorData"]["code"].as_str() {
                Some("stale") => "stale",
                Some("lossy") => "lossy",
                Some("forbidden") => "forbidden",
                Some("not_found") => "not_found",
                Some("signed_out") => "signed_out",
                Some("invalid") => "invalid",
                Some("invalid_email") => "invalid_email",
                Some("self") => "self",
                Some("already_member") => "already_member",
                Some("limit") => "limit",
                _ => "server",
            };
            // Service words can echo credentials: remove grant tokens before returning them.
            let mut message = reply["errorData"]["message"]
                .as_str()
                .unwrap_or("The shared notes' server refused that change.")
                .to_owned();
            message = message.replace(&token.raw, "[sign-in]");
            if let Some(session) = self.session() {
                for secret in [
                    Some(session.grant.access_token),
                    session.grant.refresh_token,
                    session.grant.id_token,
                ]
                .into_iter()
                .flatten()
                {
                    if !secret.is_empty() {
                        message = message.replace(&secret, "[sign-in]");
                    }
                }
            }
            message = self.placeholders.lock().unwrap().scrub(&message);
            return Err(super::notes::error(code, &message));
        }
        Err(network())
    }
}
pub async fn invoke(
    engine: &Arc<Engine>,
    name: &str,
    args: &Value,
    surface: Surface,
) -> Option<CommandResult> {
    if ![
        "account_status",
        "account_sign_in",
        "account_cancel_sign_in",
        "account_sign_out",
        "account_token",
        "account_relay_open",
        "account_relay_send",
        "account_relay_close",
        "notes_link_shared",
        "notes_unlink_shared",
        "notes_sync_shared",
    ]
    .contains(&name)
    {
        return None;
    }
    if surface != Surface::Main {
        return Some(Err(CommandError::forbidden(
            "The account is used from the main window.",
        )));
    }
    let a = &engine.account;
    Some(
        async {
            match name {
                "account_status" => Ok(a.status()),
                "account_sign_in" => a.sign_in().await,
                "account_sign_out" => a.sign_out().await,
                "account_cancel_sign_in" => {
                    {
                        let mut s = a.state.lock().unwrap();
                        // Ends the attempt only: a refresh under way keeps its rotated grant.
                        s.attempt += 1;
                        if let Some(tx) = s.signing.take() {
                            let _ = tx.send(true);
                        }
                    }
                    a.changed();
                    Ok(a.status())
                }
                "account_token" => {
                    let token = match a.token(args["force"] == true).await {
                        Ok(t) => Some(a.placeholders.lock().unwrap().issue(&t)),
                        Err(_) => None,
                    };
                    Ok(json!({"token":token}))
                }
                "account_relay_open" => {
                    let url = args["url"]
                        .as_str()
                        .filter(|s| s.len() <= 300)
                        .ok_or_else(network)?;
                    super::account_relay::open(engine, url)
                }
                "account_relay_send" => {
                    a.relay.send(
                        args["socket"].as_u64().unwrap_or(0),
                        args["data"].as_str().unwrap_or(""),
                    );
                    Ok(Value::Null)
                }
                "account_relay_close" => {
                    let requested = args["code"].as_u64().unwrap_or(1000);
                    let code = if requested == 1000 || (3000..=4999).contains(&requested) {
                        requested as u16
                    } else {
                        1000
                    };
                    a.relay.close_with(
                        args["socket"].as_u64().unwrap_or(0),
                        code,
                        args["reason"]
                            .as_str()
                            .unwrap_or("")
                            .chars()
                            .scan(0usize, |used, c| {
                                *used += c.len_utf8();
                                (*used <= 120).then_some(c)
                            })
                            .collect(),
                    );
                    Ok(Value::Null)
                }
                "notes_link_shared" | "notes_unlink_shared" => {
                    let id = super::notes::id(args)?;
                    let link = if name == "notes_link_shared" {
                        a.link(args)?
                    } else {
                        Value::Null
                    };
                    let n = engine.notes.set_shared(id, link)?;
                    super::notes::notify(engine, id, "sharing");
                    Ok(n.payload())
                }
                _ => {
                    let link = a.link(args)?;
                    let n = engine.notes.apply_shared(
                        link,
                        args["title"].as_str().unwrap_or(""),
                        args["markdown"]
                            .as_str()
                            .ok_or_else(|| super::notes::invalid("The note's text is missing."))?,
                        args["kind"].as_str().unwrap_or("note"),
                        shared_meeting(&args["meeting"]),
                    )?;
                    super::notes::notify(engine, &n.id, "shared");
                    Ok(n.payload())
                }
            }
        }
        .await,
    )
}
pub fn shared_meeting(raw: &Value) -> Value {
    if !raw.is_object() {
        return Value::Null;
    }
    let mut out = json!({"version":1,"shared":true,"service_name":raw["service_name"].as_str().unwrap_or("").chars().take(80).collect::<String>(),
        "transcript":raw["transcript"].as_array().map(|a|a.iter().take(5000).filter_map(|t|Some(json!({"speaker":if t["speaker"]=="you"{"you"}else{"them"},"start":t["start"].as_f64()?,"end":t["end"].as_f64()?,"text":t["text"].as_str()?.chars().take(20000).collect::<String>()}))).collect::<Vec<_>>()).unwrap_or_default()});
    for key in ["started_at", "duration_ms"] {
        if raw[key].is_number() {
            out[key] = raw[key].clone();
        }
    }
    out
}
#[cfg(test)]
mod tests;

/// Native tools edit the server first: append is relative to its current end; replacement checks the copy's version.
pub async fn shared_edit(
    engine: &Engine,
    name: &str,
    args: &Value,
) -> Result<String, CommandError> {
    let note = engine.notes.note(super::notes::id(args)?)?;
    let link = &note.shared;
    let a = &engine.account;
    if !a.owns(link) {
        return Err(super::notes::invalid(
            "Sign in to this shared note's account to change it.",
        ));
    }
    if link["role"] == "viewer" {
        return Err(super::notes::invalid("This note is shared to read only."));
    }
    let append = name == "notes_append";
    let text = if append {
        args["text"].as_str().unwrap_or("").trim()
    } else {
        args["body"]
            .as_str()
            .ok_or_else(|| super::notes::invalid("Give the note's complete new text as body."))?
    };
    let body = super::notes::valid_body(text)?;
    if append && body.is_empty() {
        return Err(super::notes::invalid("There's nothing to add."));
    }
    let title = args["title"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .map(super::notes::valid_title)
        .transpose()?;
    let mut call = json!({"id":link["id"],"markdown":body});
    if !append {
        call["version"] = link["version"].clone();
        if let Some(t) = &title {
            call["title"] = json!(t);
        }
    }
    let result = a
        .call(
            "mutation",
            if append {
                "notes:appendText"
            } else {
                "notes:replaceText"
            },
            call,
        )
        .await;
    let reply = match result {
        Err(e) if e.code == "stale" => {
            if let Ok(current) = a
                .call("query", "notes:content", json!({"id":link["id"]}))
                .await
            {
                if let Some(body) = current["markdown"].as_str() {
                    let mut next = link.clone();
                    next["version"] = current["version"].clone();
                    let _ = engine.notes.apply_shared(
                        next,
                        current["title"].as_str().unwrap_or(&note.title),
                        body,
                        &note.kind,
                        Value::Null,
                    );
                    super::notes::notify(engine, &note.id, "shared");
                }
            }
            return Err(super::notes::invalid("Someone changed this shared note. Read the note again (notes_read) and make the edit on its current text."));
        }
        other => other?,
    };
    let body = reply["markdown"]
        .as_str()
        .ok_or_else(|| super::notes::invalid("The server didn't say what the note is now."))?;
    if !reply["version"].is_number() {
        return Err(super::notes::invalid(
            "The server didn't say what the note is now.",
        ));
    }
    let mut next = link.clone();
    next["version"] = reply["version"].clone();
    let saved = engine.notes.apply_shared(
        next,
        title.as_deref().unwrap_or(&note.title),
        body,
        &note.kind,
        Value::Null,
    )?;
    super::notes::notify(engine, &saved.id, "shared");
    let mut out = json!({"id":saved.id,"title":saved.title,"undoable":false,"shared":true});
    out[if append { "appended" } else { "edited" }] = true.into();
    Ok(out.to_string())
}
