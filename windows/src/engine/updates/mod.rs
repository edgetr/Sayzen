//! Shared Sparkle appcast, with Ed25519 verified Windows installers.
mod feed;
#[cfg(test)]
mod tests;
use super::Platform;
use feed::Item;
use reqwest::Url;
use serde_json::{json, Value};
use std::{
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};

const PLIST: &str = include_str!("../../../../Resources/Info.plist");
pub const NOTICE_SECONDS: u64 = 4;
/// A value from the Mac's Info.plist (the feed and the public key both engines share). It starts with Apple's
/// DOCTYPE line, which the XML parser refuses unless asked; it is read once and only from this file.
fn plist(key: &str) -> String {
    // Acceptance builds only: never consult runtime overrides in a shipping build.
    #[cfg(feature = "test-hooks")]
    if let Some(name) = match key {
        "SUFeedURL" => Some("SAYZEN_TEST_UPDATE_FEED"),
        "SUPublicEDKey" => Some("SAYZEN_TEST_UPDATE_KEY"),
        _ => None,
    } {
        if let Ok(value) = std::env::var(name) { return value; }
    }
    let options = roxmltree::ParsingOptions { allow_dtd: true, ..Default::default() };
    let doc = roxmltree::Document::parse_with_options(PLIST, options).expect("Resources/Info.plist is valid XML");
    doc.descendants()
        .find(|n| n.has_tag_name("key") && n.text() == Some(key))
        .and_then(|n| n.next_sibling_element())
        .and_then(|n| n.text())
        .expect("updater plist value")
        .into()
}
fn idle() -> Value {
    json!({"phase":"idle","available":false,"version":null,"notes":[],"progress":null,"message":null})
}
struct State {
    status: Value,
    busy: bool,
    item: Option<Item>,
    path: Option<PathBuf>,
    install: bool,
    generation: u64,
}
pub struct Updater {
    platform: Arc<dyn Platform>,
    directory: PathBuf,
    state: Mutex<State>,
}
impl Updater {
    pub fn new(platform: Arc<dyn Platform>, directory: PathBuf) -> Arc<Self> {
        let this = Arc::new(Self {
            platform,
            directory,
            state: Mutex::new(State {
                status: idle(),
                busy: false,
                item: None,
                path: None,
                install: false,
                generation: 0,
            }),
        });
        #[cfg(not(test))]
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            let weak = Arc::downgrade(&this);
            runtime.spawn(async move {
                tokio::time::sleep(Duration::from_secs(8)).await;
                loop {
                    let Some(updater) = weak.upgrade() else { break };
                    updater.check(false);
                    drop(updater);
                    tokio::time::sleep(Duration::from_secs(1200)).await;
                }
            });
        }
        this
    }
    pub fn status(&self) -> Value {
        self.state.lock().unwrap().status.clone()
    }
    fn publish(&self, s: &mut State, phase: &str, progress: Option<f64>, message: Option<String>) {
        s.generation += 1;
        s.status = json!({"phase":phase,"available":(["available","downloading","ready","installing"].contains(&phase)),"version":s.item.as_ref().map(|i| &i.display),"notes":s.item.as_ref().map(|i| i.notes.clone()).unwrap_or_default(),"progress":progress,"message":message});
        self.platform
            .emit(None, "update-status-changed", s.status.clone());
    }
    fn notice(self: &Arc<Self>, phase: &str, message: Option<String>) {
        let generation = {
            let mut s = self.state.lock().unwrap();
            self.publish(&mut s, phase, None, message);
            s.generation
        };
        let this = self.clone();
        let delay = if phase == "failed" { 8 } else { NOTICE_SECONDS };
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(delay)).await;
            this.settle(generation);
        });
    }
    /// Ends a notice once its time is up, unless something newer is showing.
    fn settle(&self, generation: u64) {
        let mut s = self.state.lock().unwrap();
        if s.generation != generation {
            return;
        }
        s.item = None;
        // An installer that wouldn't start goes with its notice. Left in place, no later check would run, and a
        // second try would find the update's details gone.
        if let Some(path) = s.path.take() {
            let _ = std::fs::remove_file(path);
        }
        self.publish(&mut s, "idle", None, None);
    }
    pub fn check(self: &Arc<Self>, asked: bool) {
        {
            let mut s = self.state.lock().unwrap();
            if s.busy || s.path.is_some() {
                return;
            }
            s.busy = true;
            if asked {
                self.publish(&mut s, "checking", None, None);
            }
        }
        let this = self.clone();
        tokio::spawn(async move {
            let result = this.run_check(asked).await;
            let install = {
                let mut s = this.state.lock().unwrap();
                s.busy = false;
                let install = s.install;
                s.install = false;
                install
            };
            if let Err(e) = result {
                let show = asked || install;
                if show {
                    this.notice("failed", Some(e.to_string()));
                }
            }
        });
    }
    async fn run_check(self: &Arc<Self>, asked: bool) -> anyhow::Result<()> {
        let feed_url = Url::parse(&plist("SUFeedURL"))?;
        let bytes = download(&feed_url, &feed_url, 3_000_000, |_| {}).await?;
        let item = feed::parse(std::str::from_utf8(&bytes)?, env!("CARGO_PKG_VERSION"))?;
        let Some(item) = item else {
            self.state.lock().unwrap().item = None;
            if asked {
                self.notice("current", None);
            } else {
                let mut s = self.state.lock().unwrap();
                if ["available", "checking"].contains(&s.status["phase"].as_str().unwrap_or("")) {
                    self.publish(&mut s, "idle", None, None);
                }
            }
            return Ok(());
        };
        {
            let mut s = self.state.lock().unwrap();
            s.item = Some(item.clone());
        }
        self.download_item(item).await
    }
    async fn download_item(self: &Arc<Self>, item: Item) -> anyhow::Result<()> {
        let url = Url::parse(&item.url)?;
        let origin = Url::parse(&plist("SUFeedURL"))?;
        let result = download(&url, &origin, item.length, |received| {
            let mut s = self.state.lock().unwrap();
            if s.install {
                self.publish(
                    &mut s,
                    "downloading",
                    Some(received as f64 / item.length as f64),
                    None,
                );
            }
        })
        .await;
        let bytes = match result {
            Ok(b) => b,
            Err(e) => {
                let mut s = self.state.lock().unwrap();
                if !s.install {
                    self.publish(&mut s, "available", None, None);
                }
                return Err(e);
            }
        };
        feed::verify(
            &bytes,
            item.length,
            &item.signature,
            &plist("SUPublicEDKey"),
        )?;
        tokio::fs::create_dir_all(&self.directory).await?;
        let path = self.directory.join(format!("{}.exe", uuid::Uuid::new_v4()));
        tokio::fs::write(&path, &bytes).await?;
        let install = {
            let mut s = self.state.lock().unwrap();
            s.path = Some(path);
            self.publish(&mut s, "ready", None, None);
            s.install
        };
        if install {
            self.launch().await?;
        }
        Ok(())
    }
    pub fn install(self: &Arc<Self>) {
        let (path, item) = {
            let mut s = self.state.lock().unwrap();
            s.install = true;
            if s.busy {
                self.publish(&mut s, "downloading", None, None);
                return;
            }
            s.busy = true;
            if s.path.is_none() && s.item.is_some() {
                self.publish(&mut s, "downloading", None, None);
            }
            (s.path.clone(), s.item.clone())
        };
        let this = self.clone();
        tokio::spawn(async move {
            let result = if path.is_some() {
                this.launch().await
            } else if let Some(item) = item {
                this.download_item(item).await
            } else {
                Ok(())
            };
            {
                let mut s = this.state.lock().unwrap();
                s.busy = false;
                s.install = false;
            }
            if let Err(e) = result {
                this.notice("failed", Some(e.to_string()));
            }
        });
    }
    async fn launch(&self) -> anyhow::Result<()> {
        let (path, item) = {
            let s = self.state.lock().unwrap();
            (s.path.clone(), s.item.clone())
        };
        let (Some(path), Some(item)) = (path, item) else {
            anyhow::bail!("No update is ready to install.");
        };
        let bytes = tokio::fs::read(&path).await?;
        let verification = feed::verify(
            &bytes,
            item.length,
            &item.signature,
            &plist("SUPublicEDKey"),
        );
        if let Err(error) = verification {
            // A cached installer may have changed since download. Discard it before any retry.
            tokio::fs::remove_file(&path).await?;
            self.state.lock().unwrap().path = None;
            return Err(error);
        }
        {
            let mut s = self.state.lock().unwrap();
            self.publish(&mut s, "installing", None, None);
        }
        self.platform
            .install_update(&path)
            .map_err(anyhow::Error::from)
    }
}
fn allowed(url: &Url, feed: &Url) -> bool {
    #[cfg(feature = "test-hooks")]
    if url.scheme() == "http" && url.host_str() == Some("127.0.0.1")
        && feed.scheme() == "http" && feed.host_str() == Some("127.0.0.1")
        && url.port() == feed.port() && url.username().is_empty() && url.password().is_none() {
        return true;
    }
    url.scheme() == "https"
        && url.username().is_empty()
        && url.password().is_none()
        && url.host_str().is_some_and(|h| {
            // GitHub serves release assets from release-assets.githubusercontent.com (seen on 2026-10-31 following
            // the real feed's redirect), and formerly from objects.githubusercontent.com.
            ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(&h)
                || Some(h) == feed.host_str()
        })
}
async fn download(
    url: &Url,
    feed: &Url,
    limit: usize,
    progress: impl Fn(usize),
) -> anyhow::Result<Vec<u8>> {
    let mut url = url.clone();
    let client = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(300))
        .build()?;
    for _ in 0..=10 {
        anyhow::ensure!(allowed(&url, feed), "Update address is not allowed");
        let mut response = client.get(url.clone()).send().await?;
        if response.status().is_redirection() {
            url = url.join(
                response
                    .headers()
                    .get("location")
                    .ok_or_else(|| anyhow::anyhow!("Missing redirect"))?
                    .to_str()?,
            )?;
            continue;
        }
        response.error_for_status_ref()?;
        let mut bytes = vec![];
        while let Some(chunk) = response.chunk().await? {
            anyhow::ensure!(
                bytes.len() + chunk.len() <= limit,
                "Update exceeds expected length"
            );
            bytes.extend_from_slice(&chunk);
            progress(bytes.len());
        }
        return Ok(bytes);
    }
    Err(anyhow::anyhow!("Too many update redirects"))
}

#[cfg(test)]
mod plist_tests {
    #[test]
    fn the_shared_feed_and_key_are_read_from_info_plist() {
        assert!(super::plist("SUFeedURL").starts_with("https://"));
        assert_eq!(super::plist("SUPublicEDKey").len(), 44);
    }
}

/// Startup only: `new` may be given a caller-owned temporary folder by tests.
pub fn sweep(directory: &std::path::Path) {
    if let Ok(entries)=std::fs::read_dir(directory) {
        for entry in entries.flatten() {
            let path=entry.path();
            if path.extension().is_some_and(|e|e.eq_ignore_ascii_case("exe")) && entry.file_type().is_ok_and(|t|t.is_file()) { let _=std::fs::remove_file(path); }
        }
    }
}

#[cfg(test)]
mod sweep_tests {
 #[test] fn startup_removes_only_installers_in_its_folder() {
  let dir=std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());std::fs::create_dir_all(dir.join("nested")).unwrap();
  for file in ["old.exe","old.EXE","keep.txt","nested/keep.exe"] {std::fs::write(dir.join(file),b"fixture").unwrap();}
  super::sweep(&dir); assert!(!dir.join("old.exe").exists());assert!(!dir.join("old.EXE").exists());
  assert!(dir.join("keep.txt").exists());assert!(dir.join("nested/keep.exe").exists());std::fs::remove_dir_all(dir).unwrap();
 }
}
