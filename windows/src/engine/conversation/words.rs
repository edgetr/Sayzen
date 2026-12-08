//! The words a conversation listens for, as the Mac reads them: `StopPhrase` and `AssistantConversation`'s spoken
//! stop, noise and cleanup (AssistantConversation.swift), `WakePhrase` (WakeWord.swift), and `SpeechOutput.plain`
//! (SpeechOutput.swift).

use crate::engine::recording::words::spoken_enter;
use regex::Regex;
use serde_json::Value;
use std::sync::LazyLock;
use unicode_normalization::UnicodeNormalization;

/// Unicode's punctuation (general category P), which Swift's `CharacterSet.punctuationCharacters` is: ASCII's
/// punctuation without its symbols ($ + < = > ^ ` | ~), and the marks a transcript has (quotes, dashes, ellipsis…).
pub fn punctuation(c: char) -> bool {
    matches!(c, '!' | '"' | '#' | '%' | '&' | '\'' | '(' | ')' | '*' | ',' | '-' | '.' | '/' | ':' | ';' | '?' | '@' | '[' | '\\' | ']' | '_' | '{' | '}'
        | '¡' | '§' | '«' | '¶' | '·' | '»' | '¿' | '\u{2010}'..='\u{2027}' | '\u{2030}'..='\u{205E}' | '、' | '。' | '「' | '」')
        && !matches!(c, '\u{2028}' | '\u{2029}' | '\u{202A}'..='\u{202F}' | '\u{2044}' | '\u{2052}')
}

fn trim_punctuation_and_space(text: &str) -> &str { text.trim_matches(|c: char| c.is_whitespace() || punctuation(c)) }

/// A spoken "stop" on its own ("Stop.", "stop listening"): listening stops at once and it is never sent.
pub fn is_spoken_stop(text: &str) -> bool {
    let bare = trim_punctuation_and_space(&text.to_lowercase()).to_owned();
    ["stop", "stop listening"].contains(&bare.as_str())
}

/// `AssistantConversation.cleaned`: a final spoken "enter" is a command, not words.
pub fn cleaned(text: &str) -> String { spoken_enter::stripping(text.trim(), false).trim().to_owned() }

/// `AssistantConversation.isNoise`: what Whisper writes for a cough or a breath ("Thank you.", "you"), dropped when the
/// sound was short.
pub fn is_noise(text: &str, seconds: f64) -> bool {
    const PHANTOMS: [&str; 8] = ["you", "thank you", "thanks for watching", "bye", "okay", "hmm", "uh", "um"];
    let lower = text.to_lowercase();
    let bare = lower.trim_matches(|c: char| punctuation(c) || c == ' ' || c == '\t');
    bare.is_empty() || (PHANTOMS.contains(&bare) && seconds < 1.2)
}

/// `StopPhrase`: saying you're done, matched on its own with politeness around it ("okay, that's all, thanks!"), so
/// "that's all I need for the email" is still a request. Anything less clear-cut is the model's call.
pub mod stop_phrase {
    use super::punctuation;

    pub const PHRASES: [&str; 15] = [
        "stop listening", "you can stop listening", "stop listening to me", "you can stop listening to me", "that's all", "that is all", "that's it",
        "that's all for now", "that's it for now", "that's enough", "that'll be all", "we're done", "i'm done", "we're good", "all done",
    ];
    /// Words around the phrase that don't change it.
    pub const FILLERS: [&str; 14] = ["ok", "okay", "alright", "so", "yeah", "yes", "well", "thanks", "thank", "you", "sayzen", "for", "now", "please"];

    pub fn matches(text: &str) -> bool {
        let lower = text.to_lowercase().replace('’', "'");
        let spaced: String = lower.chars().map(|c| if punctuation(c) && c != '\'' { ' ' } else { c }).collect();
        let mut words: Vec<&str> = spaced.split_whitespace().collect();
        if words.len() > 10 { return false; }
        let phrase = |words: &[&str]| PHRASES.contains(&words.join(" ").as_str());
        while words.first().is_some_and(|w| FILLERS.contains(w)) && !phrase(&words) { words.remove(0); }
        while words.last().is_some_and(|w| FILLERS.contains(w)) && !phrase(&words) { words.pop(); }
        phrase(&words)
    }
}

/// `WakePhrase`: "Hey Sayzen" at the start of what was said. Whisper hears the name in several ways ("Hey, Saizen",
/// "hey say zen", "Hey Sason"), so the name is matched by sound, not spelling.
pub mod wake_phrase {
    use super::*;

    pub const GREETINGS: [&str; 7] = ["hey", "hi", "hay", "ok", "okay", "hei", "hej"];
    /// Real words that sound close to the name: "Hey, season…" isn't a call.
    pub const LOOKALIKES: [&str; 15] = ["season", "seasons", "saying", "sayings", "seizing", "sizing", "sizes", "raisin", "mason", "jason", "nissan", "sasin", "sessions", "session", "seasonal"];

    /// What follows the phrase, or `None` when it isn't there.
    pub fn remainder(text: &str) -> Option<String> {
        let words: Vec<&str> = text.split_whitespace().collect();
        let bare: Vec<String> = words.iter().map(|w| fold(&w.to_lowercase()).chars().filter(|c| c.is_alphabetic()).collect()).collect();
        let greeting = bare.iter().take(3).position(|w| GREETINGS.contains(&w.as_str()))?;
        let after = greeting + 1;
        for length in [1, 2] {
            if after + length > bare.len() { continue; }
            let name = bare[after..after + length].concat();
            if !sounds(&name) { continue; }
            let rest = words[after + length..].join(" ");
            return Some(trim_punctuation_and_space(&rest).to_owned());
        }
        None
    }

    /// Diacritics removed, as `folding(options: .diacriticInsensitive)`.
    fn fold(word: &str) -> String { word.nfd().filter(|c| !unicode_normalization::char::is_combining_mark(*c)).collect() }

    /// Whether a word sounds like "Sayzen": s or z, a vowel sound, z or s, an e-ish ending.
    pub fn sounds(word: &str) -> bool {
        if LOOKALIKES.contains(&word) { return false; }
        let mut spoken = word.to_owned();
        for (from, to) in [("ai", "ay"), ("ei", "ay"), ("ey", "ay"), ("a", "ay"), ("ayy", "ay"), ("ss", "s"), ("z", "s"), ("on", "en"), ("in", "en"), ("an", "en"), ("yn", "en")] {
            spoken = spoken.replace(from, to);
        }
        spoken = spoken.replace("ayy", "ay");
        distance(&spoken, "saysen") <= 2 && spoken.starts_with('s') && spoken.chars().count() >= 4
    }

    pub fn distance(a: &str, b: &str) -> usize {
        let (a, b): (Vec<char>, Vec<char>) = (a.chars().collect(), b.chars().collect());
        if a.is_empty() { return b.len(); }
        let mut previous: Vec<usize> = (0..=b.len()).collect();
        for (i, x) in a.iter().enumerate() {
            let mut current = vec![i + 1];
            for (j, y) in b.iter().enumerate() {
                current.push((previous[j + 1] + 1).min(current[j] + 1).min(previous[j] + usize::from(x != y)));
            }
            previous = current;
        }
        previous[b.len()]
    }
}

/// `AssistantConversation.action`: one line of what a turn did, for the model's next turn ("Done in this turn").
pub fn action(name: &str, arguments: &Value, result: &str) -> String {
    let mut parts = vec![name.replace("mcp__sayzen__", "").replace("mcp__system__", "").replace("mcp__web__", "")];
    if let Some(op) = arguments["op"].as_str() { parts.push(op.to_owned()); }
    if let Some(title) = arguments["title"].as_str() { parts.push(format!("\"{}\"", title.chars().take(80).collect::<String>())); }
    if let Some(project) = arguments["project"].as_str() { parts.push(format!("in {project}")); }
    if let Some(task) = serde_json::from_str::<Value>(result).ok().and_then(|v| v["taskId"].as_str().map(str::to_owned)) { parts.push(format!("task {task}")); }
    if result.starts_with("Error") { parts.push("(failed)".into()); }
    parts.join(" ")
}

static LIST_MARK: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^\s*(#+|[-*•]|\d+[.)])\s+").unwrap());
static LINK: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\[([^\]]+)\]\([^)]+\)").unwrap());
static ADDRESS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"https?://\S+").unwrap());
static EMPHASIS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\*\*|__|`|~~").unwrap());
static SPACES: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\s{2,}").unwrap());

/// `SpeechOutput.plain`: words to say. No Markdown marks, links read by their text, code read as it is, and each line
/// ends as a sentence, so a list is read with a pause between its items.
pub fn plain(text: &str) -> String {
    text.split(['\n', '\r', '\u{0B}', '\u{0C}', '\u{85}', '\u{2028}', '\u{2029}'])
        .map(|line| {
            let value = LIST_MARK.replace(line, "");
            let value = LINK.replace_all(&value, "$1");
            let value = ADDRESS.replace_all(&value, "");
            let value = EMPHASIS.replace_all(&value, "");
            SPACES.replace_all(&value, " ").trim_matches(|c: char| c == ' ' || c == '\t').to_owned()
        })
        .filter(|line| !line.is_empty())
        .map(|line| if line.ends_with(['.', '!', '?', ':', ';']) { line } else { line + "." })
        .collect::<Vec<_>>()
        .join(" ")
}
