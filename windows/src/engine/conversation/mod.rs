//! The Assistant's voice: the Windows port of `AssistantConversation`, `ConversationCapture`, `WakeWordListener`,
//! `SpeechOutput` and `BackgroundAudio`, with the conversation half of `WebCoordinator` (Sources/Sayzen).
//!
//! A hands-free conversation keeps the microphone open. Each thing said is cut at a pause ([`segmenter`]) and
//! transcribed on this PC, in the order it was said; what was said since the last reply goes to the model once the
//! person has paused for a moment, so "rework Volplane… don't do it" arrives as one thought. The model routes work to
//! the Assistant's task threads and keeps listening until the person says they are done ("Stop", "that's all", a
//! final "enter", or the model's `end_conversation`), presses Esc, or goes quiet for Settings › Assistant's minutes.
//! Work already started keeps going.
//!
//! "Hey Sayzen", while armed, transcribes short speech only to look for the name, then drops it; nothing is kept or
//! sent before the name. It never listens during a conversation or recording, with the screen locked or off, or on a
//! low battery.
//!
//! One lock holds the state, and it is the innermost lock: nothing here takes the recorder's or the Assistant's lock
//! while holding it. A change returns effects ([`Fx`]), run once the lock is released.

#[cfg(any(windows, test))]
pub mod capture_health;
pub mod background;
pub mod segmenter;
pub mod speech;
pub mod words;
#[cfg(test)]
mod tests;

use super::assistant;
use super::error::{CommandError, CommandResult};
use super::library::history::{encode_wav, HistoryEntry, StoredToolEntry, VoiceMode};
use super::providers::client::{ChatEvent, ToolExecutor};
use super::recording::{self, session};
use super::{Engine, Surface};
use segmenter::{Event, Segmenter, Utterance, RATE};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::future::Future;
use std::sync::atomic::{AtomicBool, AtomicU8, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, oneshot};
use tokio::task::AbortHandle;
use uuid::Uuid;

/// The microphone for listening that goes on: 16 kHz mono handed over as it arrives and kept nowhere, so a
/// conversation or an armed "Hey Sayzen" can listen for hours. Dropping it closes the microphone.
pub trait Listening: Send {
    /// Native stream origin, for aligning narration with screen ink.
    fn started_at(&self) -> Option<Instant> { None }
    /// The samples since the last call.
    fn take(&mut self) -> Vec<f32>;
    /// The microphone went away (unplugged, disabled).
    fn lost(&self) -> bool;
    /// Number of samples discarded since the last drain (bounded native input buffers).
    fn dropped(&mut self) -> usize { 0 }
}

/// `AssistantConversation.Timing`.
#[derive(Debug, Clone, Copy)]
pub struct Timing {
    /// After the last utterance ends (itself 0.9 s of quiet), how long to wait for more before acting.
    pub settle: Duration,
    /// Quiet that ends the conversation.
    pub silence: Duration,
    /// How long the finished conversation stays on screen before folding away.
    pub linger: Duration,
}

impl Default for Timing {
    fn default() -> Self { Self { settle: Duration::from_millis(1_200), silence: Duration::from_secs(120), linger: Duration::from_secs(45) } }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase { Listening, Paused, Finishing, Ended }

impl Phase {
    pub fn label(self) -> &'static str {
        match self { Phase::Listening => "listening", Phase::Paused => "paused", Phase::Finishing => "finishing", Phase::Ended => "ended" }
    }
}

#[derive(Debug, Clone)]
struct Heard { id: Uuid, text: String, pending: bool }

#[derive(Debug, Clone)]
struct Turn { said: String, reply: String, actions: Vec<String>, context: String }

/// A running microphone's pump, owned by whoever listens.
struct Mic { generation: u64, control: Arc<AtomicU8>, done: Option<oneshot::Receiver<Option<Utterance>>> }

const RUN: u8 = 0;
const DRAIN: u8 = 1;
const CLOSE: u8 = 2;

impl Mic {
    /// Closing is letting go: see `Drop`.
    fn close(self) {}
}

/// A microphone nobody holds any more is closed.
impl Drop for Mic {
    fn drop(&mut self) { let _ = self.control.compare_exchange(RUN, CLOSE, Ordering::SeqCst, Ordering::SeqCst); }
}

/// What a change asks for once the lock is released.
enum Fx {
    /// The island and Home show it again.
    Changed,
    /// Only the island (the meter).
    Island,
    Settle(u64, Duration),
    Silence(u64, Duration),
    Linger(u64, Duration),
    Turn(Box<TurnStart>),
    Drain(Mic),
    Close(Mic),
    Resume,
    Ended,
    /// Speech that interrupts Sayzen: it stops talking.
    SpokenStop,
    Abort(AbortHandle),
    Record(Box<Record>),
}

struct TurnStart { turn: Uuid, said: String, history: Vec<Turn>, actions: Arc<Mutex<Vec<String>>> }

struct Record { said: String, reply: String, error: Option<String>, audio: Vec<f32>, steps: Vec<Value> }

/// What every change sees: whether what the microphone hears now is Sayzen's own voice, and where effects go.
struct Cx<'a> { ignores: bool, fx: &'a mut Vec<Fx> }

impl Cx<'_> {
    fn push(&mut self, fx: Fx) { self.fx.push(fx) }
}

/// `AssistantConversation` for a spoken conversation.
pub(crate) struct Conversation {
    id: Uuid,
    phase: Phase,
    heard: Vec<Heard>,
    steps: Vec<Value>,
    reply: String,
    speaking: bool,
    thinking: bool,
    turns: Vec<Turn>,
    levels: Vec<f32>,
    failure: Option<String>,
    failure_code: Option<&'static str>,
    current_said: String,
    timing: Timing,
    pending_transcriptions: usize,
    ready: Vec<(Uuid, String, Vec<f32>)>,
    settle: u64,
    silence: u64,
    linger: u64,
    turn: Option<AbortHandle>,
    current_turn: Option<Uuid>,
    turn_record: Option<(String, Vec<f32>, Arc<Mutex<Vec<String>>>)>,
    /// "That's all" was said: anything transcribed after it was said after it.
    stop_phrase_heard: bool,
    /// Listening has stopped and the microphone is handing over what was still being said.
    draining: bool,
    /// What was said with "Hey Sayzen": answered once the microphone is open.
    pending_request: Option<String>,
    during_output: HashSet<Uuid>,
    /// The utterance being heard began while Sayzen spoke.
    own_voice_utterance: bool,
    /// Speech may interrupt Sayzen: a matching Bluetooth headset is both the microphone and the output.
    interrupts: bool,
    dismissed: bool,
    /// The microphone this conversation expects: set as it opens, cleared when it closes.
    mic_generation: Option<u64>,
    mic: Option<Mic>,
    resuming: bool,
    transcriber: Option<(mpsc::Sender<(Uuid, Vec<f32>)>, AbortHandle)>,
}

impl Conversation {
    fn new(timing: Timing) -> Self {
        Self {
            id: Uuid::new_v4(), phase: Phase::Listening, heard: vec![], steps: vec![], reply: String::new(), speaking: false, thinking: false, turns: vec![],
            levels: vec![], failure: None, failure_code: None, current_said: String::new(), timing, pending_transcriptions: 0, ready: vec![], settle: 0,
            silence: 0, linger: 0, turn: None, current_turn: None, turn_record: None, stop_phrase_heard: false, draining: false, pending_request: None,
            during_output: HashSet::new(), own_voice_utterance: false, interrupts: false, dismissed: false, mic_generation: None, mic: None,
            resuming: false, transcriber: None,
        }
    }

    fn is_listening(&self) -> bool { self.phase == Phase::Listening }
    fn is_active(&self) -> bool { self.phase != Phase::Ended }
    /// The person is mid-utterance, or the microphone is still handing over what they said.
    fn is_taking_in(&self) -> bool { self.speaking || self.draining }
    fn has_pending_input(&self) -> bool { self.is_taking_in() || self.pending_transcriptions > 0 || !self.ready.is_empty() }

    // MARK: What was said

    fn speech_started(&mut self, cx: &mut Cx) {
        if self.phase != Phase::Listening { return; }
        // Begun while Sayzen spoke: the utterance it starts is Sayzen's own voice, however long after it ends.
        self.own_voice_utterance = cx.ignores && !self.interrupts;
        if cx.ignores && self.interrupts { cx.push(Fx::SpokenStop); }
        if self.own_voice_utterance { return; }
        self.speaking = true;
        self.settle += 1;
        self.arm_silence(cx);
        cx.push(Fx::Changed);
    }

    /// Sound that started like speech but was too short to be (a cough, a click): the person isn't speaking.
    fn speech_discarded(&mut self, cx: &mut Cx) {
        if !self.speaking { return; }
        self.speaking = false;
        self.arm_silence(cx);
        self.schedule_dispatch(cx);
        cx.push(Fx::Changed);
    }

    /// One utterance from the microphone: transcribed in the order it was said.
    fn receive(&mut self, utterance: Utterance, cx: &mut Cx) {
        let open = self.phase == Phase::Listening || (matches!(self.phase, Phase::Finishing | Phase::Paused) && self.draining);
        if !open { return; }
        // At most eight utterances (including queued and ready audio) wait behind a slow model.
        if self.pending_transcriptions + self.ready.len() >= 8 {
            self.fail("Speech is arriving faster than it can be processed. Start a new conversation.", "speech_backlog", cx);
            return;
        }
        // Heard while Sayzen spoke, or begun then: its own voice, dropped rather than answered.
        let during_output = (cx.ignores || self.own_voice_utterance) && !self.interrupts;
        self.own_voice_utterance = false;
        self.speaking = false;
        let entry = Heard { id: Uuid::new_v4(), text: String::new(), pending: true };
        if during_output { self.during_output.insert(entry.id); }
        let id = entry.id;
        self.heard.push(entry);
        if self.heard.len() > 24 { let extra = self.heard.len() - 24; self.heard.drain(..extra); }
        self.pending_transcriptions += 1;
        let sent = self.transcriber.as_ref().is_some_and(|(queue, _)| queue.try_send((id, utterance.samples.clone())).is_ok());
        if !sent { self.transcribed(id, String::new(), vec![], cx); return; }
        self.arm_silence(cx);
        cx.push(Fx::Changed);
    }

    /// Text said, as if transcribed (what came with "Hey Sayzen", and tests).
    fn receive_text(&mut self, text: String, cx: &mut Cx) {
        if self.phase != Phase::Listening { return; }
        self.speaking = false;
        let entry = Heard { id: Uuid::new_v4(), text: String::new(), pending: true };
        let id = entry.id;
        self.heard.push(entry);
        self.pending_transcriptions += 1;
        self.transcribed(id, text, vec![], cx);
    }

    fn transcribed(&mut self, id: Uuid, raw: String, audio: Vec<f32>, cx: &mut Cx) {
        self.pending_transcriptions = self.pending_transcriptions.saturating_sub(1);
        self.take_transcription(id, raw, audio, cx);
        self.finish_if_done(cx);
    }

    fn take_transcription(&mut self, id: Uuid, raw: String, audio: Vec<f32>, cx: &mut Cx) {
        if self.dismissed || self.phase == Phase::Ended { return; }
        if self.during_output.remove(&id) {
            self.heard.retain(|h| h.id != id);
            self.speaking = false;
            self.schedule_dispatch(cx);
            return;
        }
        if words::is_spoken_stop(&raw) {
            self.heard.retain(|h| h.id != id);
            cx.push(Fx::SpokenStop);
            self.stop_phrase_heard = true;
            self.stop_listening(cx);
            cx.push(Fx::Changed);
            return;
        }
        // A final spoken "enter" finishes listening, like letting go of the key: what came before it is still sent.
        let enter = !self.stop_phrase_heard && recording::words::spoken_enter::ends_with_enter(raw.trim(), false);
        self.place_transcription(id, &raw, &audio, cx);
        if enter {
            self.stop_phrase_heard = true;
            self.stop_listening(cx);
            cx.push(Fx::Changed);
        }
    }

    fn place_transcription(&mut self, id: Uuid, raw: &str, audio: &[f32], cx: &mut Cx) {
        let text = words::cleaned(raw);
        // Still handled when it has scrolled out of the shown list (a long backlog): only its line is gone.
        let index = self.heard.iter().position(|h| h.id == id);
        if text.is_empty() || words::is_noise(&text, audio.len() as f64 / RATE as f64) {
            if let Some(index) = index { self.heard.remove(index); }
            cx.push(Fx::Changed);
            self.schedule_dispatch(cx);
            return;
        }
        if let Some(index) = index { self.heard[index].text = text.clone(); self.heard[index].pending = false; }
        // Transcribed in order, so this was said after "that's all": not a request any more. What was said before it
        // may have been waiting for this transcription: it goes now.
        if self.stop_phrase_heard { self.schedule_dispatch(cx); return; }
        if words::stop_phrase::matches(&text) {
            // "That's all": stop listening now; whatever was already said is still answered.
            self.stop_phrase_heard = true;
            self.stop_listening(cx);
            cx.push(Fx::Changed);
            return;
        }
        self.ready.push((id, text, audio.to_vec()));
        cx.push(Fx::Changed);
        self.schedule_dispatch(cx);
    }

    fn schedule_dispatch(&mut self, cx: &mut Cx) {
        self.settle += 1;
        if self.ready.is_empty() || self.thinking { return; }
        // Still speaking or still transcribing: the batch isn't complete yet.
        if self.speaking || self.draining || self.pending_transcriptions > 0 { return; }
        let wait = if self.phase == Phase::Listening { self.timing.settle } else { Duration::ZERO };
        cx.push(Fx::Settle(self.settle, wait));
    }

    // MARK: Turns

    fn dispatch(&mut self, cx: &mut Cx) {
        if self.ready.is_empty() || self.thinking || self.dismissed || self.phase == Phase::Ended { return; }
        let batch = std::mem::take(&mut self.ready);
        let said = batch.iter().map(|(_, text, _)| text.as_str()).collect::<Vec<_>>().join(" ");
        // Each utterance's audio, with a short gap between them, kept with the turn in History.
        let mut audio = vec![];
        for (_, _, samples) in &batch {
            audio.extend_from_slice(samples);
            if !samples.is_empty() { audio.extend(std::iter::repeat_n(0.0, 4_800)); }
        }
        self.thinking = true;
        self.reply.clear();
        self.steps.clear();
        self.failure = None;
        self.failure_code = None;
        self.current_said = said.clone();
        let turn = Uuid::new_v4();
        self.current_turn = Some(turn);
        let actions = Arc::new(Mutex::new(vec![]));
        self.turn_record = Some((said.clone(), audio, actions.clone()));
        let history = self.turns.iter().rev().take(20).rev().cloned().collect();
        cx.push(Fx::Changed);
        cx.push(Fx::Turn(Box::new(TurnStart { turn, said, history, actions })));
    }

    fn turn_finished(&mut self, turn: Uuid, context: String, result: Result<String, CommandError>, cx: &mut Cx) {
        if self.current_turn != Some(turn) { return; }
        self.turn = None;
        let Some((said, audio, actions)) = self.turn_record.take() else { return };
        let actions = actions.lock().unwrap().clone();
        let mut error = None;
        match result {
            Ok(text) => self.reply = text,
            Err(failure) => {
                self.failure_code = (failure.code == "missing_key").then_some("missing_key");
                self.failure = Some(failure.message.clone());
                error = Some(failure.message);
            }
        }
        if self.dismissed {
            if !actions.is_empty() { cx.push(self.record(said, audio, error)); }
            return;
        }
        self.turns.push(Turn { said: said.clone(), reply: self.reply.clone(), actions, context });
        cx.push(self.record(said, audio, error));
        self.thinking = false;
        self.arm_silence(cx);
        self.schedule_dispatch(cx);
        self.finish_if_done(cx);
        cx.push(Fx::Changed);
    }

    /// `error` is this turn's own failure (the provider's), not a notice shown meanwhile (a word not heard).
    fn record(&self, said: String, audio: Vec<f32>, error: Option<String>) -> Fx {
        Fx::Record(Box::new(Record { said, reply: self.reply.clone(), error, audio, steps: self.steps.clone() }))
    }

    fn track(&mut self, step: Value) {
        let id = step["id"].as_str().unwrap_or("").to_owned();
        match self.steps.iter_mut().find(|s| s["id"] == id.as_str()) { Some(kept) => *kept = step, None => self.steps.push(step) }
    }

    // MARK: Ending

    /// Stops listening. A turn already running, and what was already said, are still answered.
    fn stop_listening(&mut self, cx: &mut Cx) {
        if !matches!(self.phase, Phase::Listening | Phase::Paused) { return; }
        let hearing = self.phase == Phase::Listening;
        self.phase = Phase::Finishing;
        self.speaking = false;
        self.levels.clear();
        self.silence += 1;
        self.settle += 1;
        if self.draining {
            // A pause's hand-over is still running: it finishes this, with what it holds.
            self.schedule_dispatch(cx);
        } else if let Some(mic) = self.mic.take().filter(|_| hearing) {
            // What was being said as listening stopped is still heard: the microphone hands it over first.
            self.draining = true;
            cx.push(Fx::Drain(mic));
        } else {
            // Paused, its microphone already handed over (or, as it was taken, closed).
            self.close_mic(cx);
            // Said but not yet sent: send it now rather than waiting for a pause that will never come.
            self.schedule_dispatch(cx);
        }
        self.finish_if_done(cx);
        cx.push(Fx::Changed);
    }

    fn drained(&mut self, generation: u64, last: Option<Utterance>, cx: &mut Cx) {
        if self.mic_generation == Some(generation) {
            if let Some(last) = last { self.receive(last, cx); }
            self.mic_generation = None;
        }
        self.draining = false;
        self.schedule_dispatch(cx);
        self.finish_if_done(cx);
        cx.push(Fx::Changed);
    }

    /// Ends once listening has stopped and nothing is left: no transcription, nothing said waiting, no reply running.
    fn finish_if_done(&mut self, cx: &mut Cx) {
        if self.phase != Phase::Finishing || self.draining || self.pending_transcriptions > 0 || !self.ready.is_empty() || self.thinking { return; }
        self.finish(cx);
    }

    /// Esc: stop listening; a second Esc (or Close) while it finishes or once it has ended folds it away.
    fn end(&mut self, cx: &mut Cx) {
        if matches!(self.phase, Phase::Ended | Phase::Finishing) { self.dismiss(cx); return; }
        self.stop_listening(cx);
    }

    fn finish(&mut self, cx: &mut Cx) {
        if self.phase == Phase::Ended { return; }
        self.close_mic(cx);
        self.phase = Phase::Ended;
        self.speaking = false;
        self.thinking = false;
        self.levels.clear();
        self.silence += 1;
        self.settle += 1;
        self.linger += 1;
        cx.push(Fx::Linger(self.linger, self.timing.linger));
        cx.push(Fx::Changed);
        cx.push(Fx::Ended);
    }

    fn dismiss(&mut self, cx: &mut Cx) {
        if self.dismissed { return; }
        self.dismissed = true;
        self.pending_request = None;
        if self.phase != Phase::Ended {
            self.close_mic(cx);
            if let Some(turn) = self.turn.take() {
                cx.push(Fx::Abort(turn));
                // Closed mid-turn: what it already started (a task) is still saved, so it stays this conversation's.
                if let Some((said, audio, actions)) = self.turn_record.take() {
                    if !actions.lock().unwrap().is_empty() { cx.push(self.record(said, audio, None)); }
                }
            }
            self.draining = false;
            if let Some((_, worker)) = self.transcriber.take() { cx.push(Fx::Abort(worker)); }
            self.ready.clear();
            self.phase = Phase::Ended;
        }
        self.linger += 1;
        self.silence += 1;
        self.settle += 1;
        cx.push(Fx::Changed);
    }

    fn fail(&mut self, message: &str, code: &'static str, cx: &mut Cx) {
        self.failure = Some(message.to_owned());
        self.failure_code = Some(code);
        self.stop_listening(cx);
    }

    fn arm_silence(&mut self, cx: &mut Cx) {
        self.silence += 1;
        if self.phase != Phase::Listening { return; }
        cx.push(Fx::Silence(self.silence, self.timing.silence));
    }

    fn silence_elapsed(&mut self, cx: &mut Cx) {
        if self.phase != Phase::Listening { return; }
        // Never in the middle of something: speech, a transcription or a reply restart the wait.
        if self.speaking || self.thinking || self.pending_transcriptions > 0 { self.arm_silence(cx); return; }
        self.stop_listening(cx);
    }

    /// While the person dictates or holds the key for a single question, the conversation stops hearing them.
    fn pause(&mut self, cx: &mut Cx) {
        if self.phase != Phase::Listening { return; }
        self.phase = Phase::Paused;
        self.speaking = false;
        self.levels.clear();
        self.silence += 1;
        // What was said just before the key went down is still heard: the microphone hands it over first (once: a
        // pause during a hand-over already under way leaves it to finish).
        if !self.draining {
            match self.mic.take() {
                Some(mic) => { self.draining = true; cx.push(Fx::Drain(mic)); }
                None => self.close_mic(cx),
            }
        }
        cx.push(Fx::Changed);
    }

    fn resume(&mut self, cx: &mut Cx) {
        if self.phase != Phase::Paused { return; }
        self.phase = Phase::Listening;
        cx.push(Fx::Changed);
        // Several resumes close together open the microphone once.
        if self.resuming { return; }
        self.resuming = true;
        cx.push(Fx::Resume);
    }

    fn close_mic(&mut self, cx: &mut Cx) {
        self.mic_generation = None;
        if let Some(mic) = self.mic.take() { cx.push(Fx::Close(mic)); }
    }

    /// The microphone is open: listening starts, and what came with "Hey Sayzen" is answered.
    fn opened(&mut self, cx: &mut Cx) {
        self.arm_silence(cx);
        if let Some(text) = self.pending_request.take().filter(|t| !t.is_empty()) {
            if self.phase == Phase::Listening { self.receive_text(text, cx); } else { self.pending_request = Some(text); }
        }
    }

    // MARK: For the island and Home

    fn snapshot(&self, engine: &Engine) -> Value {
        let steps: Vec<Value> = self.steps.iter().map(|step| {
            let metadata = engine.tools.metadata(step["name"].as_str().unwrap_or(""));
            json!({"id": step["id"], "name": step["name"], "arguments": step["input"], "status": step["status"],
                   "serverId": metadata["serverId"], "toolName": metadata["toolName"], "title": metadata["toolTitle"]})
        }).collect();
        json!({
            "id": session::id(self.id), "phase": self.phase.label(), "speaking": self.speaking, "thinking": self.thinking,
            "heard": self.heard.iter().rev().take(6).rev().map(|h| json!({"id": session::id(h.id), "text": h.text, "pending": h.pending})).collect::<Vec<_>>(),
            "steps": steps, "reply": self.reply, "error": self.failure, "errorCode": self.failure_code, "levels": self.levels, "turns": self.turns.len(),
        })
    }

    fn home(&self) -> Value {
        let heard = self.heard.iter().rev().take(3).rev().map(|h| h.text.as_str()).collect::<Vec<_>>().join(" ");
        json!({"phase": self.phase.label(), "thinking": self.thinking, "reply": self.reply, "heard": heard})
    }
}

// MARK: The engine's share

/// "Hey Sayzen": armed by Settings › Assistant while agents work and after a conversation, or always.
#[derive(Default)]
struct Wake {
    armed: bool,
    /// Which arming an open belongs to: a stale open can neither keep the microphone nor disarm a newer one.
    arming: u64,
    checking: bool,
    mic: Option<Mic>,
    microphone: Option<String>,
}

/// A finished task, as the spoken report tells it (`AssistantTasks.Report`).
#[derive(Clone)]
pub(crate) struct Report { pub id: Uuid, pub revision: u64, pub number: usize, pub title: String, pub status: String, pub reply: String }

#[derive(Default)]
pub(crate) struct State {
    conversation: Option<Conversation>,
    ended_at: Option<Instant>,
    task_completed_at: Option<Instant>,
    /// The microphone the conversation listens on, to notice another being chosen in Settings.
    microphone: Option<Option<String>>,
    wake: Wake,
    speech: speech::State,
    microphones: u64,
    reports: Vec<Report>,
    summarizing: bool,
}

pub struct Voice {
    weak: OnceLock<Weak<Engine>>,
    runtime: OnceLock<tokio::runtime::Handle>,
    state: Mutex<State>,
    background: background::Background,
    home_pending: AtomicBool,
    silent: AtomicBool,
    /// Tests shorten the waits.
    timing: Mutex<Option<Timing>>,
}

impl Default for Voice {
    fn default() -> Self { Self::new() }
}

impl Voice {
    pub fn new() -> Self {
        Self {
            weak: OnceLock::new(), runtime: OnceLock::new(), state: Mutex::default(), background: background::Background::default(),
            home_pending: AtomicBool::new(false), silent: AtomicBool::new(speech::silent_from_environment()), timing: Mutex::new(None),
        }
    }

    fn engine(&self) -> Option<Arc<Engine>> { self.weak.get().and_then(Weak::upgrade) }

    /// With `SAYZEN_SILENT=1`, nothing is played.
    pub fn silent(&self) -> bool { self.silent.load(Ordering::SeqCst) }
    #[cfg(test)]
    pub(crate) fn set_silent(&self, silent: bool) { self.silent.store(silent, Ordering::SeqCst) }

    /// Work for the engine's runtime, also from a thread of the shell's (speech ending).
    fn spawn(&self, work: impl Future<Output = ()> + Send + 'static) -> Option<tokio::task::JoinHandle<()>> {
        let handle = tokio::runtime::Handle::try_current().ok().or_else(|| self.runtime.get().cloned())?;
        Some(handle.spawn(work))
    }

    fn next_microphone(&self) -> u64 {
        let mut state = self.state.lock().unwrap();
        state.microphones += 1;
        state.microphones
    }

    /// The conversation as the island shows it, or `None`.
    fn snapshot(&self, engine: &Engine) -> Value {
        let state = self.state.lock().unwrap();
        state.conversation.as_ref().filter(|c| !c.dismissed).map(|c| c.snapshot(engine)).unwrap_or(Value::Null)
    }

    /// A conversation is listening, answering, or showing how it ended.
    pub(crate) fn on_screen(&self) -> bool { self.state.lock().unwrap().conversation.as_ref().is_some_and(|c| !c.dismissed) }

    pub(crate) fn active(&self) -> bool { self.state.lock().unwrap().conversation.as_ref().is_some_and(|c| c.is_active()) }
}

/// The Assistant's `AudioHost`: Home and the island see the conversation through it.
struct Host(Weak<Engine>);

impl assistant::AudioHost for Host {
    fn voice(&self) -> Value {
        let Some(engine) = self.0.upgrade() else { return Value::Null };
        let state = engine.voice.state.lock().unwrap();
        state.conversation.as_ref().filter(|c| !c.dismissed).map(Conversation::home).unwrap_or(Value::Null)
    }
    fn conversation(&self) -> Value { self.0.upgrade().map(|engine| engine.voice.snapshot(&engine)).unwrap_or(Value::Null) }
    fn speaking(&self) -> bool { self.0.upgrade().is_some_and(|engine| engine.platform.is_speaking()) }
    fn end(&self, dismiss: bool) {
        let Some(engine) = self.0.upgrade() else { return };
        end(&engine, dismiss);
    }
    fn toggle(&self) -> CommandResult {
        if let Some(engine) = self.0.upgrade() { toggle(&engine); }
        Ok(Value::Null)
    }
    fn speak_test(&self, text: &str) -> CommandResult {
        if let Some(engine) = self.0.upgrade() { speech::say(&engine, &text.chars().take(300).collect::<String>()); }
        Ok(Value::Null)
    }
    fn stop_speaking(&self) -> CommandResult {
        if let Some(engine) = self.0.upgrade() { speech::stop(&engine); }
        Ok(Value::Null)
    }
}

/// Connects the voice to its engine; once there is a runtime, [`start`] keeps it in step.
pub fn install(engine: &Arc<Engine>) {
    let _ = engine.voice.weak.set(Arc::downgrade(engine));
    engine.voice.background.recover(engine.platform.as_ref(), engine.storage.join("background-audio.json"));
    *engine.assistant.audio.lock().unwrap() = Arc::new(Host(Arc::downgrade(engine)));
}

/// Every second: the conditions for listening, a paused conversation, the microphone chosen, "Hey Sayzen".
pub fn start(engine: &Arc<Engine>) {
    let _ = engine.voice.runtime.set(tokio::runtime::Handle::current());
    let weak = Arc::downgrade(engine);
    tokio::spawn(async move {
        loop {
            tokio::time::sleep(Duration::from_secs(1)).await;
            let Some(engine) = weak.upgrade() else { return };
            sync(&engine);
        }
    });
}

/// Sayzen is quitting: other apps get their volume back, Sayzen stops talking, and the microphones close.
pub fn shutdown(engine: &Arc<Engine>) {
    super::monitor::stop(engine);
    engine.platform.stop_speaking();
    let mics = {
        let mut state = engine.voice.state.lock().unwrap();
        let mut mics: Vec<Mic> = state.wake.mic.take().into_iter().collect();
        state.wake.armed = false;
        if let Some(c) = state.conversation.as_mut() { mics.extend(c.mic.take()); c.mic_generation = None; }
        mics
    };
    for mic in mics { mic.close(); }
    engine.voice.background.restore(&engine.platform);
}

/// Runs a change on the conversation `id`, then its effects.
fn with<R>(engine: &Arc<Engine>, id: Uuid, change: impl FnOnce(&mut Conversation, &mut Cx) -> R) -> Option<R> {
    let mut fx = vec![];
    let result = {
        let mut state = engine.voice.state.lock().unwrap();
        let ignores = state.speech.ignores_speech(Instant::now());
        let conversation = state.conversation.as_mut().filter(|c| c.id == id)?;
        let mut cx = Cx { ignores, fx: &mut fx };
        change(conversation, &mut cx)
    };
    run(engine, id, fx);
    Some(result)
}

fn current(engine: &Engine) -> Option<Uuid> { engine.voice.state.lock().unwrap().conversation.as_ref().map(|c| c.id) }

fn run(engine: &Arc<Engine>, id: Uuid, effects: Vec<Fx>) {
    let mut changed = false;
    let mut island = false;
    for effect in effects {
        match effect {
            Fx::Changed => changed = true,
            Fx::Island => island = true,
            Fx::Settle(generation, wait) => timer(engine, id, wait, move |c, cx| if c.settle == generation { c.dispatch(cx) }),
            Fx::Silence(generation, wait) => timer(engine, id, wait, move |c, cx| if c.silence == generation { c.silence_elapsed(cx) }),
            Fx::Linger(generation, wait) => timer(engine, id, wait, move |c, cx| if c.linger == generation { c.dismiss(cx) }),
            Fx::Turn(start) => begin_turn(engine, id, *start),
            Fx::Drain(mic) => {
                let owner = engine.clone();
                engine.voice.spawn(async move {
                    let generation = mic.generation;
                    let last = drain(mic).await;
                    with(&owner, id, |c, cx| c.drained(generation, last, cx));
                });
            }
            Fx::Close(mic) => mic.close(),
            Fx::Resume => {
                let owner = engine.clone();
                engine.voice.spawn(async move { resume(&owner, id).await });
            }
            Fx::Ended => {
                engine.voice.state.lock().unwrap().ended_at = Some(Instant::now());
                let owner = engine.clone();
                engine.voice.spawn(async move { sync(&owner) });
            }
            Fx::SpokenStop => {
                engine.voice.state.lock().unwrap().speech.pending_reply = None;
                speech::stop(engine);
            }
            Fx::Abort(handle) => handle.abort(),
            Fx::Record(record) => keep(engine, id, *record),
        }
    }
    if changed { changed_all(engine); } else if island { engine.publish_island(); }
}

fn timer(engine: &Arc<Engine>, id: Uuid, wait: Duration, fire: impl FnOnce(&mut Conversation, &mut Cx) + Send + 'static) {
    let owner = engine.clone();
    engine.voice.spawn(async move {
        if !wait.is_zero() { tokio::time::sleep(wait).await; }
        with(&owner, id, fire);
    });
}

/// The island at once, Home at most every 120 ms (a reply streams in many small pieces).
fn changed_all(engine: &Arc<Engine>) {
    engine.publish_island();
    changed_home(engine);
}

pub(crate) fn changed_home(engine: &Arc<Engine>) {
    if engine.voice.home_pending.swap(true, Ordering::SeqCst) { return; }
    let owner = engine.clone();
    engine.voice.spawn(async move {
        tokio::time::sleep(Duration::from_millis(120)).await;
        owner.voice.home_pending.store(false, Ordering::SeqCst);
        assistant::home_changed(&owner);
        speak_pending_reply(&owner);
    });
}

// MARK: The microphone

#[derive(Clone, Copy)]
enum Listener { Conversation(Uuid), Wake(u64) }

/// Opens the microphone and starts handing what it hears to `listener`.
async fn open_mic(engine: &Arc<Engine>, microphone: Option<String>, listener: Listener, generation: u64) -> Result<Mic, CommandError> {
    let platform = engine.platform.clone();
    let stream = tokio::task::spawn_blocking(move || platform.start_listening(microphone.as_deref())).await
        .map_err(|_| CommandError::coded("The microphone could not start.", "capture_start_failed"))??;
    let control = Arc::new(AtomicU8::new(RUN));
    let (done, finished) = oneshot::channel();
    let weak = Arc::downgrade(engine);
    let pump_control = control.clone();
    engine.voice.spawn(async move { pump(weak, stream, pump_control, listener, generation, done).await });
    Ok(Mic { generation, control, done: Some(finished) })
}

/// Stops the microphone but keeps what was being said: utterances already cut arrive first, and speech still going
/// comes back as the last one.
async fn drain(mut mic: Mic) -> Option<Utterance> {
    mic.control.store(DRAIN, Ordering::SeqCst);
    mic.done.take()?.await.ok().flatten()
}

/// `ConversationPipeline`: the meter every 50 ms and the segmenter's events, in order, off the microphone's thread.
async fn pump(engine: Weak<Engine>, mut stream: Box<dyn Listening>, control: Arc<AtomicU8>, listener: Listener, generation: u64, done: oneshot::Sender<Option<Utterance>>) {
    let mut segmenter = Segmenter::default();
    let mut meter: Vec<f32> = vec![];
    let mut last = None;
    loop {
        let wanted = control.load(Ordering::SeqCst);
        if wanted == CLOSE { break; }
        let samples = stream.take();
        let Some(engine) = engine.upgrade() else { break };
        if matches!(listener, Listener::Conversation(_)) {
            meter.extend_from_slice(&samples);
            while meter.len() >= 800 {
                let bars = recording::words::bars(&meter[..800], 10);
                meter.drain(..800);
                deliver(&engine, listener, generation, Sound::Levels(bars));
            }
        }
        for event in segmenter.append(&samples) { deliver(&engine, listener, generation, Sound::Event(event)); }
        if stream.lost() { deliver(&engine, listener, generation, Sound::Failure); break; }
        if wanted == DRAIN { last = segmenter.finish(); break; }
        drop(engine);
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let _ = done.send(last);
    // Closing a microphone waits for its thread: never on the async threads.
    tokio::task::spawn_blocking(move || drop(stream));
}

enum Sound { Levels(Vec<f32>), Event(Event), Failure }

fn deliver(engine: &Arc<Engine>, listener: Listener, generation: u64, heard: Sound) {
    match listener {
        Listener::Conversation(id) => {
            // Audio routing may change without the microphone changing. Match
            // AssistantConversation.swift:142-143,163: check isolation per utterance.
            let interrupts = matches!(&heard, Sound::Event(Event::SpeechStarted(_) | Event::Utterance(_)))
                .then(|| engine.platform.speech_interruptible(recording::microphone(engine).as_deref()));
            let moved = matches!(heard, Sound::Failure) && default_moved(engine);
            with(engine, id, |c, cx| {
                if c.mic_generation != Some(generation) { return; }
                if let Some(interrupts) = interrupts { c.interrupts = interrupts; }
                // The system's microphone went and Windows has another now: listening goes on with that one, as the
                // Mac's MicrophoneChangeObserver pauses and resumes. A picked microphone that went stays an error.
                if moved { c.pause(cx); c.resume(cx); return; }
                match heard {
                    Sound::Levels(bars) => if c.phase == Phase::Listening { c.levels = bars; cx.push(Fx::Island); },
                    Sound::Event(Event::SpeechStarted(_)) => c.speech_started(cx),
                    Sound::Event(Event::Discarded) => c.speech_discarded(cx),
                    Sound::Event(Event::Utterance(utterance)) => c.receive(utterance, cx),
                    Sound::Failure => c.fail("The microphone stopped.", "microphone", cx),
                }
            });
        }
        Listener::Wake(arming) => match heard {
            Sound::Event(Event::Utterance(utterance)) => wake_heard(engine, arming, utterance),
            Sound::Failure => {
                let mic = {
                    let mut state = engine.voice.state.lock().unwrap();
                    if state.wake.arming != arming { return; }
                    state.wake.armed = false;
                    state.wake.mic.take()
                };
                if let Some(mic) = mic { mic.close(); }
            }
            _ => {}
        },
    }
}

/// The conversation listened on the system's microphone, and the system's input is now another one: the stream that
/// was lost belonged to an input that is no longer the default (unplugged or switched). The conversation then expects
/// the new one.
fn default_moved(engine: &Arc<Engine>) -> bool {
    if recording::microphone(engine).is_some() { return false; }
    let Some(now) = engine.platform.default_microphone() else { return false };
    let mut state = engine.voice.state.lock().unwrap();
    if state.microphone.as_ref().is_some_and(|expected| expected.as_deref() != Some(now.as_str())) {
        state.microphone = Some(Some(now));
        return true;
    }
    false
}

/// Microphones came or went, or Windows' input changed (`MicrophoneChangeObserver`): the pages list them again, and
/// listening that goes on moves to the input that is current now, at once rather than at the next second's check.
pub fn microphones_changed(engine: &Arc<Engine>) {
    engine.platform.emit(None, "microphones-changed", Value::Null);
    sync(engine);
}

/// Resolve the system input each time we synchronize, just as MicrophoneChangeObserver does
/// in WebCoordinator.swift:400-408. A static selection remains pinned to its endpoint.
fn selected_microphone(engine: &Engine) -> Option<String> {
    recording::microphone(engine).or_else(|| engine.platform.default_microphone())
}

/// Opens the conversation's microphone: once at the start, and again after each pause.
async fn listen(engine: &Arc<Engine>, id: Uuid, microphone: Option<String>) -> Result<(), CommandError> {
    let generation = engine.voice.next_microphone();
    let expected = with(engine, id, |c, _| {
        if c.phase != Phase::Listening { return false; }
        c.mic_generation = Some(generation);
        true
    });
    if expected != Some(true) { return Ok(()); }
    let platform = engine.platform.clone();
    let selected = microphone.clone();
    let interrupts = tokio::task::spawn_blocking(move || platform.speech_interruptible(selected.as_deref())).await.unwrap_or(false);
    let opened = open_mic(engine, microphone, Listener::Conversation(id), generation).await;
    let mut opened = match opened { Ok(mic) => Some(mic), Err(error) => {
        let current = with(engine, id, |c, _| c.mic_generation == Some(generation)).unwrap_or(false);
        // Superseded meanwhile (a pause, a stop, Close): that owns the conversation now.
        return if current { Err(error) } else { Ok(()) };
    } };
    let kept = with(engine, id, |c, cx| {
        // Closed or paused while it opened: this microphone is no one's.
        if c.mic_generation != Some(generation) || c.phase != Phase::Listening { return false; }
        c.mic = opened.take();
        c.interrupts = interrupts;
        c.opened(cx);
        true
    }).unwrap_or(false);
    if !kept { if let Some(mic) = opened { mic.close(); } }
    Ok(())
}

async fn resume(engine: &Arc<Engine>, id: Uuid) {
    // The pause's hand-over finishes first: reopening the microphone would drop it.
    loop {
        let draining = engine.voice.state.lock().unwrap().conversation.as_ref().filter(|c| c.id == id).map(|c| c.draining);
        match draining { Some(true) => tokio::time::sleep(Duration::from_millis(20)).await, Some(false) => break, None => return }
    }
    let listening = with(engine, id, |c, _| { c.resuming = false; c.phase == Phase::Listening }).unwrap_or(false);
    if !listening { return; }
    let microphone = selected_microphone(engine);
    engine.voice.state.lock().unwrap().microphone = Some(microphone.clone());
    if let Err(error) = listen(engine, id, microphone).await {
        with(engine, id, |c, cx| c.fail(&error.message, "microphone", cx));
    }
}

/// Transcribes each utterance in the order it was said (`conversationTranscript`).
fn transcriber(engine: &Arc<Engine>, id: Uuid) -> (mpsc::Sender<(Uuid, Vec<f32>)>, AbortHandle) {
    let (queue, mut work) = mpsc::channel::<(Uuid, Vec<f32>)>(8);
    let weak = Arc::downgrade(engine);
    let task = engine.voice.spawn(async move {
        while let Some((entry, samples)) = work.recv().await {
            let Some(engine) = weak.upgrade() else { return };
            let heard = transcribe(&engine, samples.clone()).await;
            with(&engine, id, |c, cx| {
                let text = match heard {
                    Ok(text) => text,
                    Err(error) => {
                        // Said but not heard: the island says so rather than the words vanishing.
                        c.failure = Some(format!("That couldn't be heard: {}", error.message));
                        c.failure_code = Some("not_heard");
                        String::new()
                    }
                };
                c.transcribed(entry, text, samples, cx);
            });
        }
    });
    (queue, task.expect("the engine's runtime").abort_handle())
}

/// Words in one utterance, with agent names put right (`AppModel.conversationTranscript`).
pub(crate) async fn transcribe(engine: &Arc<Engine>, samples: Vec<f32>) -> Result<String, CommandError> {
    ready_whisper(engine).await?;
    let language = super::library::whisper_language(engine);
    let heard = recording::hear(engine, samples, &language).await?;
    Ok(super::agents::names::correct(&heard.text))
}

/// Unloaded meanwhile: loaded again first.
async fn ready_whisper(engine: &Arc<Engine>) -> Result<(), CommandError> {
    let not_ready = || CommandError { message: "Whisper isn't ready.".into(), kind: "model", code: "whisper", retryable: false };
    match recording::whisper_readiness(engine) {
        recording::Readiness::Ready => Ok(()),
        recording::Readiness::Loading => {
            for _ in 0..1_200 {
                if recording::whisper_ready(engine) { return Ok(()); }
                if engine.platform.whisper_state().preparing.is_none() { break; }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            if recording::whisper_ready(engine) { Ok(()) } else { Err(not_ready()) }
        }
        _ => Err(not_ready()),
    }
}

// MARK: Turns

fn end_tool() -> Value {
    json!({"name": "end_conversation", "description": assistant::prompts::END_TOOL_DESCRIPTION, "input_schema": {"type": "object", "properties": {}}})
}

/// What the model should know at each turn: the time, the task threads and the coding tasks.
async fn context(engine: &Arc<Engine>) -> String {
    let now = chrono::Local::now().format("%A, %B %-d, %Y at %H:%M");
    let agents = engine.assistant.agents.lock().unwrap().clone();
    let tasks = agents.status().await.ok().filter(|t| !t.is_empty() && t != "[]");
    format!("Now: {now}.\nSayzen task threads: {}\n{}", assistant::digest(engine),
            tasks.map(|t| format!("Agent tasks (running, then the latest finished): {t}")).unwrap_or_else(|| "Agent tasks: none yet.".into()))
}

/// The conversation so far: what was said and answered, with what each turn did, then what was just said.
fn messages(history: &[Turn], said: &str) -> Vec<Value> {
    let mut messages = vec![];
    for turn in history {
        messages.push(json!({"role": "user", "content": if turn.context.is_empty() { turn.said.clone() } else { format!("{}\n\n{}", turn.context, turn.said) }}));
        let actions: Vec<&str> = turn.actions.iter().map(String::as_str).filter(|a| !a.starts_with("assistant_task ")).collect();
        let done = if actions.is_empty() { String::new() } else { format!("\n\n(Done in this turn: {})", actions.join("; ")) };
        messages.push(json!({"role": "assistant", "content": format!("{}{done}", if turn.reply.is_empty() { "…" } else { &turn.reply })}));
    }
    messages.push(json!({"role": "user", "content": said}));
    messages
}

fn begin_turn(engine: &Arc<Engine>, id: Uuid, start: TurnStart) {
    let owner = engine.clone();
    let turn = start.turn;
    let Some(handle) = engine.voice.spawn(async move {
        let TurnStart { turn, said, history, actions } = start;
        assistant::expire_personal_results(&owner);
        let context = format!("\n\n{}", context(&owner).await);
        let result = match assistant::require_key(&owner) {
            Err(error) => Err(error),
            Ok(()) => {
                let system = format!("{}\n\n{}", assistant::prompts::voice(), assistant::prompts::ROUTER);
                let weak = Arc::downgrade(&owner);
                let events: assistant::Events = Arc::new(move |event| {
                    let Some(engine) = weak.upgrade() else { return };
                    with(&engine, id, |c, cx| {
                        if c.current_turn != Some(turn) { return; }
                        match event {
                            ChatEvent::Text(fragment) => { c.reply.push_str(&fragment); cx.push(Fx::Changed); }
                            ChatEvent::Tool(card) => {
                                c.track(json!({"id": card.id, "name": card.name, "input": card.input, "status": card.status, "result": card.result.chars().take(128_000).collect::<String>()}));
                                cx.push(Fx::Changed);
                            }
                            _ => {}
                        }
                    });
                });
                let execute = executor(&owner, id, turn, actions.clone());
                assistant::run(&owner, false, system, context.clone(), messages(&history, &said), vec![assistant::task_definition(), end_tool()], execute, events).await
            }
        };
        with(&owner, id, |c, cx| c.turn_finished(turn, context, result, cx));
    }) else { return };
    let abort = handle.abort_handle();
    let kept = with(engine, id, |c, _| { if c.current_turn == Some(turn) && !c.dismissed { c.turn = Some(abort.clone()); true } else { false } }).unwrap_or(false);
    if !kept { abort.abort(); }
}

/// The turn's tools: `end_conversation` here, the rest as the Assistant runs them. A conversation paused for a held-key
/// question keeps its tools (and any approval they ask for) waiting until it listens again, so nothing is asked behind
/// the question on screen.
fn executor(engine: &Arc<Engine>, id: Uuid, turn: Uuid, actions: Arc<Mutex<Vec<String>>>) -> ToolExecutor {
    let inner = assistant::executor(engine, turn, None, false, false);
    let weak = Arc::downgrade(engine);
    Arc::new(move |call, name, input| {
        let (inner, weak, actions) = (inner.clone(), weak.clone(), actions.clone());
        Box::pin(async move {
            let Some(engine) = weak.upgrade() else { return "Error: The conversation ended.".into() };
            if name == "end_conversation" {
                with(&engine, id, |c, cx| c.stop_listening(cx));
                actions.lock().unwrap().push("stopped listening".into());
                return "Listening has stopped. Work already started keeps going. Reply with a one-line wrap-up.".into();
            }
            loop {
                let phase = engine.voice.state.lock().unwrap().conversation.as_ref().filter(|c| c.id == id && !c.dismissed).map(|c| c.phase);
                match phase {
                    Some(Phase::Paused) => tokio::time::sleep(Duration::from_millis(200)).await,
                    Some(_) => break,
                    None => return "Error: The conversation ended.".into(),
                }
            }
            let result = inner(call, name.clone(), input.clone()).await;
            actions.lock().unwrap().push(words::action(&name, &input, &result));
            // Kept on its step at once: closed before the provider reports it, the turn still saves what the tool
            // returned (a task's id, so the task stays this conversation's).
            with(&engine, id, |c, _| {
                if let Some(step) = c.steps.iter_mut().rev().find(|s| s["name"] == name.as_str() && s["status"] == "running") {
                    step["status"] = (if result.starts_with("Error:") { "error" } else { "completed" }).into();
                    step["result"] = result.chars().take(128_000).collect::<String>().into();
                }
            });
            result
        })
    })
}

/// Keeps a finished turn in History with its recording, and reads the reply aloud when Settings › Assistant says so.
fn keep(engine: &Arc<Engine>, id: Uuid, record: Record) {
    if record.said.is_empty() { return; }
    let mut entry = HistoryEntry::new(VoiceMode::Assistant, record.said, record.reply.clone(), record.audio.len() as f64 / RATE as f64);
    entry.session_id = Some(session::id(id));
    entry.conversation = Some(true);
    entry.error = record.error.clone();
    let tools: Vec<StoredToolEntry> = record.steps.iter().map(|step| {
        let name = step["name"].as_str().unwrap_or("").to_owned();
        let metadata = engine.tools.metadata(&name);
        let text = |key: &str| metadata[key].as_str().map(str::to_owned);
        StoredToolEntry {
            id: step["id"].as_str().map(str::to_owned).unwrap_or_else(|| Uuid::new_v4().to_string()), name,
            arguments: serde_json::to_string(&step["input"]).unwrap_or_else(|_| "{}".into()), result: step["result"].as_str().unwrap_or("").to_owned(),
            status: step["status"].as_str().unwrap_or("completed").to_owned(), server_id: text("serverId"), server_name: text("serverName"),
            tool_name: text("toolName"), title: text("toolTitle"), duration_ms: None,
        }
    }).collect();
    entry.tool_entries = (!tools.is_empty()).then_some(tools);
    let audio = (!record.audio.is_empty()).then(|| encode_wav(&record.audio, RATE as u32));
    if engine.library.append_history(engine, entry, audio.as_deref()).is_ok() {
        engine.platform.emit(Some(Surface::Main), "history-updated", Value::Null);
    }
    let speaks = engine.settings().get("speak_replies").and_then(Value::as_bool) == Some(true);
    if current(engine) == Some(id) && record.error.is_none() && !record.reply.is_empty() && speaks {
        engine.voice.state.lock().unwrap().speech.pending_reply = Some(record.reply);
        speak_pending_reply(engine);
    }
}

// MARK: Starting and ending

/// The hands-free key and Home's Talk: starts a conversation, or ends the one that is listening.
pub(crate) fn toggle(engine: &Arc<Engine>) {
    let running = {
        let state = engine.voice.state.lock().unwrap();
        state.conversation.as_ref().filter(|c| c.is_active()).map(|c| (c.id, matches!(c.phase, Phase::Listening | Phase::Paused)))
    };
    match running {
        Some((id, listening)) => { with(engine, id, |c, cx| if listening { c.stop_listening(cx) } else { c.dismiss(cx) }); }
        None => start_conversation(engine, None),
    }
    recording::resync_hotkeys(engine);
    sync(engine);
}

/// `conversation_end` (Esc) and `conversation_close`.
pub(crate) fn end(engine: &Arc<Engine>, dismiss: bool) {
    let Some(id) = current(engine) else { return };
    with(engine, id, |c, cx| if dismiss { c.dismiss(cx) } else { c.end(cx) });
    sync(engine);
}

/// ToastNotice's payload (ToastSurface.swift:72-86); words come from overlay.json on the page.
pub(crate) fn notice(engine: &Engine, kind: &str) {
    let loading = kind == "model_loading";
    let denied = kind == "microphone_denied";
    let model = kind.starts_with("model_");
    engine.platform.emit(Some(Surface::Toast), "toast-show", json!({
        "id": if model { "model" } else { "microphone" }, "kind": kind,
        "variant": if loading { "info" } else { "error" },
        "data": if loading { json!({}) } else if denied { json!({"url": "ms-settings:privacy-microphone"}) }
            else { json!({"screen": "settings/dictation"}) },
        "actions": if loading { json!([]) } else { json!([if denied { "open_system_settings" } else { "open_settings" }, "dismiss"]) },
        "durationMs": if loading { 5_000 } else { 10_000 }
    }));
}

/// A new conversation; `initial` is what was said after "Hey Sayzen", answered as its first thought.
pub(crate) fn start_conversation(engine: &Arc<Engine>, initial: Option<String>) {
    // Not while a held-key question is still being heard or answered: the island shows that.
    if engine.annotate.active() || engine.voice.active() || recording::busy(engine) || engine.platform.screen_away() { return; }
    disarm_wake(engine);
    // The person is about to speak: Sayzen stops talking, or the conversation would ignore them until it ends.
    speech::stop(engine);
    match recording::whisper_readiness(engine) {
        recording::Readiness::Ready | recording::Readiness::Loading => {}
        recording::Readiness::Preparing => { notice(engine, "model_loading"); return; }
        recording::Readiness::Missing => { notice(engine, "model_missing"); return; }
    }
    // The microphone test gives way too (`startConversation`'s `stopMicrophoneMonitor`).
    super::monitor::stop(engine);
    // A Commands answer still open gives way: the island shows one thing, and now it is the conversation.
    recording::cancel_answer(engine);
    let minutes = engine.settings().get("assistant_silence_minutes").and_then(Value::as_f64).unwrap_or(2.0).max(1.0);
    let timing = engine.voice.timing.lock().unwrap().unwrap_or(Timing { silence: Duration::from_secs_f64(60.0 * minutes), ..Timing::default() });
    let mut conversation = Conversation::new(timing);
    let id = conversation.id;
    conversation.pending_request = initial;
    conversation.transcriber = Some(transcriber(engine, id));
    let microphone = selected_microphone(engine);
    {
        let mut state = engine.voice.state.lock().unwrap();
        if let Some(old) = state.conversation.take() { if let Some(mic) = old.mic { mic.close(); } if let Some((_, worker)) = old.transcriber { worker.abort(); } }
        state.conversation = Some(conversation);
        state.microphone = Some(microphone.clone());
    }
    super::assistant::begin_session(engine);
    changed_all(engine);
    let owner = engine.clone();
    engine.voice.spawn(async move {
        if let Err(error) = listen(&owner, id, microphone).await {
            with(&owner, id, |c, cx| c.dismiss(cx));
            notice(&owner, if error.code == "microphone_denied" { "microphone_denied" } else { "microphone_failed" });
        }
    });
}

/// Dictating or asking one question during a conversation: it stops hearing until that's done. An approval the
/// conversation is waiting on would be hidden behind the question: it is declined instead.
pub(crate) fn recording_starts(engine: &Arc<Engine>) {
    disarm_wake(engine);
    speech::stop(engine);
    let Some((id, turn)) = ({
        let state = engine.voice.state.lock().unwrap();
        state.conversation.as_ref().filter(|c| c.is_listening()).map(|c| (c.id, c.thinking.then_some(c.current_turn).flatten()))
    }) else { return };
    if let Some(turn) = turn { engine.tools.cancel_pending_approvals(turn); }
    with(engine, id, |c, cx| c.pause(cx));
}

/// The recorder changed: other apps' volume follows its listening, and a paused conversation listens again once the
/// held-key question's answer is gone.
pub(crate) fn recording_changed(engine: &Arc<Engine>) {
    let (listening, idle) = (recording::listening(engine), recording::idle(engine));
    let enabled = engine.settings().get("mute_background").and_then(Value::as_bool).unwrap_or(true);
    engine.voice.background.update(&engine.platform, listening, enabled);
    if idle { resume_if_paused(engine); speak_deferred_if_free(engine); }
}

fn resume_if_paused(engine: &Arc<Engine>) {
    let Some(id) = ({ let state = engine.voice.state.lock().unwrap(); state.conversation.as_ref().filter(|c| c.phase == Phase::Paused).map(|c| c.id) }) else { return };
    with(engine, id, |c, cx| c.resume(cx));
}

/// `synchronize`, the conversation's half: what changes with the PC's state, the microphone chosen and "Hey Sayzen".
pub(crate) fn sync(engine: &Arc<Engine>) {
    // A locked or sleeping PC is never listened to: the conversation stops hearing at once.
    if engine.platform.screen_away() {
        if let Some(id) = current(engine) { with(engine, id, |c, cx| c.stop_listening(cx)); }
        speech::stop(engine);
    }
    if recording::idle(engine) { resume_if_paused(engine); }
    let microphone = selected_microphone(engine);
    let reopen = {
        let mut state = engine.voice.state.lock().unwrap();
        if state.conversation.as_ref().is_some_and(|c| c.dismissed) { state.conversation = None; }
        // Another microphone chosen in Settings mid-conversation: it listens on that one from now on.
        let listening = state.conversation.as_ref().filter(|c| c.is_listening()).map(|c| c.id);
        match listening {
            Some(id) if state.microphone.as_ref() != Some(&microphone) => { state.microphone = Some(microphone); Some(id) }
            _ => None,
        }
    };
    if let Some(id) = reopen {
        with(engine, id, |c, cx| { c.pause(cx); c.resume(cx); });
    }
    speak_deferred_if_free(engine);
    let wanted = wants_wake_word(engine);
    update_wake(engine, wanted, selected_microphone(engine));
}

// MARK: "Hey Sayzen"

/// Whether "Hey Sayzen" should be listened for now: as the setting says, never during a conversation or a recording,
/// never while Sayzen speaks (it would hear itself), and never with the screen locked or off or the battery low.
fn wants_wake_word(engine: &Arc<Engine>) -> bool {
    let settings = engine.settings();
    let mode = settings.get("wake_word").and_then(Value::as_str).unwrap_or("agents");
    if engine.annotate.active() || engine.meetings.recording() || mode == "off" || engine.voice.active() || recording::busy(engine) || recording::capturing(engine) { return false; }
    let (speaking, after, grace) = {
        let state = engine.voice.state.lock().unwrap();
        (state.speech.ignores_speech(Instant::now()), state.ended_at.is_some_and(|at| at.elapsed() < Duration::from_secs(600)), state.task_completed_at.is_some_and(|at| at.elapsed() < Duration::from_secs(12)))
    };
    if speaking || engine.platform.screen_away() || engine.platform.battery_low() { return false; }
    let agents = super::agents::host::island(engine).0.as_array().is_some_and(|a| !a.is_empty()) || assistant::tasks_active(engine);
    (mode == "always" || agents || grace || after) && recording::whisper_readiness(engine) == recording::Readiness::Ready
}

fn disarm_wake(engine: &Arc<Engine>) { update_wake(engine, false, None); }

/// `WakeWordListener.update`.
fn update_wake(engine: &Arc<Engine>, wanted: bool, microphone: Option<String>) {
    let mut closed = vec![];
    let open = {
        let mut state = engine.voice.state.lock().unwrap();
        let wake = &mut state.wake;
        // Another microphone chosen while armed: it listens on that one from now on.
        if wanted && wake.armed && wake.microphone != microphone {
            wake.arming += 1;
            wake.armed = false;
            closed.extend(wake.mic.take());
        }
        if wanted && !wake.armed {
            wake.armed = true;
            wake.arming += 1;
            wake.microphone = microphone.clone();
            Some(wake.arming)
        } else {
            if !wanted && (wake.armed || wake.mic.is_some()) {
                wake.arming += 1;
                wake.armed = false;
                closed.extend(wake.mic.take());
            }
            None
        }
    };
    for mic in closed { mic.close(); }
    let Some(arming) = open else { return };
    let owner = engine.clone();
    engine.voice.spawn(async move {
        let generation = owner.voice.next_microphone();
        let opened = open_mic(&owner, microphone, Listener::Wake(arming), generation).await;
        let mut state = owner.voice.state.lock().unwrap();
        match opened {
            // Disarmed while the microphone was opening: close it again.
            Ok(mic) if state.wake.arming == arming && state.wake.armed => state.wake.mic = Some(mic),
            Ok(mic) => mic.close(),
            Err(_) => if state.wake.arming == arming { state.wake.armed = false },
        }
    });
}

/// One utterance while armed: only one that could hold the phrase is transcribed, then dropped.
fn wake_heard(engine: &Arc<Engine>, arming: u64, utterance: Utterance) {
    {
        let mut state = engine.voice.state.lock().unwrap();
        let wake = &mut state.wake;
        // The phrase alone is short; with a question after it, a few seconds. Longer speech is a conversation in the
        // room, not someone talking to Sayzen.
        if !wake.armed || wake.arming != arming || wake.checking || utterance.duration() > 8.0 { return; }
        wake.checking = true;
    }
    #[cfg(feature = "test-hooks")]
    engine.platform.test_speech_event("wake-eligible", (utterance.duration() * 1000.0) as u64);
    let owner = engine.clone();
    engine.voice.spawn(async move {
        let text = transcribe(&owner, utterance.samples).await.unwrap_or_default();
        let rest = {
            let mut state = owner.voice.state.lock().unwrap();
            state.wake.checking = false;
            // Heard under this arming only: disarmed (or re-armed) meanwhile, the phrase is stale.
            if !state.wake.armed || state.wake.arming != arming { return; }
            words::wake_phrase::remainder(&text)
        };
        #[cfg(feature = "test-hooks")]
        owner.platform.test_speech_event(if rest.is_some() { "wake-hit" } else { "wake-miss" }, 1);
        let Some(rest) = rest else { return };
        // Not while Sayzen speaks, or just after: it would be answering itself.
        let recent = owner.voice.state.lock().unwrap().speech.until.is_some_and(|until| until + Duration::from_secs(8) > Instant::now());
        if !wants_wake_word(&owner) || recent { return; }
        start_conversation(&owner, Some(rest));
    });
}

// MARK: Speech

/// The spoken conversation's reply, once the person has stopped speaking and nothing else records: a reply that
/// started over their follow-up would make the conversation drop it as Sayzen's own voice.
fn speak_pending_reply(engine: &Arc<Engine>) {
    let (busy, capturing) = (recording::busy(engine), recording::capturing(engine));
    let text = {
        let mut state = engine.voice.state.lock().unwrap();
        if state.speech.pending_reply.is_none() { return; }
        let Some(c) = state.conversation.as_ref().filter(|c| !c.dismissed) else { state.speech.pending_reply = None; return };
        if c.has_pending_input() || c.phase == Phase::Paused || capturing || busy { return; }
        state.speech.pending_reply.take()
    };
    if let Some(text) = text { speech::speak(engine, &text); }
}

/// What Sayzen said on its own (a schedule's result, the pulse): read aloud with "Read answers aloud" on, once the
/// microphone and conversations are free.
pub(crate) fn speak_on_own(engine: &Arc<Engine>, text: &str) {
    if text.is_empty() || engine.settings().get("speak_replies").and_then(Value::as_bool) != Some(true) { return; }
    engine.voice.state.lock().unwrap().speech.deferred = Some((text.to_owned(), Instant::now()));
    speak_deferred_if_free(engine);
}

fn speak_deferred_if_free(engine: &Arc<Engine>) {
    if engine.voice.state.lock().unwrap().speech.deferred.is_none() { return; }
    if engine.annotate.active() || recording::busy(engine) || recording::capturing(engine) || engine.voice.active() { return; }
    let waiting = engine.voice.state.lock().unwrap().speech.deferred.take();
    // Held back more than a few minutes, it is old news: it stays in the island and Activity, unsaid.
    if let Some((text, _)) = waiting.filter(|(_, at)| at.elapsed() < Duration::from_secs(300)) { speech::speak(engine, &text); }
}

/// A task finished while a conversation listens with "Read answers aloud" on: its result is told in a few sentences
/// once the person isn't speaking (`scheduleTaskSummary`).
pub(crate) fn task_completed(engine: &Engine) {
    engine.voice.state.lock().unwrap().task_completed_at = Some(Instant::now());
}

pub(crate) fn task_finished(engine: &Engine, report: Report) {
    task_completed(engine);
    let Some(engine) = engine.voice.engine() else { return };
    if engine.settings().get("speak_replies").and_then(Value::as_bool) != Some(true) { return; }
    {
        let mut state = engine.voice.state.lock().unwrap();
        if !state.conversation.as_ref().is_some_and(|c| c.is_listening()) { return; }
        state.reports.retain(|r| r.id != report.id);
        state.reports.push(report);
    }
    schedule_report(&engine);
}

fn schedule_report(engine: &Arc<Engine>) {
    {
        let mut state = engine.voice.state.lock().unwrap();
        if state.summarizing || state.reports.is_empty() { return; }
        state.summarizing = true;
    }
    let owner = engine.clone();
    engine.voice.spawn(async move {
        tokio::time::sleep(Duration::from_millis(1_500)).await;
        report(&owner).await;
        let listening = {
            let mut state = owner.voice.state.lock().unwrap();
            state.summarizing = false;
            if !state.conversation.as_ref().is_some_and(|c| c.is_listening()) { state.reports.clear(); }
            state.conversation.as_ref().is_some_and(|c| c.is_listening())
        };
        if listening { schedule_report(&owner); }
    });
}

/// Whether the conversation `id` is free to be told something: listening, not answering, nothing said waiting, and
/// Sayzen not speaking.
fn free(engine: &Engine, id: Uuid, turns: Option<usize>) -> bool {
    let state = engine.voice.state.lock().unwrap();
    let Some(c) = state.conversation.as_ref().filter(|c| c.id == id) else { return false };
    c.is_listening() && !c.thinking && !c.has_pending_input() && turns.is_none_or(|t| t == c.turns.len()) && !state.speech.ignores_speech(Instant::now())
}

async fn report(engine: &Arc<Engine>) {
    let Some((id, turns)) = ({
        let state = engine.voice.state.lock().unwrap();
        state.conversation.as_ref().filter(|c| c.is_listening()).map(|c| (c.id, c.turns.len()))
    }) else { return };
    // Active speech, a turn or a request waiting in the island postpones the report.
    if !free(engine, id, None) || assistant::chat_awaits_approval(engine) || !super::agents::host::island(engine).1.is_null() { return; }
    let mut reports = std::mem::take(&mut engine.voice.state.lock().unwrap().reports);
    reports.sort_by_key(|r| r.number);
    let results: Vec<Value> = reports.iter().map(|r| json!({"title": r.title, "status": r.status, "result": r.reply.chars().take(6_000).collect::<String>()})).collect();
    let postpone = |engine: &Engine, reports: Vec<Report>| {
        let kept: Vec<Report> = reports.into_iter().filter(|r| assistant::task_unchanged(engine, r.id, r.revision)).collect();
        engine.voice.state.lock().unwrap().reports.extend(kept);
    };
    let summary = assistant::run(engine, false, assistant::prompts::TASK_REPORT.into(), assistant::prompts::REPLY_LANGUAGE.into(),
        vec![json!({"role": "user", "content": Value::Array(results).to_string()})], vec![],
        Arc::new(|_, _, _| Box::pin(async { "Error: No tools for a report.".to_owned() })), Arc::new(|_| {})).await;
    // Results remain available in the task rail and History.
    let Ok(summary) = summary else { return };
    if !reports.iter().all(|r| assistant::task_unchanged(engine, r.id, r.revision)) || !free(engine, id, Some(turns))
        || recording::busy(engine) || recording::capturing(engine) {
        postpone(engine, reports);
        return;
    }
    speech::speak(engine, &summary);
}

// MARK: Shortcuts

/// Esc with only the conversation on screen: it stops listening, or folds away once it has.
pub(crate) fn escape(engine: &Arc<Engine>) {
    if engine.voice.on_screen() && recording::idle(engine) { end(engine, false); }
}
