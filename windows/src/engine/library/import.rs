//! Importing a Wispr Flow profile's dictionary and snippets, as on the Mac (Sources/Sayzen/LocalMigration.swift and
//! `importWisprFlow` in AppBackend.swift). Wispr Flow for Windows keeps the same `flow.sqlite` under `%APPDATA%`; the
//! platform reads its rows read-only (`Platform::read_wispr_flow`).

use super::dictionary::{self, mutate_term};
use super::snippets::{mutate_snippet, snippets_value};
use super::{cleaned, normalized, transact};
use crate::engine::error::{CommandError, CommandResult};
use crate::engine::Engine;
use serde_json::{json, Value};
use std::collections::HashSet;
use std::sync::Arc;

/// The rows of Wispr Flow's `Dictionary` table: (phrase, replacement). A row whose text wasn't text is `(None, None)`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct WisprFlowRows {
    /// `isSnippet = 0 AND isDeleted = 0 AND phrase != 'undefined undefined'`
    pub dictionary: Vec<(Option<String>, Option<String>)>,
    /// `isSnippet = 1 AND isDeleted = 0 AND replacement IS NOT NULL AND replacement != ''`
    pub snippets: Vec<(Option<String>, Option<String>)>,
}

/// The queries the platform runs, the Mac's own.
pub const SCHEMA_QUERY: &str = "SELECT phrase, replacement, isSnippet, isDeleted FROM Dictionary LIMIT 0";
pub const DICTIONARY_QUERY: &str = "SELECT phrase, replacement FROM Dictionary WHERE isSnippet = 0 AND isDeleted = 0 AND phrase != 'undefined undefined'";
pub const SNIPPETS_QUERY: &str = "SELECT phrase, replacement FROM Dictionary WHERE isSnippet = 1 AND isDeleted = 0 AND replacement IS NOT NULL AND replacement != ''";

pub fn migration_error(message: &str, code: &'static str, retryable: bool) -> CommandError {
    CommandError { message: message.into(), kind: "migration", code, retryable }
}

struct Preview {
    dictionary: Vec<(String, Option<String>)>,
    snippets: Vec<(String, String)>,
    warnings: Vec<String>,
}

impl Preview {
    fn payload(&self) -> Value {
        json!({
            "dictionary": self.dictionary.iter().map(|(phrase, replacement)| json!({"phrase": phrase, "replacement": replacement})).collect::<Vec<_>>(),
            "snippets": self.snippets.iter().map(|(trigger, content)| json!({"trigger": trigger, "content": content})).collect::<Vec<_>>(),
            "warnings": self.warnings,
        })
    }
}

fn preview_of(rows: WisprFlowRows) -> Preview {
    let mut preview = Preview { dictionary: vec![], snippets: vec![], warnings: vec![] };
    for (phrase, replacement) in rows.dictionary {
        match phrase { Some(phrase) => preview.dictionary.push((phrase, replacement)), None => preview.warnings.push("An invalid dictionary row was skipped.".into()) }
    }
    for row in rows.snippets {
        match row { (Some(trigger), Some(content)) => preview.snippets.push((trigger, content)), _ => preview.warnings.push("An invalid snippet row was skipped.".into()) }
    }
    preview
}

/// The profile's rows, read off the async threads. `None` when there is no profile.
async fn read(engine: &Arc<Engine>) -> Result<Option<Preview>, CommandError> {
    let platform = engine.platform.clone();
    let rows = tokio::task::spawn_blocking(move || platform.read_wispr_flow()).await
        .map_err(|_| migration_error("Wispr Flow's local profile could not be read. The source was not changed.", "source_unreadable", false))??;
    Ok(rows.map(preview_of))
}

async fn preview(engine: &Arc<Engine>) -> Result<Preview, CommandError> {
    read(engine).await?.ok_or_else(|| migration_error("Wispr Flow's local flow.sqlite profile was not found.", "source_missing", false))
}

fn strings(args: &Value, key: &str) -> Option<HashSet<String>> {
    let list = args.get(key)?.as_array()?;
    list.iter().map(|v| v.as_str().map(str::to_owned)).collect()
}

async fn import(engine: &Arc<Engine>, args: &Value) -> CommandResult {
    let (Some(selected_dictionary), Some(selected_snippets)) = (strings(args, "dictionaryPhrases"), strings(args, "snippetTriggers")) else {
        return Err(CommandError::invalid("Choose the dictionary entries and snippets to import."));
    };
    let (mut dictionary_imported, mut snippets_imported, mut dictionary_skipped, mut snippets_skipped, mut dictionary_full) = (0, 0, 0, 0, 0);
    let mut warnings: Vec<String> = Vec::new();
    if !selected_dictionary.is_empty() || !selected_snippets.is_empty() {
        let preview = preview(engine).await?;
        warnings = preview.warnings.clone();
        let found_dictionary: HashSet<&String> = preview.dictionary.iter().map(|(p, _)| p).collect();
        let found_snippets: HashSet<&String> = preview.snippets.iter().map(|(t, _)| t).collect();
        let missing_dictionary = selected_dictionary.iter().filter(|p| !found_dictionary.contains(p)).count();
        let missing_snippets = selected_snippets.iter().filter(|t| !found_snippets.contains(t)).count();
        dictionary_skipped += missing_dictionary;
        snippets_skipped += missing_snippets;
        if missing_dictionary > 0 || missing_snippets > 0 { warnings.push("Some selected items are no longer present in the Wispr Flow profile.".into()); }
        transact(engine, |store| {
            let (mut terms, healthy) = dictionary::load(store);
            if !healthy { return Err(CommandError::storage("Saved UI data could not be read. The existing file was preserved.", "corrupt_state")); }
            let mut snippets = super::snippets::snippets_from(store)?;
            for (phrase, replacement) in preview.dictionary.iter().filter(|(p, _)| selected_dictionary.contains(p)) {
                let replacement = replacement.as_deref().map(cleaned).unwrap_or_default();
                let args = if replacement.is_empty() { json!({"word": phrase, "misspellings": []}) } else { json!({"word": replacement, "misspellings": [phrase]}) };
                match mutate_term(&mut terms, false, &args) {
                    Ok(result) if result["outcome"] == "unchanged" => dictionary_skipped += 1,
                    Ok(_) => dictionary_imported += 1,
                    Err(error) if error.code == "dictionary_full" => dictionary_full += 1,
                    Err(error) => { dictionary_skipped += 1; warnings.push(format!("A selected dictionary entry could not be imported: {}", error.message)); }
                }
            }
            for (trigger, content) in preview.snippets.iter().filter(|(t, _)| selected_snippets.contains(t)) {
                if snippets.iter().any(|s| normalized(&s.trigger) == normalized(trigger)) { snippets_skipped += 1; continue; }
                match mutate_snippet(&mut snippets, false, &json!({"trigger": trigger, "content": content})) {
                    Ok(()) => snippets_imported += 1,
                    Err(error) => { snippets_skipped += 1; warnings.push(format!("A selected snippet could not be imported: {}", error.message)); }
                }
            }
            let terms_value = Value::Array(terms.into_iter().map(Value::Object).collect());
            Ok(((), vec![("dictionary", terms_value), ("snippets", snippets_value(&snippets))]))
        })?;
    }
    Ok(json!({"dictionary_imported": dictionary_imported, "snippets_imported": snippets_imported, "dictionary_skipped": dictionary_skipped,
              "dictionary_skipped_full": dictionary_full, "snippets_skipped": snippets_skipped, "warnings": warnings}))
}

pub async fn invoke(engine: &Arc<Engine>, command: &str, args: &Value) -> Option<CommandResult> {
    Some(match command {
        "check_wisprflow_available" => read(engine).await.map(|found| match found {
            Some(preview) => json!({"available": true, "dictionary_count": preview.dictionary.len(), "snippets_count": preview.snippets.len()}),
            None => json!({"available": false, "dictionary_count": 0, "snippets_count": 0}),
        }),
        "get_wisprflow_preview" => preview(engine).await.map(|p| p.payload()),
        "import_wisprflow" => import(engine, args).await,
        _ => return None,
    })
}
