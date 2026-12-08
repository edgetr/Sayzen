//! How the Dictionary and Snippets shape a dictation, before and after the AI cleanup, as on the Mac
//! (Sources/Sayzen/DictationVocabulary.swift and `TextRules` in Storage.swift).
//!
//! Snippets expand wherever their phrase is said. With an AI cleanup, the cleanup reads the transcript with each
//! phrase marked (`⟦1:my email⟧`) and writes the marker back (`⟦1⟧`) where the saved text goes, or keeps the words
//! (`⟦1 keep: my email⟧`) only where the sentence is about the thing itself. Dictionary words are put right locally
//! (exact spellings, split or joined words, close sound-alikes) and spelled letters become capitals, never inside
//! snippet text.

use chrono::{DateTime, FixedOffset, Local, Offset};
use fancy_regex::{NoExpand, Regex as Fancy, RegexBuilder};
use regex::Regex;
use std::collections::{HashMap, HashSet};
use unicode_normalization::char::is_combining_mark;
use unicode_normalization::UnicodeNormalization;

/// A word Whisper may hear (`spoken`) and how it is written.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct VocabularyEntry {
    pub spoken: String,
    pub written: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Snippet {
    pub id: String,
    pub trigger: String,
    pub content: String,
}

/// A snippet said in this dictation.
#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct Inserted {
    pub trigger: String,
    /// The saved text with its {sz.…} tags filled in: what is written.
    pub content: String,
    /// The saved text as written in Snippets, tags unfilled: what the cleanup is shown, so the clipboard a tag would
    /// bring in is not sent only to judge the sentence.
    pub template: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct Prepared {
    /// Every phrase expanded: the result when no AI cleanup runs.
    pub text: String,
    pub inserted: Vec<Inserted>,
    /// The whole dictation was one snippet's phrase: the text is the snippet, and needs no cleanup.
    pub is_whole_snippet: bool,
    /// What the AI cleanup reads: the transcript with each snippet phrase marked, numbered as in `offered`.
    pub cleanup_input: String,
    pub offered: Vec<Inserted>,
    pub skip_spelled_letters: bool,
}

/// The values snippet tags are filled with: `{sz.clipboard}`, `{sz.datetime}` and `{sz.timezone}`.
#[derive(Clone, Debug)]
pub struct DynamicContext {
    pub clipboard: String,
    pub date: DateTime<FixedOffset>,
}

impl Default for DynamicContext {
    fn default() -> Self { Self::new(String::new()) }
}

impl DynamicContext {
    pub fn new(clipboard: String) -> Self {
        let now = Local::now();
        Self { clipboard, date: now.with_timezone(&now.offset().fix()) }
    }

    fn timezone_offset(&self) -> String {
        let seconds = self.date.offset().local_minus_utc();
        let absolute = seconds.abs();
        format!("{}{:02}:{:02}", if seconds < 0 { "-" } else { "+" }, absolute / 3_600, absolute / 60 % 60)
    }

    /// The Mac writes the date as its medium date and short time ("Oct 31, 2026 at 3:04 PM").
    pub fn expand(&self, content: &str) -> String {
        content.replace("{sz.clipboard}", &self.clipboard)
            .replace("{sz.datetime}", &self.date.format("%b %-d, %Y at %-I:%M %p").to_string())
            .replace("{sz.timezone}", &self.timezone_offset())
    }
}

fn fancy(pattern: &str, case_insensitive: bool) -> Option<Fancy> {
    RegexBuilder::new(pattern).case_insensitive(case_insensitive).build().ok()
}

fn fancy_ranges(regex: &Fancy, text: &str) -> Vec<(usize, usize)> {
    regex.find_iter(text).flatten().map(|m| (m.start(), m.end())).collect()
}

fn escape(text: &str) -> String { fancy_regex::escape(text).into_owned() }

/// Collapsed whitespace and composed characters, as Dictionary words are stored.
fn cleaned(text: &str) -> String { text.split_whitespace().collect::<Vec<_>>().join(" ").nfc().collect() }

fn trim_spaces(text: &str) -> &str {
    text.trim_matches(|c: char| c.is_whitespace() && !matches!(c, '\n' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}' | '\u{b}' | '\u{c}'))
}

/// The letters-and-digits words of a phrase, lowercased: what two spellings of the same phrase share.
pub fn words(text: &str) -> Vec<String> {
    let lowered = text.nfc().collect::<String>().to_lowercase().replace('ı', "i").replace("i\u{307}", "i");
    lowered.split(|c: char| !(c.is_alphabetic() || c.is_numeric())).filter(|w| !w.is_empty()).map(str::to_owned).collect()
}

/// Expands every snippet whose phrase is said, alone or inside a sentence, ignoring capitals, punctuation, a hyphen
/// ("e-mail") and dotted and dotless i. Longer phrases win over shorter ones they contain.
pub fn expand_snippets(text: &str, snippets: &[Snippet], context: &DynamicContext) -> Prepared {
    let usable: Vec<&Snippet> = snippets.iter().filter(|s| !words(&s.trigger).is_empty()).collect();
    let trimmed = text.trim();
    let said = words(trimmed);
    if !said.is_empty() {
        if let Some(whole) = usable.iter().find(|s| words(&s.trigger) == said) {
            let content = context.expand(&whole.content);
            return Prepared {
                text: content.clone(),
                inserted: vec![Inserted { trigger: whole.trigger.clone(), content: content.clone(), template: Some(whole.content.clone()) }],
                is_whole_snippet: true,
                cleanup_input: content,
                offered: vec![],
                skip_spelled_letters: false,
            };
        }
    }
    let mut ordered = usable.clone();
    ordered.sort_by_key(|s| std::cmp::Reverse(words(&s.trigger).concat().chars().count()));
    let mut found: Vec<((usize, usize), &Snippet)> = Vec::new();
    for snippet in ordered {
        let Some(regex) = trigger_expression(&snippet.trigger) else { continue };
        for range in fancy_ranges(&regex, trimmed) {
            if !found.iter().any(|((start, end), _)| *start < range.1 && range.0 < *end) { found.push((range, snippet)); }
        }
    }
    if found.is_empty() { return Prepared { text: trimmed.to_owned(), cleanup_input: trimmed.to_owned(), ..Default::default() }; }
    // Numbered in reading order, one number per snippet however often it is said.
    found.sort_by_key(|((start, _), _)| *start);
    let mut offered: Vec<Inserted> = Vec::new();
    let mut numbers: HashMap<&str, usize> = HashMap::new();
    for (_, snippet) in &found {
        if numbers.contains_key(snippet.id.as_str()) { continue; }
        offered.push(Inserted { trigger: snippet.trigger.clone(), content: context.expand(&snippet.content), template: Some(snippet.content.clone()) });
        numbers.insert(&snippet.id, offered.len());
    }
    // Replaced from the end, so the earlier ranges still hold in both texts.
    let (mut result, mut marked) = (trimmed.to_owned(), trimmed.to_owned());
    let mut inserted: Vec<Inserted> = Vec::new();
    for ((start, end), snippet) in found.iter().rev() {
        let number = numbers[snippet.id.as_str()];
        let item = &offered[number - 1];
        result.replace_range(start..end, &item.content);
        marked.replace_range(start..end, &marker(number, &trimmed[*start..*end]));
        if !inserted.iter().any(|i| i.content == item.content) { inserted.insert(0, item.clone()); }
    }
    Prepared { text: result, inserted, is_whole_snippet: false, cleanup_input: marked, offered, skip_spelled_letters: false }
}

/// The phrase as a pattern: its words in order, with spaces or dashes (or nothing) between them, and an optional dash
/// inside a word.
pub fn trigger_expression(trigger: &str) -> Option<Fancy> {
    let parts = words(trigger);
    if parts.is_empty() { return None; }
    let body = parts.iter().map(|word| {
        word.chars().map(|c| if "iıİI".contains(c) { "[iıİI]".to_owned() } else { escape(&c.to_string()) })
            .collect::<Vec<_>>().join(r"\p{Pd}?")
    }).collect::<Vec<_>>().join(r"[\s\p{Pd}]*");
    fancy(&format!(r"(?<![\p{{L}}\p{{M}}\p{{N}}]){body}(?![\p{{L}}\p{{M}}\p{{N}}])"), true)
}

/// How a snippet phrase is marked for the cleanup: its number and the words as heard.
pub fn marker(number: usize, spoken: &str) -> String {
    format!("⟦{number}:{}⟧", spoken.replace(['⟦', '⟧'], ""))
}

/// Rebuilds `text` marker by marker: `transform_words` maps the text between markers, `transform_marker` each marker
/// (its number, the phrase it carried, and whether the cleanup asked to keep the words).
pub fn map_markers(text: &str, transform_words: &mut dyn FnMut(&str) -> String,
                   transform_marker: &mut dyn FnMut(usize, Option<&str>, bool) -> String) -> String {
    let expression = Regex::new(r"(?i)⟦\s*(\d{1,3})\s*(keep)?\s*(?::([^⟧]*))?⟧").expect("valid marker pattern");
    let mut result = String::new();
    let mut last = 0;
    for captures in expression.captures_iter(text) {
        let whole = captures.get(0).expect("match");
        result += &transform_words(&text[last..whole.start()]);
        let number = captures[1].parse::<usize>().unwrap_or(0);
        let phrase = captures.get(3).map(|m| trim_spaces(m.as_str()));
        result += &transform_marker(number, phrase, captures.get(2).is_some());
        last = whole.end();
    }
    result + &transform_words(&text[last..])
}

/// The cleaned text with each marker replaced by its snippet's saved text, exactly. `transform` (the local Dictionary
/// pass) runs only on the words around them. A marker with an unknown number, or one the cleanup asked to keep, keeps
/// the words it carried. A snippet whose marker the reply lost altogether expands wherever its phrase still stands.
pub fn fill_markers(text: &str, offered: &[Inserted], transform: &dyn Fn(&str) -> String) -> String {
    let contents: Vec<String> = offered.iter().map(|i| i.content.clone()).collect();
    let mut seen = HashSet::new();
    let mut result = map_markers(text, &mut |part| outside(&contents, part, transform), &mut |number, phrase, keep| {
        seen.insert(number);
        if number == 0 || number > offered.len() || keep { return phrase.map(transform).unwrap_or_default(); }
        offered[number - 1].content.clone()
    });
    for (index, snippet) in offered.iter().enumerate() {
        if seen.contains(&(index + 1)) { continue; }
        let Some(regex) = trigger_expression(&snippet.trigger) else { continue };
        result = outside(&contents, &result, &|part: &str| regex.replace_all(part, NoExpand(&snippet.content)).into_owned());
    }
    result
}

/// Applies `transform` to the text around the snippet text, which stays exactly as inserted.
pub fn outside(protected: &[String], text: &str, transform: &dyn Fn(&str) -> String) -> String {
    let mut keep: Vec<&String> = protected.iter().filter(|p| !p.is_empty()).collect();
    keep.sort_by_key(|p| std::cmp::Reverse(p.chars().count()));
    let mut first: Option<(&String, usize)> = None;
    for content in &keep {
        if let Some(start) = text.find(content.as_str()) {
            if first.is_none_or(|(_, best)| start < best) { first = Some((content, start)); }
        }
    }
    let Some((content, start)) = first else { return transform(text) };
    let owned: Vec<String> = keep.into_iter().cloned().collect();
    transform(&text[..start]) + content + &outside(&owned, &text[start + content.len()..], transform)
}

/// The words the local pass may write: the Dictionary's own words, and project names whose spelling no ordinary word
/// has (the others get no spoken form, so "Glide" never rewrites "glide").
pub fn local_terms(vocabulary: &[VocabularyEntry]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut terms = Vec::new();
    for entry in vocabulary.iter().filter(|e| !e.spoken.is_empty() && !e.written.is_empty()) {
        let written = cleaned(&entry.written);
        if !written.is_empty() && seen.insert(written.to_lowercase()) { terms.push(written); }
    }
    terms
}

/// Writes Dictionary words exactly as they are spelled: the stated spellings, any capitals, a word split or joined
/// differently, and, for a long enough single word, a close sound-alike.
pub fn apply_dictionary(text: &str, vocabulary: &[VocabularyEntry]) -> String {
    let mut result = text.to_owned();
    for entry in vocabulary.iter().filter(|e| !e.spoken.is_empty()) {
        let pattern = format!(r"(?<![\p{{L}}\p{{N}}_]){}(?![\p{{L}}\p{{N}}_])", escape(&entry.spoken));
        let Some(regex) = fancy(&pattern, true) else { continue };
        result = regex.replace_all(&result, NoExpand(&entry.written)).into_owned();
    }
    sound_alike::correct(&result, &local_terms(vocabulary))
}

/// The most Dictionary words the cleanup is told; hand-written words come first, then project names.
#[cfg(test)]
pub const PROMPT_TERM_LIMIT: usize = 150;

/// What the cleanup is told about snippet markers. Expanding is the default; the words stay only where the sentence is
/// unmistakably about the thing itself.
#[cfg(test)]
pub fn snippet_instructions(offered: &[Inserted]) -> String {
    let list: Vec<String> = offered.iter().enumerate().map(|(index, snippet)| {
        let saved = snippet.template.as_ref().unwrap_or(&snippet.content).replace('\n', " ");
        let shown = if saved.chars().count() > 160 { saved.chars().take(160).collect::<String>() + "…" } else { saved };
        format!("⟦{}⟧ phrase \"{}\", saved text: {shown}", index + 1, snippet.trigger)
    }).collect();
    format!("Snippets. The speaker saved some phrases as shortcuts for longer text. In the transcript each one is marked with a number and the words as heard, like ⟦1:my email⟧:\n\
{}\n\
For each marked phrase, write only its marker, ⟦1⟧, in its place; Sayzen puts the saved text there. This is the default. Write the marker whenever the speaker could want the saved text there, including when the phrase is said on its own, given, sent to, used, or named as a contact: \"use my email\", \"send it to my email\", \"it's my email\", \"you can reach me at my email\", \"my email is below\".\n\
Only when the sentence leaves no doubt that the speaker means the thing itself, not its saved text, keep the words, and say so by writing the marker with the word keep and the words, cleaned up: ⟦1 keep: my email⟧. For example \"check my email\", \"my email app is slow\", \"it's somewhere in my email inbox\". If you are unsure, write ⟦1⟧.\n\
Every marker in the transcript must appear in your reply, as ⟦1⟧ or with keep; a marker left out is filled with the saved text. Never write a snippet's saved text yourself, never change a marker's number, and never add a marker where the transcript has none.",
        list.join("\n"))
}

/// What the cleanup is told about the Dictionary, spelled letters and the snippets said.
#[cfg(test)]
pub fn cleanup_instructions(vocabulary: &[VocabularyEntry], offered: &[Inserted]) -> String {
    stable_instructions(vocabulary) + &snippet_context(offered)
}

/// The snippets said, which change with every dictation; empty when none was said.
#[cfg(test)]
pub fn snippet_context(offered: &[Inserted]) -> String {
    if offered.is_empty() { String::new() } else { format!("\n\n{}", snippet_instructions(offered)) }
}

/// The Dictionary and spelled letters: the same from one dictation to the next.
#[cfg(test)]
fn stable_instructions(vocabulary: &[VocabularyEntry]) -> String {
    let mut order: Vec<String> = Vec::new();
    let mut heard: HashMap<String, Vec<String>> = HashMap::new();
    for entry in vocabulary {
        let written = cleaned(&entry.written);
        if written.is_empty() { continue; }
        if !heard.contains_key(&written) { heard.insert(written.clone(), vec![]); order.push(written.clone()); }
        let spoken = cleaned(&entry.spoken);
        let list = heard.get_mut(&written).expect("inserted above");
        if !spoken.is_empty() && spoken.to_lowercase() != written.to_lowercase() && !list.contains(&spoken) { list.push(spoken); }
    }
    let mut sections = Vec::new();
    if !order.is_empty() {
        let (mut lines, mut length) = (Vec::new(), 0);
        for word in order.iter().take(PROMPT_TERM_LIMIT) {
            let alternatives = &heard[word];
            let line = format!("- {word}{}", if alternatives.is_empty() { String::new() } else { format!(" (heard as: {})", alternatives.join(", ")) });
            let count = line.chars().count();
            if length + count > 6_000 { break; }
            lines.push(line);
            length += count;
        }
        sections.push(format!("The speaker's dictionary. Write these words exactly as listed, with the same capitals, accents and spacing, every time they occur. Speech recognition often mishears them as ordinary words or splits them into several (\"wall plane\" for \"Volplane\"). Where a word or phrase in the transcript sounds like one of them and fits the sentence, replace it with the dictionary word.\n{}", lines.join("\n")));
    }
    sections.push("When the speaker names a letter or spells something out letter by letter, write the letters as capitals (\"the letter V\", not \"the letter we\").".to_owned());
    sections.join("\n\n")
}

/// The cleanup's system prompt: the formatting instructions, then the Dictionary and the snippets said.
#[cfg(test)]
pub fn cleanup_system(base: &str, vocabulary: &[VocabularyEntry], offered: &[Inserted]) -> String {
    let (stable, context) = cleanup_system_parts(base, vocabulary, offered);
    stable + &context
}

/// The same prompt in two parts: what stays the same across dictations (cached), then the snippets said.
#[cfg(test)]
pub fn cleanup_system_parts(base: &str, vocabulary: &[VocabularyEntry], offered: &[Inserted]) -> (String, String) {
    (format!("{base}\n\n{}", stable_instructions(vocabulary)), snippet_context(offered))
}

/// Whisper's text before and after the AI cleanup (`TextRules` on the Mac).
pub mod text_rules {
    use super::*;

    pub fn apply_raw_style(text: &str, style: &str) -> String {
        if style == "lowercase" { text.to_lowercase() } else { text.to_owned() }
    }

    #[cfg(test)]
    pub fn apply(text: &str, vocabulary: &[VocabularyEntry], snippets: &[Snippet], context: &DynamicContext) -> String {
        prepare(text, vocabulary, snippets, context).text
    }

    /// Snippets expanded wherever their phrase is said, then, around the inserted text, Dictionary words and spelled
    /// letters put right. `cleanup_input` is the same text with the snippet phrases marked instead.
    #[cfg(test)]
    pub fn prepare(text: &str, vocabulary: &[VocabularyEntry], snippets: &[Snippet], context: &DynamicContext) -> Prepared {
        prepare_language(text,vocabulary,snippets,context,true)
    }

    pub fn english(setting: &str, detected: Option<&str>) -> bool { setting == "en" || (setting == "auto" && detected == Some("en")) }

    pub fn prepare_language(text: &str, vocabulary: &[VocabularyEntry], snippets: &[Snippet], context: &DynamicContext, english: bool) -> Prepared {
        let mut prepared = expand_snippets(text, snippets, context);
        prepared.skip_spelled_letters = !english;
        if prepared.is_whole_snippet { return prepared; }
        let contents: Vec<String> = prepared.inserted.iter().map(|i| i.content.clone()).collect();
        let local = |part: &str| local(part, vocabulary, english);
        prepared.text = outside(&contents, &prepared.text, &local);
        prepared.cleanup_input = map_markers(&prepared.cleanup_input, &mut |part| local(part),
                                             &mut |number, phrase, _| marker(number, phrase.unwrap_or("")));
        prepared
    }

    /// The cleaned text after the AI cleanup: each snippet marker becomes its saved text, exactly, and the
    /// Dictionary's spellings are applied again around it.
    pub fn finish(text: &str, prepared: &Prepared, vocabulary: &[VocabularyEntry]) -> String {
        fill_markers(text.trim(), &prepared.offered, &|part: &str| local(part, vocabulary, !prepared.skip_spelled_letters))
    }

    fn local(text: &str, vocabulary: &[VocabularyEntry], english: bool) -> String {
        let text=apply_dictionary(text,vocabulary);
        if english { spelled_letters::apply(&text) } else { text }
    }
}

/// Matches a Dictionary word against what Whisper wrote for it. A sound-alike must have the same consonant skeleton,
/// be close in spelling, and be one or two words for a single long word: "wall plane" becomes "Volplane", while
/// "the planes" stays as it is.
pub mod sound_alike {
    use super::*;

    struct Term { written: String, letters: String, key: String, single_word: bool }
    struct Word { start: usize, end: usize, stem_end: usize }

    pub fn correct(text: &str, raw_terms: &[String]) -> String {
        let terms: Vec<Term> = raw_terms.iter().filter_map(|written| {
            let letters = fold(written);
            (letters.chars().count() >= 3).then(|| Term {
                written: written.clone(), key: key(&letters), letters, single_word: !written.chars().any(char::is_whitespace),
            })
        }).collect();
        if terms.is_empty() { return text.to_owned(); }
        let words = tokens(text);
        if words.is_empty() { return text.to_owned(); }
        let (mut output, mut cursor, mut index) = (String::new(), 0, 0);
        while index < words.len() {
            let mut replaced = false;
            'search: for pass in 0..2 {
                for length in (1..=3.min(words.len() - index)).rev() {
                    let window = &words[index..index + length];
                    if !joinable(window, text) { continue; }
                    let candidate = &text[window[0].start..window[length - 1].stem_end];
                    let letters = fold(candidate);
                    let sound = if pass == 1 && length <= 2 { key(&letters) } else { String::new() };
                    if let Some(term) = terms.iter().find(|term| matches(term, &letters, &sound, length, pass)) {
                        if candidate == term.written { break 'search; }
                        output += &text[cursor..window[0].start];
                        output += &term.written;
                        cursor = window[length - 1].stem_end;
                        index += length;
                        replaced = true;
                        break 'search;
                    }
                }
            }
            if !replaced { index += 1; }
        }
        output + &text[cursor..]
    }

    /// Pass 0 is an exact match of the letters; pass 1 a sound-alike.
    fn matches(term: &Term, letters: &str, sound: &str, words: usize, pass: usize) -> bool {
        let term_count = term.letters.chars().count();
        if pass == 0 {
            // Joining words is only safe for a word long enough not to arise by chance ("a pp" is not "App").
            return letters == term.letters && (words == 1 || term_count >= 5);
        }
        let count = letters.chars().count();
        if !(term.single_word && words <= 2 && term_count >= 5 && term.key.chars().count() >= 4 && letters != term.letters
            && count.abs_diff(term_count) <= 3 && sound == term.key) { return false; }
        distance(letters, &term.letters) <= 2.max(term_count * 2 / 5)
    }

    /// Words with only spaces or a single hyphen between them can be one word said apart.
    fn joinable(window: &[Word], text: &str) -> bool {
        window.windows(2).all(|pair| {
            let (left, right) = (&pair[0], &pair[1]);
            // "Sayzen'in plane": a suffix ends the name.
            if left.stem_end != left.end { return false; }
            let gap = &text[left.end..right.start];
            gap.chars().count() <= 3 && gap.chars().all(|c| c == ' ' || c == '-') && gap.matches('-').count() <= 1
        })
    }

    /// The words of `text`. A suffix after an apostrophe ("Volplane's") is not part of the name.
    fn tokens(text: &str) -> Vec<Word> {
        let regex = Regex::new(r"[\p{L}\p{M}\p{N}]+(?:['’][\p{L}\p{M}\p{N}]+)*").expect("valid token pattern");
        regex.find_iter(text).map(|m| {
            let stem_end = m.as_str().find(['\'', '’']).map(|offset| m.start() + offset).unwrap_or(m.end());
            Word { start: m.start(), end: m.end(), stem_end }
        }).collect()
    }

    /// Lowercase letters and digits only, accents and dotless i folded to their plain Latin form.
    pub fn fold(text: &str) -> String {
        let lowered = text.replace(['ı', 'İ'], "i").to_lowercase();
        lowered.nfd().filter(|c| !is_combining_mark(*c)).filter(|c| c.is_alphabetic() || c.is_numeric()).collect()
    }

    /// The consonant skeleton: sounds Whisper confuses share a letter, vowels count only at the start, and repeats
    /// collapse. "volplane" and "wallplane" are both FLPLN.
    pub fn key(letters: &str) -> String {
        let characters: Vec<char> = letters.chars().collect();
        let mut key: Vec<char> = Vec::new();
        for (index, &character) in characters.iter().enumerate() {
            let next = characters.get(index + 1).copied();
            let sound = match character {
                'a' | 'e' | 'i' | 'o' | 'u' | 'y' => (index == 0).then_some('A'),
                'p' => Some(if next == Some('h') { 'F' } else { 'P' }),
                'b' => Some('P'),
                'f' | 'v' | 'w' => Some('F'),
                'c' | 'k' | 'q' | 'g' => Some('K'),
                's' | 'z' | 'x' | 'j' => Some('S'),
                'd' | 't' => Some('T'),
                'm' | 'n' => Some('N'),
                'h' => None,
                other if other.is_alphabetic() || other.is_numeric() => other.to_uppercase().next(),
                _ => None,
            };
            if let Some(sound) = sound { if key.last() != Some(&sound) { key.push(sound); } }
        }
        key.into_iter().collect()
    }

    pub fn distance(a: &str, b: &str) -> usize {
        let (a, b): (Vec<char>, Vec<char>) = (a.chars().collect(), b.chars().collect());
        if a.is_empty() { return b.len(); }
        if b.is_empty() { return a.len(); }
        let mut previous: Vec<usize> = (0..=b.len()).collect();
        for i in 1..=a.len() {
            let mut current = vec![i; b.len() + 1];
            for j in 1..=b.len() {
                current[j] = (previous[j] + 1).min(current[j - 1] + 1).min(previous[j - 1] + usize::from(a[i - 1] != b[j - 1]));
            }
            previous = current;
        }
        previous[b.len()]
    }
}

/// Letters said on their own are written as capitals: "plan b" is "plan B", "v o l" is "V O L", and a letter named
/// after "the letter" is the capital even when Whisper heard a word: "the letter we" is "the letter V".
pub mod spelled_letters {
    use super::*;

    /// Words Whisper writes for a letter's name.
    const TABLE: &[(&str, &[&str])] = &[
        ("A", &["a", "ay"]), ("B", &["b", "bee", "be"]), ("C", &["c", "see", "sea", "cee"]), ("D", &["d", "dee"]), ("E", &["e"]),
        ("F", &["f", "ef", "eff"]), ("G", &["g", "gee"]), ("H", &["h", "aitch"]), ("I", &["i", "eye"]), ("J", &["j", "jay"]),
        ("K", &["k", "kay"]), ("L", &["l", "el", "ell"]), ("M", &["m", "em"]), ("N", &["n", "en"]), ("O", &["o", "oh"]),
        ("P", &["p", "pee", "pea"]), ("Q", &["q", "cue", "queue"]), ("R", &["r", "are", "ar"]), ("S", &["s", "ess", "es"]),
        ("T", &["t", "tee", "tea"]), ("U", &["u", "you"]), ("V", &["v", "vee", "we", "wee"]),
        ("W", &["w", "double you", "double u"]), ("X", &["x", "ex"]), ("Y", &["y", "why", "wye"]), ("Z", &["z", "zee", "zed"]),
    ];

    fn names() -> HashMap<&'static str, &'static str> {
        TABLE.iter().flat_map(|(letter, spoken)| spoken.iter().map(move |word| (*word, *letter))).collect()
    }

    fn alternatives() -> String {
        let mut keys: Vec<&str> = TABLE.iter().flat_map(|(_, spoken)| spoken.iter().copied()).collect();
        keys.sort_by(|a, b| b.chars().count().cmp(&a.chars().count()).then(a.cmp(b)));
        keys.iter().map(|k| escape(k)).collect::<Vec<_>>().join("|")
    }

    pub fn apply(text: &str) -> String { single(&sequences(&named(text))) }

    /// "the letter v" → "the letter V"; "the letter we." → "the letter V.". A word that sounds like a letter counts
    /// only where it can't be a word: after "the letter" at the end of a phrase ("the letter we sent" is left alone).
    fn named(text: &str) -> String {
        let names = names();
        let alternatives = alternatives();
        let rules = [
            r"(?<![\p{L}])(?:the|capital)\s+letter\s+(\p{L})(?![\p{L}\p{N}'’])".to_owned(),
            format!(r#"(?<![\p{{L}}])(?:the|capital)\s+letter\s+({alternatives})(?=\s*(?:[.,;:!?)"”]|$))"#),
        ];
        let mut result = text.to_owned();
        for pattern in rules {
            let Some(regex) = fancy(&pattern, true) else { continue };
            let found: Vec<(usize, usize)> = regex.captures_iter(&result).flatten()
                .filter_map(|c| c.get(1).map(|m| (m.start(), m.end()))).collect();
            for (start, end) in found.into_iter().rev() {
                let spoken = &result[start..end];
                let letter = names.get(spoken.to_lowercase().as_str())
                    .map(|l| l.to_string())
                    .or_else(|| (spoken.chars().count() == 1).then(|| spoken.to_uppercase()));
                if let Some(letter) = letter { result.replace_range(start..end, &letter); }
            }
        }
        result
    }

    /// Three or more single letters in a row ("v o l", "v-o-l-p"), or two joined by a hyphen ("v-o"), are spelling.
    fn sequences(text: &str) -> String {
        let letter = "[a-z]";
        let pattern = format!(r"(?<![\p{{L}}\p{{N}}'’]){letter}(?:(?:[ .]+|\s*-\s*){letter}){{2,}}(?![\p{{L}}\p{{N}}'’])|(?<![\p{{L}}\p{{N}}'’]){letter}-{letter}(?![\p{{L}}\p{{N}}'’-])");
        let Some(regex) = fancy(&pattern, true) else { return text.to_owned() };
        let mut result = text.to_owned();
        for (start, end) in fancy_ranges(&regex, text).into_iter().rev() {
            let upper = result[start..end].to_uppercase();
            result.replace_range(start..end, &upper);
        }
        result
    }

    /// A lone consonant letter ("plan b", "vitamin d") is a capital. Vowels are left alone: "a", "o" and "e" are words
    /// in English, and so is a unit after a number ("200 g").
    fn single(text: &str) -> String {
        let Some(regex) = fancy(r"(?<![\p{L}\p{N}'’.@/\\_-])([bcdfghjklmnpqrstvwxyz])(?![\p{L}\p{N}'’@/\\_-]|\.[\p{L}\p{N}])", false) else {
            return text.to_owned();
        };
        let mut result = text.to_owned();
        for (start, end) in fancy_ranges(&regex, text).into_iter().rev() {
            let before = trim_spaces(&result[..start]);
            if before.chars().last().is_some_and(char::is_numeric) { continue; }
            let upper = result[start..end].to_uppercase();
            result.replace_range(start..end, &upper);
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::text_rules::{finish, prepare};
    use super::*;

    fn snippet(trigger: &str, content: &str) -> Snippet {
        Snippet { id: uuid::Uuid::new_v4().to_string(), trigger: trigger.into(), content: content.into() }
    }
    fn entry(spoken: &str, written: &str) -> VocabularyEntry { VocabularyEntry { spoken: spoken.into(), written: written.into() } }

    #[test]
    fn snippets_expand_inside_sentences_and_mark_the_cleanup_input() {
        let snippets = [snippet("my email", "ege@example.com"), snippet("my work email", "ege@work.com")];
        let prepared = expand_snippets("Send it to my E-mail and my work email please", &snippets, &DynamicContext::default());
        assert_eq!(prepared.text, "Send it to ege@example.com and ege@work.com please");
        assert_eq!(prepared.cleanup_input, "Send it to ⟦1:my E-mail⟧ and ⟦2:my work email⟧ please");
        assert_eq!(prepared.offered.len(), 2);
        let whole = expand_snippets("My email.", &snippets, &DynamicContext::default());
        assert!(whole.is_whole_snippet);
        assert_eq!(whole.text, "ege@example.com");
    }

    #[test]
    fn markers_are_filled_kept_or_recovered() {
        let snippets = [snippet("my email", "ege@example.com")];
        let prepared = prepare("write to my email and check my email", &[], &snippets, &DynamicContext::default());
        assert_eq!(finish("Write to ⟦1⟧ and check ⟦1 keep: my email⟧.", &prepared, &[]), "Write to ege@example.com and check my email.");
        // A reply that lost the marker still expands where the phrase stands.
        assert_eq!(finish("Write to my email.", &prepared, &[]), "Write to ege@example.com.");
    }

    #[test]
    fn dictionary_words_are_written_as_spelled() {
        let vocabulary = [entry("Volplane", "Volplane"), entry("selin idin", "Selin Aydın"), entry("Sayzen", "Sayzen")];
        assert_eq!(apply_dictionary("i talked to selin idin about volplane", &vocabulary), "i talked to Selin Aydın about Volplane");
        assert_eq!(apply_dictionary("the wall plane build and say zen", &vocabulary), "the Volplane build and Sayzen");
        assert_eq!(apply_dictionary("the planes glide", &vocabulary), "the planes glide");
        assert_eq!(apply_dictionary("Volplane's docs", &vocabulary), "Volplane's docs");
    }

    #[test]
    fn spelled_letters_become_capitals() {
        assert_eq!(spelled_letters::apply("plan b and vitamin d but 200 g"), "plan B and vitamin D but 200 g");
        assert_eq!(spelled_letters::apply("spell it v o l"), "spell it V O L");
        assert_eq!(spelled_letters::apply("the letter we."), "the letter V.");
        assert_eq!(spelled_letters::apply("the letter be."), "the letter B.");
        assert_eq!(spelled_letters::apply("capital letter zed"), "capital letter Z");
        assert_eq!(spelled_letters::apply("the letter we sent"), "the letter we sent");
    }

    #[test]
    fn sound_keys_match_the_mac() {
        assert_eq!(sound_alike::key("volplane"), "FLPLN");
        assert_eq!(sound_alike::key("wallplane"), "FLPLN");
        assert_eq!(sound_alike::fold("Beşiktaş-İ"), "besiktasi");
    }

    #[test]
    fn dynamic_tags_fill_in() {
        let date = DateTime::parse_from_rfc3339("2026-10-31T15:04:00+03:00").unwrap();
        let context = DynamicContext { clipboard: "copied".into(), date };
        assert_eq!(context.expand("{sz.clipboard} {sz.datetime} {sz.timezone}"), "copied Oct 31, 2026 at 3:04 PM +03:00");
    }

    #[test]
    fn cleanup_instructions_list_the_dictionary() {
        let text = cleanup_instructions(&[entry("Volplane", "Volplane"), entry("wall plane", "Volplane")], &[]);
        assert!(text.contains("- Volplane (heard as: wall plane)"));
        assert!(text.ends_with("(\"the letter V\", not \"the letter we\")."));
    }
}

#[cfg(test)]
mod language_tests {
 use super::*;
 #[test] fn spelling_requires_known_english() {
  for (setting,detected,expected) in [("en",None,true),("auto",Some("en"),true),("auto",Some("es"),false),("auto",None,false)] {
   assert_eq!(text_rules::english(setting,detected),expected);
   let prepared=text_rules::prepare_language("Juan y María van al cine.",&[],&[],&DynamicContext::new(String::new()),expected);
   if !expected {assert_eq!(prepared.text,"Juan y María van al cine."); assert_eq!(text_rules::finish(&prepared.text,&prepared,&[]),prepared.text);}
  }
 }
}
