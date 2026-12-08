//! `UtteranceSegmenter` (ConversationAudio.swift): cuts a continuous 16 kHz stream into utterances, speech that starts
//! after quiet and ends at a pause. Pure, so a conversation can be replayed in tests. Speech is judged in 20 ms blocks
//! against a quiet level that follows the room (a fan or a café raises it), never below `SpeechPause::QUIET_LEVEL`.

use crate::engine::recording::words::SpeechPause;

pub const RATE: usize = 16_000;
pub const BLOCK: usize = 320;
/// The loudest sample of each of the last three seconds' blocks: the quietest of them is the room.
const ROOM_WINDOW_BLOCKS: usize = 150;

#[derive(Debug, Clone, PartialEq)]
pub struct Utterance {
    pub samples: Vec<f32>,
    /// Seconds since the stream began.
    pub start: f64,
    pub end: f64,
}

impl Utterance {
    pub fn duration(&self) -> f64 { self.end - self.start }
}

#[derive(Debug, Clone, PartialEq)]
pub enum Event {
    SpeechStarted(f64),
    Utterance(Utterance),
    /// Speech that began but was too short to be speech (a cough, a click).
    Discarded,
}

#[derive(Debug, Clone)]
pub struct Segmenter {
    /// Voiced blocks in a row that start speech (60 ms), so a click or a cough's tail doesn't.
    pub onset_blocks: usize,
    /// Quiet that ends an utterance: a pause between thoughts, not between words.
    pub pause_seconds: f64,
    /// Kept before the first voiced block, so a soft first syllable isn't cut.
    pub lead_seconds: f64,
    /// Kept after the last voiced block.
    pub tail_seconds: f64,
    /// Shorter speech is noise (a door, a cough): dropped.
    pub minimum_speech_seconds: f64,
    /// A monologue is cut here at the next quiet block, or hard at `maximum_seconds + pause_seconds`.
    pub maximum_seconds: f64,
    speaking: bool,
    position: usize,
    history: Vec<f32>,
    current: Vec<f32>,
    current_start: usize,
    voiced_run: usize,
    quiet_run: usize,
    voiced_total: usize,
    pending: Vec<f32>,
    recent_peaks: Vec<f32>,
    recent_index: usize,
}

impl Default for Segmenter {
    fn default() -> Self {
        Self {
            onset_blocks: 3, pause_seconds: 0.9, lead_seconds: 0.3, tail_seconds: 0.2, minimum_speech_seconds: 0.25, maximum_seconds: 120.0,
            speaking: false, position: 0, history: vec![], current: vec![], current_start: 0, voiced_run: 0, quiet_run: 0, voiced_total: 0,
            pending: vec![], recent_peaks: vec![], recent_index: 0,
        }
    }
}

impl Segmenter {
    pub fn quiet_level(&self) -> f32 {
        let room = self.recent_peaks.iter().copied().fold(f32::INFINITY, f32::min);
        let room = if room.is_finite() { room } else { 0.0 };
        SpeechPause::QUIET_LEVEL.max(room.min(0.08) * 2.5)
    }

    pub fn append(&mut self, samples: &[f32]) -> Vec<Event> {
        self.pending.extend_from_slice(samples);
        let mut events = vec![];
        let mut offset = 0;
        while self.pending.len() - offset >= BLOCK {
            let block: Vec<f32> = self.pending[offset..offset + BLOCK].to_vec();
            offset += BLOCK;
            if let Some(event) = self.process(&block) { events.push(event); }
        }
        self.pending.drain(..offset);
        events
    }

    /// Ends the stream: speech still going becomes an utterance if it is long enough.
    pub fn finish(&mut self) -> Option<Utterance> {
        if !self.speaking { return None; }
        self.speaking = false;
        (self.voiced_seconds() >= self.minimum_speech_seconds).then(|| self.utterance(self.quiet_run))
    }

    fn voiced_seconds(&self) -> f64 { (self.voiced_total * BLOCK) as f64 / RATE as f64 }

    fn process(&mut self, block: &[f32]) -> Option<Event> {
        let peak = block.iter().fold(0f32, |peak, s| peak.max(s.abs()));
        if self.recent_peaks.len() < ROOM_WINDOW_BLOCKS { self.recent_peaks.push(peak); } else { self.recent_peaks[self.recent_index] = peak; }
        self.recent_index = (self.recent_index + 1) % ROOM_WINDOW_BLOCKS;
        let voiced = peak > self.quiet_level();
        self.position += BLOCK;
        if !self.speaking {
            self.history.extend_from_slice(block);
            let keep = (self.lead_seconds * RATE as f64) as usize + BLOCK * self.onset_blocks;
            if self.history.len() > keep { let extra = self.history.len() - keep; self.history.drain(..extra); }
            self.voiced_run = if voiced { self.voiced_run + 1 } else { 0 };
            if self.voiced_run < self.onset_blocks { return None; }
            self.speaking = true;
            self.current = std::mem::take(&mut self.history);
            self.current_start = self.position - self.current.len();
            self.voiced_total = self.voiced_run;
            self.quiet_run = 0;
            self.voiced_run = 0;
            return Some(Event::SpeechStarted(self.current_start as f64 / RATE as f64));
        }
        self.current.extend_from_slice(block);
        if voiced { self.voiced_total += 1; self.quiet_run = 0; } else { self.quiet_run += 1; }
        let pause_blocks = (self.pause_seconds * RATE as f64) as usize / BLOCK;
        let length = (self.position - self.current_start) as f64 / RATE as f64;
        let paused = self.quiet_run >= pause_blocks;
        let too_long = length >= self.maximum_seconds && (!voiced || length >= self.maximum_seconds + self.pause_seconds);
        if !(paused || too_long) { return None; }
        self.speaking = false;
        let event = if self.voiced_seconds() < self.minimum_speech_seconds {
            self.quiet_run = 0;
            Event::Discarded
        } else {
            let result = self.utterance(self.quiet_run);
            self.quiet_run = 0;
            Event::Utterance(result)
        };
        self.current.clear();
        Some(event)
    }

    fn utterance(&self, quiet: usize) -> Utterance {
        let tail = (self.tail_seconds * RATE as f64) as usize;
        let drop = (quiet * BLOCK).saturating_sub(tail);
        let keep = self.current.len() - drop.min(self.current.len());
        let samples = self.current[..keep].to_vec();
        let start = self.current_start as f64 / RATE as f64;
        Utterance { end: start + samples.len() as f64 / RATE as f64, samples, start }
    }
}
