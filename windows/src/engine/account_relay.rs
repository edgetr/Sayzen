//! Pinned native WebSocket transport. No credential ever enters a page or diagnostic.
use super::{
    account::{error, Configuration, IDToken},
    error::CommandResult,
    Engine, Surface,
};
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, VecDeque},
    sync::{Arc, Mutex},
};
use tokio_tungstenite::tungstenite::{protocol::WebSocketConfig, Message};
const LIMIT: usize = 16 * 1024 * 1024;
#[derive(Default)]
pub struct Placeholders(VecDeque<(String, String)>);
impl Placeholders {
    pub fn issue(&mut self, t: &IDToken) -> String {
        let encode = |v: Value| super::connections::oauth::base64_url(v.to_string().as_bytes());
        let p = format!(
            "{}.{}.placeholder",
            encode(json!({"alg":"none","typ":"sayzen-placeholder"})),
            encode(
                json!({"iat":super::connections::oauth::now() as i64,"exp":t.claims["exp"],"jti":super::connections::oauth::random_token(16)})
            )
        );
        self.0.push_back((p.clone(), t.raw.clone()));
        while self.0.len() > 8 {
            self.0.pop_front();
        }
        p
    }
    pub fn clear(&mut self) {
        self.0.clear();
    }
    pub fn scrub(&self, text: &str) -> String {
        self.0.iter().fold(text.into(), |s, (p, t)| s.replace(t, p))
    }
    pub fn rewrite(&self, text: &str) -> Option<String> {
        if text.len() > LIMIT {
            return None;
        }
        let v: Value = serde_json::from_str(text).ok()?;
        if !v.is_object() {
            return None;
        }
        if v["type"] != "Authenticate" || v["tokenType"] == "None" {
            return Some(text.into());
        }
        if v["tokenType"] != "User" {
            return None;
        }
        let placeholder = v["value"].as_str()?;
        let token = &self.0.iter().find(|(p, _)| p == placeholder)?.1;
        let quoted = format!("\"{placeholder}\"");
        if text.matches(&quoted).count() != 1 {
            return None;
        }
        Some(text.replace(&quoted, &format!("\"{token}\"")))
    }
}
enum Out {
    Text(String),
    Close(u16, String),
}
#[derive(Default)]
pub struct Relay {
    state: Mutex<(u64, BTreeMap<u64, tokio::sync::mpsc::Sender<Out>>)>,
}
impl Relay {
    pub fn close_all(&self) {
        let mut state = self.state.lock().unwrap();
        state.1.clear();
    }
    pub fn close(&self, id: u64) {
        self.close_with(id, 1000, String::new());
    }
    pub fn close_with(&self, id: u64, code: u16, reason: String) {
        if let Some(tx) = self.state.lock().unwrap().1.remove(&id) {
            let _ = tx.try_send(Out::Close(code, reason));
        }
    }
    pub fn send(&self, id: u64, text: &str) {
        let mut state = self.state.lock().unwrap();
        if let Some(tx) = state.1.get(&id) {
            if text.len() > LIMIT || tx.try_send(Out::Text(text.into())).is_err() {
                state.1.remove(&id);
            }
        }
    }
}
fn emit(e: &Engine, id: u64, kind: &str, data: Option<String>, code: u16, reason: &str) {
    e.platform.emit(
        Some(Surface::Main),
        "account-relay",
        json!({"socket":id,"type":kind,"data":data,"code":code,"reason":reason}),
    );
}
pub fn open(engine: &Arc<Engine>, raw: &str) -> CommandResult {
    let a = &engine.account;
    let url = a
        .configuration
        .as_ref()
        .and_then(|c: &Configuration| c.relay_url(raw))
        .ok_or(error(
            "account_relay_refused",
            "Only the shared notes' server can be connected.",
        ))?;
    let (tx, mut rx) = tokio::sync::mpsc::channel(16);
    let id = {
        let mut s = a.relay.state.lock().unwrap();
        while s.1.len() >= 4 {
            let oldest = *s.1.keys().next().unwrap();
            s.1.remove(&oldest);
        }
        s.0 += 1;
        let id = s.0;
        s.1.insert(id, tx);
        id
    };
    let weak = Arc::downgrade(engine);
    tokio::spawn(async move {
        let config = WebSocketConfig::default()
            .max_message_size(Some(64 * 1024 * 1024))
            .max_frame_size(Some(64 * 1024 * 1024));
        let connected = tokio::select! { _=rx.recv()=>{
            if let Some(e)=weak.upgrade(){e.account.relay.close(id);emit(&e,id,"close",None,1000,"");}
            return
        }, r=tokio_tungstenite::connect_async_with_config(url.as_str(),Some(config),false)=>r };
        let Ok((mut ws, _)) = connected else {
            if let Some(e) = weak.upgrade() {
                e.account.relay.close(id);
                emit(&e, id, "close", None, 1006, "");
            }
            return;
        };
        if let Some(e) = weak.upgrade() {
            emit(&e, id, "open", None, 0, "");
        } else {
            return;
        }
        let (mut code, mut reason) = (1000, String::new());
        loop {
            tokio::select! {
                out=rx.recv()=>match out {
                    Some(Out::Close(c,r))=>{code=c;reason=r;break},
                    Some(Out::Text(text))=>{
                        let rewritten=weak.upgrade().and_then(|e|e.account.placeholders.lock().unwrap().rewrite(&text));
                        let Some(text)=rewritten else{code=4001;reason="Sign in again.".into();break};
                        if ws.send(Message::Text(text.into())).await.is_err(){code=1006;break}
                    },
                    _=>break
                },
                msg=ws.next()=>match msg{
                    Some(Ok(Message::Text(text)))=>{
                        if let Some(e)=weak.upgrade(){let state=e.account.relay.state.lock().unwrap();if !state.1.contains_key(&id){break}let clean=e.account.placeholders.lock().unwrap().scrub(text.as_str());emit(&e,id,"message",Some(clean),0,"");drop(state);}else{break}
                    },
                    Some(Ok(Message::Close(frame)))=>{if let Some(f)=frame{code=f.code.into();}break},
                    Some(Ok(Message::Ping(data)))=>{if ws.send(Message::Pong(data)).await.is_err(){break}},
                    Some(Ok(Message::Pong(_)))=>{},
                    _=>{code=1006;break}
                }
            }
        }
        let wire_code = if code == 1000 || (3000..=4999).contains(&code) {
            code
        } else {
            1000
        };
        let _ = ws
            .close(Some(tokio_tungstenite::tungstenite::protocol::CloseFrame {
                code: wire_code.into(),
                reason: reason.clone().into(),
            }))
            .await;
        if let Some(e) = weak.upgrade() {
            e.account.relay.close(id);
            emit(&e, id, "close", None, code, &reason);
        }
    });
    Ok(json!({"socket":id}))
}
