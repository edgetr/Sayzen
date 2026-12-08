//! The microphone test of Settings › Dictation and onboarding (`MicrophoneMonitor` and its owner in
//! `WebCoordinator`, Sources/Sayzen): `start_mic_monitor` opens the chosen microphone and sends the main window
//! `amplitude-update`, 0…100, at 20 Hz, until `stop_mic_monitor`, a settings change, a recording or conversation
//! starting, the main window closing or Sayzen quitting. Nothing it hears is kept, transcribed or sent: only one
//! 50 ms window and its level are held. A failure to open arrives as `mic-monitor-error` `{message}`.

use super::error::CommandError;
use super::recording::{self, words};
use super::{Cancellation, Engine, Surface};
use serde_json::{json, Value};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// The level meter's window (`MicrophoneLevelMeter.windowFrames`): 50 ms at 16 kHz.
const WINDOW: usize = 800;
/// How often the level goes out (the Mac's 0.05 s timer).
const TICK: Duration = Duration::from_millis(50);
/// A level older than this is silence (`MicrophoneLevelMeter.level`).
const FRESH: Duration = Duration::from_millis(200);

/// Windows' own words for a blocked microphone (`CaptureError::Blocked`); the pages look for "microphone access".
pub const BLOCKED: &str = "Windows is blocking the microphone. Turn on microphone access for desktop apps in Windows Settings › Privacy & security › Microphone.";
/// `WebCoordinator.startMicrophoneMonitor`'s refusal while a recording runs.
pub const BUSY: &str = "Finish the recording before testing the microphone.";

#[derive(Default)]
pub struct Monitor(Mutex<State>);

#[derive(Default)]
struct State {
    /// Which start the running monitor belongs to: a stale one neither emits nor reports.
    generation: u64,
    running: Option<Cancellation>,
}

/// `MicrophoneLevelMeter`: the latest complete 50 ms window's RMS on the −60…0 dB scale, zero once samples stop.
#[derive(Default)]
pub(crate) struct Meter {
    window: Vec<f32>,
    latest: f32,
    measured: Option<Instant>,
}

impl Meter {
    pub(crate) fn append(&mut self, samples: &[f32], now: Instant) {
        let mut rest = samples;
        while !rest.is_empty() {
            let take = (WINDOW - self.window.len()).min(rest.len());
            self.window.extend_from_slice(&rest[..take]);
            rest = &rest[take..];
            if self.window.len() == WINDOW {
                self.latest = words::bars(&self.window, 1)[0];
                self.measured = Some(now);
                self.window.clear();
            }
        }
    }

    pub(crate) fn level(&self, now: Instant) -> f32 {
        if self.measured.is_some_and(|at| now.saturating_duration_since(at) < FRESH) { self.latest } else { 0.0 }
    }
}

/// `startMicrophoneMonitor`: refuses while a recording runs or the microphone is blocked; otherwise answers at once
/// and opens the microphone in the background.
pub(crate) fn start(engine: &Arc<Engine>) -> Result<(), CommandError> {
    stop(engine);
    let allowed = engine.platform.permissions().get("microphone").and_then(Value::as_bool).unwrap_or(false);
    if !allowed { return Err(CommandError::coded(BLOCKED, "microphone_denied")); }
    if !recording::microphone_free(engine) { return Err(CommandError::invalid(BUSY)); }
    let cancel = Cancellation::default();
    let generation = {
        let mut state = engine.monitor.0.lock().unwrap();
        state.generation += 1;
        state.running = Some(cancel.clone());
        state.generation
    };
    let microphone = recording::microphone(engine);
    let weak = Arc::downgrade(engine);
    let platform = engine.platform.clone();
    tokio::spawn(async move {
        let opened = tokio::task::spawn_blocking(move || platform.start_listening(microphone.as_deref())).await;
        let stream = match opened {
            Ok(Ok(stream)) => stream,
            failed => {
                let message = match failed { Ok(Err(error)) => error.message, _ => "The microphone could not start.".into() };
                if let Some(engine) = weak.upgrade() { fail(&engine, generation, message); }
                return;
            }
        };
        let mut stream = stream;
        let mut meter = Meter::default();
        let mut ticks = tokio::time::interval_at(tokio::time::Instant::now() + TICK, TICK);
        ticks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            if cancel.is_cancelled() { break; }
            ticks.tick().await;
            if cancel.is_cancelled() { break; }
            let Some(engine) = weak.upgrade() else { break };
            let now = Instant::now();
            meter.append(&stream.take(), now);
            engine.platform.emit(Some(Surface::Main), "amplitude-update", json!(f64::from(meter.level(now)) * 100.0));
        }
        // Closing a microphone waits for its thread: never on the async threads.
        tokio::task::spawn_blocking(move || drop(stream));
    });
    Ok(())
}

/// `stopMicrophoneMonitor`: the microphone closes and the meter falls to zero.
pub(crate) fn stop(engine: &Engine) {
    let running = {
        let mut state = engine.monitor.0.lock().unwrap();
        state.generation += 1;
        state.running.take()
    };
    let Some(running) = running else { return };
    running.cancel();
    engine.platform.emit(Some(Surface::Main), "amplitude-update", json!(0.0));
}

/// Whether a monitor runs (or is opening).
#[cfg(test)]
fn running(engine: &Engine) -> bool { engine.monitor.0.lock().unwrap().running.is_some() }

fn fail(engine: &Arc<Engine>, generation: u64, message: String) {
    if engine.monitor.0.lock().unwrap().generation != generation { return; }
    stop(engine);
    engine.platform.emit(None, "mic-monitor-error", json!({ "message": message }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::tests::engine;
    use std::sync::atomic::Ordering;

    fn levels(platform: &crate::engine::tests::FakePlatform) -> Vec<f64> {
        platform.events.lock().unwrap().iter()
            .filter(|(surface, event, _)| *surface == Some(Surface::Main) && event == "amplitude-update")
            .map(|(_, _, payload)| payload.as_f64().expect("a number")).collect()
    }

    async fn wait_until(what: &str, mut done: impl FnMut() -> bool) {
        for _ in 0..300 {
            if done() { return; }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("never: {what}");
    }

    #[test]
    fn the_meter_measures_whole_50_ms_windows_and_falls_to_zero() {
        let start = Instant::now();
        let mut meter = Meter::default();
        // Less than a window: nothing measured yet.
        meter.append(&[1.0; 799], start);
        assert_eq!(meter.level(start), 0.0);
        // The window completes: full scale.
        meter.append(&[1.0; 1], start);
        assert!((meter.level(start) - 1.0).abs() < 1e-6);
        // Half the dB range (−30 dB) in the next window, measured from samples split across two takes.
        meter.append(&[0.031_622_8; 300], start);
        meter.append(&[0.031_622_8; 500], start);
        assert!((meter.level(start) - 0.5).abs() < 1e-3);
        // No samples for 200 ms: silence, as the Mac's meter says.
        assert!(meter.level(start + Duration::from_millis(199)) > 0.0);
        assert_eq!(meter.level(start + Duration::from_millis(200)), 0.0);
    }

    #[tokio::test]
    async fn levels_go_to_the_main_window_at_20_hz_until_stopped() {
        let (platform, engine, dir) = engine();
        // A full-scale tone, then quiet.
        platform.streams.lock().unwrap().push_back(vec![1.0; 800 * 6]);
        assert_eq!(engine.invoke("start_mic_monitor", json!({}), Surface::Main).await.unwrap(), Value::Null);
        wait_until("levels", || levels(&platform).len() >= 8).await;
        let heard = levels(&platform);
        assert!((heard[0] - 100.0).abs() < 1e-3, "{heard:?}");
        assert!(heard.iter().all(|level| (0.0..=100.0).contains(level)));
        assert_eq!(*heard.last().unwrap(), 0.0, "quiet after the tone");
        assert_eq!(*platform.listens.lock().unwrap(), 1);
        assert_eq!(*platform.listened_devices.lock().unwrap(), vec![None], "the system's microphone");
        // 20 a second, never faster: half a second brings at most 10 (and one more for a tick on the edge).
        let before = levels(&platform).len();
        tokio::time::sleep(Duration::from_millis(500)).await;
        let sent = levels(&platform).len() - before;
        assert!((3..=11).contains(&sent), "{sent} levels in 0.5 s");

        engine.invoke("stop_mic_monitor", json!({}), Surface::Main).await.unwrap();
        assert!(!running(&engine));
        let count = levels(&platform).len();
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(levels(&platform).len(), count, "nothing after stopping");
        assert_eq!(*levels(&platform).last().unwrap(), 0.0);
        // Stopping again sends nothing more.
        engine.invoke("stop_mic_monitor", json!({}), Surface::Main).await.unwrap();
        assert_eq!(levels(&platform).len(), count);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn it_listens_on_the_chosen_microphone_and_a_settings_change_stops_it() {
        let (platform, engine, dir) = engine();
        let pick = json!({"intent": {"type": "select_static_microphone", "reference": "mic-1"}});
        engine.invoke("update_settings_intent", pick, Surface::Main).await.unwrap();
        engine.invoke("start_mic_monitor", json!({}), Surface::Main).await.unwrap();
        wait_until("levels", || !levels(&platform).is_empty()).await;
        assert_eq!(*platform.listened_devices.lock().unwrap(), vec![Some("mic-1".to_owned())]);
        let off = json!({"intent": {"type": "set_boolean_preference", "key": "live_words", "enabled": false}});
        engine.invoke("update_settings_intent", off, Surface::Main).await.unwrap();
        assert!(!running(&engine));
        let count = levels(&platform).len();
        tokio::time::sleep(Duration::from_millis(150)).await;
        assert_eq!(levels(&platform).len(), count);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_blocked_or_failing_microphone_is_reported() {
        let (platform, engine, dir) = engine();
        platform.microphone_blocked.store(true, Ordering::SeqCst);
        let error = engine.invoke("start_mic_monitor", json!({}), Surface::Main).await.unwrap_err();
        assert_eq!((error.code, error.message.as_str()), ("microphone_denied", BLOCKED));
        assert_eq!(*platform.listens.lock().unwrap(), 0);

        platform.microphone_blocked.store(false, Ordering::SeqCst);
        platform.listen_fails.store(true, Ordering::SeqCst);
        engine.invoke("start_mic_monitor", json!({}), Surface::Main).await.unwrap();
        let error = || platform.events.lock().unwrap().iter().find(|(_, event, _)| event == "mic-monitor-error").cloned();
        wait_until("an error", || error().is_some()).await;
        let (surface, _, payload) = error().unwrap();
        assert_eq!((surface, payload), (None, json!({"message": "No microphone"})));
        assert!(!running(&engine));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn it_never_runs_alongside_a_recording() {
        let (platform, engine, dir) = engine();
        *platform.whisper.lock().unwrap() = Some(crate::engine::providers::WhisperState {
            loaded: Some("parakeet-tdt-0.6b-v2".into()), loaded_ready: true, preparing: None, stage: crate::engine::providers::WhisperStage::Ready, progress: None,
            downloaded: vec!["parakeet-tdt-0.6b-v2".into()], incomplete: vec![], status: String::new(),
        });
        *platform.microphone.lock().unwrap() = Some(vec![0.3; 16_000]);
        engine.invoke("start_mic_monitor", json!({}), Surface::Main).await.unwrap();
        assert!(running(&engine));
        // A recording starting stops the test (`onOperationBegan`).
        engine.invoke("queued_hotkey_start", json!({}), Surface::Main).await.unwrap();
        wait_until("recording", || recording::capturing(&engine)).await;
        assert!(!running(&engine));
        // While it records, the test is refused.
        let error = engine.invoke("start_mic_monitor", json!({}), Surface::Main).await.unwrap_err();
        assert_eq!(error.message, BUSY);
        assert!(!running(&engine));
        std::fs::remove_dir_all(dir).unwrap();
    }
}
