//! The rules one voice attempt follows, ported one for one from the Mac: who owns it and which events it sends
//! (`RecordingSessionLifecycle.swift`), whether a new one may start (`RecordingStartAdmission.swift`), when a stop
//! is a short press (`RecordingStopPolicy.swift`), the ten-minute limit (`RecordingDurationPolicy.swift`), when a
//! surface was first shown (`RecordingPresentationAnchors.swift`), which surfaces show (`RecordingSurfaceVisibility`)
//! and the microphone's start-up watchdog (`CaptureStartupWatchdog.swift`). Nothing here waits or touches Windows;
//! the recorder (`super`) owns the clocks.

use serde_json::{json, Value};
use std::time::{Duration, Instant};
use uuid::Uuid;

/// Dictation, or a question for Commands (the Mac's `VoiceMode.assistant`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Mode { #[default] Dictation, Assistant }

impl Mode {
    /// The overlay's name for it.
    pub fn label(self) -> &'static str { if self == Mode::Assistant { "command" } else { "dictation" } }
}

/// `VoicePhase`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Phase { #[default] Idle, Preparing, Listening, Transcribing, Thinking, Answer, Error }

impl Phase {
    pub fn label(self) -> &'static str {
        match self {
            Phase::Idle => "idle", Phase::Preparing => "preparing", Phase::Listening => "listening", Phase::Transcribing => "transcribing",
            Phase::Thinking => "thinking", Phase::Answer => "answer", Phase::Error => "error",
        }
    }
    /// `VoicePhase.isBusy`.
    pub fn is_busy(self) -> bool { matches!(self, Phase::Preparing | Phase::Listening | Phase::Transcribing | Phase::Thinking) }
}

/// The Mac writes turn ids as `UUID().uuidString`: uppercase.
pub fn id(uuid: Uuid) -> String { uuid.to_string().to_uppercase() }

/// Native-only timing for a short press's stop cue. The main window's event payload is unchanged.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ShortPressSound {
    pub recording_started_at: Option<Instant>,
    pub mode: Mode,
    pub turn: Uuid,
}

/// `RecordingSessionEvent`.
#[derive(Debug, Clone, PartialEq)]
pub struct Event {
    pub name: String,
    pub payload: Value,
    pub short_press_sound: Option<ShortPressSound>,
    pub blocked_start_sound_eligible: Option<bool>,
}

impl Event {
    pub fn new(name: &str, payload: Value) -> Self { Self { name: name.into(), payload, short_press_sound: None, blocked_start_sound_eligible: None } }
}

/// How a voice attempt ended (`RecordingSessionLifecycle.Outcome`).
#[derive(Debug, Clone, PartialEq)]
pub enum Outcome {
    Completed(String),
    NoSpeech,
    TooShort,
    ShortPress { recording_started_at: Option<Instant> },
    Error { code: String, message: String },
    Cancelled,
    Discarded,
    Interrupted,
}

/// Native ownership of one voice attempt. Outcomes are emitted once, and a stale turn can't revive it.
#[derive(Debug, Clone, Default)]
pub struct Lifecycle {
    pub turn: Option<Uuid>,
    pub mode: Mode,
    pub active: bool,
    pub capturing: bool,
    pub first_pcm: bool,
    pub terminal: Option<Value>,
}

impl Lifecycle {
    fn visual(&self, phase: &str) -> Event { Event::new("overlay-visual-transition", json!({"mode": self.mode.label(), "phase": phase})) }

    pub fn begin(&mut self, turn: Uuid, mode: Mode) -> Vec<Event> {
        if self.turn == Some(turn) { return vec![]; }
        *self = Self { turn: Some(turn), mode, active: true, capturing: true, first_pcm: false, terminal: None };
        vec![
            Event::new(if mode == Mode::Assistant { "command-hotkey-press" } else { "hotkey-press" }, Value::Null),
            Event::new("session-transition", json!({"type": "began", "token": id(turn)})),
            self.visual("recording"),
            Event::new("recording-state", json!({"recording": true})),
            Event::new("session-transition", json!({"type": "warmup_marked"})),
        ]
    }

    pub fn receive_first_pcm(&mut self, turn: Uuid) -> Vec<Event> {
        if self.turn != Some(turn) || !self.active || !self.capturing || self.first_pcm { return vec![]; }
        self.first_pcm = true;
        vec![Event::new("session-transition", json!({"type": "first_audio_marked"}))]
    }

    pub fn stop(&mut self, turn: Uuid, short_press_sound: Option<ShortPressSound>) -> Vec<Event> {
        if self.turn != Some(turn) || !self.active || !self.capturing { return vec![]; }
        self.capturing = false;
        vec![Event { short_press_sound, ..Event::new("recording-state", json!({"recording": false})) }, self.visual("processing")]
    }

    pub fn finish(&mut self, turn: Uuid, outcome: Outcome) -> Vec<Event> {
        if self.turn != Some(turn) || !self.active { return vec![]; }
        let token = id(turn);
        if outcome == Outcome::Interrupted {
            // A processing interruption has no recording-stop, cancel, final, or visual-idle event.
            if self.mode != Mode::Assistant || self.capturing { return vec![]; }
            self.active = false;
            self.terminal = Some(json!({"id": format!("{token}:interrupted"), "turnId": token, "kind": "interrupted", "payload": {}}));
            return vec![Event::new("command-response-discarded", Value::Null)];
        }
        let short_press = match outcome {
            Outcome::ShortPress { recording_started_at } => Some(ShortPressSound { recording_started_at, mode: self.mode, turn }),
            _ => None,
        };
        let mut events = self.stop(turn, short_press);
        self.active = false;
        let assistant = self.mode == Mode::Assistant;
        let (kind, payload) = match &outcome {
            Outcome::Completed(text) => {
                let payload = if assistant { json!({"text": text}) } else { json!(text) };
                events.push(Event::new(if assistant { "command-response-final" } else { "transcription-final" }, payload.clone()));
                ("completed", payload)
            }
            Outcome::NoSpeech => {
                let payload = json!({"reason": "backend_empty_final", "audio_saved": false, "session_id": token});
                events.push(Event::new("transcription-no-speech", payload.clone()));
                ("no_speech", payload)
            }
            Outcome::TooShort | Outcome::ShortPress { .. } => {
                let payload = json!({"code": "too_short", "message": "The recording was too short.", "session_id": token});
                events.push(Event::new("transcription-error", payload.clone()));
                ("too_short", payload)
            }
            Outcome::Error { code, message } => {
                let payload = json!({"code": code, "message": message, "session_id": token});
                events.push(Event::new("transcription-error", payload.clone()));
                ("error", payload)
            }
            Outcome::Cancelled | Outcome::Discarded => {
                events.push(Event::new(if assistant { "command-hotkey-cancel" } else { "hotkey-cancel" }, Value::Null));
                (if outcome == Outcome::Discarded { "discarded" } else { "cancelled" }, json!({}))
            }
            Outcome::Interrupted => unreachable!("handled above"),
        };
        events.push(self.visual("idle"));
        self.terminal = Some(json!({"id": format!("{token}:{kind}"), "turnId": token, "kind": kind, "payload": payload}));
        events
    }

    /// The snapshot's `voice`.
    pub fn snapshot(&self) -> Value {
        json!({"turnId": self.turn.map(id).unwrap_or_default(), "active": self.active, "capturing": self.capturing,
               "firstPCM": self.first_pcm, "terminal": self.terminal.clone().unwrap_or(Value::Null)})
    }
}

/// Floors a positive interval to whole milliseconds; zero for an interval that runs backwards.
pub fn whole_milliseconds(from: Instant, to: Instant) -> u64 {
    to.checked_duration_since(from).map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX)).unwrap_or(0)
}

/// `RecordingStopPolicy`.
pub mod stop {
    use super::*;

    pub const SHORT_PRESS_MS: u64 = 400;

    /// Whether a stop applies the 400 ms short-press cutoff (`currentSession`) or is an already matched token
    /// (`matchingToken`, the ten-minute auto stop).
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum Request { CurrentSession, MatchingToken }

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub struct Decision { pub duration_ms: u64, pub discard_short_press: bool }

    /// For an admitted live capture. The anchor is the session's creation, before the microphone is ready.
    pub fn decision(created_at: Option<Instant>, now: Instant, request: Request) -> Decision {
        let elapsed = created_at.map(|start| whole_milliseconds(start, now)).unwrap_or(0);
        let threshold = if request == Request::CurrentSession { SHORT_PRESS_MS } else { 0 };
        Decision { duration_ms: elapsed, discard_short_press: elapsed < threshold }
    }

    /// After a genuine short-press discard: how long its stop cue waits. No anchor means no delay.
    pub fn short_discard_delay_ms(recording_started_at: Option<Instant>, surface_shown_at: Option<Instant>, now: Instant) -> u64 {
        let anchor = match (recording_started_at, surface_shown_at) {
            (Some(start), Some(shown)) => Some(start.max(shown)),
            (start, shown) => start.or(shown),
        };
        let Some(anchor) = anchor else { return 0 };
        let elapsed = whole_milliseconds(anchor, now);
        SHORT_PRESS_MS.saturating_sub(elapsed)
    }
}

/// `RecordingStartAdmission`. Call after any old session's cancellation has completed.
pub mod admission {
    use super::*;

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum Reason { Visual, Processing, Teardown, Debounce }

    impl Reason {
        pub fn label(self) -> &'static str {
            match self { Reason::Visual => "visual_in_progress", Reason::Processing => "processing_in_progress", Reason::Teardown => "teardown_in_progress", Reason::Debounce => "debounce" }
        }
    }

    /// The timing anchors outlive the operation that set them.
    #[derive(Debug, Clone, Copy, Default)]
    pub struct Snapshot {
        pub recording_started_at: Option<Instant>,
        pub speaking_shown_at: Option<Instant>,
        pub command_shown_at: Option<Instant>,
        /// 0 none, 1 preparing, 3 listening, 4 other, 5 transcribing or thinking.
        pub phase: u8,
        pub token_present: bool,
        pub completed_at: Option<Instant>,
    }

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub struct Rejection { pub reason: Reason, pub remaining_ms: u64, pub sound_eligible: bool }

    impl Rejection {
        pub fn event(&self) -> Event {
            Event { blocked_start_sound_eligible: Some(self.sound_eligible),
                    ..Event::new("recording-start-blocked", json!({"reason": self.reason.label(), "remaining_ms": self.remaining_ms})) }
        }
    }

    pub fn rejection(mode: Mode, snapshot: &Snapshot, now: Instant, interrupted_pending_approval: bool) -> Option<Rejection> {
        let sound_eligible = !(snapshot.token_present && (1..=3).contains(&snapshot.phase));
        let mut visual = stop::short_discard_delay_ms(snapshot.recording_started_at, snapshot.speaking_shown_at, now);
        if mode == Mode::Dictation {
            visual = visual.max(stop::short_discard_delay_ms(snapshot.recording_started_at, snapshot.command_shown_at, now));
        }
        let reject = |reason, remaining_ms, sound_eligible| Some(Rejection { reason, remaining_ms, sound_eligible });
        if visual > 0 { return reject(Reason::Visual, 0, sound_eligible); }
        if snapshot.phase == 5 { return reject(Reason::Processing, 0, sound_eligible); }
        if snapshot.phase != 0 || snapshot.token_present { return reject(Reason::Teardown, 0, sound_eligible); }
        // Only the native pending-approval interruption is exempt from the debounce.
        if !interrupted_pending_approval {
            if let Some(completed) = snapshot.completed_at {
                let elapsed = whole_milliseconds(completed, now);
                if elapsed < 100 { return reject(Reason::Debounce, 100 - elapsed, false); }
            }
        }
        None
    }
}

/// `RecordingDurationPolicy`: a warning at nine minutes, an automatic stop at 9:55, ten minutes the limit. The
/// recorder runs the timers; this keeps who owns them.
pub mod duration {
    use super::*;

    pub const WARNING_MS: u64 = 540_000;
    pub const AUTO_STOP_MS: u64 = 595_000;
    pub const LIMIT_MS: u64 = 600_000;
    /// The capture's own cap, a fallback if the timer is late: ten minutes of 16 kHz samples.
    pub const CAPTURE_MAXIMUM_SAMPLES: usize = 600 * 16_000;

    pub enum Result { Success { pasted: bool }, Failure { audio_saved: bool } }

    #[derive(Debug, Default)]
    pub struct Policy {
        owner: Option<Uuid>,
        pub generation: u64,
        capturing: bool,
        limit_reached: bool,
    }

    impl Policy {
        /// A new owner; returns the generation its timers carry.
        pub fn begin(&mut self, turn: Uuid) -> u64 {
            self.cancel();
            self.owner = Some(turn);
            self.capturing = true;
            self.generation
        }

        pub fn warning(&self, turn: Uuid, generation: u64) -> Option<Event> {
            (self.generation == generation && self.owner == Some(turn) && self.capturing).then(|| Event::new("recording-duration-warning",
                json!({"token": id(turn), "limit_ms": LIMIT_MS, "elapsed_ms": WARNING_MS, "auto_stop_ms": AUTO_STOP_MS})))
        }

        /// The limit was reached (the timer, or the capture's own cap): true when the recording should stop now.
        pub fn reached_limit(&mut self, turn: Uuid) -> bool {
            if self.owner != Some(turn) || !self.capturing { return false; }
            self.capturing = false;
            self.limit_reached = true;
            self.generation += 1;
            true
        }

        pub fn stopped(&mut self, turn: Uuid) {
            if self.owner != Some(turn) { return; }
            self.capturing = false;
            self.generation += 1;
        }

        pub fn did_reach_limit(&self, turn: Uuid) -> bool { self.owner == Some(turn) && self.limit_reached }

        /// After the actual result. Ordinary manual stops never notify.
        pub fn finish(&mut self, turn: Uuid, result: Result, session_id: Option<&str>) -> Option<Event> {
            if self.owner != Some(turn) { return None; }
            let notify = self.limit_reached;
            self.cancel();
            if !notify { return None; }
            let (outcome, pasted) = match result {
                Result::Success { pasted } => ("success", pasted),
                Result::Failure { audio_saved } => (if audio_saved { "failed_audio_saved" } else { "failed_no_history" }, false),
            };
            let mut payload = json!({"token": id(turn), "limit_ms": LIMIT_MS, "auto_stop_ms": AUTO_STOP_MS, "outcome": outcome, "pasted": pasted});
            if let Some(session) = session_id.filter(|s| !s.is_empty()) { payload["session_id"] = session.into(); }
            Some(Event::new("recording-duration-limit-reached", payload))
        }

        pub fn cancel(&mut self) {
            self.generation += 1;
            self.owner = None;
            self.capturing = false;
            self.limit_reached = false;
        }
    }
}

/// `CaptureStartupWatchdog`: the microphone must deliver its first input within these waits, or the start fails.
pub mod watchdog {
    use super::*;
    pub const INTERVALS: [Duration; 3] = [Duration::from_millis(800), Duration::from_millis(700), Duration::from_millis(4_500)];
    pub const ERROR_CODE: &str = "capture_start_timeout";
    pub const ERROR_MESSAGE: &str = "Microphone activation timed out. Please try again.";
}

/// Which surface a presentation anchor belongs to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Shown { Speaking, Command }

/// The first presentation of each surface per turn (`RecordingPresentationAnchors`).
#[derive(Debug, Default)]
pub struct Anchors {
    turn: Option<String>,
    speaking: Option<Instant>,
    command: Option<Instant>,
}

impl Anchors {
    /// Returns whether this was the turn's first presentation of that surface.
    pub fn presented(&mut self, surface: Shown, turn: &str, at: Instant) -> bool {
        if self.turn.as_deref() != Some(turn) { self.turn = Some(turn.to_owned()); self.speaking = None; self.command = None; }
        let slot = if surface == Shown::Speaking { &mut self.speaking } else { &mut self.command };
        if slot.is_some() { return false; }
        *slot = Some(at);
        true
    }

    pub fn shown_at(&self, surface: Shown, turn: &str) -> Option<Instant> {
        if self.turn.as_deref() != Some(turn) { return None; }
        if surface == Shown::Speaking { self.speaking } else { self.command }
    }
}

/// `RecordingSurfaceVisibility` for the web interface, which always presents its voice surfaces.
pub mod visibility {
    use super::*;

    /// Whether the pill shows, from the recording's visual phase (`recordingVisualPhase`).
    pub fn shows_speaking(visual_phase: &str, mode: Mode, recording_in_island: bool) -> bool {
        if mode == Mode::Assistant { return visual_phase == "recording" && !recording_in_island; }
        visual_phase != "idle"
    }

    /// Whether the island shows a Commands turn.
    pub fn shows_command_response(mode: Mode, phase: Phase, model_preparation: bool, recording_in_island: bool) -> bool {
        if mode != Mode::Assistant || phase == Phase::Idle || model_preparation { return false; }
        if matches!(phase, Phase::Preparing | Phase::Listening) { return recording_in_island; }
        true
    }




}
