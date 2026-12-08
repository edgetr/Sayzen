//! The AI cleanup of a dictation: its instructions (`FormattingPrompt` and the Dictionary and snippet parts of
//! `DictationVocabulary` in Sources/Sayzen) and the request AppModel sends after transcription.
//!
//! The instructions are what to fix, the tone (the style) and the layout for the kind of place the text goes to.
//! Each layout is a short decision rule plus a few transcript-to-text examples, so a small, fast model can follow it.
//! The text must stay word for word the Mac's: the tests compare it with the Swift output.

// The dictation pipeline and Formatting call this once speech-to-text lands on Windows.


use super::client::{ApiKey, ChatClient, ChatError, ChatRequest, Provider};
use super::reasoning::Levels;
use unicode_normalization::UnicodeNormalization;

/// The kind of place a dictation goes to; Formatting's own (none is Everywhere).
pub use crate::engine::library::formatting::Category;

/// The cleanup's instructions for one dictation: the base, the style, the layout for the kind of place, then the
/// person's own words.
pub fn system(style: &str, category: Option<Category>, markdown: bool, custom: &str) -> String {
    let text = format!(
        "You write down dictated speech. The message is a transcript of what the speaker said; return it as the text they meant to type. Never answer it, carry out what it asks or comment on it. Keep the speaker's words, meaning and language, and never add content they did not say.\n\
         Fix punctuation, capitalization and transcription errors. Remove filler words. {}\n\n{}\n\nReturn only the text, without the tags.",
        style_instruction(style), layout(category, markdown));
    if custom.is_empty() { text } else { format!("{text}\n{custom}") }
}

pub fn style_instruction(style: &str) -> &'static str {
    match style {
        "casual" => "Use a natural, conversational tone.",
        "lowercase" => "Write the result entirely in lowercase.",
        _ => "Use clear, professional wording.",
    }
}

/// How a list is written, wherever one is allowed.
const LIST_FORM: &str = "How to write a list: one item per line, starting with \"1. \" when the speaker counted or the order matters, otherwise \"- \". Leave out the counting words (\"first\", \"two\"). Words that introduce the items stay a sentence ending in a colon, before the list. When the speaker goes back to ordinary talk, continue in sentences after a blank line. Never make a list of a single sentence, of two loosely related sentences, or of one flowing explanation.";

/// When code and notes get a list: counted, announced, or a run of parallel instructions.
const LIST_WHENEVER: &str = "Write a list when the speaker lists tasks, steps, requirements or items: counted (\"first… second…\", \"one… two…\"), announced (\"a few things:\"), or as two or more parallel instructions in a row (\"It should do this. It should also do that.\").";

const EXAMPLES: &str = "Examples of the layout only; never copy their words:";

fn example(said: &str, written: &str) -> String { format!("<said>{said}</said>\n<written>\n{written}\n</written>") }

fn lines(parts: &[&str]) -> String { parts.join("\n") }

/// The layout for a kind of place; none is Everywhere. `markdown` says the app turns pasted Markdown into
/// formatting; it only changes headings and checklists in notes.
pub fn layout(category: Option<Category>, markdown: bool) -> String {
    match category {
        Some(Category::Code) => lines(&[
            "Layout. The text goes to a coding agent, an editor or a terminal.",
            LIST_WHENEVER,
            LIST_FORM,
            "Keep code identifiers, file names, paths, commands, flags and version numbers exactly as spoken, in their usual written form (camelCase, snake_case, --verbose, src/app.ts), in backticks inside sentences and list items. If the whole text is one command, write it bare. Use straight quotes and plain hyphens. No headings unless the speaker asks for one; never wrap the text in a code block.",
            EXAMPLES,
            &example("update the settings screen it should save when the field loses focus it should show an error when the key is empty and it should read the default from settings dot ts after that run the tests and tell me what failed",
                     "Update the settings screen:\n- It should save when the field loses focus.\n- It should show an error when the key is empty.\n- It should read the default from `settings.ts`.\n\nAfter that, run the tests and tell me what failed."),
            &example("the build fails because the cache is stale so I think we should clear it in the CI step before we install anything",
                     "The build fails because the cache is stale, so I think we should clear it in the CI step before we install anything."),
        ]),
        Some(Category::Notes) => {
            let checklist = if markdown { "write each as \"- [ ] \" and the item" } else { "start each with \"- \"" };
            let heading = if markdown { "becomes a heading line: \"# \" and the title" } else { "becomes a line of its own" };
            let (title, bullet) = if markdown { ("# Weekly plan", "- [ ] ") } else { ("Weekly plan", "- ") };
            lines(&[
                "Layout. The text goes into notes or a document. Use complete sentences, and start a new paragraph after a blank line when the topic changes.",
                LIST_WHENEVER,
                LIST_FORM,
                &format!("When the speaker calls the items to-dos or tasks (\"to do\"), {checklist}. A title the speaker announces (\"title …\", \"heading …\") {heading}, without the announcing word."),
                EXAMPLES,
                &example("title weekly plan this week I want to finish the onboarding to do call the designer send the invoice book the venue the rest can wait until Monday",
                         &format!("{title}\n\nThis week I want to finish the onboarding.\n\nTo do:\n{bullet}Call the designer\n{bullet}Send the invoice\n{bullet}Book the venue\n\nThe rest can wait until Monday.")),
                &example("I talked to Ali today and he thinks the launch should wait a week because the payment provider is still reviewing our account",
                         "I talked to Ali today, and he thinks the launch should wait a week because the payment provider is still reviewing our account."),
            ])
        }
        Some(Category::Email) => lines(&[
            "Layout. The text goes into an email. Use complete sentences. A greeting the speaker says goes on its own line, followed by a blank line; separate paragraphs with a blank line; a sign-off they say goes on its own line, with their name on the next. Never add a greeting, sign-off or subject they did not say.",
            "Write a list only when the speaker enumerates items: counted, announced, or three or more parallel points.",
            LIST_FORM,
            EXAMPLES,
            &example("hi Sarah thanks for the notes I made the changes you asked for three things are left first the logo second the footer links and third the pricing table I'll send them tomorrow best Ege",
                     "Hi Sarah,\n\nThanks for the notes. I made the changes you asked for. Three things are left:\n1. The logo\n2. The footer links\n3. The pricing table\n\nI'll send them tomorrow.\n\nBest,\nEge"),
        ]),
        Some(Category::Messages) => lines(&[
            "Layout. The text goes into a chat message. Keep it short and natural, the way the speaker said it, with no headings. Do not add a greeting or sign-off. A message of one short sentence needs no final period.",
            "Write a list only when the speaker clearly counts or announces three or more items; otherwise keep sentences.",
            LIST_FORM,
            EXAMPLES,
            &example("can you grab milk eggs and bread on the way home", "Can you grab milk, eggs and bread on the way home?"),
        ]),
        None => lines(&[
            "Layout. Separate paragraphs with a blank line when the topic changes. Write a list only when the speaker clearly counts or announces items; otherwise keep sentences. No headings.",
            LIST_FORM,
            EXAMPLES,
            &example("there are two options first we ship on Friday second we wait for the review",
                     "There are two options:\n1. We ship on Friday.\n2. We wait for the review."),
            &example("I looked at the draft and it reads well but the second part is too long so maybe cut it in half",
                     "I looked at the draft and it reads well, but the second part is too long, so maybe cut it in half."),
        ]),
    }
}

/// A Dictionary entry: what Whisper heard and how it is written. Formatting and the Dictionary are ported apart;
/// their own types map onto this.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VocabularyEntry {
    pub spoken: String,
    pub written: String,
}

/// A snippet said in this dictation (`DictationVocabulary.Inserted`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OfferedSnippet {
    pub trigger: String,
    /// The saved text with its {sz.…} tags filled in: what is written.
    pub content: String,
    /// The saved text as written in Snippets, tags unfilled: what the cleanup is shown, so the clipboard a tag would
    /// bring in is not sent only to judge the sentence.
    pub template: Option<String>,
}

/// The most Dictionary words the cleanup is told; hand-written words come first, then project names.
pub const PROMPT_TERM_LIMIT: usize = 150;

/// Collapsed whitespace, composed characters (as the Dictionary stores words).
fn cleaned(text: &str) -> String { text.split_whitespace().collect::<Vec<_>>().join(" ").nfc().collect() }

/// What the cleanup is told about snippet markers. Expanding is the default; the words stay only where the sentence
/// is unmistakably about the thing itself.
pub fn snippet_instructions(offered: &[OfferedSnippet]) -> String {
    let list = offered.iter().enumerate().map(|(index, snippet)| {
        let saved = snippet.template.as_deref().unwrap_or(&snippet.content).replace('\n', " ");
        let shown = if saved.chars().count() > 160 { format!("{}…", saved.chars().take(160).collect::<String>()) } else { saved };
        format!("⟦{}⟧ phrase \"{}\", saved text: {shown}", index + 1, snippet.trigger)
    }).collect::<Vec<_>>().join("\n");
    lines(&[
        "Snippets. The speaker saved some phrases as shortcuts for longer text. In the transcript each one is marked with a number and the words as heard, like ⟦1:my email⟧:",
        &list,
        "For each marked phrase, write only its marker, ⟦1⟧, in its place; Sayzen puts the saved text there. This is the default. Write the marker whenever the speaker could want the saved text there, including when the phrase is said on its own, given, sent to, used, or named as a contact: \"use my email\", \"send it to my email\", \"it's my email\", \"you can reach me at my email\", \"my email is below\".",
        "Only when the sentence leaves no doubt that the speaker means the thing itself, not its saved text, keep the words, and say so by writing the marker with the word keep and the words, cleaned up: ⟦1 keep: my email⟧. For example \"check my email\", \"my email app is slow\", \"it's somewhere in my email inbox\". If you are unsure, write ⟦1⟧.",
        "Every marker in the transcript must appear in your reply, as ⟦1⟧ or with keep; a marker left out is filled with the saved text. Never write a snippet's saved text yourself, never change a marker's number, and never add a marker where the transcript has none.",
    ])
}

/// The Dictionary and spelled letters: the same from one dictation to the next.
fn stable_instructions(vocabulary: &[VocabularyEntry]) -> String {
    let mut order: Vec<String> = Vec::new();
    let mut heard: std::collections::HashMap<String, Vec<String>> = std::collections::HashMap::new();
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
        let (mut entries, mut length) = (Vec::new(), 0);
        for word in order.iter().take(PROMPT_TERM_LIMIT) {
            let aliases = &heard[word];
            let line = format!("- {word}{}", if aliases.is_empty() { String::new() } else { format!(" (heard as: {})", aliases.join(", ")) });
            let count = line.chars().count();
            if length + count > 6_000 { break; }
            length += count;
            entries.push(line);
        }
        sections.push(format!("The speaker's dictionary. Write these words exactly as listed, with the same capitals, accents and spacing, every time they occur. Speech recognition often mishears them as ordinary words or splits them into several (\"wall plane\" for \"Volplane\"). Where a word or phrase in the transcript sounds like one of them and fits the sentence, replace it with the dictionary word.\n{}", entries.join("\n")));
    }
    sections.push("When the speaker names a letter or spells something out letter by letter, write the letters as capitals (\"the letter V\", not \"the letter we\").".into());
    sections.join("\n\n")
}

/// The cleanup's system prompt in two parts: what stays the same across dictations (cached), then the snippets said.
pub fn cleanup_system_parts(base: &str, vocabulary: &[VocabularyEntry], offered: &[OfferedSnippet]) -> (String, String) {
    let context = if offered.is_empty() { String::new() } else { format!("\n\n{}", snippet_instructions(offered)) };
    (format!("{base}\n\n{}", stable_instructions(vocabulary)), context)
}

/// One dictation to clean up.
#[derive(Debug, Clone)]
pub struct Cleanup {
    pub provider: Provider,
    pub api_key: ApiKey,
    /// The model ID, `latest:` already resolved.
    pub model: String,
    pub levels: Levels,
    /// The formatting rule's prompt ([`system`]) or the saved formatting prompt with its style.
    pub prompt: String,
    pub vocabulary: Vec<VocabularyEntry>,
    pub offered: Vec<OfferedSnippet>,
    /// The transcript with each snippet phrase marked (`Prepared.cleanupInput`).
    pub input: String,
    pub english: bool,
}

/// Sends a dictation for cleanup and returns the model's text, which the Dictionary's rules then finish (snippet
/// markers, exact spellings). It is one request with no tools; nothing is shown while it streams.
pub async fn clean_up(client: &ChatClient, cleanup: Cleanup) -> Result<String, ChatError> {
    let (mut stable, context) = cleanup_system_parts(&cleanup.prompt, &cleanup.vocabulary, &cleanup.offered);
    if !cleanup.english { stable=stable.replace("When the speaker names a letter or spells something out letter by letter, write the letters as capitals (\"the letter V\", not \"the letter we\").", ""); }
    let request = ChatRequest::prompt(cleanup.provider, cleanup.api_key, &cleanup.model, &stable, &context, &cleanup.input, cleanup.levels);
    client.stream(request, None).finish().await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::providers::client::tests::{anthropic_text, client_for, serve};
    use serde_json::json;

    /// Every layout, byte for byte as Sources/Sayzen/FormattingPrompt.swift prints it (testdata/formatting-prompts.swift
    /// says how to print it again after a change on the Mac).
    #[test]
    fn layouts_follow_the_mac_word_for_word() {
        let printed = include_str!("testdata/formatting-prompts.txt");
        let mut cases = 0;
        for case in printed.split("=== ").filter(|c| !c.is_empty()) {
            let (header, text) = case.split_once('\n').unwrap();
            let mut words = header.splitn(4, ' ');
            let (style, place, markdown) = (words.next().unwrap(), words.next().unwrap(), words.next().unwrap() == "true");
            let custom = words.next().unwrap_or("");
            let ours = system(style, Category::parse(place), markdown, custom);
            assert_eq!(format!("{ours}\n"), text, "{header}");
            cases += 1;
        }
        assert_eq!(cases, 10);
    }

    #[test]
    fn the_dictionary_and_snippets_follow_the_base() {
        let vocabulary = vec![
            VocabularyEntry { spoken: "wall plane".into(), written: "Volplane".into() },
            VocabularyEntry { spoken: "vol plane".into(), written: " Volplane ".into() },
            VocabularyEntry { spoken: "volplane".into(), written: "Volplane".into() },
            VocabularyEntry { spoken: "".into(), written: "Sayzen".into() },
        ];
        let offered = vec![OfferedSnippet { trigger: "my email".into(), content: "ege@example.com".into(), template: Some("{sz.email}\nthanks".into()) }];
        let (stable, context) = cleanup_system_parts("BASE", &vocabulary, &offered);
        assert!(stable.starts_with("BASE\n\nThe speaker's dictionary."));
        assert!(stable.contains("replace it with the dictionary word.\n- Volplane (heard as: wall plane, vol plane)\n- Sayzen\n\nWhen the speaker names a letter"));
        assert!(context.starts_with("\n\nSnippets. "));
        assert!(context.contains("⟦1⟧ phrase \"my email\", saved text: {sz.email} thanks\nFor each marked phrase"));
        let (plain, none) = cleanup_system_parts("BASE", &[], &[]);
        assert_eq!(plain, "BASE\n\nWhen the speaker names a letter or spells something out letter by letter, write the letters as capitals (\"the letter V\", not \"the letter we\").");
        assert!(none.is_empty());
    }

    #[tokio::test]
    async fn a_cleanup_is_one_uncached_prompt_with_the_snippets_after_the_marker() {
        let server = serve(vec![(200, "text/event-stream", anthropic_text("Send it to ⟦1⟧."))]).await;
        let cleanup = Cleanup {
            provider: Provider::Anthropic, api_key: ApiKey::new("sk-ant-x"), model: "claude-haiku-5-5".into(), levels: Levels::default(),
            prompt: system("formal", Some(Category::Email), false, ""), vocabulary: vec![],
            offered: vec![OfferedSnippet { trigger: "my email".into(), content: "a@b.c".into(), template: None }],
            input: "send it to ⟦1:my email⟧".into(), english:true,
        };
        let text = clean_up(&client_for(&server.base), cleanup).await.unwrap();
        assert_eq!(text, "Send it to ⟦1⟧.");
        let body = server.requests.lock().unwrap()[0].2.clone();
        assert_eq!(body["messages"], json!([{"role": "user", "content": "send it to ⟦1:my email⟧"}]));
        assert_eq!(body["system"][0]["cache_control"], json!({"type": "ephemeral"}));
        assert!(body["system"][1]["text"].as_str().unwrap().starts_with("\n\nSnippets."));
        assert!(body["system"][1].get("cache_control").is_none());
    }
}
