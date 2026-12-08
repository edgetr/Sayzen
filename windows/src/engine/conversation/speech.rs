//! Answers read aloud (`SpeechOutput` and the speech half of WebCoordinator+Autonomy.swift): only with Settings ›
//! Assistant's "Read answers aloud" on (off by default), never to a locked or sleeping PC, and never over the person.
//! The shell says them with Windows' own voices; this decides what is said, in which voice, and when the microphone
//! should take what it hears for Sayzen's own voice.

use super::words;
use crate::engine::Engine;
use serde_json::Value;
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant};

/// One of the PC's voices.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VoiceInfo {
    pub id: String,
    /// BCP-47, "en-US", "de-DE".
    pub language: String,
    pub name: String,
}

/// Where speech goes. `Nowhere` is still synthesized, so the flow runs, but nothing is played.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Output { Speakers, Nowhere }

/// With `SAYZEN_SILENT=1` nothing Sayzen says is ever played, so the test laptop stays silent.
pub fn silent_from_environment() -> bool { std::env::var_os("SAYZEN_SILENT").is_some_and(|value| value == "1") }

/// `SpeechOutput.best`: a voice of the answer's language, for English the person's own region first ("en-GB" for
/// someone in Britain, else "US"). `None` leaves the choice to Windows. Windows' voices carry no quality grade, so
/// among equals the order Windows lists them in decides.
pub fn best(voices: &[VoiceInfo], language: &str, region: Option<&str>) -> Option<String> {
    let preferred = (language == "en").then(|| region.filter(|r| !r.is_empty()).unwrap_or("US").to_uppercase());
    let matching: Vec<&VoiceInfo> = voices.iter().filter(|v| {
        let tag = v.language.to_lowercase();
        tag == language || tag.starts_with(&format!("{language}-"))
    }).collect();
    let local = |v: &VoiceInfo| preferred.as_ref().is_some_and(|region| v.language.to_uppercase().ends_with(&format!("-{region}")));
    matching.iter().find(|v| local(v)).or(matching.first()).map(|v| v.id.clone())
}

/// What is being said, and what waits to be.
#[derive(Default)]
pub(super) struct State {
    /// While Sayzen speaks, and a moment after: what the microphone hears then is Sayzen, not the person.
    pub until: Option<Instant>,
    /// The spoken conversation's latest reply, said once the person isn't in the middle of saying something.
    pub pending_reply: Option<String>,
    /// Something Sayzen said on its own, said once the person isn't speaking; dropped when older than five minutes.
    pub deferred: Option<(String, Instant)>,
}

impl State {
    pub fn ignores_speech(&self, now: Instant) -> bool { self.until.is_some_and(|until| until > now) }
}

fn rate(engine: &Engine) -> f64 { engine.settings().get("speech_rate").and_then(Value::as_f64).unwrap_or(1.0).clamp(0.7, 1.4) }

/// `SpeechOutput.speak`: `text` with Markdown and links read as plain words, after anything already being said.
pub fn say(engine: &Arc<Engine>, text: &str) {
    let plain = words::plain(text);
    if plain.is_empty() { return; }
    let spoken: String = plain.chars().take(2_000).collect();
    // Answers are in English unless the person uses another language, and nothing here tells which one that is, so
    // the voice is English: from where the person lives first.
    let voice = best(&engine.platform.speech_voices(), "en", engine.platform.region().as_deref());
    // Roughly how long it will take, so the microphone can ignore it even before the first word.
    {
        let mut state = engine.voice.state.lock().unwrap();
        let now = Instant::now();
        let start = state.speech.until.filter(|u| *u > now).unwrap_or(now);
        state.speech.until = Some(start + Duration::from_secs_f64(spoken.chars().count() as f64 / 14.0 + 1.0));
    }
    let output = if engine.voice.silent() { Output::Nowhere } else { Output::Speakers };
    let weak: Weak<Engine> = Arc::downgrade(engine);
    engine.platform.speak(&spoken, voice.as_deref(), rate(engine), output, Arc::new(move || { if let Some(engine) = weak.upgrade() { finished(&engine) } }));
    super::changed_home(engine);
}

/// `SpeechOutput.stop`.
pub fn stop(engine: &Arc<Engine>) {
    if !engine.platform.is_speaking() { return; }
    engine.platform.stop_speaking();
    engine.voice.state.lock().unwrap().speech.until = Some(Instant::now() + Duration::from_millis(400));
    super::changed_home(engine);
}

/// Everything queued was said (or stopped).
fn finished(engine: &Arc<Engine>) {
    if engine.platform.is_speaking() { return; }
    engine.voice.state.lock().unwrap().speech.until = Some(Instant::now() + Duration::from_millis(400));
    super::changed_home(engine);
    // "Hey Sayzen" listens again once the moment after speech has passed.
    let owner = engine.clone();
    engine.voice.spawn(async move { tokio::time::sleep(Duration::from_millis(600)).await; super::sync(&owner); });
}

/// `WebCoordinator.speak`: an answer read aloud, only with "Read answers aloud" on and never to a locked or sleeping PC.
pub fn speak(engine: &Arc<Engine>, text: &str) {
    if engine.settings().get("speak_replies").and_then(Value::as_bool) != Some(true) || engine.platform.screen_away() { return; }
    say(engine, text);
}
