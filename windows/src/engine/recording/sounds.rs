//! Sayzen's interaction cues (`InteractionSoundPolicy.swift`): they follow the capture's own lifecycle, not the
//! text or model phases. Both a normal stop and a discarded capture play the stop cue; closing the island doesn't.
//! Playing is `Platform::play_sound`, which on Windows plays nothing while `SAYZEN_SILENT=1` is set.

use super::session::{stop, Event};
use std::time::Instant;

/// `InteractionSoundPlayer.Cue`: the file names in `Resources/Sounds`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Cue { RecordingStart, RecordingStop, RecordingBlocked }

impl Cue {
    pub fn file(self) -> &'static str {
        match self { Cue::RecordingStart => "recording-start", Cue::RecordingStop => "recording-stop", Cue::RecordingBlocked => "recording-blocked" }
    }
}

#[derive(Debug, Default)]
pub struct Policy { recording: bool }

impl Policy {
    /// A short press's stop cue waits until the surface has been up for the short-press time.
    pub fn delay_ms(&self, event: &Event, surface_shown_at: Option<Instant>, now: Instant) -> u64 {
        let Some(timing) = event.short_press_sound.filter(|_| event.name == "recording-state") else { return 0 };
        stop::short_discard_delay_ms(timing.recording_started_at, surface_shown_at, now)
    }

    pub fn cue(&mut self, event: &Event, enabled: bool) -> Option<Cue> {
        if event.name == "recording-start-blocked" {
            let eligible = event.blocked_start_sound_eligible.unwrap_or(event.payload["reason"] == "processing_in_progress");
            return (enabled && eligible && !self.recording).then_some(Cue::RecordingBlocked);
        }
        if event.name != "recording-state" { return None; }
        let next = event.payload["recording"].as_bool()?;
        if next == self.recording { return None; }
        self.recording = next;
        if !enabled { return None; }
        Some(if next { Cue::RecordingStart } else { Cue::RecordingStop })
    }
}
