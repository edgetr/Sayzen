//! Answers read aloud with Windows' own voices (the Mac's `SpeechOutput`): WinRT's
//! `Windows.Media.SpeechSynthesis.SpeechSynthesizer` turns the text into a WAV stream
//! (https://learn.microsoft.com/uwp/api/windows.media.speechsynthesis.speechsynthesizer.synthesizetexttostreamasync), at
//! `SpeechSynthesizerOptions.SpeakingRate` (0.5…6, 1 is the voice's normal rate;
//! https://learn.microsoft.com/uwp/api/windows.media.speechsynthesis.speechsynthesizeroptions.speakingrate), and
//! `Windows.Media.Playback.MediaPlayer` plays it (https://learn.microsoft.com/uwp/api/windows.media.playback.mediaplayer).
//! Voices are listed by `SpeechSynthesizer.AllVoices`, each with its BCP-47 `Language`
//! (https://learn.microsoft.com/uwp/api/windows.media.speechsynthesis.voiceinformation).
//!
//! One thread says one thing after another. With `SAYZEN_SILENT=1`, or when the engine asks for `Output::Nowhere`,
//! the speech is still synthesized and timed, but no player is ever made: nothing reaches a speaker.

use crate::engine::conversation::speech::{Output, VoiceInfo};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};
use windows::core::HSTRING;
use windows::Media::Core::MediaSource;
use windows::Media::Playback::{MediaPlayer, MediaPlayerAudioCategory};
use windows::Media::SpeechSynthesis::{SpeechSynthesisStream, SpeechSynthesizer};
use windows::Storage::Streams::DataReader;
use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};

struct Say {
    text: String,
    voice: Option<String>,
    rate: f64,
    output: Output,
    finished: Arc<dyn Fn() + Send + Sync>,
    /// Said only while no stop came after it was asked for.
    generation: u64,
}

#[derive(Default)]
pub struct Speaker {
    queue: Mutex<Option<mpsc::Sender<Say>>>,
    speaking: Arc<AtomicBool>,
    /// Each stop moves this on: what was asked for before it is dropped, and what is playing stops.
    generation: Arc<AtomicU64>,
    waiting: Arc<AtomicU64>,
}

impl Speaker {
    pub fn speak(&self, text: &str, voice: Option<&str>, rate: f64, output: Output, finished: Arc<dyn Fn() + Send + Sync>) {
        let say = Say { text: text.to_owned(), voice: voice.map(str::to_owned), rate, output, finished, generation: self.generation.load(Ordering::SeqCst) };
        self.waiting.fetch_add(1, Ordering::SeqCst);
        self.speaking.store(true, Ordering::SeqCst);
        let mut queue = self.queue.lock().unwrap();
        let sender = queue.get_or_insert_with(|| {
            let (sender, jobs) = mpsc::channel();
            let (speaking, generation, waiting) = (self.speaking.clone(), self.generation.clone(), self.waiting.clone());
            let _ = std::thread::Builder::new().name("sayzen-speech".into()).spawn(move || work(jobs, speaking, generation, waiting));
            sender
        });
        if let Err(mpsc::SendError(say)) = sender.send(say) {
            self.waiting.fetch_sub(1, Ordering::SeqCst);
            self.speaking.store(self.waiting.load(Ordering::SeqCst) > 0, Ordering::SeqCst);
            (say.finished)();
        }
    }

    pub fn stop(&self) { self.generation.fetch_add(1, Ordering::SeqCst); }

    pub fn is_speaking(&self) -> bool { self.speaking.load(Ordering::SeqCst) }
}

fn work(jobs: mpsc::Receiver<Say>, speaking: Arc<AtomicBool>, generation: Arc<AtomicU64>, waiting: Arc<AtomicU64>) {
    unsafe { let _ = CoInitializeEx(None, COINIT_MULTITHREADED); }
    let synthesizer = SpeechSynthesizer::new().ok();
    // Made on the first spoken answer only, and never while Sayzen must stay silent.
    let mut player: Option<MediaPlayer> = None;
    for say in jobs {
        if say.generation == generation.load(Ordering::SeqCst) {
            if let Some(synthesizer) = &synthesizer {
                let silent = say.output == Output::Nowhere || super::sounds::silent();
                let _ = say_one(synthesizer, &mut player, &say, silent, &generation);
            }
        }
        let left = waiting.fetch_sub(1, Ordering::SeqCst) - 1;
        if left == 0 { speaking.store(false, Ordering::SeqCst); }
        (say.finished)();
    }
}

fn say_one(synthesizer: &SpeechSynthesizer, player: &mut Option<MediaPlayer>, say: &Say, silent: bool, generation: &AtomicU64) -> windows::core::Result<()> {
    if let Some(id) = &say.voice {
        let voices = SpeechSynthesizer::AllVoices()?;
        for index in 0..voices.Size()? {
            let voice = voices.GetAt(index)?;
            if voice.Id()?.to_string() == *id { synthesizer.SetVoice(&voice)?; break; }
        }
    }
    synthesizer.Options()?.SetSpeakingRate(say.rate.clamp(0.5, 6.0))?;
    let stream = synthesizer.SynthesizeTextToStreamAsync(&HSTRING::from(say.text.as_str()))?.join()?;
    let length = wav_seconds(&stream).unwrap_or_else(|| say.text.chars().count() as f64 / 14.0);
    if say.generation != generation.load(Ordering::SeqCst) { return Ok(()); }
    let started = Instant::now();
    if !silent {
        if player.is_none() {
            let made = MediaPlayer::new()?;
            made.SetAudioCategory(MediaPlayerAudioCategory::Speech)?;
            *player = Some(made);
        }
        let player = player.as_ref().unwrap();
        player.SetSource(&MediaSource::CreateFromStream(&stream, &stream.ContentType()?)?)?;
        player.Play()?;
    }
    // Played (or, silent, timed) to its end, unless a stop comes first.
    while started.elapsed() < Duration::from_secs_f64(length + 0.2) {
        if say.generation != generation.load(Ordering::SeqCst) {
            if let Some(player) = player.as_ref().filter(|_| !silent) { let _ = player.Pause(); }
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    Ok(())
}

/// How long the synthesized WAV lasts, from its `fmt ` byte rate and `data` size.
fn wav_seconds(stream: &SpeechSynthesisStream) -> Option<f64> {
    let size = u32::try_from(stream.Size().ok()?).ok()?;
    let reader = DataReader::CreateDataReader(&stream.GetInputStreamAt(0).ok()?).ok()?;
    let loaded = reader.LoadAsync(size).ok()?.join().ok()?;
    let mut bytes = vec![0u8; loaded as usize];
    reader.ReadBytes(&mut bytes).ok()?;
    wav_duration(&bytes)
}

/// A RIFF/WAVE file's length in seconds.
pub fn wav_duration(bytes: &[u8]) -> Option<f64> {
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" { return None; }
    let (mut at, mut rate, mut data) = (12usize, None, None);
    while at + 8 <= bytes.len() {
        let size = u32::from_le_bytes(bytes[at + 4..at + 8].try_into().ok()?) as usize;
        match &bytes[at..at + 4] {
            b"fmt " if at + 20 <= bytes.len() => rate = Some(u32::from_le_bytes(bytes[at + 16..at + 20].try_into().ok()?)),
            b"data" => data = Some(size.min(bytes.len().saturating_sub(at + 8))),
            _ => {}
        }
        at += 8 + size + (size & 1);
    }
    let rate = rate.filter(|r| *r > 0)?;
    Some(data? as f64 / f64::from(rate))
}

/// Windows' voices, for the engine to choose from by language.
pub fn voices() -> Vec<VoiceInfo> {
    unsafe { let _ = CoInitializeEx(None, COINIT_MULTITHREADED); }
    let Ok(all) = SpeechSynthesizer::AllVoices() else { return vec![] };
    (0..all.Size().unwrap_or(0)).filter_map(|index| {
        let voice = all.GetAt(index).ok()?;
        Some(VoiceInfo { id: voice.Id().ok()?.to_string(), language: voice.Language().ok()?.to_string(), name: voice.DisplayName().ok()?.to_string() })
    }).collect()
}

/// The person's region from Windows' locale ("en-GB" → "GB").
pub fn region() -> Option<String> {
    let mut buffer = [0u16; 85];
    let length = unsafe { windows::Win32::Globalization::GetUserDefaultLocaleName(&mut buffer) };
    if length <= 1 { return None; }
    let name = String::from_utf16_lossy(&buffer[..length as usize - 1]);
    name.rsplit('-').next().filter(|r| r.len() == 2 && r.chars().all(|c| c.is_ascii_alphabetic())).map(str::to_uppercase)
}
