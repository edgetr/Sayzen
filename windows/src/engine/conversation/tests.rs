//! The conversation's rules against the Mac's (AssistantConversationTests, UtteranceSegmenterTests, WakePhraseTests,
//! StopPhraseTests, SpeechOutputTests, BackgroundAudioTests in Tests/SayzenTests), and whole conversations through
//! `FakePlatform`: a fake microphone that goes on, a fake Whisper and a fake model. No real provider is called and
//! nothing is played.

use super::segmenter::{Event, Segmenter, Utterance};
use super::speech::{best, Output, VoiceInfo};
use super::words::{self, stop_phrase, wake_phrase};
use super::*;
use crate::engine::assistant::{ChatDriver, Events, Run};
use crate::engine::providers::client::{ChatEvent, ChatRequest, ToolCard, ToolExecutor};
use crate::engine::providers::{WhisperStage, WhisperState};
use crate::engine::tests::{engine, FakePlatform};
use crate::engine::Platform;
use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::atomic::Ordering;

// MARK: Pure rules

fn tone(seconds: f64, level: f32) -> Vec<f32> {
    (0..(seconds * 16_000.0) as usize).map(|i| if i % 2 == 0 { level } else { -level }).collect()
}

fn quiet(seconds: f64) -> Vec<f32> { vec![0.0; (seconds * 16_000.0) as usize] }

#[test]
fn speech_is_cut_at_a_pause_between_thoughts() {
    let mut segmenter = Segmenter::default();
    let mut stream = quiet(0.5);
    stream.extend(tone(1.0, 0.3));
    // A breath between words (0.5 s) doesn't cut; a pause (0.9 s) does.
    stream.extend(quiet(0.5));
    stream.extend(tone(0.5, 0.3));
    stream.extend(quiet(1.2));
    stream.extend(tone(0.6, 0.3));
    stream.extend(quiet(1.0));
    let events = segmenter.append(&stream);
    let started: Vec<f64> = events.iter().filter_map(|e| if let Event::SpeechStarted(at) = e { Some(*at) } else { None }).collect();
    let cut: Vec<&Utterance> = events.iter().filter_map(|e| if let Event::Utterance(u) = e { Some(u) } else { None }).collect();
    assert_eq!(cut.len(), 2, "{events:?}");
    assert_eq!(started.len(), 2);
    // 0.3 s kept before the first voiced block, so a soft first syllable isn't cut.
    assert!((cut[0].start - 0.2).abs() < 0.03, "{}", cut[0].start);
    // The speech, the breath inside it and 0.2 s after the last voiced block.
    assert!((cut[0].duration() - 2.5).abs() < 0.05, "{}", cut[0].duration());
    assert!((cut[1].duration() - 1.1).abs() < 0.05, "{}", cut[1].duration());
    assert_eq!(cut[0].samples.len() as f64 / 16_000.0, cut[0].duration());
}

#[test]
fn a_click_is_dropped_and_speech_still_going_is_kept_at_the_end() {
    let mut segmenter = Segmenter::default();
    let mut stream = tone(0.1, 0.5);
    stream.extend(quiet(1.0));
    let events = segmenter.append(&stream);
    assert!(matches!(events[..], [Event::SpeechStarted(_), Event::Discarded]), "{events:?}");
    // Speech still going when listening stops is the last utterance; too short, nothing.
    assert!(segmenter.append(&tone(0.8, 0.3)).iter().any(|e| matches!(e, Event::SpeechStarted(_))));
    let last = segmenter.finish().unwrap();
    assert!(last.duration() > 0.8);
    assert!(segmenter.finish().is_none());
    let mut short = Segmenter::default();
    short.append(&tone(0.1, 0.3));
    assert!(short.finish().is_none());
}

#[test]
fn the_quiet_level_follows_the_room() {
    let mut segmenter = Segmenter::default();
    assert_eq!(segmenter.quiet_level(), 0.02);
    // A fan: 0.05 everywhere is the room, not speech.
    let events = segmenter.append(&tone(3.0, 0.05));
    assert!((segmenter.quiet_level() - 0.125).abs() < 1e-6);
    let after: Vec<Event> = segmenter.append(&tone(1.0, 0.05));
    assert!(events.len() <= 2 && after.is_empty(), "{events:?} {after:?}");
}

#[test]
fn saying_youre_done_is_matched_on_its_own() {
    for said in ["That's all.", "okay, that's all, thanks!", "Stop listening", "Thank you, that’s it for now."] {
        assert!(stop_phrase::matches(said), "{said}");
    }
    for said in ["That's all I need for the email.", "Is that all?", "Stop the build.", "", "Tamam, bu kadar."] {
        assert!(!stop_phrase::matches(said), "{said}");
    }
    for said in ["Stop.", "stop", "Stop listening."] { assert!(words::is_spoken_stop(said), "{said}"); }
    assert!(!words::is_spoken_stop("Stop the timer."));
    assert!(!words::is_spoken_stop("Dur!"));
}

#[test]
fn whisper_phantoms_are_noise_only_when_short() {
    assert!(words::is_noise("Thank you.", 0.8));
    assert!(!words::is_noise("Thank you.", 2.0));
    assert!(words::is_noise("...", 3.0));
    assert!(!words::is_noise("Open my mail.", 0.8));
    assert_eq!(words::cleaned("Send the report, enter."), "Send the report.");
}

#[test]
fn hey_sayzen_is_heard_by_sound() {
    assert_eq!(wake_phrase::remainder("Hey Sayzen, what's the time?").as_deref(), Some("what's the time"));
    assert_eq!(wake_phrase::remainder("Hey, Saizen. Open my mail.").as_deref(), Some("Open my mail"));
    assert_eq!(wake_phrase::remainder("hey say zen open mail").as_deref(), Some("open mail"));
    assert_eq!(wake_phrase::remainder("OK Sason").as_deref(), Some(""));
    assert_eq!(wake_phrase::remainder("Hey Seyzen, what's on today?").as_deref(), Some("what's on today"));
    // Real words that sound close, other names, and the name too late.
    assert_eq!(wake_phrase::remainder("Hey, season tickets are on sale."), None);
    assert_eq!(wake_phrase::remainder("Hey Jason, come here."), None);
    assert_eq!(wake_phrase::remainder("I told him hey there Sayzen"), None);
    assert_eq!(wake_phrase::remainder("The meeting is at noon."), None);
    assert_eq!(wake_phrase::distance("kitten", "sitting"), 3);
}

#[test]
fn answers_are_read_as_plain_words() {
    assert_eq!(words::plain("## Done\n- **Build** passed\n- See [the PR](https://github.com/x/y/pull/1)\n\nhttps://example.com"),
               "Done. Build passed. See the PR.");
    assert_eq!(words::plain("Is it `ready`?"), "Is it ready?");
    assert_eq!(words::plain("   \n"), "");
}

#[test]
fn the_voice_is_english_from_where_the_person_lives() {
    let voices = [
        VoiceInfo { id: "katja".into(), language: "de-DE".into(), name: "Microsoft Katja".into() },
        VoiceInfo { id: "david".into(), language: "en-US".into(), name: "Microsoft David".into() },
        VoiceInfo { id: "hazel".into(), language: "en-GB".into(), name: "Microsoft Hazel".into() },
    ];
    // English from where the person lives first, else the first English voice.
    assert_eq!(best(&voices, "en", Some("GB")).as_deref(), Some("hazel"));
    assert_eq!(best(&voices, "en", None).as_deref(), Some("david"));
    assert_eq!(best(&voices, "en", Some("AU")).as_deref(), Some("david"));
    assert_eq!(best(&voices[..1], "en", None), None);
}

// MARK: Whole conversations

/// The model: each call takes the next script of tool calls, then replies.
#[derive(Default)]
struct Model {
    calls: Mutex<Vec<ChatRequest>>,
    scripts: Mutex<VecDeque<Vec<(String, Value)>>>,
    replies: Mutex<VecDeque<String>>,
}

impl ChatDriver for Model {
    fn stream(&self, request: ChatRequest, execute: ToolExecutor, events: Events) -> Run {
        let script = self.scripts.lock().unwrap().pop_front().unwrap_or_default();
        let reply = self.replies.lock().unwrap().pop_front().unwrap_or_else(|| "On it.".into());
        self.calls.lock().unwrap().push(request);
        Box::pin(async move {
            for (index, (name, input)) in script.into_iter().enumerate() {
                let id = format!("call-{index}");
                events(ChatEvent::Tool(ToolCard { id: id.clone(), name: name.clone(), input: input.clone(), status: "running", result: String::new() }));
                let result = execute(id.clone(), name.clone(), input.clone()).await;
                events(ChatEvent::Tool(ToolCard { id, name, input, status: "completed", result }));
            }
            events(ChatEvent::Text(reply.clone()));
            Ok(reply)
        })
    }
}

struct Setup { platform: Arc<FakePlatform>, engine: Arc<Engine>, dir: PathBuf, model: Arc<Model> }

impl Drop for Setup {
    fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.dir); }
}

async fn setup() -> Setup {
    let (platform, engine, dir) = engine();
    *platform.whisper.lock().unwrap() = Some(WhisperState {
        loaded: Some("parakeet-tdt-0.6b-v2".into()), loaded_ready: true, preparing: None, stage: WhisperStage::Ready, progress: None,
        downloaded: vec!["parakeet-tdt-0.6b-v2".into()], incomplete: vec![], status: String::new(),
    });
    let provider = engine.assistant_model(false).0;
    engine.credentials.write(&crate::engine::credentials::api_key_account(provider.id()), b"test-key").unwrap();
    *engine.voice.timing.lock().unwrap() = Some(Timing { settle: Duration::from_millis(300), silence: Duration::from_secs(30), linger: Duration::from_secs(30) });
    engine.voice.set_silent(false);
    intent(&engine, json!({"type": "set_wake_word", "mode": "off"})).await;
    let model = Arc::new(Model::default());
    *engine.assistant.chat.lock().unwrap() = model.clone();
    Setup { platform, engine, dir, model }
}

async fn intent(engine: &Arc<Engine>, intent: Value) {
    engine.invoke("update_settings_intent", json!({"intent": intent}), Surface::Main).await.unwrap();
}

async fn until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(6);
    while !done() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

fn phase(engine: &Engine) -> Option<Phase> { engine.voice.state.lock().unwrap().conversation.as_ref().map(|c| c.phase) }

fn id(engine: &Engine) -> Uuid { current(engine).unwrap() }

fn requests(model: &Model) -> Vec<String> {
    model.calls.lock().unwrap().iter().map(|r| r.messages.last().and_then(|m| m["content"].as_str()).unwrap_or("").to_owned()).collect()
}

/// Starts a conversation as the hands-free key does, and waits for its microphone.
async fn talk(setup: &Setup) {
    setup.engine.invoke("assistant_voice_toggle", json!({}), Surface::Main).await.unwrap();
    until("the microphone", || setup.engine.voice.state.lock().unwrap().conversation.as_ref().is_some_and(|c| c.mic.is_some())).await;
}

/// A dictation from the key, held long enough to count, as the recorder's tests make one.
async fn dictate(setup: &Setup) {
    // Past the last recording's end, so the new one is admitted.
    setup.engine.recording.advance(600);
    setup.engine.invoke("queued_hotkey_start", json!({"mode": "dictation"}), Surface::Main).await.unwrap();
    until("recording", || crate::engine::recording::listening(&setup.engine) && crate::engine::recording::first_audio(&setup.engine)).await;
    setup.engine.recording.advance(600);
}

/// One utterance as the microphone cuts it, heard by the fake Whisper as `text`.
fn say(setup: &Setup, text: &str, seconds: f64) {
    setup.platform.hearing.lock().unwrap().push_back(text.into());
    let utterance = Utterance { samples: tone(seconds, 0.2), start: 0.0, end: seconds };
    with(&setup.engine, id(&setup.engine), |c, cx| c.receive(utterance, cx));
}

#[tokio::test]
async fn a_request_and_its_retraction_arrive_together_from_the_microphone() {
    let setup = setup().await;
    let mut script = quiet(0.3);
    script.extend(tone(0.5, 0.3));
    script.extend(quiet(1.0));
    script.extend(tone(0.5, 0.3));
    setup.platform.streams.lock().unwrap().push_back(script);
    setup.platform.hearing.lock().unwrap().extend(["Rework Volplane.".to_owned(), "Actually, don't do it.".to_owned()]);
    talk(&setup).await;
    // Cut at the pause, transcribed in order, and sent as one thought after the person paused.
    until("the request", || !setup.model.calls.lock().unwrap().is_empty()).await;
    assert_eq!(requests(&setup.model), ["Rework Volplane. Actually, don't do it."]);
    let request = &setup.model.calls.lock().unwrap()[0];
    let tools: Vec<&str> = request.tools.iter().filter_map(|t| t["name"].as_str()).collect();
    assert_eq!(tools, ["mcp__sayzen__assistant_task", "end_conversation"]);
    assert!(request.system.contains("hands-free voice conversation on the user's Windows PC"));
    assert!(request.system.contains("You coordinate independent task threads."));
    assert!(request.system_context.contains("Sayzen task threads: []"));
    // The meter moved while it listened.
    assert!(setup.platform.snapshots.lock().unwrap().iter().any(|(_, s)| s["conversation"]["levels"].as_array().is_some_and(|l| l.len() == 10)));
}

#[tokio::test]
async fn what_was_said_since_the_last_reply_is_one_turn() {
    let setup = setup().await;
    talk(&setup).await;
    say(&setup, "What's on my calendar?", 1.5);
    until("the first turn", || setup.engine.voice.state.lock().unwrap().conversation.as_ref().is_some_and(|c| c.turns.len() == 1)).await;
    say(&setup, "And tomorrow?", 1.5);
    say(&setup, "Only the morning.", 1.5);
    until("the second turn", || setup.model.calls.lock().unwrap().len() == 2).await;
    assert_eq!(requests(&setup.model), ["What's on my calendar?", "And tomorrow? Only the morning."]);
    // The history carries the first turn, with the context it was sent with.
    let second = &setup.model.calls.lock().unwrap()[1];
    assert_eq!(second.messages.len(), 3);
    assert!(second.messages[0]["content"].as_str().unwrap().ends_with("What's on my calendar?"));
    assert!(second.messages[0]["content"].as_str().unwrap().contains("Now: "));
    assert_eq!(second.messages[1]["content"], "On it.");
    // Each turn is kept in History as part of this conversation, with its audio.
    let first = || setup.engine.library.saved_entries(&setup.engine).into_iter().find(|e| e.text == "What's on my calendar?");
    until("History", || first().is_some()).await;
    let entry = first().unwrap();
    assert_eq!(entry.conversation, Some(true));
    assert_eq!(entry.session_id.as_deref(), Some(session::id(id(&setup.engine)).as_str()));
    assert!((entry.duration - 1.8).abs() < 0.01, "{}", entry.duration);
}

#[tokio::test]
async fn a_tool_call_while_the_reply_is_answered_and_end_conversation() {
    let setup = setup().await;
    setup.model.scripts.lock().unwrap().push_back(vec![
        ("mcp__sayzen__assistant_task".into(), json!({"op": "start", "title": "Research", "instruction": "Find the flights"})),
        ("end_conversation".into(), json!({})),
    ]);
    // The worker the task starts gets its own reply.
    setup.model.replies.lock().unwrap().extend(["Started it. Bye.".to_owned(), "Found two flights.".to_owned()]);
    talk(&setup).await;
    say(&setup, "Find me flights to Izmir, and that's it.", 2.0);
    until("the end", || phase(&setup.engine) == Some(Phase::Ended)).await;
    let snapshot = setup.engine.voice.snapshot(&setup.engine);
    assert_eq!(snapshot["reply"], "Started it. Bye.");
    assert_eq!(snapshot["steps"][0]["status"], "completed");
    assert_eq!(snapshot["steps"][0]["serverId"], "sayzen");
    // The task keeps going after listening stopped.
    until("the task", || crate::engine::assistant::island_tasks(&setup.engine)[0]["status"] == "completed").await;
    // A second turn's "Done in this turn" would name what this one did.
    let turn = setup.engine.voice.state.lock().unwrap().conversation.as_ref().unwrap().turns[0].clone();
    assert_eq!(turn.actions.len(), 2);
    assert!(turn.actions[0].starts_with("assistant_task start \"Research\""), "{:?}", turn.actions);
    assert_eq!(turn.actions[1], "stopped listening");
}

#[tokio::test]
async fn stop_words_end_listening_and_are_never_sent() {
    let setup = setup().await;
    talk(&setup).await;
    say(&setup, "Stop.", 0.6);
    until("the end", || phase(&setup.engine) == Some(Phase::Ended)).await;
    assert!(setup.model.calls.lock().unwrap().is_empty());
    // Ended: the island shows how it ended, and the microphone closed.
    assert!(setup.engine.voice.state.lock().unwrap().conversation.as_ref().unwrap().mic.is_none());

    let setup = super::tests::setup().await;
    talk(&setup).await;
    say(&setup, "Draft a reply to Ada.", 1.5);
    say(&setup, "Okay, that's all, thanks!", 1.5);
    // What was said before "that's all" is still answered; the phrase itself isn't.
    until("the end", || phase(&setup.engine) == Some(Phase::Ended)).await;
    assert_eq!(requests(&setup.model), ["Draft a reply to Ada."]);

    let setup = super::tests::setup().await;
    talk(&setup).await;
    say(&setup, "Send the summary to the team, enter.", 2.0);
    until("the end", || phase(&setup.engine) == Some(Phase::Ended)).await;
    assert_eq!(requests(&setup.model), ["Send the summary to the team."]);
}

#[tokio::test]
async fn the_quiet_timeout_ends_listening_but_not_mid_speech() {
    let setup = setup().await;
    *setup.engine.voice.timing.lock().unwrap() = Some(Timing { settle: Duration::from_millis(100), silence: Duration::from_millis(300), linger: Duration::from_secs(30) });
    talk(&setup).await;
    // Speaking restarts the wait.
    with(&setup.engine, id(&setup.engine), |c, cx| c.speech_started(cx));
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(phase(&setup.engine), Some(Phase::Listening));
    with(&setup.engine, id(&setup.engine), |c, cx| c.speech_discarded(cx));
    until("quiet", || phase(&setup.engine) == Some(Phase::Ended)).await;
    assert!(setup.model.calls.lock().unwrap().is_empty());
}

#[tokio::test]
async fn the_minutes_of_quiet_come_from_settings() {
    let setup = setup().await;
    *setup.engine.voice.timing.lock().unwrap() = None;
    intent(&setup.engine, json!({"type": "set_assistant_silence_minutes", "minutes": 5})).await;
    talk(&setup).await;
    let timing = setup.engine.voice.state.lock().unwrap().conversation.as_ref().unwrap().timing;
    assert_eq!(timing.silence, Duration::from_secs(300));
    assert_eq!(timing.settle, Duration::from_millis(1_200));
}

#[tokio::test]
async fn esc_stops_listening_then_folds_the_conversation_away() {
    let setup = setup().await;
    talk(&setup).await;
    // Esc belongs to the conversation while nothing else is busy.
    until("Esc", || setup.platform.escapes.lock().unwrap().last() == Some(&true)).await;
    crate::engine::recording::shortcut(&setup.engine, crate::engine::shortcuts::Action::Escape).await;
    until("the end", || phase(&setup.engine) == Some(Phase::Ended)).await;
    assert!(setup.engine.voice.on_screen());
    // From the island: a second Esc (conversation_end) folds it away; pages can't.
    assert_eq!(setup.engine.invoke("conversation_end", json!({}), Surface::Main).await.unwrap_err().code, "forbidden");
    setup.engine.invoke("conversation_end", json!({}), Surface::Command).await.unwrap();
    assert!(!setup.engine.voice.on_screen());
    assert_eq!(setup.engine.invoke("get_assistant_home", json!({}), Surface::Main).await.unwrap()["voice"], Value::Null);
    until("Esc given back", || setup.platform.escapes.lock().unwrap().last() == Some(&false)).await;
}

#[tokio::test]
async fn the_hands_free_key_toggles_and_close_dismisses() {
    let setup = setup().await;
    use crate::engine::shortcuts::Action;
    let key = || Action::Start { slot: "persistent_command".into(), persistent: true };
    crate::engine::recording::shortcut(&setup.engine, key()).await;
    until("listening", || phase(&setup.engine) == Some(Phase::Listening)).await;
    let home = setup.engine.invoke("get_assistant_home", json!({}), Surface::Main).await.unwrap();
    assert_eq!(home["voice"], json!({"phase": "listening", "thinking": false, "reply": "", "heard": ""}));
    crate::engine::recording::shortcut(&setup.engine, key()).await;
    until("the end", || phase(&setup.engine) == Some(Phase::Ended)).await;
    // The shortcut matcher is told again that no session runs.
    assert_eq!(setup.platform.sessions.lock().unwrap().last(), Some(&false));
    // Once it has ended, the key starts a new one; Close folds that away from the island.
    let first = id(&setup.engine);
    talk(&setup).await;
    assert_ne!(id(&setup.engine), first);
    setup.engine.invoke("conversation_close", json!({}), Surface::Command).await.unwrap();
    assert!(!setup.engine.voice.on_screen());
    // Two taps of the Commands key: the question just started becomes a conversation.
    crate::engine::recording::shortcut(&setup.engine, Action::Promote("persistent_command".into())).await;
    until("listening", || phase(&setup.engine) == Some(Phase::Listening)).await;
}

#[tokio::test]
async fn a_dictation_pauses_the_conversation_and_it_listens_again_after() {
    let setup = setup().await;
    // Without a key the dictation keeps Whisper's words, so no provider is asked.
    let provider = setup.engine.assistant_model(false).0;
    setup.engine.credentials.write(&crate::engine::credentials::api_key_account(provider.id()), b"").unwrap();
    *setup.platform.microphone.lock().unwrap() = Some(tone(1.0, 0.2));
    *setup.platform.context.lock().unwrap() = Some(json!({"executable": "notepad.exe"}));
    *setup.platform.editable.lock().unwrap() = true;
    *setup.platform.insert_works.lock().unwrap() = true;
    talk(&setup).await;
    let opened = *setup.platform.listens.lock().unwrap();
    // The live words hear the dictation too: it is heard the same each time.
    *setup.platform.heard.lock().unwrap() = "Hello there.".into();
    dictate(&setup).await;
    assert_eq!(phase(&setup.engine), Some(Phase::Paused));
    setup.engine.invoke("queued_hotkey_stop", json!({}), Surface::Main).await.unwrap();
    until("the dictation", || !setup.platform.inserted.lock().unwrap().is_empty()).await;
    until("listening again", || phase(&setup.engine) == Some(Phase::Listening) && *setup.platform.listens.lock().unwrap() == opened + 1).await;
    assert!(setup.model.calls.lock().unwrap().is_empty());
}

#[tokio::test]
async fn a_locked_screen_stops_listening_and_nothing_starts() {
    let setup = setup().await;
    talk(&setup).await;
    setup.platform.away.store(true, Ordering::SeqCst);
    sync(&setup.engine);
    until("the end", || phase(&setup.engine) == Some(Phase::Ended)).await;
    setup.engine.invoke("conversation_close", json!({}), Surface::Command).await.unwrap();
    setup.engine.invoke("assistant_voice_toggle", json!({}), Surface::Main).await.unwrap();
    assert!(!setup.engine.voice.on_screen());
}

#[tokio::test]
async fn a_missing_key_is_said_in_the_island() {
    let setup = setup().await;
    let provider = setup.engine.assistant_model(false).0;
    setup.engine.credentials.write(&crate::engine::credentials::api_key_account(provider.id()), b"").unwrap();
    talk(&setup).await;
    say(&setup, "Book a table.", 1.5);
    until("the failure", || setup.engine.voice.snapshot(&setup.engine)["errorCode"] == "missing_key").await;
    assert!(setup.model.calls.lock().unwrap().is_empty());
    assert_eq!(phase(&setup.engine), Some(Phase::Listening));
}

// MARK: Speech

#[tokio::test]
async fn replies_are_read_aloud_only_when_asked_and_never_to_a_locked_pc() {
    let setup = setup().await;
    setup.platform.voices.lock().unwrap().extend([
        VoiceInfo { id: "david".into(), language: "en-US".into(), name: "David".into() },
        VoiceInfo { id: "hazel".into(), language: "en-GB".into(), name: "Hazel".into() },
        VoiceInfo { id: "katja".into(), language: "de-DE".into(), name: "Katja".into() },
    ]);
    setup.model.replies.lock().unwrap().extend(["Your next meeting is at **three**.".to_owned(), "It's at three.".to_owned()]);
    talk(&setup).await;
    say(&setup, "When's my next meeting?", 1.5);
    until("the reply", || setup.engine.voice.state.lock().unwrap().conversation.as_ref().is_some_and(|c| c.turns.len() == 1)).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    // Off by default.
    assert!(setup.platform.spoken.lock().unwrap().is_empty());
    intent(&setup.engine, json!({"type": "set_boolean_preference", "key": "speak_replies", "enabled": true})).await;
    say(&setup, "And the one after?", 1.5);
    until("speech", || !setup.platform.spoken.lock().unwrap().is_empty()).await;
    let (text, voice, rate, output) = setup.platform.spoken.lock().unwrap()[0].clone();
    assert_eq!((text.as_str(), voice.as_deref(), rate, output), ("It's at three.", Some("hazel"), 1.0, Output::Speakers));
    // While it speaks, the microphone hears Sayzen: what it hears then is dropped, not answered.
    assert!(setup.engine.voice.state.lock().unwrap().speech.ignores_speech(Instant::now()));
    say(&setup, "It's at three.", 1.5);
    tokio::time::sleep(Duration::from_millis(600)).await;
    assert_eq!(setup.model.calls.lock().unwrap().len(), 2);
    // Locked: nothing is said.
    setup.platform.away.store(true, Ordering::SeqCst);
    speech::speak(&setup.engine, "Hello.");
    assert_eq!(setup.platform.spoken.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn speaking_over_sayzen_stops_it_only_with_a_matching_headset() {
    let setup = setup().await;
    talk(&setup).await;
    setup.engine.invoke("assistant_speak_test", json!({"text": "This is how answers sound."}), Surface::Main).await.unwrap();
    // Speaker output: the person's voice can't be told from Sayzen's, so speech doesn't interrupt.
    with(&setup.engine, id(&setup.engine), |c, cx| c.speech_started(cx));
    assert_eq!(*setup.platform.stops.lock().unwrap(), 0);
    assert!(setup.platform.is_speaking());
    // A Bluetooth headset that is both microphone and output: speaking stops Sayzen.
    with(&setup.engine, id(&setup.engine), |c, _| c.interrupts = true);
    with(&setup.engine, id(&setup.engine), |c, cx| c.speech_started(cx));
    assert_eq!(*setup.platform.stops.lock().unwrap(), 1);
    assert!(!setup.platform.is_speaking());
    // And the headset's words are answered.
    say(&setup, "Wait, read the second one.", 1.5);
    until("the request", || setup.model.calls.lock().unwrap().len() == 1).await;
}

#[tokio::test]
async fn the_speech_test_and_stop_come_from_the_main_window() {
    let setup = setup().await;
    let long = "a".repeat(400);
    setup.engine.invoke("assistant_speak_test", json!({"text": long}), Surface::Main).await.unwrap();
    assert_eq!(setup.platform.spoken.lock().unwrap()[0].0.chars().count(), 301);
    assert!(setup.engine.invoke("get_assistant_home", json!({}), Surface::Main).await.unwrap()["speaking"].as_bool().unwrap());
    setup.engine.invoke("assistant_speak_stop", json!({}), Surface::Main).await.unwrap();
    assert!(!setup.platform.is_speaking());
    for command in ["assistant_speak_test", "assistant_speak_stop", "assistant_voice_toggle"] {
        assert_eq!(setup.engine.invoke(command, json!({}), Surface::Command).await.unwrap_err().code, "forbidden");
    }
}

#[tokio::test]
async fn silent_mode_plays_nothing() {
    let setup = setup().await;
    setup.engine.voice.set_silent(true);
    intent(&setup.engine, json!({"type": "set_boolean_preference", "key": "speak_replies", "enabled": true})).await;
    setup.engine.invoke("assistant_speak_test", json!({"text": "Testing."}), Surface::Main).await.unwrap();
    speech::speak(&setup.engine, "A schedule's result.");
    let spoken = setup.platform.spoken.lock().unwrap().clone();
    // Still synthesized, so the flow runs, but sent nowhere.
    assert_eq!(spoken.len(), 2);
    assert!(spoken.iter().all(|(_, _, _, output)| *output == Output::Nowhere));
}

#[tokio::test]
async fn what_sayzen_says_on_its_own_waits_for_the_conversation() {
    let setup = setup().await;
    intent(&setup.engine, json!({"type": "set_boolean_preference", "key": "speak_replies", "enabled": true})).await;
    talk(&setup).await;
    speak_on_own(&setup.engine, "Your 3 pm moved to 4.");
    assert!(setup.platform.spoken.lock().unwrap().is_empty());
    setup.engine.invoke("conversation_close", json!({}), Surface::Command).await.unwrap();
    sync(&setup.engine);
    assert_eq!(setup.platform.spoken.lock().unwrap()[0].0, "Your 3 pm moved to 4.");
}

// MARK: "Hey Sayzen"

fn armed(engine: &Engine) -> bool { engine.voice.state.lock().unwrap().wake.armed }

#[tokio::test]
async fn hey_sayzen_listens_only_when_it_may() {
    let setup = setup().await;
    intent(&setup.engine, json!({"type": "set_wake_word", "mode": "always"})).await;
    sync(&setup.engine);
    assert!(armed(&setup.engine));
    until("its microphone", || setup.engine.voice.state.lock().unwrap().wake.mic.is_some()).await;
    // Locked or asleep, on a low battery, during a recording or a conversation: it doesn't listen.
    setup.platform.away.store(true, Ordering::SeqCst);
    sync(&setup.engine);
    assert!(!armed(&setup.engine) && setup.engine.voice.state.lock().unwrap().wake.mic.is_none());
    setup.platform.away.store(false, Ordering::SeqCst);
    setup.platform.low_battery.store(true, Ordering::SeqCst);
    sync(&setup.engine);
    assert!(!armed(&setup.engine));
    setup.platform.low_battery.store(false, Ordering::SeqCst);
    sync(&setup.engine);
    assert!(armed(&setup.engine));
    *setup.platform.microphone.lock().unwrap() = Some(tone(1.0, 0.2));
    setup.engine.invoke("queued_hotkey_start", json!({"mode": "dictation"}), Surface::Main).await.unwrap();
    sync(&setup.engine);
    assert!(!armed(&setup.engine));
    setup.engine.invoke("cancel_recording", json!({}), Surface::Main).await.unwrap();
    sync(&setup.engine);
    assert!(armed(&setup.engine));
    talk(&setup).await;
    assert!(!armed(&setup.engine));
    // "agents": only while agents work, or within ten minutes of a conversation.
    setup.engine.invoke("conversation_close", json!({}), Surface::Command).await.unwrap();
    intent(&setup.engine, json!({"type": "set_wake_word", "mode": "agents"})).await;
    sync(&setup.engine);
    assert!(!armed(&setup.engine));
    setup.engine.voice.state.lock().unwrap().ended_at = Some(Instant::now());
    sync(&setup.engine);
    assert!(armed(&setup.engine));
    intent(&setup.engine, json!({"type": "set_wake_word", "mode": "off"})).await;
    sync(&setup.engine);
    assert!(!armed(&setup.engine));
}

#[tokio::test]
async fn what_hey_sayzen_hears_is_dropped_unless_it_is_the_name() {
    let setup = setup().await;
    intent(&setup.engine, json!({"type": "set_wake_word", "mode": "always"})).await;
    sync(&setup.engine);
    let arming = setup.engine.voice.state.lock().unwrap().wake.arming;
    let heard = |text: &str, seconds: f64| {
        setup.platform.hearing.lock().unwrap().push_back(text.into());
        wake_heard(&setup.engine, arming, Utterance { samples: tone(seconds, 0.2), start: 0.0, end: seconds });
    };
    // Long speech is a conversation in the room: not even transcribed.
    heard("Hey Sayzen, this is long.", 9.0);
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(setup.platform.transcribed.lock().unwrap().is_empty());
    setup.platform.hearing.lock().unwrap().clear();
    // Speech without the name: transcribed, then dropped. Nothing is kept or sent.
    heard("The meeting is at noon.", 2.0);
    until("the check", || setup.platform.transcribed.lock().unwrap().len() == 1 && !setup.engine.voice.state.lock().unwrap().wake.checking).await;
    assert!(!setup.engine.voice.on_screen());
    assert!(setup.model.calls.lock().unwrap().is_empty());
    assert!(setup.engine.library.saved_entries(&setup.engine).is_empty());
    // The name: a conversation starts with what followed it as its first thought.
    heard("Hey Sayzen, what's on today?", 2.0);
    until("the request", || !setup.model.calls.lock().unwrap().is_empty()).await;
    assert_eq!(requests(&setup.model), ["what's on today"]);
    assert!(!armed(&setup.engine));
}

// MARK: Other apps' audio

#[tokio::test]
async fn other_apps_play_quieter_while_a_recording_listens() {
    let setup = setup().await;
    setup.platform.volumes.lock().unwrap().extend([("spotify".to_owned(), 0.8), ("zoom".to_owned(), 0.5)]);
    *setup.platform.microphone.lock().unwrap() = Some(tone(1.0, 0.2));
    dictate(&setup).await;
    until("quieter", || { let volumes=setup.platform.volumes.lock().unwrap(); volumes["spotify"] < 0.2 && (volumes["zoom"]-0.1).abs()<1e-6 }).await;
    assert!((setup.platform.volumes.lock().unwrap()["zoom"] - 0.1).abs() < 1e-6);
    // The person turns Zoom up meanwhile: that volume is theirs.
    setup.platform.volumes.lock().unwrap().insert("zoom".into(), 0.7);
    setup.engine.invoke("cancel_recording", json!({}), Surface::Main).await.unwrap();
    until("back", || (setup.platform.volumes.lock().unwrap()["spotify"] - 0.8).abs() < 1e-6).await;
    assert_eq!(setup.platform.volumes.lock().unwrap()["zoom"], 0.7);
    // Off in Settings: nothing changes.
    intent(&setup.engine, json!({"type": "set_boolean_preference", "key": "mute_background", "enabled": false})).await;
    dictate(&setup).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(setup.platform.volumes.lock().unwrap()["spotify"], 0.8);
    // Quitting gives every app its volume back first.
    intent(&setup.engine, json!({"type": "set_boolean_preference", "key": "mute_background", "enabled": true})).await;
    setup.engine.invoke("cancel_recording", json!({}), Surface::Main).await.unwrap();
    dictate(&setup).await;
    until("quieter", || setup.platform.volumes.lock().unwrap()["spotify"] < 0.2).await;
    shutdown(&setup.engine);
    assert_eq!(setup.platform.volumes.lock().unwrap()["spotify"], 0.8);
}

#[test]
fn slow_transcription_cannot_accumulate_unbounded_audio() {
    let mut c = Conversation::new(Timing::default());
    let (queue, _work) = mpsc::channel(8);
    // No worker consumes: a stalled model must stop capture at the budget.
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let task = runtime.spawn(async { std::future::pending::<()>().await });
    c.transcriber = Some((queue, task.abort_handle()));
    let mut effects = vec![];
    let mut cx = Cx { ignores: false, fx: &mut effects };
    for _ in 0..20 { c.receive(Utterance { samples: tone(1.0, 0.2), start: 0.0, end: 1.0 }, &mut cx); }
    assert!(c.pending_transcriptions <= 8);
    assert_ne!(c.phase, Phase::Listening);
    let strings: Value = serde_json::from_str(include_str!("../../../../i18n/en/overlay.json")).unwrap();
    assert!(strings["conversation"]["errors"]["speech_backlog"].as_str().is_some_and(|text| !text.is_empty()));
}

#[tokio::test]
async fn completing_a_task_keeps_wake_listening_for_twelve_seconds() {
    let setup = setup().await;
    intent(&setup.engine, json!({"type": "set_wake_word", "mode": "agents"})).await;
    task_finished(&setup.engine, Report { id: Uuid::new_v4(), revision: 0, number: 1, title: "Task".into(), status: "completed".into(), reply: "Done".into() });
    assert!(wants_wake_word(&setup.engine));
    setup.engine.voice.state.lock().unwrap().task_completed_at = Some(Instant::now() - Duration::from_secs(11));
    assert!(wants_wake_word(&setup.engine));
    setup.engine.voice.state.lock().unwrap().task_completed_at = Some(Instant::now() - Duration::from_secs(12));
    assert!(!wants_wake_word(&setup.engine));
}

#[tokio::test]
async fn missing_model_and_failed_microphone_show_actionable_toasts() {
    let setup = setup().await;
    *setup.platform.whisper.lock().unwrap() = None;
    start_conversation(&setup.engine, None);
    assert!(setup.platform.events.lock().unwrap().iter().any(|(surface, event, payload)|
        *surface == Some(Surface::Toast) && event == "toast-show" && payload["kind"] == "model_missing" && payload["data"]["screen"] == "settings/dictation"));
}

#[tokio::test]
async fn a_failed_microphone_shows_a_toast() {
    let setup = setup().await;
    setup.platform.listen_fails.store(true, Ordering::SeqCst);
    start_conversation(&setup.engine, None);
    until("microphone toast", || setup.platform.events.lock().unwrap().iter().any(|(surface, event, payload)|
        *surface == Some(Surface::Toast) && event == "toast-show" && payload["kind"] == "microphone_failed" && payload["durationMs"] == 10_000)).await;
    assert!(!setup.engine.voice.active());
}

#[tokio::test]
async fn system_microphone_changes_reopen_conversation_and_wake_listening() {
    let setup = setup().await;
    *setup.platform.default_input.lock().unwrap() = Some("first".into());
    talk(&setup).await;
    *setup.platform.default_input.lock().unwrap() = Some("second".into());
    sync(&setup.engine);
    until("the new conversation input", || setup.platform.listened_devices.lock().unwrap().last() == Some(&Some("second".into()))).await;
    setup.engine.invoke("conversation_close", json!({}), Surface::Command).await.unwrap();
    intent(&setup.engine, json!({"type": "set_wake_word", "mode": "always"})).await;
    until("wake microphone", || setup.engine.voice.state.lock().unwrap().wake.mic.is_some()).await;
    *setup.platform.default_input.lock().unwrap() = Some("third".into());
    sync(&setup.engine);
    until("the new wake input", || setup.platform.listened_devices.lock().unwrap().last() == Some(&Some("third".into()))).await;
}

/// G8: a device notification lists the microphones again on every page and moves listening at once; an unplugged
/// system microphone moves a conversation to Windows' new input instead of ending it, and a picked one that goes
/// still ends it.
#[tokio::test]
async fn device_changes_reach_the_pages_and_an_unplugged_default_keeps_the_conversation() {
    let setup = setup().await;
    *setup.platform.default_input.lock().unwrap() = Some("first".into());
    talk(&setup).await;
    *setup.platform.default_input.lock().unwrap() = Some("second".into());
    microphones_changed(&setup.engine);
    assert!(setup.platform.events.lock().unwrap().iter().any(|(surface, event, payload)| surface.is_none() && event == "microphones-changed" && payload.is_null()));
    until("the new conversation input", || setup.platform.listened_devices.lock().unwrap().last() == Some(&Some("second".into()))).await;
    until("listening again", || phase(&setup.engine) == Some(Phase::Listening) && setup.engine.voice.state.lock().unwrap().conversation.as_ref().is_some_and(|c| c.mic.is_some())).await;

    // The default input unplugged before any notice: its stream is lost, and Windows already has another.
    *setup.platform.default_input.lock().unwrap() = Some("third".into());
    setup.platform.unplug.store(true, std::sync::atomic::Ordering::SeqCst);
    until("the next input", || setup.platform.listened_devices.lock().unwrap().last() == Some(&Some("third".into()))).await;
    until("listening again", || phase(&setup.engine) == Some(Phase::Listening) && setup.engine.voice.state.lock().unwrap().conversation.as_ref().is_some_and(|c| c.mic.is_some())).await;
    assert!(setup.engine.voice.state.lock().unwrap().conversation.as_ref().unwrap().failure.is_none());

    // The same default lost again (nothing to move to): the conversation reports it, as before.
    setup.platform.unplug.store(true, std::sync::atomic::Ordering::SeqCst);
    until("the failure", || setup.engine.voice.state.lock().unwrap().conversation.as_ref().is_some_and(|c| c.failure.is_some())).await;
    let opened = setup.platform.listened_devices.lock().unwrap().len();
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(setup.platform.listened_devices.lock().unwrap().len(), opened, "no reopening loop");
}

/// A picked microphone that goes away ends the conversation even when Windows' default changes.
#[tokio::test]
async fn an_unplugged_picked_microphone_still_ends_the_conversation() {
    let setup = setup().await;
    *setup.platform.default_input.lock().unwrap() = Some("first".into());
    intent(&setup.engine, json!({"type": "select_static_microphone", "reference": "mic-1"})).await;
    talk(&setup).await;
    assert_eq!(setup.platform.listened_devices.lock().unwrap().last(), Some(&Some("mic-1".into())));
    *setup.platform.default_input.lock().unwrap() = Some("second".into());
    setup.platform.unplug.store(true, std::sync::atomic::Ordering::SeqCst);
    until("the failure", || setup.engine.voice.state.lock().unwrap().conversation.as_ref().is_some_and(|c| c.failure.is_some())).await;
    assert!(!setup.platform.listened_devices.lock().unwrap().iter().any(|device| device.as_deref() == Some("second")));
}

#[tokio::test]
async fn recording_takes_the_microphone_from_wake_listening_immediately() {
    let setup = setup().await;
    intent(&setup.engine, json!({"type": "set_wake_word", "mode": "always"})).await;
    until("wake microphone", || setup.engine.voice.state.lock().unwrap().wake.mic.is_some()).await;
    let control = setup.engine.voice.state.lock().unwrap().wake.mic.as_ref().unwrap().control.clone();
    recording_starts(&setup.engine);
    assert!(!armed(&setup.engine));
    assert_eq!(control.load(Ordering::SeqCst), CLOSE);
}

#[tokio::test]
async fn switching_output_to_speakers_disables_interruption_at_once() {
    let setup = setup().await;
    setup.platform.interruptible.store(true, Ordering::SeqCst);
    talk(&setup).await;
    setup.engine.invoke("assistant_speak_test", json!({"text": "An answer."}), Surface::Main).await.unwrap();
    setup.platform.interruptible.store(false, Ordering::SeqCst);
    let generation = setup.engine.voice.state.lock().unwrap().conversation.as_ref().unwrap().mic_generation.unwrap();
    deliver(&setup.engine, Listener::Conversation(id(&setup.engine)), generation, Sound::Event(Event::SpeechStarted(0.0)));
    assert_eq!(*setup.platform.stops.lock().unwrap(), 0, "speaker playback must never interrupt itself");
}
