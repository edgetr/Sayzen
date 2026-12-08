use super::*;
use base64::{engine::general_purpose::STANDARD, Engine as _};
use ed25519_dalek::{Signer, SigningKey};
#[test]
fn shared_feed_selects_windows_and_filters_notes() {
    let xml = format!(
        r#"<?xml version="1.0"?><rss version="2.0" xmlns:sparkle="{}"><channel>
    <item><sparkle:version>9.0</sparkle:version><enclosure url="https://github.com/mac.zip" length="9" sparkle:edSignature="mac"/></item>
    <item><title>Sayzen 1.2</title><pubDate>Sat, 31 Oct 2026 12:00:00 GMT</pubDate><sparkle:version>1.2</sparkle:version><sparkle:shortVersionString>1.2.0</sparkle:shortVersionString><description><![CDATA[<h2>Sayzen 1.2</h2><h3>Changes</h3><ul><li>Fast &amp; quiet</li></ul><h2>Sayzen 1.0</h2><p>Old</p>]]></description><enclosure url="https://github.com/setup.exe" length="3" type="application/octet-stream" sparkle:os="windows" sparkle:edSignature="test"/></item></channel></rss>"#,
        feed::NS
    );
    let item = feed::parse(&xml, "1.0").unwrap().unwrap();
    assert_eq!(item.version, "1.2");
    assert_eq!(item.display, "1.2.0");
    assert_eq!(item.notes,json!([{"kind":"version","text":"1.2"},{"kind":"heading","text":"Changes"},{"kind":"item","text":"Fast & quiet"}]).as_array().unwrap().clone());
    assert!(feed::parse(&xml, "1.2.0").unwrap().is_none());
}
#[test]
fn sparkle_versions_and_unversioned_notes() {
    for (a, b) in [
        ("1.10", "1.9"),
        ("1.0.0.1", "1.0.0"),
        ("1.0", "1.0b3"),
        ("2.0rc1", "2.0b9"),
    ] {
        assert!(feed::compare(a, b).is_gt(), "{a} > {b}");
    }
    assert!(feed::compare("1.0", "1.0.0").is_eq());
    assert!(feed::compare("1.0-build", "1.0").is_eq());
    assert_eq!(
        feed::notes("<p>Hi</p>", "100"),
        vec![json!({"kind":"text","text":"Hi"})]
    );
}
#[test]
fn signatures_and_length_are_mandatory() {
    let key = SigningKey::from_bytes(&rand::random());
    let data = b"installer";
    let public = STANDARD.encode(key.verifying_key().as_bytes());
    let sig = STANDARD.encode(key.sign(data).to_bytes());
    feed::verify(data, data.len(), &sig, &public).unwrap();
    assert!(feed::verify(b"Installer", data.len(), &sig, &public).is_err());
    assert!(feed::verify(data, data.len() + 1, &sig, &public).is_err());
}
#[test]
fn download_hosts_and_tls_are_restricted() {
    let feed = Url::parse("https://github.com/feed").unwrap();
    for s in [
        "http://github.com/a",
        "https://github.com.evil/a",
        "https://user@github.com/a",
        "https://127.0.0.1/a",
    ] {
        assert!(!allowed(&Url::parse(s).unwrap(), &feed));
    }
    for s in ["https://objects.githubusercontent.com/a", "https://release-assets.githubusercontent.com/github-production-release-asset/1/2"] {
        assert!(allowed(&Url::parse(s).unwrap(), &feed));
    }
}
#[tokio::test]
async fn status_contract_and_install_surface() {
    let platform = Arc::new(crate::engine::tests::FakePlatform::default());
    let engine = crate::engine::Engine::new(
        platform.clone(),
        std::env::temp_dir().join(uuid::Uuid::new_v4().to_string()),
    );
    assert_eq!(engine.updates.status(), idle());
    assert!(engine
        .invoke(
            "install_update",
            Value::Null,
            crate::engine::Surface::Overlay
        )
        .await
        .is_err());
    engine.updates.notice("current", None);
    let status = engine.updates.status();
    assert_eq!(status["phase"], "current");
    assert_eq!(status["available"], false);
    assert_eq!(
        platform.events.lock().unwrap().last().unwrap().1,
        "update-status-changed"
    );
}

#[tokio::test]
async fn current_notice_clears_and_old_timers_preserve_new_status() {
    let updater = Updater::new(
        Arc::new(crate::engine::tests::FakePlatform::default()),
        std::env::temp_dir(),
    );
    updater.notice("current", None);
    tokio::time::sleep(Duration::from_secs(NOTICE_SECONDS) + Duration::from_millis(50)).await;
    assert_eq!(updater.status(), idle());
    updater.notice("current", None);
    {
        let mut state = updater.state.lock().unwrap();
        updater.publish(&mut state, "ready", None, None);
    }
    tokio::time::sleep(Duration::from_secs(NOTICE_SECONDS) + Duration::from_millis(50)).await;
    assert_eq!(updater.status()["phase"], "ready");
}

// Generate the feed through the actual release script's --dry-run, with all external
// commands intercepted and an ephemeral test key. No production key or feed is used.
#[test]
fn release_script_windows_enclosure_round_trips() {
    let directory = std::env::temp_dir().join(format!("sayzen-feed-{}", uuid::Uuid::new_v4()));
    let script = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../scripts/test-release.mjs");
    let output = std::process::Command::new("node")
        .arg(script).arg("--fixture").arg(&directory).output().expect("Node is required for release fixture");
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    let xml = std::fs::read_to_string(directory.join("appcast.xml")).unwrap();
    let key = std::fs::read_to_string(directory.join("public-key.txt")).unwrap();
    let bytes = std::fs::read(directory.join("installer.exe")).unwrap();
    let item = super::feed::parse(&xml, "1.0.0").unwrap().unwrap();
    assert_eq!(item.version, "9.8.7");
    assert!(item.url.ends_with("Sayzen-9.8.7-setup.exe"));
    super::feed::verify(&bytes, item.length, &item.signature, &key).unwrap();
    let mut tampered = bytes.clone();
    tampered[0] ^= 1;
    assert!(super::feed::verify(&tampered, item.length, &item.signature, &key).is_err());
    assert!(super::feed::verify(&bytes, item.length + 1, &item.signature, &key).is_err());
    std::fs::remove_dir_all(directory).unwrap();
}

#[test]
fn loopback_acceptance_is_feature_gated_and_same_port_only() {
    let feed = Url::parse("http://127.0.0.1:19338/feed.xml").unwrap();
    assert_eq!(allowed(&feed, &feed), cfg!(feature = "test-hooks"));
    for address in ["http://localhost:19338/a", "http://127.0.0.1:19339/a",
        "http://user@127.0.0.1:19338/a", "http://192.168.1.2:19338/a"] {
        assert!(!allowed(&Url::parse(address).unwrap(), &feed));
    }
}

#[tokio::test]
async fn changed_cached_installer_is_removed_before_launch() {
    let directory = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    tokio::fs::create_dir_all(&directory).await.unwrap();
    let path = directory.join("cached.exe");
    tokio::fs::write(&path, b"changed").await.unwrap();
    let updater = Updater::new(Arc::new(crate::engine::tests::FakePlatform::default()), directory.clone());
    {
        let mut state = updater.state.lock().unwrap();
        state.path = Some(path.clone());
        state.item = Some(Item { version: "99".into(), display: "99".into(), url: "https://github.com/setup.exe".into(), length: 8, signature: "invalid".into(), notes: vec![] });
    }
    assert!(updater.launch().await.is_err());
    assert!(!path.exists());
    assert!(updater.state.lock().unwrap().path.is_none());
    tokio::fs::remove_dir_all(directory).await.unwrap();
}

#[tokio::test]
async fn an_installer_that_does_not_start_leaves_updates_working() {
    let directory = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    tokio::fs::create_dir_all(&directory).await.unwrap();
    let path = directory.join("ready.exe");
    tokio::fs::write(&path, b"installer").await.unwrap();
    let updater = Updater::new(Arc::new(crate::engine::tests::FakePlatform::default()), directory.clone());
    {
        let mut state = updater.state.lock().unwrap();
        state.path = Some(path.clone());
        state.item = Some(Item { version: "99".into(), display: "99".into(), url: "https://github.com/setup.exe".into(), length: 9, signature: "invalid".into(), notes: vec![] });
    }
    updater.notice("failed", Some("The installer could not be started.".into()));
    let generation = updater.state.lock().unwrap().generation;
    updater.settle(generation);
    {
        let state = updater.state.lock().unwrap();
        assert!(state.path.is_none() && state.item.is_none(), "the next check can run");
    }
    assert!(!path.exists());
    assert_eq!(updater.status(), idle());
    // Asked to install with nothing ready, it says so; it used to stop the whole app.
    assert!(updater.launch().await.is_err());
    tokio::fs::remove_dir_all(directory).await.unwrap();
}
