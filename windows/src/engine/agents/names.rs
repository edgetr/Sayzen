//! Speech recognition sometimes writes the agents' names as other words: "Codex" as "codecs" or "code x", "Claude
//! Code" as "cloud code". Commands route a task by the name said, so these are corrected, but only where an agent's
//! name belongs: after "ask", "tell", "have" or "let", after "send it to", or as the first word followed by a comma.
//! Elsewhere "codecs" and "cloud" stay. A misheard Codex only ever becomes Codex and a misheard Claude only Claude
//! (`AgentNameCorrection.swift`).

use std::ops::Range;
use std::sync::OnceLock;

struct Variant { words: Vec<&'static str>, name: &'static str, strict: bool }

fn variants() -> &'static [Variant] {
    static VARIANTS: OnceLock<Vec<Variant>> = OnceLock::new();
    VARIANTS.get_or_init(|| {
        let codex: [&[&str]; 13] = [&["codecs"], &["codec"], &["codex"], &["codexs"], &["jodex"], &["godex"], &["codecx"], &["code", "x"],
            &["code", "ex"], &["code-x"], &["code-ex"], &["co", "dex"], &["co-dex"]];
        let claude_code: [&[&str]; 7] = [&["cloud", "code"], &["clod", "code"], &["claud", "code"], &["clawed", "code"], &["claude", "cod"],
            &["clode", "code"], &["cloth", "code"]];
        let claude: [&[&str]; 5] = [&["cloud"], &["clod"], &["claud"], &["clawed"], &["clode"]];
        // Longest first, so "cloud code" wins over "cloud".
        claude_code.iter().map(|w| Variant { words: w.to_vec(), name: "Claude Code", strict: false })
            .chain(codex.iter().map(|w| Variant { words: w.to_vec(), name: "Codex", strict: ["codec", "codecs"].contains(&w.concat().as_str()) }))
            .chain(claude.iter().map(|w| Variant { words: w.to_vec(), name: "Claude", strict: true }))
            .collect()
    })
}

const ADDRESSING: [&str; 5] = ["ask", "tell", "have", "let", "hey"];
const HANDING: [&str; 11] = ["send", "sent", "hand", "handed", "give", "pass", "delegate", "forward", "assign", "over", "off"];

/// A word, lowercased, with a possessive "'s" kept apart as its ending.
struct Word { range: Range<usize>, stem: String, ending: String }

pub fn correct(text: &str) -> String {
    let words = tokenize(text);
    if words.is_empty() { return text.to_owned(); }
    let mut replacements: Vec<(Range<usize>, String)> = Vec::new();
    let mut index = 0;
    while index < words.len() {
        let Some((variant, count)) = matched(index, &words, text) else { index += 1; continue };
        let last = &words[index + count - 1];
        if is_agent_slot(index, count, &words, text, variant.strict) {
            // "Ask codex's to fix it" is a mishearing; a possessive elsewhere stays.
            let possessive = !last.ending.is_empty();
            let followed_by_to = words.get(index + count).is_some_and(|w| w.stem == "to");
            let ending = if possessive && followed_by_to { String::new() } else { normalized_ending(&last.ending) };
            replacements.push((words[index].range.start..last.range.end, format!("{}{ending}", variant.name)));
        }
        index += count;
    }
    let mut result = text.to_owned();
    for (range, replacement) in replacements.into_iter().rev() { result.replace_range(range, &replacement); }
    result
}

fn matched<'a>(index: usize, words: &[Word], text: &str) -> Option<(&'a Variant, usize)> {
    for variant in variants() {
        let count = variant.words.len();
        if index + count > words.len() { continue; }
        let candidate = &words[index..index + count];
        if !candidate.iter().zip(&variant.words).all(|(w, v)| w.stem == *v) { continue; }
        // Only the last word may carry an ending, and the words are separated by spaces alone.
        if !candidate[..count - 1].iter().all(|w| w.ending.is_empty()) { continue; }
        if candidate.windows(2).all(|pair| text[pair[0].range.end..pair[1].range.start].chars().all(|c| c == ' ')) { return Some((variant, count)); }
    }
    None
}

fn is_agent_slot(start: usize, count: usize, words: &[Word], text: &str, strict: bool) -> bool {
    let last = &words[start + count - 1];
    let next = words.get(start + count);
    let previous = start.checked_sub(1).map(|p| words[p].stem.as_str());
    let followed_by_comma = text[last.range.end..].starts_with(',');
    let followed_by_to = next.is_some_and(|n| n.stem == "to" && text[last.range.end..n.range.start].chars().all(|c| c == ' '));
    if strict && !(followed_by_to || followed_by_comma || next.is_none()) { return false; }
    if previous.is_some_and(|p| ADDRESSING.contains(&p)) { return true; }
    if previous == Some("to") && words[start.saturating_sub(5)..start - 1].iter().any(|w| HANDING.contains(&w.stem.as_str())) { return true; }
    // "Codecs, fix the tests": the name opening the request, said to the agent.
    start == 0 && followed_by_comma
}

fn tokenize(text: &str) -> Vec<Word> {
    let mut words = Vec::new();
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    let mut index = 0;
    while index < chars.len() {
        if !chars[index].1.is_alphanumeric() { index += 1; continue; }
        let mut end = index;
        while end < chars.len() && (chars[end].1.is_alphanumeric() || "'’-".contains(chars[end].1)) { end += 1; }
        // A trailing apostrophe or hyphen is punctuation.
        while end > index && "'’-".contains(chars[end - 1].1) { end -= 1; }
        let range = chars[index].0..chars.get(end).map(|c| c.0).unwrap_or(text.len());
        words.push(word(text, range));
        index = end;
    }
    words
}

fn word(text: &str, range: Range<usize>) -> Word {
    let raw = &text[range.clone()];
    if let Some(apostrophe) = raw.find(['\'', '’']) {
        if raw[apostrophe..].chars().skip(1).collect::<String>().to_lowercase() == "s" {
            return Word { range, stem: raw[..apostrophe].to_lowercase(), ending: raw[apostrophe..].to_owned() };
        }
    }
    Word { range, stem: raw.to_lowercase(), ending: String::new() }
}

/// A kept possessive is written with a straight apostrophe: "Codex's".
fn normalized_ending(ending: &str) -> String {
    match ending.strip_prefix('’') { Some(rest) => format!("'{rest}"), None => ending.to_owned() }
}

#[cfg(test)]
mod tests {
    use super::correct;

    #[test]
    fn names_are_corrected_only_where_an_agent_is_meant() {
        assert_eq!(correct("ask codecs to fix the tests"), "ask Codex to fix the tests");
        assert_eq!(correct("tell cloud code to update the docs"), "tell Claude Code to update the docs");
        assert_eq!(correct("send this over to code x"), "send this over to Codex");
        assert_eq!(correct("Codecs, fix the build"), "Codex, fix the build");
        assert_eq!(correct("ask clode code to fix it"), "ask Claude Code to fix it");
        assert_eq!(correct("have co dex check it"), "have Codex check it");
        assert_eq!(correct("tell codex’s reviewer"), "tell Codex's reviewer");
        assert_eq!(correct("ask codex's to fix it"), "ask Codex to fix it");
        assert_eq!(correct("the video codecs are broken"), "the video codecs are broken");
        assert_eq!(correct("upload it to the cloud"), "upload it to the cloud");
        assert_eq!(correct("ask Claude to review"), "ask Claude to review");
    }
}
