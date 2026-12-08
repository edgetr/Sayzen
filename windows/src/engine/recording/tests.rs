//! The recorder's rules against the Mac's (RecordingSessionLifecycleTests, RecordingStartAdmissionTests,
//! SpokenEnterTests, LiveWordsTests… in Tests/SayzenTests), and whole recordings through `FakePlatform`: a fake
//! microphone, a fake Whisper and a fake provider on 127.0.0.1. No real provider is called.

use super::session::*;
use super::words::{live, spoken_enter, SpeechPause};
use super::*;
use crate::engine::providers::client::tests::{anthropic_text, client_for, Received};
use crate::engine::tests::{engine, FakePlatform};
use std::time::{Duration, Instant};

// MARK: The lifecycle

#[test]
fn a_dictation_sends_the_macs_events_in_order() {
    let turn = Uuid::new_v4();
    let token = id(turn);
    let mut voice = Lifecycle::default();
    let began = voice.begin(turn, Mode::Dictation);
    let names: Vec<&str> = began.iter().map(|e| e.name.as_str()).collect();
    assert_eq!(names, ["hotkey-press", "session-transition", "overlay-visual-transition", "recording-state", "session-transition"]);
    assert_eq!(began[1].payload, json!({"type": "began", "token": token}));
    assert_eq!(began[2].payload, json!({"mode": "dictation", "phase": "recording"}));
    // The same turn doesn't begin twice; first audio is marked once.
    assert!(voice.begin(turn, Mode::Dictation).is_empty());
    assert_eq!(voice.receive_first_pcm(turn)[0].payload, json!({"type": "first_audio_marked"}));
    assert!(voice.receive_first_pcm(turn).is_empty());
    let finished = voice.finish(turn, Outcome::Completed("Hello.".into()));
    let names: Vec<&str> = finished.iter().map(|e| e.name.as_str()).collect();
    assert_eq!(names, ["recording-state", "overlay-visual-transition", "transcription-final", "overlay-visual-transition"]);
    assert_eq!(finished[2].payload, json!("Hello."));
    assert_eq!(voice.snapshot()["terminal"], json!({"id": format!("{token}:completed"), "turnId": token, "kind": "completed", "payload": "Hello."}));
    // Outcomes are emitted once.
    assert!(voice.finish(turn, Outcome::Cancelled).is_empty());
    assert_eq!(token, token.to_uppercase());
}

#[test]
fn commands_outcomes_have_their_own_names_and_payloads() {
    let turn = Uuid::new_v4();
    let mut voice = Lifecycle::default();
    assert_eq!(voice.begin(turn, Mode::Assistant)[0].name, "command-hotkey-press");
    let events = voice.finish(turn, Outcome::Completed("Paris.".into()));
    assert_eq!((events[2].name.as_str(), &events[2].payload), ("command-response-final", &json!({"text": "Paris."})));
    let mut voice = Lifecycle::default();
    voice.begin(turn, Mode::Assistant);
    let events = voice.finish(turn, Outcome::Discarded);
    assert_eq!(events[2].name, "command-hotkey-cancel");
    assert_eq!(voice.terminal.as_ref().unwrap()["kind"], "discarded");
    let mut voice = Lifecycle::default();
    voice.begin(turn, Mode::Dictation);
    let events = voice.finish(turn, Outcome::NoSpeech);
    assert_eq!(events[2].payload, json!({"reason": "backend_empty_final", "audio_saved": false, "session_id": id(turn)}));
    let mut voice = Lifecycle::default();
    voice.begin(turn, Mode::Dictation);
    let events = voice.finish(turn, Outcome::ShortPress { recording_started_at: None });
    assert_eq!(events[0].short_press_sound.map(|s| s.turn), Some(turn));
    assert_eq!(events[2].payload["code"], "too_short");
}

#[test]
fn only_a_processing_commands_turn_can_be_interrupted() {
    let turn = Uuid::new_v4();
    let mut voice = Lifecycle::default();
    voice.begin(turn, Mode::Assistant);
    // Still capturing: no interruption.
    assert!(voice.finish(turn, Outcome::Interrupted).is_empty());
    voice.stop(turn, None);
    let events = voice.finish(turn, Outcome::Interrupted);
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].name, "command-response-discarded");
    assert_eq!(voice.terminal.as_ref().unwrap()["kind"], "interrupted");
    let mut dictation = Lifecycle::default();
    dictation.begin(turn, Mode::Dictation);
    dictation.stop(turn, None);
    assert!(dictation.finish(turn, Outcome::Interrupted).is_empty());
}

#[test]
fn a_new_start_is_admitted_by_the_macs_rules() {
    let now = Instant::now();
    let at = |ms: u64| now + Duration::from_millis(ms);
    let fresh = admission::Snapshot::default();
    assert_eq!(admission::rejection(Mode::Dictation, &fresh, now, false), None);
    // The pill shown 100 ms ago: a short press is still being shown.
    let shown = admission::Snapshot { speaking_shown_at: Some(now), ..fresh };
    assert_eq!(admission::rejection(Mode::Dictation, &shown, at(100), false).unwrap().reason, admission::Reason::Visual);
    assert_eq!(admission::rejection(Mode::Dictation, &shown, at(400), false), None);
    // The island's clock holds dictation back, not Commands.
    let island = admission::Snapshot { command_shown_at: Some(now), ..fresh };
    assert!(admission::rejection(Mode::Dictation, &island, at(10), false).is_some());
    assert!(admission::rejection(Mode::Assistant, &island, at(10), false).is_none());
    let processing = admission::Snapshot { phase: 5, token_present: true, ..fresh };
    let rejected = admission::rejection(Mode::Dictation, &processing, now, false).unwrap();
    assert_eq!(rejected.event().payload, json!({"reason": "processing_in_progress", "remaining_ms": 0}));
    assert!(rejected.sound_eligible);
    let listening = admission::Snapshot { phase: 3, token_present: true, ..fresh };
    let rejected = admission::rejection(Mode::Dictation, &listening, now, false).unwrap();
    assert_eq!((rejected.reason, rejected.sound_eligible), (admission::Reason::Teardown, false));
    // Within 100 ms of the last outcome; the interrupted approval is exempt.
    let completed = admission::Snapshot { completed_at: Some(now), ..fresh };
    let rejected = admission::rejection(Mode::Assistant, &completed, at(30), false).unwrap();
    assert_eq!(rejected.event().payload, json!({"reason": "debounce", "remaining_ms": 70}));
    assert_eq!(rejected.event().blocked_start_sound_eligible, Some(false));
    assert!(admission::rejection(Mode::Assistant, &completed, at(30), true).is_none());
}

#[test]
fn a_stop_under_400_ms_is_a_short_press() {
    let now = Instant::now();
    let at = |ms: u64| now + Duration::from_millis(ms);
    assert!(stop::decision(Some(now), at(399), stop::Request::CurrentSession).discard_short_press);
    assert!(!stop::decision(Some(now), at(400), stop::Request::CurrentSession).discard_short_press);
    assert!(!stop::decision(Some(now), at(10), stop::Request::MatchingToken).discard_short_press);
    assert_eq!(stop::decision(None, now, stop::Request::CurrentSession).duration_ms, 0);
    assert_eq!(stop::short_discard_delay_ms(Some(now), Some(at(100)), at(150)), 350);
    assert_eq!(stop::short_discard_delay_ms(None, None, now), 0);
    assert_eq!(stop::short_discard_delay_ms(Some(at(500)), None, now), 400);
}

#[test]
fn the_ten_minute_limit_reports_only_when_reached() {
    let turn = Uuid::new_v4();
    let mut policy = duration::Policy::default();
    let generation = policy.begin(turn);
    assert_eq!(policy.warning(turn, generation).unwrap().payload, json!({"token": id(turn), "limit_ms": 600_000, "elapsed_ms": 540_000, "auto_stop_ms": 595_000}));
    policy.stopped(turn);
    assert!(policy.finish(turn, duration::Result::Success { pasted: true }, None).is_none());
    policy.begin(turn);
    assert!(policy.reached_limit(turn));
    assert!(!policy.reached_limit(turn));
    assert!(policy.did_reach_limit(turn));
    let event = policy.finish(turn, duration::Result::Success { pasted: true }, Some("S")).unwrap();
    assert_eq!(event.payload, json!({"token": id(turn), "limit_ms": 600_000, "auto_stop_ms": 595_000, "outcome": "success", "pasted": true, "session_id": "S"}));
    policy.begin(turn);
    policy.reached_limit(turn);
    assert_eq!(policy.finish(turn, duration::Result::Failure { audio_saved: false }, None).unwrap().payload["outcome"], "failed_no_history");
}

#[test]
fn a_surface_is_anchored_once_per_turn() {
    let now = Instant::now();
    let mut anchors = Anchors::default();
    assert!(anchors.presented(Shown::Speaking, "A", now));
    assert!(!anchors.presented(Shown::Speaking, "A", now + Duration::from_millis(50)));
    assert_eq!(anchors.shown_at(Shown::Speaking, "A"), Some(now));
    assert!(anchors.presented(Shown::Command, "A", now));
    assert!(anchors.presented(Shown::Speaking, "B", now));
    assert_eq!(anchors.shown_at(Shown::Command, "B"), None);
}

#[test]
fn the_surfaces_follow_the_web_interface() {
    assert!(visibility::shows_speaking("recording", Mode::Dictation, false));
    assert!(visibility::shows_speaking("processing", Mode::Dictation, false));
    assert!(!visibility::shows_speaking("processing", Mode::Assistant, false));
    assert!(!visibility::shows_speaking("recording", Mode::Assistant, true));
    assert!(!visibility::shows_command_response(Mode::Assistant, Phase::Listening, false, false));
    assert!(visibility::shows_command_response(Mode::Assistant, Phase::Listening, false, true));
    assert!(visibility::shows_command_response(Mode::Assistant, Phase::Thinking, false, false));
    assert!(!visibility::shows_command_response(Mode::Assistant, Phase::Preparing, true, true));
    assert!(!visibility::shows_command_response(Mode::Dictation, Phase::Answer, false, false));
}

// MARK: The words

#[test]
fn a_final_spoken_enter_is_found_and_removed() {
    use spoken_enter::{ending, stripping, Ending};
    assert_eq!(ending("Send it, enter.", true), Some(Ending::Word));
    assert_eq!(ending("Send it entır", true), None);
    assert_eq!(ending("ENTER!", true), Some(Ending::Word));
    assert_eq!(ending("That was entertainment.", true), None);
    assert_eq!(ending("Please re-enter", true), None);
    assert_eq!(ending("Put it in there.", true), None);
    assert_eq!(ending("Done. In there.", true), Some(Ending::Lookalike));
    assert_eq!(ending("Done. Ender.", true), None);
    assert_eq!(ending("Done. (Inter)", true), Some(Ending::Lookalike));
    assert_eq!(ending("Done. Inter.", false), None);
    assert_eq!(stripping("Send it, enter.", false), "Send it.");
    assert_eq!(stripping("Send it enter", false), "Send it");
    assert_eq!(stripping("Is it done? Enter.", false), "Is it done?");
    assert_eq!(stripping("enter", false), "");
    assert_eq!(stripping("No enter here", false), "No enter here");
    assert_eq!(stripping("Put it in there.", false), "Put it in there.");
    assert_eq!(stripping("Put it, in there.", true), "Put it.");
}

#[test]
fn the_detector_waits_for_the_speaker_to_stop() {
    let mut detector = spoken_enter::Detector::default();
    // Still speaking: the next pass must agree.
    assert!(!detector.receive("press enter", false));
    assert!(detector.receive("press enter", false));
    assert!(!detector.receive("press enter", true));
    let mut detector = spoken_enter::Detector::default();
    assert!(detector.receive("send it, enter", true));
    // A lookalike needs both a pause and a second pass.
    let mut detector = spoken_enter::Detector::default();
    assert!(!detector.receive("Done. In there.", true));
    assert!(detector.receive("Done. In there.", true));
    assert!(detector.fired_on_lookalike);
}

#[test]
fn a_pause_is_reported_once_as_it_begins() {
    let mut pause = SpeechPause::default();
    let loud = |n: usize| vec![0.3f32; n];
    let mut samples = loud(16_000);
    samples.extend(vec![0.0; 4_800]);
    let audio = RecentAudio { samples, start: 2.0 };
    assert_eq!(pause.began(&audio), Some(3.0));
    assert_eq!(pause.began(&audio), None);
    // Speaking again re-arms it.
    assert_eq!(pause.began(&RecentAudio { samples: loud(8_000), start: 0.0 }), None);
    assert!(pause.began(&audio).is_some());
    assert_eq!(SpeechPause::default().began(&RecentAudio { samples: vec![0.0; 3_000], start: 0.0 }), None);
}

fn word(text: &str, start: f64, end: f64) -> live::Word { live::Word { text: text.into(), start, end } }

#[test]
fn live_words_show_once_two_passes_agree() {
    let mut words = live::LiveWords::default();
    assert!(!words.receive(&[word("Hello", 0.0, 0.4), word("there", 0.5, 0.9)], 1.0));
    assert!(words.receive(&[word("hello,", 0.0, 0.4), word("there", 0.5, 0.9), word("friend", 1.0, 1.4)], 1.5));
    // Shown as the latest pass wrote them.
    assert_eq!(words.text(), "hello, there");
    // A shown word never changes, and the next pass lines up by time.
    assert!(words.receive(&[word("Hallo", 0.0, 0.4), word("there", 0.5, 0.9), word("friend", 1.0, 1.4)], 1.6));
    assert_eq!(words.text(), "hello, there friend");
    // A word waiting longer than the patience shows as heard.
    let mut patient = live::LiveWords::default();
    assert!(patient.receive(&[word("early", 0.0, 0.5)], 7.0));
    assert_eq!(patient.window_length(30.0), 12.0);
    assert_eq!(live::LiveWords::default().window_length(3.0), 8.0);
}

#[test]
fn words_without_timings_share_the_span_by_length() {
    let words = live::estimate("a bb", 0.0, 5.0);
    assert_eq!(words.len(), 2);
    assert!((words[0].end - 2.0).abs() < 1e-9 && (words[1].end - 5.0).abs() < 1e-9);
    assert!(live::estimate("   ", 0.0, 1.0).is_empty());
}

#[test]
fn silence_is_not_speech_and_the_meter_follows_decibels() {
    assert!(!words::heard_speech(&[0.0; 16_000]));
    assert!(!words::heard_speech(&[0.3; 1_600]));
    assert!(words::heard_speech(&[0.3; 1_920]));
    let bars = words::bars(&[1.0; 800], 10);
    assert_eq!(bars.len(), 10);
    assert!(bars.iter().all(|b| (b - 1.0).abs() < 1e-6));
    assert_eq!(words::bars(&[], 10), vec![0.0; 10]);
}

#[test]
fn cues_follow_the_capture_not_the_text() {
    let mut policy = sounds::Policy::default();
    let state = |recording: bool| Event::new("recording-state", json!({"recording": recording}));
    assert_eq!(policy.cue(&state(true), true), Some(sounds::Cue::RecordingStart));
    assert_eq!(policy.cue(&state(true), true), None);
    let blocked = Event::new("recording-start-blocked", json!({"reason": "processing_in_progress", "remaining_ms": 0}));
    // Not while recording.
    assert_eq!(policy.cue(&blocked, true), None);
    assert_eq!(policy.cue(&state(false), false), None);
    assert_eq!(policy.cue(&blocked, true), Some(sounds::Cue::RecordingBlocked));
    assert_eq!(sounds::Cue::RecordingStop.file(), "recording-stop");
    let now = Instant::now();
    let short = Event { short_press_sound: Some(ShortPressSound { recording_started_at: Some(now), mode: Mode::Dictation, turn: Uuid::new_v4() }), ..state(false) };
    assert_eq!(policy.delay_ms(&short, None, now + Duration::from_millis(100)), 300);
}

// MARK: Whole recordings

/// A fake provider on 127.0.0.1 that answers each `POST /messages` with the next canned response. Anything else (a
/// client from another test reaching a port the system handed out again) gets a 404 and uses no response.
async fn serve(responses: Vec<(u16, &'static str, String)>) -> FakeProvider {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}/", listener.local_addr().unwrap());
    let requests: Arc<Mutex<Vec<Received>>> = Arc::default();
    let kept = requests.clone();
    let responses = Arc::new(Mutex::new(std::collections::VecDeque::from(responses)));
    tokio::spawn(async move {
        // Each connection on its own, so a stray one that never speaks holds nothing up.
        while let Ok((mut socket, _)) = listener.accept().await {
            let (kept, responses) = (kept.clone(), responses.clone());
            tokio::spawn(async move {
                let (mut raw, mut buffer) = (Vec::new(), [0u8; 8192]);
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
                let next = if line.starts_with("POST /messages ") {
                    let mut responses = responses.lock().unwrap();
                    let next = responses.pop_front();
                    if next.is_some() { kept.lock().unwrap().push((line, vec![], serde_json::from_slice(&raw).unwrap_or(Value::Null))); }
                    next
                } else { None };
                let (status, content_type, body) = next.unwrap_or((404, "text/plain", String::new()));
                let reply = format!("HTTP/1.1 {status} X\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                let _ = socket.write_all(reply.as_bytes()).await;
                let _ = socket.shutdown().await;
            });
        }
    });
    FakeProvider { requests, base }
}

struct FakeProvider {
    requests: Arc<Mutex<Vec<Received>>>,
    base: String,
}

/// Waits for the island's latest snapshot to say so: the model changes a moment before its snapshot goes out.
async fn wait_island(platform: &FakePlatform, what: &str, done: impl Fn(&Value) -> bool) -> Value {
    for _ in 0..300 {
        let latest = platform.snapshots.lock().unwrap().iter().rev().find(|(s, _)| *s == Surface::Command).map(|(_, v)| v.clone());
        if let Some(latest) = latest.filter(|l| done(l)) { return latest; }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let latest = platform.snapshots.lock().unwrap().iter().rev().find(|(s, _)| *s == Surface::Command).map(|(_, v)| v.clone()).unwrap_or_default();
    let events: Vec<String> = platform.events.lock().unwrap().iter().rev().take(6).map(|(_, e, p)| format!("{e} {p}")).collect();
    panic!("the island never showed: {what}; it shows {} {:?} {:?}; latest events {events:?}", latest["phase"], latest["answer"], latest["error"]);
}

fn speech(seconds: f64) -> Vec<f32> {
    (0..(seconds * 16_000.0) as usize).map(|i| 0.3 * (i as f32 * 2.0 * std::f32::consts::PI * 220.0 / 16_000.0).sin().signum()).collect()
}

fn ready_whisper(platform: &FakePlatform) {
    *platform.whisper.lock().unwrap() = Some(crate::engine::providers::WhisperState {
        loaded: Some("parakeet-tdt-0.6b-v2".into()), loaded_ready: true, preparing: None, stage: WhisperStage::Ready, progress: None,
        downloaded: vec!["parakeet-tdt-0.6b-v2".into()], incomplete: vec![], status: "Whisper base · runs locally".into(),
    });
}

async fn wait_until(what: &str, mut done: impl FnMut() -> bool) {
    for _ in 0..300 {
        if done() { return; }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("never: {what}");
}

fn phase(engine: &Engine) -> Phase { engine.recording.model.lock().unwrap().phase }

fn main_events(platform: &FakePlatform) -> Vec<(String, Value)> {
    platform.events.lock().unwrap().iter().filter(|(s, _, _)| *s == Some(Surface::Main)).map(|(_, e, p)| (e.clone(), p.clone())).collect()
}

fn last_island(platform: &FakePlatform) -> Value {
    platform.snapshots.lock().unwrap().iter().rev().find(|(s, _)| *s == Surface::Command).map(|(_, v)| v.clone()).unwrap()
}

/// Starts a dictation from the page, waits until it listens, and lets it run past the short-press time.
async fn record(engine: &Arc<Engine>, command: &str, args: Value) {
    engine.invoke(command, args, Surface::Main).await.unwrap();
    wait_until("listening", || phase(engine) == Phase::Listening).await;
    wait_until("first audio", || engine.recording.model.lock().unwrap().voice.first_pcm).await;
    engine.recording.advance(600);
}

#[tokio::test]
async fn a_dictation_is_heard_typed_in_and_kept_in_history() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    *platform.microphone.lock().unwrap() = Some(speech(0.4));
    *platform.heard.lock().unwrap() = "Send it to the team, enter.".into();
    *platform.context.lock().unwrap() = Some(json!({"executable": "slack.exe", "site": null, "selected_text": null}));
    *platform.editable.lock().unwrap() = true;
    *platform.insert_works.lock().unwrap() = true;
    record(&engine, "queued_hotkey_start", json!({})).await;
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    wait_until("idle", || phase(&engine) == Phase::Idle && !platform.inserted.lock().unwrap().is_empty()).await;
    // The spoken "enter" finished it and is never typed; Slack's place is casual, so no capital rules change it.
    assert_eq!(platform.inserted.lock().unwrap()[0], ("Send it to the team.".into(), false, false));
    let names: Vec<String> = main_events(&platform).into_iter().map(|(e, _)| e).collect();
    let expected = ["hotkey-press", "session-transition", "overlay-visual-transition", "recording-state", "session-transition",
        "session-transition", "recording-state", "overlay-visual-transition", "transcription-final", "overlay-visual-transition"];
    let lifecycle: Vec<&str> = names.iter().map(String::as_str).filter(|n| expected.contains(n)).collect();
    assert_eq!(lifecycle, expected);
    assert!(!names.iter().any(|n| n == "text-copied"));
    assert_eq!(*platform.sounds.lock().unwrap(), ["recording-start", "recording-stop"]);
    // Whisper was told to hear English, the default.
    assert_eq!(platform.transcribed.lock().unwrap().last().unwrap().1, "en");
    let history = engine.library.saved_entries(&engine);
    let entry = &history[0];
    assert_eq!((entry.mode, entry.text.as_str(), entry.raw_text.as_deref()), (VoiceMode::Dictation, "Send it to the team.", Some("Send it to the team.")));
    assert_eq!((entry.source_app.as_deref(), entry.source_name.as_deref()), (Some("slack.exe"), Some("Slack")));
    assert!(entry.audio_path.is_some() && (entry.duration - 0.4).abs() < 1e-6);
    let session = entry.session_id.clone().unwrap();
    assert_eq!(session, session.to_uppercase());
    let saved = serde_json::to_value(entry).unwrap();
    for key in ["id", "date", "mode", "text", "answer", "duration", "sessionID", "rawText", "audioPath", "sourceApp"] { assert!(saved.get(key).is_some(), "{key}"); }
    assert_eq!(saved["mode"], "Dictation");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn with_no_text_box_the_words_go_to_the_clipboard_with_a_notice() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    *platform.microphone.lock().unwrap() = Some(speech(0.4));
    *platform.heard.lock().unwrap() = "remember the milk".into();
    *platform.context.lock().unwrap() = Some(json!({"executable": "explorer.exe"}));
    record(&engine, "queued_hotkey_start", json!({})).await;
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    wait_until("copied", || main_events(&platform).iter().any(|(e, _)| e == "text-copied")).await;
    let copied = main_events(&platform).into_iter().find(|(e, _)| e == "text-copied").unwrap().1;
    assert_eq!(copied, json!({"source": "dictation", "reason": "no_text_box"}));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_short_press_and_silence_are_not_transcribed() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    *platform.microphone.lock().unwrap() = Some(speech(0.4));
    engine.invoke("queued_hotkey_start", json!({}), Surface::Main).await.unwrap();
    wait_until("listening", || phase(&engine) == Phase::Listening).await;
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    assert_eq!(phase(&engine), Phase::Idle);
    let error = main_events(&platform).into_iter().find(|(e, _)| e == "transcription-error").unwrap().1;
    assert_eq!(error["code"], "too_short");
    // A new start within the debounce is refused with the Mac's event.
    engine.invoke("queued_hotkey_start", json!({}), Surface::Main).await.unwrap();
    assert!(main_events(&platform).iter().any(|(e, p)| e == "recording-start-blocked" && p["reason"] == "visual_in_progress" || p["reason"] == "debounce"));
    engine.recording.advance(600);
    *platform.microphone.lock().unwrap() = Some(vec![0.001; 8_000]);
    record(&engine, "queued_hotkey_start", json!({})).await;
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    wait_until("no speech", || main_events(&platform).iter().any(|(e, _)| e == "transcription-no-speech")).await;
    assert!(platform.transcribed.lock().unwrap().is_empty());
    assert!(engine.library.saved_entries(&engine).is_empty());
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn any_language_is_left_to_whisper_and_heard_once() {
    let (platform, engine, dir) = engine();
    engine.invoke("sayzen_save_provider_settings", json!({"settings": {"whisper_model": "base"}}), Surface::Main).await.unwrap();
    ready_whisper(&platform);
    { let mut state = platform.whisper.lock().unwrap(); let state = state.as_mut().unwrap(); state.loaded = Some("base".into()); state.downloaded = vec!["base".into()]; }
    engine.invoke("update_settings_intent", json!({"intent": {"type": "set_selected_languages", "languages": ["any"]}}), Surface::Main).await.unwrap();
    *platform.microphone.lock().unwrap() = Some(speech(0.4));
    *platform.heard.lock().unwrap() = "hallo zusammen".into();
    *platform.detected.lock().unwrap() = Some("de".into());
    record(&engine, "queued_hotkey_start", json!({})).await;
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    wait_until("kept", || !engine.library.saved_entries(&engine).is_empty()).await;
    // Whisper detects the language itself, and what it heard is kept without another pass in English.
    let languages: Vec<String> = platform.transcribed.lock().unwrap().iter().map(|(_, l)| l.clone()).collect();
    assert!(!languages.is_empty() && languages.iter().all(|l| l == "auto"), "{languages:?}");
    assert_eq!(engine.library.saved_entries(&engine)[0].raw_text.as_deref(), Some("hallo zusammen"));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_spoken_enter_finishes_the_recording_by_itself() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    let mut samples = speech(1.0);
    samples.extend(vec![0.0; 8_000]);
    *platform.microphone.lock().unwrap() = Some(samples);
    *platform.context.lock().unwrap() = Some(json!({"executable": "notepad.exe"}));
    *platform.editable.lock().unwrap() = true;
    *platform.insert_works.lock().unwrap() = true;
    record(&engine, "queued_hotkey_start", json!({})).await;
    // Heard only once the recording is past the short-press time, so the live words' "enter" isn't a short press.
    *platform.heard.lock().unwrap() = "Ship it, enter.".into();
    // Nobody lets go of the key: the pause and the word finish it.
    wait_until("inserted", || !platform.inserted.lock().unwrap().is_empty()).await;
    assert_eq!(platform.inserted.lock().unwrap()[0].0, "Ship it.");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn with_a_key_the_formatting_rule_sends_the_cleanup_to_the_provider() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    engine.credentials.write("anthropic-api-key", b"sk-ant-test").unwrap();
    let server = serve(vec![(200, "text/event-stream", anthropic_text("Ship it today."))]).await;
    engine.providers.use_client(client_for(&server.base));
    *platform.microphone.lock().unwrap() = Some(speech(0.4));
    *platform.heard.lock().unwrap() = "ship it uh today".into();
    *platform.context.lock().unwrap() = Some(json!({"executable": "notepad.exe"}));
    *platform.editable.lock().unwrap() = true;
    *platform.insert_works.lock().unwrap() = true;
    record(&engine, "queued_hotkey_start", json!({})).await;
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    wait_until("kept", || !engine.library.saved_entries(&engine).is_empty()).await;
    assert_eq!(platform.inserted.lock().unwrap()[0].0, "Ship it today.");
    let body = server.requests.lock().unwrap()[0].2.clone();
    assert_eq!(body["messages"], json!([{"role": "user", "content": "ship it uh today"}]));
    assert!(body["system"][0]["text"].as_str().unwrap().contains("The speaker's dictionary") || body["system"][0]["text"].as_str().unwrap().contains("letter"));
    let entry = &engine.library.saved_entries(&engine)[0];
    assert_eq!((entry.text.as_str(), entry.raw_text.as_deref()), ("Ship it today.", Some("ship it uh today")));
    std::fs::remove_dir_all(dir).unwrap();
}

/// A picture of the screen for Commands.
fn picture() -> ScreenPicture {
    ScreenPicture { media_type: "image/png".into(), data: "iVBORw0KGgo=".into(), thumbnail: "data:image/png;base64,iVBORw0KGgo=".into(),
                    identity: "screen-1".into(), app_name: Some("Notepad".into()), window_title: Some("notes.txt".into()) }
}

#[tokio::test]
async fn a_spoken_question_sees_the_screen_streams_and_follows_up() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    engine.credentials.write("anthropic-api-key", b"sk-ant-test").unwrap();
    let server = serve(vec![(200, "text/event-stream", anthropic_text("It's a note.")), (200, "text/event-stream", anthropic_text("Yes."))]).await;
    engine.providers.use_client(client_for(&server.base));
    *platform.microphone.lock().unwrap() = Some(speech(0.4));
    *platform.heard.lock().unwrap() = "what is this".into();
    *platform.screen.lock().unwrap() = Some(picture());
    *platform.context.lock().unwrap() = Some(json!({"executable": "notepad.exe", "selected_text": "buy milk"}));
    record(&engine, "queued_hotkey_start", json!({"commandMode": true})).await;
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    let island = wait_island(&platform, "the answer", |s| s["phase"] == "answer").await;
    assert_eq!((island["mode"].as_str(), island["answer"].as_str(), island["offersPaste"].as_bool()), (Some("command"), Some("It's a note."), Some(true)));
    assert_eq!(island["selectedText"], "buy milk");
    let body = server.requests.lock().unwrap()[0].2.clone();
    let content = &body["messages"][0]["content"];
    assert_eq!(content[0]["type"], "image");
    let text = content[1]["text"].as_str().unwrap();
    assert!(text.starts_with("Selected text (context):\n<selection>\nbuy milk\n</selection>\n\nRequest: what is this\n\nThe attached picture is the user's screen"));
    assert!(text.contains("(frontmost app: Notepad; window: \"notes.txt\")"));
    assert!(platform.events.lock().unwrap().iter().any(|(_, e, p)| e == "command-clipboard-image-accepted" && p["source"]["name"] == "Screen"));
    wait_until("kept", || !engine.library.saved_entries(&engine).is_empty()).await;
    let entry = engine.library.saved_entries(&engine)[0].clone();
    assert_eq!((entry.mode, entry.answer.as_str(), entry.image_source_name.as_deref()), (VoiceMode::Assistant, "It's a note.", Some("Screen")));
    // A follow-up: the same conversation, with the earlier turn before the new question.
    *platform.heard.lock().unwrap() = "is it long".into();
    *platform.screen.lock().unwrap() = None;
    engine.recording.advance(600);
    engine.invoke("start_command_followup", json!({}), Surface::Command).await.unwrap();
    wait_island(&platform, "listening in the island", |s| s["phase"] == "listening" && s["recordingInIsland"] == true).await;
    engine.recording.advance(600);
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Command).await.unwrap();
    wait_island(&platform, "the second answer", |s| s["phase"] == "answer" && s["answer"] == "Yes.").await;
    let second = server.requests.lock().unwrap()[1].2.clone();
    let messages = second["messages"].as_array().unwrap();
    assert_eq!(messages[1], json!({"role": "assistant", "content": "It's a note."}));
    assert_eq!(engine.library.saved_entries(&engine).len(), 2);
    let sessions: Vec<_> = engine.library.saved_entries(&engine).iter().map(|e| e.session_id.clone()).collect();
    assert_eq!(sessions[0], sessions[1]);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn commands_without_a_key_never_open_the_microphone() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    *platform.microphone.lock().unwrap() = Some(speech(0.4));
    engine.invoke("queued_hotkey_start", json!({"commandMode": true}), Surface::Main).await.unwrap();
    assert_eq!(phase(&engine), Phase::Error);
    assert_eq!(*platform.captures.lock().unwrap(), 0);
    let error = main_events(&platform).into_iter().find(|(e, _)| e == "transcription-error").unwrap().1;
    assert_eq!(error["message"], "Add the selected provider's API key in Settings.");
    assert!(platform.events.lock().unwrap().iter().any(|(_, e, _)| e == "open-screen-requested"));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_commands_tool_call_runs_through_the_executor_and_is_kept() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    engine.credentials.write("anthropic-api-key", b"sk-ant-test").unwrap();
    engine.invoke("update_mcp_tool_approval_policy", json!({"serverId": "system", "toolName": "utilities", "policy": "auto"}), Surface::Main).await.unwrap();
    let round = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3}}}\n\n\
event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"mcp__system__utilities\",\"input\":{}}}\n\n\
event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"action\\\":\\\"calculate\\\",\\\"expression\\\":\\\"6*7\\\"}\"}}\n\n\
event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n\
event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n\
event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    let server = serve(vec![(200, "text/event-stream", round.into()), (200, "text/event-stream", anthropic_text("42."))]).await;
    engine.providers.use_client(client_for(&server.base));
    *platform.microphone.lock().unwrap() = Some(speech(0.4));
    *platform.heard.lock().unwrap() = "six times seven".into();
    record(&engine, "queued_hotkey_start", json!({"commandMode": true})).await;
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    wait_until("kept", || !engine.library.saved_entries(&engine).is_empty()).await;
    let entry = engine.library.saved_entries(&engine)[0].clone();
    assert_eq!(entry.answer, "42.");
    let tool = &entry.tool_entries.unwrap()[0];
    assert_eq!((tool.name.as_str(), tool.status.as_str(), tool.server_id.as_deref()), ("mcp__system__utilities", "completed", Some("system")));
    assert!(tool.result.contains("42"));
    let events: Vec<String> = platform.events.lock().unwrap().iter().map(|(_, e, _)| e.clone()).collect();
    assert!(events.contains(&"command-tool-call-started".to_owned()) && events.contains(&"command-tool-call-finished".to_owned()));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn cancelling_a_follow_up_recording_brings_the_answer_back() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    engine.credentials.write("anthropic-api-key", b"sk-ant-test").unwrap();
    let server = serve(vec![(200, "text/event-stream", anthropic_text("Paris."))]).await;
    engine.providers.use_client(client_for(&server.base));
    *platform.microphone.lock().unwrap() = Some(speech(0.4));
    *platform.heard.lock().unwrap() = "capital of france".into();
    record(&engine, "queued_hotkey_start", json!({"commandMode": true})).await;
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    wait_until("answer", || phase(&engine) == Phase::Answer).await;
    engine.recording.advance(600);
    engine.invoke("command_modal_record", json!({}), Surface::Command).await.unwrap();
    wait_until("listening", || phase(&engine) == Phase::Listening).await;
    engine.invoke("cancel_recording", json!({}), Surface::Command).await.unwrap();
    let island = last_island(&platform);
    assert_eq!((island["phase"].as_str(), island["answer"].as_str(), island["offersPaste"].as_bool()), (Some("answer"), Some("Paris."), Some(false)));
    assert!(main_events(&platform).iter().any(|(e, _)| e == "command-hotkey-cancel"));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn speaking_while_an_approval_waits_declines_it_and_refines() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    engine.credentials.write("anthropic-api-key", b"sk-ant-test").unwrap();
    let round = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3}}}\n\n\
event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"mcp__system__run_command\",\"input\":{}}}\n\n\
event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"dir\\\"}\"}}\n\n\
event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n\
event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n\
event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    let server = serve(vec![(200, "text/event-stream", round.into())]).await;
    engine.providers.use_client(client_for(&server.base));
    *platform.microphone.lock().unwrap() = Some(speech(0.4));
    *platform.heard.lock().unwrap() = "list my files".into();
    record(&engine, "queued_hotkey_start", json!({"commandMode": true})).await;
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    let operation = engine.recording.model.lock().unwrap().operation;
    wait_until("approval", || engine.tools.has_pending_approval(operation)).await;
    engine.recording.advance(600);
    // The page's start waits while Commands is busy; holding the Commands key again refines (`canStartHold`).
    shortcut(&engine, crate::engine::shortcuts::Action::Start { slot: "command".into(), persistent: false }).await;
    assert!(!engine.tools.has_pending_approval(operation));
    assert!(platform.events.lock().unwrap().iter().any(|(s, e, _)| s.is_none() && e == "command-response-discarded"));
    // A new recording begins in the island, continuing the conversation.
    wait_until("listening", || phase(&engine) == Phase::Listening).await;
    let model = engine.recording.model.lock().unwrap();
    assert!(model.recording_in_island && model.mode == Mode::Assistant);
    // The declined request stays in the conversation with the Mac's explanation.
    assert_eq!(model.conversation.last().map(|t| (t.question.as_str(), t.answer.as_str())), Some(("list my files", context::CANCELLATION)));
    drop(model);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn the_overlay_snapshot_has_the_macs_fields() {
    let (platform, engine, dir) = engine();
    engine.invoke("mark_overlay_webview_ready", json!({}), Surface::Overlay).await.unwrap();
    let pill = platform.snapshots.lock().unwrap().iter().rev().find(|(s, _)| *s == Surface::Overlay).unwrap().1.clone();
    let mut keys: Vec<&str> = pill.as_object().unwrap().keys().map(String::as_str).collect();
    keys.sort();
    let mut mac = vec!["mode", "phase", "recording", "amplitude", "waveform", "voice", "modelPreparing", "transcript", "answer", "error", "turnId",
        "conversationId", "selectedText", "refinementInterrupted", "recordingInIsland", "clipboardImage", "source", "persistent", "handoff",
        "agentContinuation", "offersPaste", "agentsWorking", "liveTranscript", "theme", "accent", "glass", "glassEpoch", "islandGlass",
        "islandGlassEpoch", "menuBarHeight", "glassLook", "liveWords", "agentPermission", "agentsExpanded", "conversation", "assistantTasks",
        "awake", "notchWidth", "notchHeight", "meeting", "annotate"];
    mac.sort();
    assert_eq!(keys, mac);
    assert_eq!(pill["voice"], json!({"turnId": "", "active": false, "capturing": false, "firstPCM": false, "terminal": null}));
    assert_eq!(pill["waveform"].as_array().unwrap().len(), 10);
    assert_eq!(engine.invoke("get_overlay_visual_state", json!({}), Surface::Overlay).await.unwrap(), json!({"mode": "dictation", "phase": "idle"}));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn the_pages_recording_commands_answer_in_the_macs_shapes() {
    let (platform, engine, dir) = engine();
    let usage = engine.invoke("get_fn_key_usage", json!({}), Surface::Main).await.unwrap();
    assert_eq!(usage, json!({"usage": "do_nothing", "fn_shortcut": false, "conflict": false, "listener_ready": false}));
    assert_eq!(engine.invoke("island_marker", json!({"width": 120, "height": 30}), Surface::Main).await.unwrap(), false);
    assert_eq!(engine.invoke("island_marker", json!({"width": 120, "height": 30, "top": 500}), Surface::Command).await.unwrap(), Value::Null);
    assert_eq!(*engine.recording.marker.lock().unwrap(), Some((120.0, 30.0, 120.0)));
    assert_eq!(engine.invoke("stop_command_run", json!({"sessionId": "nope"}), Surface::Command).await.unwrap(), false);
    engine.invoke("set_island_confirmation", json!({"active": true}), Surface::Command).await.unwrap();
    assert_eq!(platform.sessions.lock().unwrap().last(), Some(&true));
    engine.invoke("set_command_modal_highlighted_text", json!({"text": "x".repeat(40_000)}), Surface::Command).await.unwrap();
    assert_eq!(engine.recording.model.lock().unwrap().highlighted.chars().count(), 32_000);
    engine.invoke("dictation_unplaced", json!({"text": "hello"}), Surface::Main).await.unwrap();
    assert_eq!(*platform.copied.lock().unwrap(), ["hello"]);
    assert!(main_events(&platform).iter().any(|(e, p)| e == "text-copied" && p == &json!({"source": "dictation", "reason": "no_text_box"})));
    // Only the main window places its own dictation.
    engine.invoke("dictation_unplaced", json!({"text": "again"}), Surface::Command).await.unwrap();
    assert_eq!(platform.copied.lock().unwrap().len(), 1);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn whisper_models_are_listed_loaded_and_deleted_as_on_the_mac() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    let rows = engine.invoke("sayzen_get_whisper_models", json!({}), Surface::Main).await.unwrap();
    assert_eq!(rows[0], json!({"family": "parakeet", "languages": "english", "id": "parakeet-tdt-0.6b-v2", "downloaded": true, "selected": true, "ready": true, "in_use": true, "state": "ready", "progress": null, "files": "complete"}));
    assert_eq!(rows[4]["id"], "large-v3-v20240930_626MB");
    assert_eq!(rows[1]["files"], "missing");
    let error = engine.invoke("sayzen_load_whisper", json!({"model": "../evil"}), Surface::Main).await.unwrap_err();
    assert_eq!(error.message, "Invalid Whisper model name");
    let settings = engine.invoke("sayzen_load_whisper", json!({"model": "small"}), Surface::Main).await.unwrap();
    assert_eq!(settings["whisper_model"], "small");
    assert_eq!(*platform.prepared.lock().unwrap(), ["small"]);
    // Loading from Settings is an operation of its own until speech-to-text says it is ready.
    assert_eq!(phase(&engine), Phase::Preparing);
    engine.invoke("sayzen_cancel_whisper_download", json!({}), Surface::Main).await.unwrap();
    assert_eq!(phase(&engine), Phase::Idle);
    let error = engine.invoke("sayzen_delete_whisper_model", json!({"model": "medium"}), Surface::Main).await.unwrap_err();
    assert_eq!(error.message, "Invalid Whisper model name");
    // The default fake platform deletes nothing.
    assert_eq!(engine.invoke("sayzen_delete_whisper_model", json!({"model": "base"}), Surface::Main).await.unwrap_err().code, "not_ported");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn a_corrected_word_in_the_pasted_text_is_learned() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    *platform.microphone.lock().unwrap() = Some(speech(0.4));
    *platform.heard.lock().unwrap() = "Deploy wall plane now".into();
    *platform.context.lock().unwrap() = Some(json!({"executable": "notepad.exe"}));
    *platform.editable.lock().unwrap() = true;
    *platform.insert_works.lock().unwrap() = true;
    let field = |value: &str| FocusedField { owner: "editor".into(), value: value.into(), caret: None };
    // The field shows the paste, then the person retypes one word and leaves it.
    platform.fields.lock().unwrap().extend([field("Note: Deploy wall plane now"), field("Note: Deploy Volplane now")]);
    record(&engine, "queued_hotkey_start", json!({})).await;
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    wait_until("inserted", || !platform.inserted.lock().unwrap().is_empty()).await;
    for _ in 0..400 {
        if platform.events.lock().unwrap().iter().any(|(_, e, _)| e == "correction-learning:learned") { break; }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let learned = platform.events.lock().unwrap().iter().find(|(_, e, _)| e == "correction-learning:learned").map(|(_, _, p)| p.clone());
    let learned = learned.expect("learned after the edit settled");
    assert_eq!((learned["word"].as_str(), learned["heard"].as_str()), (Some("Volplane"), Some("wall plane")));
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn insertion_refuses_a_changed_window_or_field() {
    use crate::engine::{Platform, InsertionTarget};
    let (p, _, root) = crate::engine::tests::engine();
    *p.editable.lock().unwrap() = true;
    let original = p.insertion_target().unwrap();
    for destination in [None, Some(InsertionTarget { window: 2, ..original.clone() }), Some(InsertionTarget { field: "other".into(), ..original.clone() })] {
        assert!(!p.insert_target("private words", destination.as_ref(), &Default::default(), false, false).unwrap());
    }
    assert!(p.inserted.lock().unwrap().is_empty());
    std::fs::remove_dir_all(root).ok();
}

#[test]
fn watcher_refuses_other_fields_and_expired_reads() {
    use crate::engine::Platform;
    let (p, _, root) = engine();
    *p.editable.lock().unwrap() = true;
    let target = p.insertion_target().unwrap();
    p.fields.lock().unwrap().push_back(FocusedField { owner: "unrelated".into(), value: "private".into(), caret: None });
    assert!(p.read_field(&target, Instant::now() + Duration::from_secs(40)).is_none());
    p.fields.lock().unwrap().front_mut().unwrap().owner = target.field.clone();
    assert!(p.read_field(&target, Instant::now()).is_none());
    *p.editable.lock().unwrap() = false;
    assert!(p.read_field(&target, Instant::now() + Duration::from_secs(40)).is_none());
    std::fs::remove_dir_all(root).ok();
}

#[tokio::test]
async fn cancelled_blocking_insertion_has_no_side_effects() {
    use crate::engine::{Platform, Cancellation};
    let (p, _, root) = engine();
    *p.editable.lock().unwrap() = true;
    let target = p.insertion_target();
    let cancel = Cancellation::default();
    let guard = cancel.guard();
    let (ready, waiting) = std::sync::mpsc::channel();
    let worker = p.clone();
    let task = tokio::task::spawn_blocking(move || {
        waiting.recv().unwrap(); // Native preparation finishes after its async owner goes away.
        worker.insert_target("late", target.as_ref(), &cancel, false, false)
    });
    drop(guard);
    ready.send(()).unwrap();
    assert!(task.await.unwrap().is_err());
    assert!(p.inserted.lock().unwrap().is_empty());
    assert!(p.copied.lock().unwrap().is_empty());
    std::fs::remove_dir_all(root).ok();
}

#[tokio::test]
async fn dictation_keeps_its_starting_field_through_transcription() {
    let (platform, engine, dir) = engine();
    ready_whisper(&platform);
    *platform.microphone.lock().unwrap() = Some(speech(0.4));
    *platform.heard.lock().unwrap() = "Original destination".into();
    *platform.context.lock().unwrap() = Some(json!({"executable": "notepad.exe", "field": "original"}));
    *platform.editable.lock().unwrap() = true;
    *platform.insert_works.lock().unwrap() = true;
    record(&engine, "queued_hotkey_start", json!({})).await;
    *platform.context.lock().unwrap() = Some(json!({"executable": "notepad.exe", "field": "different"}));
    engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    wait_until("copied after target changed", || platform.events.lock().unwrap().iter().any(|(_, event, _)| event == "text-copied")).await;
    assert!(!platform.copied.lock().unwrap().is_empty());
    assert!(platform.inserted.lock().unwrap().is_empty());
    assert!(platform.events.lock().unwrap().iter().any(|(_, event, _)| event == "text-copied"));
    std::fs::remove_dir_all(dir).ok();
}

#[tokio::test]
async fn completion_notice_followup_retains_task_and_needs_no_provider_key() {
    let (platform, engine, dir) = engine(); ready_whisper(&platform);
    *platform.microphone.lock().unwrap() = Some(speech(1.));
    let session = Uuid::new_v4();
    let card = json!({"agent":"codex","taskId":"owned-task","taskTitle":"Fix","line":"Done","answer":"Result","outcome":"finished","sessionId":session.to_string()});
    let id = {let mut n=engine.assistant.notices.lock().unwrap();let id=n.submit(card).unwrap();n.availability(true,false);n.ready(id,200.);id};
    toggle_recording(&engine,Mode::Assistant,false).await;
    wait_island(&platform,"notice follow-up recording",|v|v["phase"]=="listening").await;
    {let m=engine.recording.model.lock().unwrap();assert_eq!(m.continuing_agent.as_ref().unwrap()["taskId"],"owned-task");assert_eq!(m.conversation_id,session);assert!(m.session.key.is_none());}
    assert!(platform.events.lock().unwrap().iter().any(|(_,e,v)|e=="island-notice-continue" && v["id"]==id && v["turns"][0]["card"]["taskId"]=="owned-task"));
    update(&engine,|m|cancel_recording(&engine,m));
    {let m=engine.recording.model.lock().unwrap();assert_eq!(m.answer,"Result");assert_eq!(m.continuing_agent.as_ref().unwrap()["taskId"],"owned-task");}
    let id={let mut n=engine.assistant.notices.lock().unwrap();let id=n.submit(json!({"agent":"sayzen","taskId":"next","line":"Note","outcome":"finished"})).unwrap();n.availability(true,false);n.ready(id,200.);id};
    shortcut(&engine,crate::engine::shortcuts::Action::Escape).await;
    assert!(platform.events.lock().unwrap().iter().any(|(_,e,v)|e=="island-notice-leave" && v["id"]==id));
    update(&engine,|m|cancel(&engine,m));std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn copied_picture_null_and_stale_command_contract() {
    let (_,engine,dir)=engine();
    let current=engine.recording.model.lock().unwrap().operation;
    assert_eq!(commands::analyze_copied(&engine,Some(current),&json!({})).await.unwrap(),json!({"code":"no_image","message":"No picture is available for this command."}));
    assert!(commands::analyze_copied(&engine,Some(Uuid::new_v4()),&json!({})).await.is_err());
    assert!(commands::copied_preview(&engine,Some(current)).is_none());
    {let mut m=engine.recording.model.lock().unwrap();m.copied_image=Some(ScreenPicture{data:"private".into(),media_type:"image/png".into(),thumbnail:"preview".into(),identity:"snapshot".into(),app_name:None,window_title:None});m.copied_approved=true;}
    assert_eq!(commands::copied_preview(&engine,Some(current)).unwrap()["identity"],"snapshot");
    update(&engine,|m|cancel(&engine,m));
    assert!(engine.recording.model.lock().unwrap().copied_image.is_none());
    assert!(commands::copied_preview(&engine,Some(current)).is_none());
    std::fs::remove_dir_all(dir).unwrap();
}

// A dropped listener must cancel its spawned preview, not detach inference.
#[tokio::test]
async fn retiring_listener_cancels_native_preview() {
    let cancel = crate::engine::Cancellation::default();
    let observed = cancel.clone();
    let (ready, started) = tokio::sync::oneshot::channel();
    let task = tokio::spawn(async move {
        let _guard = cancel.guard();
        let _ = ready.send(());
        std::future::pending::<()>().await;
    });
    started.await.unwrap();
    let owner = PreviewOwner(Some(task.abort_handle()));
    drop(owner);
    assert!(task.await.unwrap_err().is_cancelled());
    assert!(observed.is_cancelled());
}

#[test]
fn cpu_pause_checks_resume_after_a_second_utterance() {
    let mut pause = SpeechPause::default();
    let audio = |quiet: usize| RecentAudio { start: 0.0, samples: [vec![0.1; 16_000], vec![0.0; quiet]].concat() };
    assert!(pause.began_after(&audio(8_000), 0.8).is_none());
    assert!(pause.began_after(&audio(12_800), 0.8).is_some());
    assert!(pause.began_after(&audio(12_800), 0.8).is_none());
    assert!(pause.began_after(&audio(0), 0.8).is_none());
    assert!(pause.began_after(&audio(12_800), 0.8).is_some());
}
