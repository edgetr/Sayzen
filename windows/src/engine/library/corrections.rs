//! Learning from corrections, as on the Mac (Sources/Sayzen/CorrectionLearning.swift), without the watcher: the
//! comparison of a pasted span with what the field holds later, the rules that pick vocabulary fixes out of an edit,
//! and the suggestions waiting for an answer. The UI Automation watcher feeds `CorrectionObservation` field values.

use super::vocabulary::sound_alike;
use std::collections::HashMap;
use std::time::{Duration, Instant, SystemTime};

/// A word the person typed in place of what Sayzen wrote: `heard_word` as dictated, `correct_word` as typed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CorrectionCandidate {
    pub id: String,
    pub heard_word: String,
    pub correct_word: String,
    pub created_at: SystemTime,
}

/// A bounded comparison of the exact insertion span. Any edit outside the span ends it.
#[derive(Clone, Debug)]
pub struct CorrectionObservation {
    pub inserted_text: String,
    prefix: String,
    suffix: String,
    deadline: Instant,
    latest: String,
    changed_at: Instant,
    compared: bool,
    active: bool,
}

impl CorrectionObservation {
    /// How long the span must stand still before it is compared.
    pub const SETTLE: Duration = Duration::from_secs(2);
    /// When the span goes away (sent, cleared, focus moved), its last version counts if it stood still this long.
    pub const BRIEF_SETTLE: Duration = Duration::from_millis(600);
    pub const LIFETIME: Duration = Duration::from_secs(40);

    /// `start` is the inserted text's character offset in `field_value`.
    pub fn new(inserted_text: &str, field_value: &str, start: usize, now: Instant) -> Option<Self> {
        let length = inserted_text.chars().count();
        let total = field_value.chars().count();
        if inserted_text.is_empty() || inserted_text.encode_utf16().count() > 16_000 || field_value.encode_utf16().count() > 128_000
            || start + length > total { return None; }
        let begin = byte_offset(field_value, start);
        let end = byte_offset(field_value, start + length);
        if &field_value[begin..end] != inserted_text { return None; }
        Some(Self {
            inserted_text: inserted_text.to_owned(), prefix: field_value[..begin].to_owned(), suffix: field_value[end..].to_owned(),
            deadline: now + Self::LIFETIME, latest: inserted_text.to_owned(), changed_at: now, compared: false, active: true,
        })
    }

    pub fn is_active(&self) -> bool { self.active }

    /// Whether the inserted text began a sentence, so its first capital says nothing about the word.
    pub fn starts_sentence(&self) -> bool {
        match self.prefix.chars().rev().find(|c| !c.is_whitespace()) {
            None => true,
            Some(last) => ".!?:\n".contains(last) || self.prefix.ends_with('\n'),
        }
    }

    /// Where the pasted text sits in the field: just before the caret (a character offset), as a paste leaves it;
    /// otherwise its last occurrence. Text the app trimmed is found too.
    pub fn locate(inserted: &str, value: &str, caret: Option<usize>, now: Instant) -> Option<Self> {
        for text in [inserted, inserted.trim()] {
            if text.is_empty() { continue; }
            let length = text.chars().count();
            if let Some(caret) = caret.filter(|c| *c >= length) {
                if let Some(observation) = Self::new(text, value, caret - length, now) { return Some(observation); }
            }
            if let Some(byte) = value.rfind(text) {
                if let Some(observation) = Self::new(text, value, value[..byte].chars().count(), now) { return Some(observation); }
            }
        }
        None
    }

    /// Feeds the field's current value (`None` when it can no longer be read). Returns the span's edited text when it
    /// is ready to compare with what was inserted.
    pub fn update(&mut self, field_value: Option<&str>, owner_matches: bool, now: Instant) -> Option<String> {
        if !self.active { return None; }
        let Some(value) = field_value.filter(|v| owner_matches && now <= self.deadline && v.encode_utf16().count() <= 128_000
            && v.starts_with(&self.prefix) && v.ends_with(&self.suffix) && v.len() >= self.prefix.len() + self.suffix.len()) else {
            return self.end(now);
        };
        let segment = &value[self.prefix.len()..value.len() - self.suffix.len()];
        if segment != self.latest {
            // Emptied (sent or cleared): the version before is the person's last word on it.
            if segment.trim().is_empty() { return self.end(now); }
            self.latest = segment.to_owned();
            self.changed_at = now;
            self.compared = false;
            return None;
        }
        if self.compared || segment == self.inserted_text || now.duration_since(self.changed_at) < Self::SETTLE { return None; }
        self.compared = true;
        Some(segment.to_owned())
    }

    fn end(&mut self, now: Instant) -> Option<String> {
        self.active = false;
        if self.compared || self.latest == self.inserted_text || now.duration_since(self.changed_at) < Self::BRIEF_SETTLE { return None; }
        self.compared = true;
        Some(self.latest.clone())
    }
}

fn byte_offset(text: &str, chars: usize) -> usize { text.char_indices().nth(chars).map(|(i, _)| i).unwrap_or(text.len()) }

/// A vocabulary fix found in an edit.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pair {
    pub heard: String,
    pub corrected: String,
}

/// Most words on either side of one replacement ("wall plane" → "Volplane" is 2 → 1).
pub const MAX_SIDE_WORDS: usize = 3;
/// More separate changes than this, or more than half the words changed, is a rewrite.
pub const MAX_CHANGES: usize = 3;

/// Words that are never a vocabulary fix, even capitalised.
const FUNCTION_WORDS: &[&str] = &[
    "a", "an", "the", "and", "or", "but", "if", "so", "of", "to", "in", "on", "at", "by", "for", "with", "from", "as",
    "is", "are", "was", "were", "be", "been", "am", "do", "does", "did", "have", "has", "had", "i", "you", "he", "she",
    "it", "we", "they", "me", "him", "her", "us", "them", "my", "your", "his", "its", "our", "their", "this", "that",
    "these", "those", "not", "no", "yes", "ok", "okay", "hi", "hey", "please", "thanks",
];

struct Token<'a> { text: &'a str, start: usize, end: usize }

fn tokens(text: &str) -> Vec<Token<'_>> {
    let pattern = regex::Regex::new(r"[\p{L}\p{N}]+(?:['’\-][\p{L}\p{N}]+)*").expect("valid word pattern");
    pattern.find_iter(text).map(|m| Token { text: m.as_str(), start: m.start(), end: m.end() }).collect()
}

/// Capitals after a word's first letter, or digits with letters: a spelling no ordinary word has.
pub fn has_distinctive_capitals(name: &str) -> bool {
    name.split(' ').any(|word| {
        word.chars().skip(1).any(char::is_uppercase) || (word.chars().any(char::is_numeric) && word.chars().any(char::is_alphabetic))
    })
}

/// Finds the vocabulary fixes in an edit of dictated text. Only small, near-inline replacements that look like a
/// name or term count; a rewrite, a deletion, an ordinary-word rephrase, a typo or an address teaches nothing.
/// `is_ordinary` says whether a lowercase word is an ordinary English word.
pub fn corrections(original: &str, edited: &str, starts_sentence: bool, is_ordinary: &dyn Fn(&str) -> bool) -> Vec<Pair> {
    let (a, b) = (tokens(original), tokens(edited));
    if a.is_empty() || a.len() > 400 || b.len() > 400 { return vec![]; }
    let hunks = changes(&a.iter().map(|t| t.text).collect::<Vec<_>>(), &b.iter().map(|t| t.text).collect::<Vec<_>>());
    let changed: usize = hunks.iter().map(|(old, new)| old.len().max(new.len())).sum();
    if hunks.is_empty() || hunks.len() > MAX_CHANGES || changed > (MAX_SIDE_WORDS + 1).max(a.len() / 2) { return vec![]; }
    let mut found: Vec<Pair> = Vec::new();
    for (old, new) in hunks {
        // A deletion or an addition replaces nothing, so there is no misheard word in it.
        if !(1..=MAX_SIDE_WORDS).contains(&old.len()) || !(1..=MAX_SIDE_WORDS).contains(&new.len()) { continue; }
        let (heard_tokens, typed_tokens) = (&a[old.clone()], &b[new.clone()]);
        if looks_like_address(original, heard_tokens) || looks_like_address(edited, typed_tokens) { continue; }
        let heard = heard_tokens.iter().map(|t| t.text).collect::<Vec<_>>().join(" ");
        let corrected = written(edited, typed_tokens);
        if !(2..=64).contains(&heard.chars().count()) || !(2..=64).contains(&corrected.chars().count())
            || !heard.chars().any(char::is_alphabetic) || !typed_tokens.iter().all(|t| t.text.chars().any(char::is_alphabetic)) { continue; }
        let (heard_key, typed_key) = (sound_alike::fold(&heard), sound_alike::fold(&corrected));
        let distance = sound_alike::distance(&heard_key, &typed_key);
        let longest = heard_key.chars().count().max(typed_key.chars().count()) as f64;
        if distance > 2.max(6.min((longest * 0.45).ceil() as usize)) { continue; }
        let typed_words: Vec<&str> = typed_tokens.iter().map(|t| t.text).collect();
        let heard_words: Vec<&str> = heard_tokens.iter().map(|t| t.text).collect();
        if typed_words.iter().all(|w| FUNCTION_WORDS.contains(&w.to_lowercase().as_str())) { continue; }
        let typed_ordinary: Vec<bool> = typed_words.iter().map(|w| is_ordinary(&w.to_lowercase())).collect();
        let heard_ordinary: Vec<bool> = heard_words.iter().map(|w| is_ordinary(&w.to_lowercase())).collect();
        let distinctive = typed_words.iter().any(|w| has_distinctive_capitals(w));
        let capitalised = typed_tokens.iter().enumerate().any(|(index, token)| {
            token.text.chars().next().is_some_and(char::is_uppercase)
                && (index > 0 || !sentence_start(edited, &b, new.start, starts_sentence))
        });
        let merged = typed_words.len() < heard_words.len() && corrected.chars().next().is_some_and(char::is_uppercase);
        let unusual = typed_ordinary.contains(&false);
        if !(distinctive || capitalised || merged || unusual) { continue; }
        // "Sayzen" → "Say Zen": splitting an unusual word into ordinary ones is a rephrase.
        if typed_words.len() > heard_words.len() && !typed_ordinary.contains(&false) && heard_ordinary.contains(&false) { continue; }
        // "receive" → "recieve": a lowercase near-copy of ordinary words is a typo, not a term.
        if !corrected.chars().any(char::is_uppercase) && unusual && !heard_ordinary.contains(&false) && distance <= 2 { continue; }
        let pair = Pair { heard, corrected };
        if !found.contains(&pair) { found.push(pair); }
    }
    found
}

/// The replaced word ranges, in order, from a longest-common-subsequence alignment of the words.
pub fn changes(a: &[&str], b: &[&str]) -> Vec<(std::ops::Range<usize>, std::ops::Range<usize>)> {
    let mut table = vec![vec![0usize; b.len() + 1]; a.len() + 1];
    for i in (0..a.len()).rev() {
        for j in (0..b.len()).rev() {
            table[i][j] = if a[i] == b[j] { table[i + 1][j + 1] + 1 } else { table[i + 1][j].max(table[i][j + 1]) };
        }
    }
    let mut result = Vec::new();
    let (mut i, mut j, mut start_i, mut start_j) = (0, 0, 0, 0);
    while i < a.len() || j < b.len() {
        if i < a.len() && j < b.len() && a[i] == b[j] {
            if start_i < i || start_j < j { result.push((start_i..i, start_j..j)); }
            i += 1; j += 1; start_i = i; start_j = j;
        } else if j < b.len() && (i == a.len() || table[i][j + 1] >= table[i + 1][j]) { j += 1; } else { i += 1; }
    }
    if start_i < i || start_j < j { result.push((start_i..i, start_j..j)); }
    result
}

/// The typed words as written: "Node.js" and "Claude Code" keep their joins; anything else is joined by a space.
fn written(text: &str, words: &[Token]) -> String {
    let (Some(first), Some(last)) = (words.first(), words.last()) else { return String::new() };
    let plain = words.windows(2).all(|pair| matches!(&text[pair[0].end..pair[1].start], " " | "." | "-" | "_"));
    if plain { text[first.start..last.end].to_owned() } else { words.iter().map(|t| t.text).collect::<Vec<_>>().join(" ") }
}

/// Emails, links, paths and domain names, judged on the space-separated chunk around the words.
fn looks_like_address(text: &str, words: &[Token]) -> bool {
    let (Some(first), Some(last)) = (words.first(), words.last()) else { return false };
    let start = text[..first.start].rfind(char::is_whitespace).map(|i| i + text[i..].chars().next().map_or(1, char::len_utf8)).unwrap_or(0);
    let end = text[last.end..].find(char::is_whitespace).map(|i| last.end + i).unwrap_or(text.len());
    let chunk = text[start..end].to_lowercase();
    if ["@", "://", "www.", "/", "\\"].iter().any(|s| chunk.contains(s)) { return true; }
    let trimmed = chunk.trim_matches(|c: char| ".,;:!?)\"'’”".contains(c));
    [".com", ".net", ".org", ".io", ".dev", ".app", ".co", ".ai", ".tr", ".edu", ".gov"].iter().any(|s| trimmed.ends_with(s))
}

fn sentence_start(text: &str, tokens: &[Token], index: usize, starts_sentence: bool) -> bool {
    if index == 0 { return starts_sentence; }
    text[tokens[index - 1].end..tokens[index].start].chars().any(|c| ".!?:\n\r".contains(c))
}

/// The suggestions still waiting for an answer, for five minutes each, at most sixteen.
#[derive(Default)]
pub struct Suggestions {
    pending: HashMap<String, CorrectionCandidate>,
}

impl Suggestions {
    const KEPT: Duration = Duration::from_secs(300);

    /// Records a correction to learn. `None` when it is no word, the same as what was heard, or already waiting.
    pub fn propose(&mut self, heard_word: &str, correct_word: &str, now: SystemTime) -> Option<CorrectionCandidate> {
        self.prune(now);
        if heard_word == correct_word || !(1..=64).contains(&heard_word.chars().count()) || !(1..=64).contains(&correct_word.chars().count())
            || !correct_word.chars().any(char::is_alphabetic) { return None; }
        let same = |a: &str, b: &str| a.to_lowercase() == b.to_lowercase();
        if self.pending.values().any(|c| same(&c.heard_word, heard_word) && same(&c.correct_word, correct_word)) { return None; }
        let value = CorrectionCandidate {
            id: uuid::Uuid::new_v4().to_string().to_uppercase(), heard_word: heard_word.into(), correct_word: correct_word.into(), created_at: now,
        };
        self.pending.insert(value.id.clone(), value.clone());
        if self.pending.len() > 16 {
            if let Some(oldest) = self.pending.values().min_by_key(|c| c.created_at).map(|c| c.id.clone()) { self.pending.remove(&oldest); }
        }
        Some(value)
    }

    pub fn candidate(&mut self, id: &str, now: SystemTime) -> Option<CorrectionCandidate> {
        self.prune(now);
        self.pending.get(id).cloned()
    }

    /// Newest first.
    pub fn candidates(&mut self, now: SystemTime) -> Vec<CorrectionCandidate> {
        self.prune(now);
        let mut list: Vec<_> = self.pending.values().cloned().collect();
        list.sort_by(|a, b| b.created_at.cmp(&a.created_at));
        list
    }

    pub fn consume(&mut self, id: &str) { self.pending.remove(id); }

    fn prune(&mut self, now: SystemTime) {
        self.pending.retain(|_, c| now.duration_since(c.created_at).map(|age| age <= Self::KEPT).unwrap_or(true));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ordinary(word: &str) -> bool {
        ["wall", "plane", "the", "build", "is", "ready", "i", "met", "receive", "say", "zen", "with"].contains(&word)
    }

    #[test]
    fn a_name_fix_is_found_and_a_rewrite_or_typo_is_not() {
        assert_eq!(corrections("the wall plane build is ready", "the Volplane build is ready", true, &ordinary),
                   vec![Pair { heard: "wall plane".into(), corrected: "Volplane".into() }]);
        assert!(corrections("I receive", "I recieve", true, &ordinary).is_empty());
        assert!(corrections("the build is ready", "nothing is like it was before today", true, &ordinary).is_empty());
        assert!(corrections("mail ege at example", "mail ege@example.com", true, &ordinary).is_empty());
    }

    #[test]
    fn an_observation_reports_the_settled_edit() {
        let start = Instant::now();
        let mut observation = CorrectionObservation::locate("wall plane", "Hi wall plane!", Some(13), start).unwrap();
        assert!(!observation.starts_sentence());
        assert_eq!(observation.update(Some("Hi Volplane!"), true, start + Duration::from_millis(200)), None);
        assert_eq!(observation.update(Some("Hi Volplane!"), true, start + Duration::from_secs(3)), Some("Volplane".into()));
        assert_eq!(observation.update(Some("Bye"), true, start + Duration::from_secs(4)), None);
        assert!(!observation.is_active());
    }

    #[test]
    fn suggestions_expire_and_skip_duplicates() {
        let mut suggestions = Suggestions::default();
        let now = SystemTime::now();
        let first = suggestions.propose("wall plane", "Volplane", now).unwrap();
        assert!(suggestions.propose("Wall Plane", "volplane", now).is_none());
        assert_eq!(suggestions.candidates(now).len(), 1);
        assert!(suggestions.candidate(&first.id, now + Duration::from_secs(301)).is_none());
    }
}
