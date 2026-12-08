use super::*;
use futures_util::FutureExt;
fn config() -> Configuration {
    Configuration::new(
        "https://clerk.example.dev",
        "client_1",
        "https://a.convex.cloud",
    )
    .unwrap()
}
fn jwt(sub: &str, exp: f64) -> String {
    format!("e30.{}.signature",oauth::base64_url(json!({"iss":"https://clerk.example.dev","aud":["client_1"],"sub":sub,"iat":oauth::now(),"exp":exp,"email":"test@example.com"}).to_string().as_bytes()))
}
#[test]
fn configuration_origins() {
    for issuer in [
        "",
        "$(ISSUER)",
        "http://evil.test",
        "https://a.test/path",
        "https://u:p@a.test",
        "https://a.test/?x=1",
        "https://a.test/#x",
    ] {
        assert!(Configuration::new(issuer, "c", "https://a.convex.cloud").is_none());
    }
    assert!(Configuration::new("http://127.0.0.1:1234", "c", "http://localhost:3210").is_some());
    assert!(Configuration::new("https://a.test", "bad client", "https://a.test").is_none());
}
#[test]
fn relay_pinning() {
    let c = config();
    assert!(c
        .relay_url("wss://a.convex.cloud/api/1.49.0/sync")
        .is_some());
    assert!(c
        .relay_url("wss://A.convex.cloud/api/1.50.0-alpha.1/sync")
        .is_some());
    for u in [
        "wss://evil.test/api/1.49.0/sync",
        "ws://a.convex.cloud/api/1.49.0/sync",
        "wss://a.convex.cloud:8443/api/1.49.0/sync",
        "wss://a.convex.cloud/api/query",
        "wss://a.convex.cloud/api/1.49.0/sync?x=1",
        "wss://u@a.convex.cloud/api/1.49.0/sync",
    ] {
        assert!(c.relay_url(u).is_none());
    }
}
#[test]
fn token_claims() {
    let raw = jwt("user_1", oauth::now() + 86000.);
    let t = IDToken::parse(&raw).unwrap();
    assert!(t.matches(&config()));
    assert!(IDToken::parse("not.a.token").is_none());
    let mut c = config();
    c.client_id = "other".into();
    assert!(!t.matches(&c));
    c = config();
    c.issuer = "https://other.test".into();
    assert!(!t.matches(&c));
}
#[test]
fn placeholder_protocol() {
    let raw = jwt("user_1", oauth::now() + 86000.);
    let t = IDToken::parse(&raw).unwrap();
    let mut p = super::super::account_relay::Placeholders::default();
    let standin = p.issue(&t);
    let frame = format!(
        r#"{{ "type":"Authenticate","tokenType":"User","value":"{standin}", "baseVersion":0 }}"#
    );
    assert_eq!(p.rewrite(&frame), Some(frame.replace(&standin, &raw)));
    let ordinary = r#"{ "type":"ModifyQuerySet", "x":1 }"#;
    assert_eq!(p.rewrite(ordinary), Some(ordinary.into()));
    for text in [
        r#"{"type":"Authenticate","tokenType":"Admin","value":"secret"}"#,
        r#"{"type":"Authenticate","tokenType":"User","value":"fake"}"#,
        "not json",
        "[]",
    ] {
        assert!(p.rewrite(text).is_none())
    }
    assert_eq!(p.scrub(&format!("bad {raw}")), format!("bad {standin}"));
    for _ in 0..8 {
        p.issue(&t);
    }
    assert!(p.rewrite(&frame).is_none());
    p.clear();
    assert_eq!(p.scrub(&raw), raw);
}
#[test]
fn shared_copy_versions_and_revisions() {
    let s = super::super::notes::Store::new(
        std::env::temp_dir().join(uuid::Uuid::new_v4().to_string()),
        Arc::new(|_| Ok(Some([42; 32]))),
    );
    let link = json!({"id":"shared1","role":"editor","account":"u","deployment":"https://a.test","version":2,"revision":2,"linked_at":123});
    let _n = s
        .apply_shared(
            link.clone(),
            "Title",
            "newer",
            "meeting",
            json!({"transcript":[{"text":"new"}]}),
        )
        .unwrap();
    let mut old = link.clone();
    old["version"] = 1.into();
    old["revision"] = 1.into();
    let n = s
        .apply_shared(old, "Title", "old", "meeting", json!({"transcript":[]}))
        .unwrap();
    assert_eq!(n.body, "newer");
    assert_eq!(n.meeting["transcript"][0]["text"], "new");
    assert_eq!(n.shared["version"], 2);
    assert!(n.list_item()["shared"].is_object());
    let copy = s.set_shared(&n.id, Value::Null).unwrap();
    assert_eq!(copy.body, "newer");
    assert!(copy.shared.is_null());
}
#[test]
fn meeting_sanitized() {
    let m = shared_meeting(
        &json!({"audio":{"file":"secret"},"attendees":["private"],"service_name":"Zoom","transcript":[{"speaker":"you","start":0,"end":2,"text":"hello"}]}),
    );
    assert!(m.get("audio").is_none());
    assert!(m.get("attendees").is_none());
    assert_eq!(m["shared"], true);
}
#[tokio::test]
async fn account_commands_main_only() {
    let p = Arc::new(super::super::tests::FakePlatform::default());
    let e = Engine::new(
        p,
        std::env::temp_dir().join(uuid::Uuid::new_v4().to_string()),
    );
    for name in [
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
    ] {
        assert_eq!(
            e.invoke(name, json!({}), Surface::Command)
                .await
                .unwrap_err()
                .code,
            "forbidden"
        );
    }
}

/// No model calls or mail. Uses only the development Clerk/Convex instances; opt in explicitly.
#[tokio::test]
#[ignore = "SAYZEN_ACCOUNT_E2E=1; needs local account.json, clerk-dev.json, Node and Playwright Chromium"]
async fn live_account_e2e() {
    if std::env::var("SAYZEN_ACCOUNT_E2E").as_deref() != Ok("1") {
        return;
    }
    let home = std::env::var("HOME")
        .or_else(|_| std::env::var("USERPROFILE"))
        .unwrap();
    let public: Value = serde_json::from_slice(
        &std::fs::read(format!("{home}/.config/sayzen/account.json")).unwrap(),
    )
    .unwrap();
    let c = Configuration::new(
        public["clerk_frontend_api"].as_str().unwrap(),
        public["clerk_oauth_client_id"].as_str().unwrap(),
        public["convex_url"].as_str().unwrap(),
    )
    .unwrap();
    assert!(c.issuer.ends_with(".clerk.accounts.dev"));
    let dir = std::env::temp_dir().join(format!("sayzen-rust-account-{}", uuid::Uuid::new_v4()));
    let p = Arc::new(super::super::tests::FakePlatform::default());
    let e = Engine::with_account(p.clone(), dir.clone(), Some(c.clone()));
    let name = format!(
        "rust{}",
        (0..12)
            .map(|_| (b'a' + rand::random::<u8>() % 26) as char)
            .collect::<String>()
    );
    let web = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../web");
    let mut browser = None;
    let mut shared_id = None;
    let result:Result<(),CommandError>=std::panic::AssertUnwindSafe(async {
        e.account.sign_in_with(|url|{
            let child=tokio::process::Command::new("node").current_dir(&web).arg("dev/account-e2e/signin-page.mjs").arg(url).arg(&name)
                .stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).kill_on_drop(true).spawn().map_err(|_|super::super::tools::McpError::Network)?;
            browser=Some(child);Ok(())
        }).await?;
        if let Some(child)=browser.as_mut(){assert!(child.wait().await.unwrap().success());}
        e.account.call("mutation","users:ensure",json!({})).await?;
        let token=e.account.token(false).await?;
        let placeholder=e.account.placeholders.lock().unwrap().issue(&token);
        let socket=super::super::account_relay::open(&e,&format!("{}/api/1.49.0/sync",c.convex_url.replace("https://","wss://")))?["socket"].as_u64().unwrap();
        let deadline=tokio::time::Instant::now()+Duration::from_secs(20);
        loop{
            if p.events.lock().unwrap().iter().any(|(_,n,v)|n=="account-relay"&&v["socket"]==socket&&v["type"]=="open"){break}
            assert!(tokio::time::Instant::now()<deadline,"relay didn't open");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        e.account.relay.send(socket,&json!({"type":"Connect","sessionId":uuid::Uuid::new_v4().to_string(),"connectionCount":0,"lastCloseReason":null,"maxObservedTimestamp":null}).to_string());
        e.account.relay.send(socket,&json!({"type":"Authenticate","baseVersion":0,"tokenType":"User","value":placeholder}).to_string());
        e.account.relay.send(socket,&json!({"type":"ModifyQuerySet","baseVersion":0,"newVersion":1,"modifications":[{"type":"Add","queryId":0,"udfPath":"users:me","args":[{}]}]}).to_string());
        let deadline=tokio::time::Instant::now()+Duration::from_secs(20);
        loop {
            let received=p.events.lock().unwrap().iter().any(|(_,name,v)|name=="account-relay"&&v["socket"]==socket&&v["type"]=="message"&&v["data"].as_str().is_some_and(|s|s.contains("QueryUpdated")));
            if received{break}
            assert!(tokio::time::Instant::now()<deadline,"relay query didn't answer");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(!p.events.lock().unwrap().iter().any(|(_,_,v)|v.to_string().contains(&token.raw)),"real token reached an event");
        let shared=e.account.call("mutation","notes:share",json!({"title":"Rust E2E","kind":"note","markdown":"Original."})).await?;
        shared_id=Some(shared["id"].clone());
        let link=e.account.link(&json!({"shared_id":shared["id"],"role":"owner","version":shared["version"]}))?;
        let n=e.notes.apply_shared(link,"Rust E2E","Original.","note",Value::Null)?;
        // A collaborator's newer text is already on the server when the stale copy appends.
        e.account.call("mutation","notes:appendText",json!({"id":shared["id"],"markdown":"Newer words."})).await?;
        shared_edit(&e,"notes_append",&json!({"id":n.id,"text":"Sayzen added this."})).await?;
        let copy=e.notes.note(&n.id)?;
        assert!(copy.body.contains("Newer words.")&&copy.body.contains("Sayzen added this."));
        e.account.call("mutation","notes:appendText",json!({"id":shared["id"],"markdown":"Even newer."})).await?;
        assert!(shared_edit(&e,"notes_edit",&json!({"id":n.id,"body":"Would erase words."})).await.is_err());
        assert!(e.notes.note(&n.id)?.body.contains("Even newer."));
        let old=e.account.session().unwrap().grant;
        let rotated=oauth::refresh(&old).await.map_err(|_|network())?;
        assert_ne!(old.refresh_token,rotated.refresh_token,"refresh did not rotate");
        assert!(oauth::refresh(&old).await.is_err(),"old refresh token still works");
        let renewed=Session::from(rotated,&c)?;e.account.save(&renewed)?;
        let token=e.account.token(false).await?;
        assert!(token.matches(&c));
        e.account.relay.close(socket);
        Ok(())
    }).catch_unwind().await.unwrap_or_else(|_|Err(network()));
    let note_clean = if let Some(id) = shared_id {
        e.account
            .call("mutation", "notes:unshare", json!({"id":id}))
            .await
            .is_ok()
    } else {
        true
    };
    let grant = e.account.session().map(|s| s.grant);
    e.account.sign_out().await.unwrap();
    if let Some(g) = grant {
        assert!(oauth::refresh(&g).await.is_err(), "revoked grant accepted");
    }
    if let Some(mut child) = browser {
        let _ = child.kill().await;
    }
    let cleanup = r#"
        import {readFileSync} from 'node:fs'; import {homedir} from 'node:os';
        const key=JSON.parse(readFileSync(homedir()+'/.config/sayzen/clerk-dev.json')).secret_key;
        if(!key.startsWith('sk_test_'))process.exit(2);
        const headers={Authorization:'Bearer '+key};
        const users=await(await fetch('https://api.clerk.com/v1/users?email_address='+encodeURIComponent('sayzen-e2e-'+process.argv[1]+'+clerk_test@example.com'),{headers})).json();
        if(!Array.isArray(users))process.exit(3);
        for(const u of users){const r=await fetch('https://api.clerk.com/v1/users/'+u.id,{method:'DELETE',headers});if(!r.ok)process.exit(4);}
    "#;
    let status = tokio::process::Command::new("node")
        .args(["--input-type=module", "-e", cleanup, &name])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .await
        .unwrap();
    assert!(status.success(), "test user cleanup failed");
    drop(e);
    std::fs::remove_dir_all(dir).unwrap();
    assert!(note_clean, "test note cleanup failed");
    assert!(
        result.is_ok(),
        "live account E2E failed: {:?}",
        result.err().map(|e| e.code)
    );
}

async fn token_server(
    reply: Value,
    delay: u64,
) -> (String, Arc<Mutex<Vec<String>>>, tokio::task::JoinHandle<()>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let requests = Arc::new(Mutex::new(Vec::new()));
    let seen = requests.clone();
    let task = tokio::spawn(async move {
        loop {
            let Ok((mut socket, _)) = listener.accept().await else {
                break;
            };
            let reply = reply.clone();
            let seen = seen.clone();
            tokio::spawn(async move {
                let mut data = Vec::new();
                let mut buf = [0; 4096];
                loop {
                    let n = socket.read(&mut buf).await.unwrap_or(0);
                    if n == 0 {
                        return;
                    }
                    data.extend_from_slice(&buf[..n]);
                    if let Some(end) = data.windows(4).position(|w| w == b"\r\n\r\n") {
                        let headers = String::from_utf8_lossy(&data[..end]);
                        let length = headers
                            .lines()
                            .find_map(|l| {
                                l.to_ascii_lowercase()
                                    .strip_prefix("content-length:")
                                    .and_then(|s| s.trim().parse::<usize>().ok())
                            })
                            .unwrap_or(0);
                        if data.len() >= end + 4 + length {
                            break;
                        }
                    }
                }
                seen.lock()
                    .unwrap()
                    .push(String::from_utf8_lossy(&data).into());
                tokio::time::sleep(Duration::from_millis(delay)).await;
                let status = if reply.get("error").is_some() {
                    400
                } else {
                    200
                };
                let body = reply.to_string();
                let answer=format!("HTTP/1.1 {status} OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",body.len(),body);
                let _ = socket.write_all(answer.as_bytes()).await;
            });
        }
    });
    (url, requests, task)
}
fn session_at(endpoint: &str) -> Session {
    let c = config();
    let grant = OAuthGrant {
        access_token: "access-old".into(),
        id_token: Some(jwt("user_1", oauth::now() - 1.)),
        refresh_token: Some("refresh-old".into()),
        expires_at: None,
        scope: None,
        client: c.client(),
        token_endpoint: endpoint.into(),
        revocation_endpoint: None,
        resource: None,
        account: None,
    };
    Session::from(grant, &c).unwrap()
}
#[tokio::test]
async fn refresh_is_single_rotates_and_is_sealed() {
    let raw = jwt("user_1", oauth::now() + 86000.);
    let (url, requests, task) = token_server(
        json!({"access_token":"access-new","refresh_token":"refresh-new","id_token":raw}),
        30,
    )
    .await;
    let key = [17; 32];
    let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    std::fs::create_dir(&dir).unwrap();
    let file = dir.join("credentials.sealed");
    let store = Arc::new(CredentialStore::new(
        Some(file.clone()),
        Arc::new(move || Ok(key)),
    ));
    let mut a = Account::new(
        store,
        Arc::new(super::super::tests::FakePlatform::default()),
    );
    a.configuration = Some(config());
    a.save(&session_at(&url)).unwrap();
    let (one, two) = tokio::join!(a.token(false), a.token(false));
    assert!(one.is_ok() && two.is_ok());
    assert_eq!(requests.lock().unwrap().len(), 1);
    assert_eq!(
        a.session().unwrap().grant.refresh_token.as_deref(),
        Some("refresh-new")
    );
    let bytes = std::fs::read(&file).unwrap();
    assert!(!bytes.windows(raw.len()).any(|w| w == raw.as_bytes()));
    assert!(!String::from_utf8_lossy(&bytes).contains("refresh-new"));
    task.abort();
    std::fs::remove_dir_all(dir).unwrap();
}
#[tokio::test]
async fn sign_out_during_refresh_never_restores_session() {
    let (url,requests,task)=token_server(json!({"access_token":"new","refresh_token":"new-refresh","id_token":jwt("user_1",oauth::now()+86000.)}),100).await;
    let mut a = Account::new(
        Arc::new(CredentialStore::ephemeral()),
        Arc::new(super::super::tests::FakePlatform::default()),
    );
    a.configuration = Some(config());
    a.save(&session_at(&url)).unwrap();
    let refresh = a.token(false);
    let signout = async {
        while requests.lock().unwrap().is_empty() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        a.sign_out().await.unwrap();
    };
    let (r, _) = tokio::join!(refresh, signout);
    assert!(r.is_err());
    assert!(a.session().is_none());
    task.abort();
}
#[tokio::test]
async fn refresh_rejects_other_subject_and_marks_expiry() {
    for (reply, expired) in [
        (
            json!({"access_token":"new","id_token":jwt("user_2",oauth::now()+86000.)}),
            false,
        ),
        (json!({"error":"invalid_grant"}), true),
    ] {
        let (url, _, task) = token_server(reply, 0).await;
        let mut a = Account::new(
            Arc::new(CredentialStore::ephemeral()),
            Arc::new(super::super::tests::FakePlatform::default()),
        );
        a.configuration = Some(config());
        a.save(&session_at(&url)).unwrap();
        assert!(a.token(false).await.is_err());
        assert_eq!(a.status()["expired"], expired);
        assert_eq!(a.session().unwrap().subject, "user_1");
        task.abort();
    }
}
#[tokio::test]
async fn native_edits_preserve_newer_words_and_refuse_stale() {
    let (url, requests, task) = token_server(
        json!({"status":"success","value":{"version":5,"markdown":"Collaborator.\n\nAddition."}}),
        0,
    )
    .await;
    let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    let mut c = config();
    c.convex_url = url.clone();
    let e = Engine::with_account(
        Arc::new(super::super::tests::FakePlatform::default()),
        dir.clone(),
        Some(c),
    );
    let mut s = session_at(&url);
    s.grant.id_token = Some(jwt("user_1", oauth::now() + 86000.));
    e.account.save(&s).unwrap();
    let link = e
        .account
        .link(&json!({"shared_id":"shared1","role":"owner","version":1}))
        .unwrap();
    let n = e
        .notes
        .apply_shared(link, "Title", "Old copy.", "note", Value::Null)
        .unwrap();
    let result = shared_edit(&e, "notes_append", &json!({"id":n.id,"text":"Addition."}))
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(&result).unwrap()["undoable"],
        false
    );
    assert_eq!(
        e.notes.note(&n.id).unwrap().body,
        "Collaborator.\n\nAddition."
    );
    let request = requests.lock().unwrap()[0].clone();
    assert!(request.starts_with("POST /api/mutation"));
    assert!(request.contains("notes:appendText"));
    assert!(!request.contains("Old copy."));
    task.abort();
    drop(e);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn stale_replace_rereads_without_advancing_details_revision() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        for stale in [true, false] {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = vec![0; 16384];
            let _ = socket.read(&mut buf).await.unwrap();
            let reply = if stale {
                json!({"status":"error","errorData":{"code":"stale","message":"Changed"}})
            } else {
                json!({"status":"success","value":{"version":8,"revision":9,"title":"Current","markdown":"Other person's words."}})
            };
            let body = reply.to_string();
            socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",body.len(),body).as_bytes()).await.unwrap();
        }
    });
    let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    let mut c = config();
    c.convex_url = url.clone();
    let e = Engine::with_account(
        Arc::new(super::super::tests::FakePlatform::default()),
        dir.clone(),
        Some(c),
    );
    let mut s = session_at(&url);
    s.grant.id_token = Some(jwt("user_1", oauth::now() + 86000.));
    e.account.save(&s).unwrap();
    let link = e
        .account
        .link(&json!({"shared_id":"shared1","role":"editor","version":1,"revision":2}))
        .unwrap();
    let n = e
        .notes
        .apply_shared(link, "Title", "Old copy.", "note", Value::Null)
        .unwrap();
    let failure = shared_edit(&e, "notes_edit", &json!({"id":n.id,"body":"Overwrite."}))
        .await
        .unwrap_err();
    assert!(failure.message.contains("notes_read"));
    let n = e.notes.note(&n.id).unwrap();
    assert_eq!(n.body, "Other person's words.");
    assert_eq!(n.shared["version"], 8);
    assert_eq!(n.shared["revision"], 2);
    server.await.unwrap();
    drop(e);
    std::fs::remove_dir_all(dir).unwrap();
}
#[tokio::test]
async fn sharing_notifies_and_owner_meeting_stays_local() {
    let p = Arc::new(super::super::tests::FakePlatform::default());
    let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    let e = Engine::with_account(p.clone(), dir.clone(), Some(config()));
    let mut s = session_at("http://127.0.0.1:9");
    s.grant.id_token = Some(jwt("user_1", oauth::now() + 86000.));
    e.account.save(&s).unwrap();
    let n = e
        .notes
        .create_meeting(
            "Title",
            "Body",
            json!({"audio":{"file":"keep.enc"},"transcript":[{"text":"local"}]}),
        )
        .unwrap();
    e.invoke(
        "notes_link_shared",
        json!({"id":n.id,"shared_id":"share1","role":"owner","version":1}),
        Surface::Main,
    )
    .await
    .unwrap();
    e.invoke("notes_sync_shared",json!({"shared_id":"share1","role":"owner","version":2,"title":"Title","kind":"meeting","markdown":"Remote","meeting":{"transcript":[]}}),Surface::Main).await.unwrap();
    assert_eq!(
        e.notes.note(&n.id).unwrap().meeting["audio"]["file"],
        "keep.enc"
    );
    e.invoke("notes_unlink_shared", json!({"id":n.id}), Surface::Main)
        .await
        .unwrap();
    let events = p.events.lock().unwrap();
    let sources = events
        .iter()
        .filter(|(_, name, _)| name == "notes-changed")
        .map(|(_, _, v)| v["source"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(sources, ["sharing", "shared", "sharing"]);
    drop(events);
    drop(e);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn relay_swaps_scrubs_and_refuses_admin() {
    use futures_util::{SinkExt, StreamExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let received = Arc::new(Mutex::new(String::new()));
    let record = received.clone();
    let server = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let mut ws = tokio_tungstenite::accept_async(socket).await.unwrap();
        if let Some(Ok(tokio_tungstenite::tungstenite::Message::Text(text))) = ws.next().await {
            *record.lock().unwrap() = text.to_string();
            ws.send(tokio_tungstenite::tungstenite::Message::Text(text))
                .await
                .unwrap();
        }
        let _ = ws.next().await;
    });
    let p = Arc::new(super::super::tests::FakePlatform::default());
    let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    let mut c = config();
    c.convex_url = format!("http://{address}");
    let e = Engine::with_account(p.clone(), dir.clone(), Some(c));
    let raw = jwt("user_1", oauth::now() + 86000.);
    let placeholder = e
        .account
        .placeholders
        .lock()
        .unwrap()
        .issue(&IDToken::parse(&raw).unwrap());
    let id = super::super::account_relay::open(&e, &format!("ws://{address}/api/1.49.0/sync"))
        .unwrap()["socket"]
        .as_u64()
        .unwrap();
    async fn event(p: &super::super::tests::FakePlatform, kind: &str) -> Value {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        loop {
            if let Some(v) = p
                .events
                .lock()
                .unwrap()
                .iter()
                .find(|(_, n, v)| n == "account-relay" && v["type"] == kind)
                .map(|(_, _, v)| v.clone())
            {
                return v;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "relay event missing"
            );
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }
    event(&p, "open").await;
    let text =
        format!(r#"{{ "type":"Authenticate", "tokenType":"User", "value":"{placeholder}" }}"#);
    e.account.relay.send(id, &text);
    let incoming = event(&p, "message").await;
    assert_eq!(*received.lock().unwrap(), text.replace(&placeholder, &raw));
    assert_eq!(incoming["data"], text);
    e.account.relay.send(
        id,
        r#"{"type":"Authenticate","tokenType":"Admin","value":"key"}"#,
    );
    assert_eq!(event(&p, "close").await["code"], 4001);
    assert!(p
        .events
        .lock()
        .unwrap()
        .iter()
        .all(|(surface, _, v)| *surface == Some(Surface::Main) && !v.to_string().contains(&raw)));
    server.abort();
    drop(e);
    let _ = std::fs::remove_dir_all(dir);
}
#[tokio::test]
async fn a_refresh_never_writes_over_a_newer_sign_in_and_cancel_keeps_its_grant() {
    // A sign-in saved while a refresh is in flight (generation moves on save): the refresh's result is dropped.
    let (url, requests, task) = token_server(json!({"access_token":"new","refresh_token":"new-refresh","id_token":jwt("user_1",oauth::now()+86000.)}), 100).await;
    let mut a = Account::new(Arc::new(CredentialStore::ephemeral()), Arc::new(super::super::tests::FakePlatform::default()));
    a.configuration = Some(config());
    a.save(&session_at(&url)).unwrap();
    let refresh = a.token(false);
    let signed_in = async {
        while requests.lock().unwrap().is_empty() { tokio::time::sleep(Duration::from_millis(5)).await; }
        let mut other = session_at(&url);
        other.grant.refresh_token = Some("refresh-of-the-new-sign-in".into());
        let mut state = a.state.lock().unwrap();
        state.generation += 1;
        a.save(&other).unwrap();
    };
    let (r, _) = tokio::join!(refresh, signed_in);
    assert!(r.is_err());
    assert_eq!(a.session().unwrap().grant.refresh_token.as_deref(), Some("refresh-of-the-new-sign-in"));
    task.abort();

    // Cancelling a sign-in ends only the attempt: a refresh under way keeps its rotated grant.
    let (url, requests, task) = token_server(json!({"access_token":"new","refresh_token":"rotated","id_token":jwt("user_1",oauth::now()+86000.)}), 100).await;
    a.save(&session_at(&url)).unwrap();
    let refresh = a.token(false);
    let cancel = async {
        while requests.lock().unwrap().is_empty() { tokio::time::sleep(Duration::from_millis(5)).await; }
        a.state.lock().unwrap().attempt += 1;
    };
    let (r, _) = tokio::join!(refresh, cancel);
    assert!(r.is_ok());
    assert_eq!(a.session().unwrap().grant.refresh_token.as_deref(), Some("rotated"));
    task.abort();
}
