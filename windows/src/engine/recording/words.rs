//! What the recorder reads in the words and the audio, ported from the Mac: a final spoken "enter"
//! (`SpokenEnter.swift`), the moment a speaker pauses (`SpeechPause`), the words shown while speaking
//! (`LiveWords.swift`), whether a recording had speech in it (`SpeechPresence`) and the meter's bars
//! (`AudioSignalMeter`).

/// Samples per second: what capture records and Whisper reads.
pub const RATE: f64 = 16_000.0;

/// `SpokenEnter`: saying "enter" as the last word finishes a recording, as letting go of the key would.
pub mod spoken_enter {
    /// The word itself.
    pub const WORDS: [&str; 1] = ["enter"];
    /// Ways Whisper writes the word that are also words of their own; they count only as a sentence of their own.
    const LOOKALIKES: [&[&str]; 2] = [&["inter"], &["in", "there"]];
    const CLOSING: [char; 18] = ['.', ',', '!', '?', ';', ':', '…', '"', '\'', '”', '’', '»', ')', ']', '}', '-', '–', '—'];
    const OPENING: [char; 8] = ['"', '\'', '“', '‘', '«', '(', '[', '{'];
    const TERMINAL: [char; 4] = ['.', '!', '?', '…'];
    const SEPARATORS: [char; 6] = [',', ';', ':', '-', '–', '—'];

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum Ending {
        /// The word itself, or a spelling that means nothing else.
        Word,
        /// A lookalike standing as a sentence of its own.
        Lookalike,
    }

    pub fn ending(text: &str, lookalikes: bool) -> Option<Ending> { split(text, lookalikes, true).map(|(_, _, ending)| ending) }

    pub fn ends_with_enter(text: &str, lookalikes: bool) -> bool { ending(text, lookalikes).is_some() }

    /// The text without a final spoken "enter". The sentence keeps the mark that followed the word, so
    /// "Send it, enter." becomes "Send it.". Lookalikes are removed only when asked.
    pub fn stripping(text: &str, lookalikes: bool) -> String {
        let Some((kept, mark, _)) = split(text, lookalikes, false) else { return text.to_owned() };
        let chars: Vec<char> = text.chars().collect();
        let mut result: Vec<char> = chars[..kept].to_vec();
        while result.last().is_some_and(|c| c.is_whitespace() || SEPARATORS.contains(c)) { result.pop(); }
        if result.is_empty() { return String::new(); }
        if !result.last().is_some_and(|c| TERMINAL.contains(c)) { result.extend(mark.chars()); }
        result.into_iter().collect()
    }

    /// The length in characters of the text before the word, the mark that followed it, and the kind of ending.
    fn split(text: &str, lookalikes: bool, alone: bool) -> Option<(usize, String, Ending)> {
        let chars: Vec<char> = text.chars().collect();
        let mut end = chars.len();
        while end > 0 && (chars[end - 1].is_whitespace() || CLOSING.contains(&chars[end - 1])) { end -= 1; }
        let mark: String = chars[end..].iter().filter(|c| TERMINAL.contains(c)).collect();
        // The last word, then the one before it for a two-word lookalike.
        let mut finals: Vec<(usize, String)> = Vec::new();
        let mut cursor = end;
        for _ in 0..2 {
            let mut start = cursor;
            while start > 0 && chars[start - 1].is_alphabetic() { start -= 1; }
            if start >= cursor { break; }
            finals.insert(0, (start, chars[start..cursor].iter().collect::<String>().to_lowercase()));
            cursor = start;
            if !(cursor > 0 && chars[cursor - 1] == ' ') { break; }
            cursor -= 1;
        }
        let last = finals.last()?;
        if WORDS.contains(&last.1.as_str()) {
            if let Some(start) = word_start(&chars, last.0) { return Some((start, mark, Ending::Word)); }
        }
        if !lookalikes { return None; }
        for phrase in LOOKALIKES {
            if phrase.len() > finals.len() { continue; }
            let tail = &finals[finals.len() - phrase.len()..];
            if !tail.iter().map(|(_, w)| w.as_str()).eq(phrase.iter().copied()) { continue; }
            let Some(start) = word_start(&chars, tail[0].0) else { continue };
            if alone && !stands_alone(&chars, start) { continue; }
            return Some((start, mark, Ending::Lookalike));
        }
        None
    }

    /// Where the word begins, with an opening quote or bracket before it; none when it is glued to something else.
    fn word_start(chars: &[char], index: usize) -> Option<usize> {
        let mut start = index;
        if start > 0 && OPENING.contains(&chars[start - 1]) { start -= 1; }
        if start > 0 && !chars[start - 1].is_whitespace() { return None; }
        Some(start)
    }

    /// Whether only the start of the text or a sentence's end comes before `index`.
    fn stands_alone(chars: &[char], index: usize) -> bool {
        match chars[..index].iter().rev().find(|c| !c.is_whitespace() && !OPENING.contains(c)) {
            None => true,
            Some(c) => TERMINAL.contains(c),
        }
    }

    /// `SpokenEnterDetector`: decides from the live words when a spoken "enter" should finish the recording. It fires
    /// at most once, and only after the speaker stops: the audio since is quiet, or a second pass still ends in it.
    #[derive(Debug, Default, Clone)]
    pub struct Detector {
        pub fired: bool,
        /// It fired on a lookalike, so the final transcript loses that too.
        pub fired_on_lookalike: bool,
        previous_ended: bool,
    }

    impl Detector {
        pub fn receive(&mut self, transcript: &str, speaker_paused: bool) -> bool {
            if self.fired { return false; }
            let ending = ending(transcript, true);
            let previous = self.previous_ended;
            self.previous_ended = ending.is_some();
            match ending {
                Some(Ending::Word) if speaker_paused || previous => {}
                Some(Ending::Lookalike) if speaker_paused && previous => self.fired_on_lookalike = true,
                _ => return false,
            }
            self.fired = true;
            true
        }
    }
}

/// The latest seconds of a recording: its samples, and where they start, in seconds since it began.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct RecentAudio {
    pub samples: Vec<f32>,
    pub start: f64,
}

impl RecentAudio {
    pub fn end(&self) -> f64 { self.start + self.samples.len() as f64 / RATE }
}

/// `SpeechPause`: notices the moment a speaker stops, once per pause.
#[derive(Debug, Default, Clone)]
pub struct SpeechPause { in_pause: bool }

impl SpeechPause {
    pub const QUIET_LEVEL: f32 = 0.02;
    pub const QUIET_SECONDS: f64 = 0.25;
    /// How much audio before the pause the quick check hears: enough for "…and enter".
    pub const CHECK_SECONDS: f64 = 2.5;

    /// When a pause begins, where the speech before it ended (seconds since the recording began).
    #[cfg(test)]
    pub fn began(&mut self, audio: &RecentAudio) -> Option<f64> {
        self.began_after(audio, Self::QUIET_SECONDS)
    }

    /// CPU recognition waits longer, while still resetting on resumed speech.
    pub fn began_after(&mut self, audio: &RecentAudio, quiet_seconds: f64) -> Option<f64> {
        let quiet = (quiet_seconds * RATE) as usize;
        if audio.samples.len() <= quiet { return None; }
        let (spoken, tail) = audio.samples.split_at(audio.samples.len() - quiet);
        if !tail.iter().all(|s| s.abs() <= Self::QUIET_LEVEL) { self.in_pause = false; return None; }
        if self.in_pause { return None; }
        let last = spoken.iter().rposition(|s| s.abs() > Self::QUIET_LEVEL)?;
        self.in_pause = true;
        Some(audio.start + (last + 1) as f64 / RATE)
    }
}

/// `LiveWords`: a word is shown once two passes in a row agree on it, and a shown word never changes. Passes are
/// lined up by time, not spelling.
pub mod live {
    #[derive(Debug, Clone, PartialEq)]
    pub struct Word {
        pub text: String,
        pub start: f64,
        pub end: f64,
    }

    /// What one live pass heard.
    #[derive(Debug, Clone, PartialEq, Default)]
    pub struct Preview {
        pub text: String,
        pub words: Vec<Word>,
    }

    impl Preview {
        /// The same words timed from the start of the recording rather than of the pass's audio.
        pub fn shifted(&self, offset: f64) -> Self {
            Self { text: self.text.clone(), words: self.words.iter().map(|w| Word { text: w.text.clone(), start: w.start + offset, end: w.end + offset }).collect() }
        }
    }

    #[derive(Debug, Default, Clone)]
    pub struct LiveWords {
        pub shown: Vec<String>,
        pub shown_until: f64,
        pending: Vec<Word>,
    }

    impl LiveWords {
        /// Each pass hears at least this many seconds of the latest audio,
        pub const WINDOW: f64 = 8.0;
        /// and reaches back to just before the first word not shown yet, up to this many.
        pub const LONGEST_WINDOW: f64 = 12.0;
        /// A word still waiting this long after it began is shown as the latest pass heard it.
        pub const PATIENCE: f64 = 6.0;

        pub fn text(&self) -> String { self.shown.join(" ") }

        pub fn window_length(&self, now: f64) -> f64 { Self::LONGEST_WINDOW.min(Self::WINDOW.max(now - self.shown_until + 2.0)) }

        /// Takes one pass's words, timed since the recording began, and the end of its audio; true when more show.
        pub fn receive(&mut self, heard: &[Word], end: f64) -> bool {
            // Whisper hears a window padded with silence, and can place a made-up word in the padding.
            let clipped: Vec<Word> = heard.iter().filter(|w| w.start < end).map(|w| Word { text: w.text.clone(), start: w.start, end: w.end.min(end) }).collect();
            let fresh = self.unshown(&clipped);
            let mut agreed = 0;
            while agreed < fresh.len() && agreed < self.pending.len() && same(&fresh[agreed].text, &self.pending[agreed].text) { agreed += 1; }
            while agreed < fresh.len() && fresh[agreed].start < end - Self::PATIENCE { agreed += 1; }
            self.shown.extend(fresh[..agreed].iter().map(|w| w.text.clone()));
            if agreed > 0 { self.shown_until = self.shown_until.max(fresh[agreed - 1].end); }
            self.pending = fresh[agreed..].to_vec();
            agreed > 0
        }

        fn unshown(&self, heard: &[Word]) -> Vec<Word> {
            let middle = |w: &Word| (w.start + w.end) / 2.0;
            let cut = heard.iter().position(|w| middle(w) > self.shown_until).unwrap_or(heard.len());
            let mut fresh = heard[cut..].to_vec();
            if cut > 0 {
                if let (Some(next), Some(last)) = (self.pending.first(), self.shown.last()) {
                    let before = &heard[cut - 1];
                    if self.shown_until - middle(before) < 0.5 && same(&before.text, &next.text) && !same(&before.text, last) { fresh.insert(0, before.clone()); }
                }
            }
            let Some(first) = fresh.first() else { return fresh };
            if first.start >= self.shown_until + 1.0 { return fresh; }
            let longest = 5.min(self.shown.len()).min(fresh.len());
            for length in (1..=longest).rev() {
                let tail = &self.shown[self.shown.len() - length..];
                if tail.iter().zip(&fresh[..length]).all(|(a, b)| same(a, &b.text)) { fresh.drain(..length); break; }
            }
            fresh
        }
    }

    /// Words match whatever their case and surrounding punctuation.
    pub fn same(a: &str, b: &str) -> bool { fold(a) == fold(b) }

    fn fold(word: &str) -> String {
        word.to_lowercase().trim_matches(|c: char| !c.is_alphanumeric() && !c.is_whitespace()).to_owned()
    }

    /// Timings for words that came without their own: the span is shared out by the length of each word.
    pub fn estimate(text: &str, start: f64, end: f64) -> Vec<Word> {
        let words: Vec<&str> = text.split_whitespace().collect();
        let letters: f64 = words.iter().map(|w| w.chars().count() as f64 + 1.0).sum();
        if letters <= 0.0 { return vec![]; }
        let span = (end - start).max(0.0);
        let mut cursor = start;
        words.into_iter().map(|word| {
            let length = span * (word.chars().count() as f64 + 1.0) / letters;
            let timed = Word { text: word.to_owned(), start: cursor, end: cursor + length };
            cursor += length;
            timed
        }).collect()
    }
}

/// `SpeechPresence`: a recording that never rose above the room isn't transcribed (Whisper writes "Thank you." for
/// near-silence, and Commands would answer it). Speech is 0.12 s of 20 ms blocks louder than a pause.
pub fn heard_speech(samples: &[f32]) -> bool {
    const BLOCK: usize = 320;
    let voiced = samples.chunks_exact(BLOCK).filter(|block| block.iter().fold(0f32, |peak, s| peak.max(s.abs())) > SpeechPause::QUIET_LEVEL).count();
    (voiced * BLOCK) as f64 / RATE >= 0.12
}

/// `AudioSignalMeter`: ten bars of RMS on a −60…0 dB scale.
pub fn bars(samples: &[f32], count: usize) -> Vec<f32> {
    let count = count.max(1);
    if samples.is_empty() { return vec![0.0; count]; }
    (0..count).map(|index| {
        let (start, end) = (index * samples.len() / count, (index + 1) * samples.len() / count);
        if end <= start { return 0.0; }
        let square: f64 = samples[start..end].iter().map(|&s| { let s = if s.is_finite() { s.clamp(-1.0, 1.0) } else { 0.0 }; f64::from(s) * f64::from(s) }).sum();
        let rms = (square / (end - start) as f64).sqrt() as f32;
        if rms <= 0.0 { 0.0 } else { ((20.0 * rms.log10() + 60.0) / 60.0).clamp(0.0, 1.0) }
    }).collect()
}
