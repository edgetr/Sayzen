//! `BackgroundAudio` (BackgroundAudio.swift): while a recording listens, other apps play at a fifth of their volume
//! (Settings › Dictation › "Mute background audio", on by default), and get it back afterwards. On Windows each
//! other app's own audio session is turned down (`IAudioSessionManager2`); the master volume is never touched. A
//! volume the person changed meanwhile is theirs: it is left as they set it.
//!
//! The volume calls block, so one thread of its own makes them, in the order they were asked for.
//!
//! Windows remembers each app's volume, so a Sayzen that crashed while others were turned down would leave them quiet
//! for good. The turned-down sessions are therefore written to `background-audio.json` while they last, and the next
//! launch gives back any volume still where Sayzen left it (`recover`).

use crate::engine::Platform;
use std::sync::atomic::{AtomicBool, Ordering};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::sync::{mpsc, Arc, Mutex, OnceLock};
use std::time::Duration;

enum Job {
    Reduce,
    Restore(Option<mpsc::Sender<()>>),
}

/// A turned-down session: the volume it had, and the one it was given.
#[derive(Serialize, Deserialize)]
struct Lease { session: String, original: f32, reduced: f32 }

pub struct Background {
    active: AtomicBool,
    worker: Mutex<Option<mpsc::Sender<Job>>>,
    ledger: OnceLock<PathBuf>,
}

impl Default for Background {
    fn default() -> Self { Self { active: AtomicBool::new(false), worker: Mutex::new(None), ledger: OnceLock::new() } }
}

impl Background {
    /// At launch: gives back the volumes an earlier Sayzen turned down and never restored, then keeps its own
    /// turned-down sessions in `ledger` from now on. A volume the person has changed since is left alone.
    pub fn recover(&self, platform: &dyn Platform, ledger: PathBuf) {
        if let Some(mut leases) = std::fs::read(&ledger).ok().and_then(|data| serde_json::from_slice::<Vec<Lease>>(&data).ok()) {
            restore(platform, &mut leases);
            record(Some(&ledger), &leases);
        }
        let _ = self.ledger.set(ledger);
    }

    /// `update(recording:enabled:)`: turns the other apps down when a recording begins listening, back when it ends.
    pub fn update(&self, platform: &Arc<dyn Platform>, recording: bool, enabled: bool) {
        let reduce = recording && enabled;
        if self.active.swap(reduce, Ordering::SeqCst) == reduce { return; }
        self.send(platform, if reduce { Job::Reduce } else { Job::Restore(None) });
    }

    /// Waits for the other apps to get their volume back, so quitting never leaves them quiet.
    pub fn restore(&self, platform: &Arc<dyn Platform>) {
        self.active.store(false, Ordering::SeqCst);
        let (done, wait) = mpsc::channel();
        self.send(platform, Job::Restore(Some(done)));
        let _ = wait.recv_timeout(Duration::from_secs(3));
    }

    fn send(&self, platform: &Arc<dyn Platform>, job: Job) {
        let mut worker = self.worker.lock().unwrap();
        let sender = worker.get_or_insert_with(|| {
            let (sender, jobs) = mpsc::channel();
            let platform = platform.clone();
            let ledger = self.ledger.get().cloned();
            let _ = std::thread::Builder::new().name("sayzen-background-audio".into()).spawn(move || work(platform, jobs, ledger));
            sender
        });
        let _ = sender.send(job);
    }
}

fn work(platform: Arc<dyn Platform>, jobs: mpsc::Receiver<Job>, ledger: Option<PathBuf>) {
    let mut leases: Vec<Lease> = ledger.as_deref().and_then(|path| std::fs::read(path).ok())
        .and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
    for job in jobs {
        match job {
            Job::Reduce => {
                restore(platform.as_ref(), &mut leases);
                for session in platform.background_sessions() {
                    // Never stack a second lease over a restore that failed.
                    if leases.iter().any(|lease| lease.session == session) { continue; }
                    let Some(value) = platform.background_volume(&session).filter(|v| v.is_finite() && *v > 0.0) else { continue };
                    let reduced = value * 0.2;
                    leases.push(Lease { session: session.clone(), original: value, reduced });
                    // Write ahead: even a crash inside the volume setter can be recovered.
                    if !record(ledger.as_deref(), &leases) { leases.pop(); continue; }
                    platform.set_background_volume(&session, reduced);
                }
            }
            Job::Restore(done) => {
                restore(platform.as_ref(), &mut leases);
                // The ledger is settled before anyone waiting hears it's done: quitting next must find it right.
                record(ledger.as_deref(), &leases);
                if let Some(done) = done { let _ = done.send(()); }
                continue;
            }
        }
        record(ledger.as_deref(), &leases);
    }
    // The engine went away: whatever is still turned down gets its volume back.
    restore(platform.as_ref(), &mut leases);
    record(ledger.as_deref(), &leases);
}

/// Keeps the ledger to what is turned down right now: written while there is something, gone when nothing is.
fn record(ledger: Option<&Path>, leases: &[Lease]) -> bool {
    let Some(ledger) = ledger else { return true };
    if leases.is_empty() { return std::fs::remove_file(ledger).is_ok() || !ledger.exists(); }
    serde_json::to_vec(leases).ok().is_some_and(|data| crate::engine::settings::write_atomic(ledger, &data).is_ok())
}

fn restore(platform: &dyn Platform, leases: &mut Vec<Lease>) {
    leases.retain(|lease| {
        let Some(current) = platform.background_volume(&lease.session) else { return true };
        (current - lease.reduced).abs() < 0.005 && !platform.set_background_volume(&lease.session, lease.original)
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::tests::FakePlatform;

    fn ledger() -> PathBuf { std::env::temp_dir().join(format!("sayzen-background-{}.json", uuid::Uuid::new_v4())) }

    #[test]
    fn a_crashed_sayzens_turned_down_apps_get_their_volume_back_at_the_next_launch() {
        let ledger = ledger();
        let platform = FakePlatform::default();
        platform.volumes.lock().unwrap().extend([("music".to_owned(), 0.16), ("call".to_owned(), 0.5)]);
        // What a Sayzen that crashed left behind: music turned down from 0.8, the call too but then moved by hand.
        std::fs::write(&ledger, serde_json::to_vec(&vec![
            Lease { session: "music".into(), original: 0.8, reduced: 0.16 },
            Lease { session: "call".into(), original: 1.0, reduced: 0.2 },
        ]).unwrap()).unwrap();
        Background::default().recover(&platform, ledger.clone());
        let volumes = platform.volumes.lock().unwrap();
        assert!((volumes["music"] - 0.8).abs() < 1e-6);
        assert!((volumes["call"] - 0.5).abs() < 1e-6, "a volume the person changed is theirs");
        assert!(!ledger.exists());
    }

    #[test]
    fn an_unwritable_ledger_prevents_reduction() {
        let path = ledger();
        // A file cannot be used as the ledger's parent directory.
        std::fs::write(&path, b"blocked").unwrap();
        let fake = Arc::new(FakePlatform::default());
        fake.volumes.lock().unwrap().insert("music".into(), 0.8);
        let (sender, jobs) = mpsc::channel();
        sender.send(Job::Reduce).unwrap();
        drop(sender);
        work(fake.clone(), jobs, Some(path.join("ledger.json")));
        assert!(fake.volume_changes.lock().unwrap().is_empty());
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn failed_recovery_keeps_the_lease_for_the_next_launch() {
        let path = ledger();
        let fake = FakePlatform::default();
        fake.volumes.lock().unwrap().insert("music".into(), 0.16);
        fake.volume_fails.store(true, Ordering::SeqCst);
        std::fs::write(&path, serde_json::to_vec(&vec![Lease { session: "music".into(), original: 0.8, reduced: 0.16 }]).unwrap()).unwrap();
        Background::default().recover(&fake, path.clone());
        assert!(path.exists());
        fake.volume_fails.store(false, Ordering::SeqCst);
        Background::default().recover(&fake, path.clone());
        assert_eq!(fake.volumes.lock().unwrap()["music"], 0.8);
        assert!(!path.exists());
    }

    #[test]
    fn new_work_preserves_an_unrestored_lease_from_launch() {
        let path = ledger();
        let fake = Arc::new(FakePlatform::default());
        fake.volumes.lock().unwrap().insert("music".into(), 0.16);
        fake.volume_fails.store(true, Ordering::SeqCst);
        std::fs::write(&path, serde_json::to_vec(&vec![Lease { session: "music".into(), original: 0.8, reduced: 0.16 }]).unwrap()).unwrap();
        Background::default().recover(fake.as_ref(), path.clone());
        let (sender, jobs) = mpsc::channel();
        sender.send(Job::Reduce).unwrap(); drop(sender);
        work(fake.clone(), jobs, Some(path.clone()));
        let leases: Vec<Lease> = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(leases[0].original, 0.8);
        fake.volume_fails.store(false, Ordering::SeqCst);
        Background::default().recover(fake.as_ref(), path);
        assert_eq!(fake.volumes.lock().unwrap()["music"], 0.8);
    }

    #[test]
    fn the_ledger_lasts_exactly_as_long_as_something_is_turned_down() {
        let ledger = ledger();
        let fake = Arc::new(FakePlatform::default());
        fake.volumes.lock().unwrap().insert("music".to_owned(), 0.8);
        let platform: Arc<dyn Platform> = fake.clone();
        let background = Background::default();
        background.recover(platform.as_ref(), ledger.clone());
        background.update(&platform, true, true);
        // The worker writes the ledger (synced to disk, which takes a while when the whole suite writes at once) and
        // only then turns the music down: both are waited for, not just the file.
        let lowered = || (fake.volumes.lock().unwrap()["music"] - 0.16).abs() < 1e-6;
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while !(ledger.exists() && lowered()) && std::time::Instant::now() < deadline { std::thread::sleep(Duration::from_millis(10)); }
        assert!(ledger.exists(), "written while the music is turned down");
        assert!((fake.volumes.lock().unwrap()["music"] - 0.16).abs() < 1e-6);
        background.restore(&platform);
        assert!(!ledger.exists(), "gone once the music has its volume back");
        assert!((fake.volumes.lock().unwrap()["music"] - 0.8).abs() < 1e-6);
    }
}
