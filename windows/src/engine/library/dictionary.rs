//! The Dictionary as the Mac keeps it in `frontend-state.json` (AppBackend.swift: `mutateTerm`, project names and
//! learning from corrections): `{id, word, misspellings, source?}` terms, up to 100 written by hand, then up to 200
//! project names (`source: "projects"`) that don't count toward that limit.

use super::corrections::{self, CorrectionCandidate};
use super::projects::{self, Found};
use super::vocabulary::VocabularyEntry;
use super::{cleaned, new_id, normalized, transact, Library};
use crate::engine::error::{CommandError, CommandResult};
use crate::engine::settings::SettingsStore;
use crate::engine::Engine;
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::sync::Arc;
use std::time::{Instant, SystemTime};

pub const PROJECT_SOURCE: &str = "projects";
pub const HAND_WRITTEN_LIMIT: usize = 100;
pub const PROJECT_TERM_LIMIT: usize = 200;
pub const PROJECT_SCAN_INTERVAL: f64 = 86_400.0;

pub type Term = Map<String, Value>;

fn word(term: &Term) -> &str { term.get("word").and_then(Value::as_str).unwrap_or("") }
fn id(term: &Term) -> &str { term.get("id").and_then(Value::as_str).unwrap_or("") }
fn misspellings(term: &Term) -> Vec<String> {
    term.get("misspellings").and_then(Value::as_array).into_iter().flatten().filter_map(|v| v.as_str().map(str::to_owned)).collect()
}
pub fn is_project_term(term: &Term) -> bool { term.get("source").and_then(Value::as_str) == Some(PROJECT_SOURCE) }
fn keys(term: &Term) -> HashSet<String> {
    std::iter::once(normalized(word(term))).chain(misspellings(term).iter().map(|m| normalized(m))).collect()
}

fn valid_stored_term(value: &Value) -> Option<Term> {
    let term = value.as_object()?;
    let id = term.get("id")?.as_str().filter(|i| !i.is_empty())?;
    let word = term.get("word")?.as_str().filter(|w| !cleaned(w).is_empty())?;
    let aliases = term.get("misspellings")?.as_array()?;
    if !aliases.iter().all(Value::is_string) { return None; }
    let mut valid = json!({"id": id, "word": word, "misspellings": aliases});
    if is_project_term(term) { valid["source"] = PROJECT_SOURCE.into(); }
    valid.as_object().cloned()
}

/// The stored Dictionary, and whether every term in it was readable. A Dictionary with an unreadable term is never
/// saved over, as on the Mac.
pub fn load(store: &SettingsStore) -> (Vec<Term>, bool) {
    let Some(stored) = store.saved_value("dictionary").and_then(Value::as_array) else { return (vec![], true) };
    let terms: Vec<Term> = stored.iter().filter_map(valid_stored_term).collect();
    let healthy = terms.len() == stored.len();
    (terms, healthy)
}

fn loaded(store: &SettingsStore) -> Result<Vec<Term>, CommandError> {
    match load(store) {
        (terms, true) => Ok(terms),
        _ => Err(CommandError::storage("Saved UI data could not be read. The existing file was preserved.", "corrupt_state")),
    }
}

fn terms_value(terms: &[Term]) -> Value { Value::Array(terms.iter().cloned().map(Value::Object).collect()) }

/// The words Whisper is conditioned on and text rules rewrite, in priority order: every hand-written word with its
/// spellings, then project names. A project name is also rewritten after transcription only when its capitals can't
/// be an ordinary word's (FitLink); "Glide" only guides Whisper.
pub fn vocabulary_of(dictionary: &[Term]) -> Vec<VocabularyEntry> {
    let hand_written = dictionary.iter().filter(|t| !is_project_term(t)).flat_map(|term| {
        let written = word(term).to_owned();
        std::iter::once(written.clone()).chain(misspellings(term)).map(move |spoken| VocabularyEntry { spoken, written: written.clone() })
    });
    let projects = dictionary.iter().filter(|t| is_project_term(t) && !word(t).is_empty()).map(|term| {
        let written = word(term).to_owned();
        VocabularyEntry { spoken: if corrections::has_distinctive_capitals(&written) { written.clone() } else { String::new() }, written }
    });
    hand_written.chain(projects).collect()
}

pub fn vocabulary(engine: &Engine) -> Vec<VocabularyEntry> { vocabulary_of(&load(&engine.settings.lock().unwrap()).0) }

/// Adds a word, or edits one (`editing`), with the Mac's rules: misspellings merge and dedupe, a word or misspelling
/// can belong to one hand-written term only, and a project name the word overlaps gives way to it.
pub fn mutate_term(dictionary: &mut Vec<Term>, editing: bool, args: &Value) -> Result<Value, CommandError> {
    let raw_word = args.get("word").and_then(Value::as_str).ok_or_else(|| CommandError::invalid("Enter a word"))?;
    let (written, normalized_word) = (cleaned(raw_word), normalized(raw_word));
    if written.is_empty() { return Err(CommandError::invalid("Enter a word")); }
    let requested: Vec<String> = args.get("misspellings").and_then(Value::as_array)
        .filter(|list| list.iter().all(Value::is_string))
        .map(|list| list.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect())
        .ok_or_else(|| CommandError::invalid("Misspellings must be a list of words"))?;
    let wanted_id = args.get("id").and_then(Value::as_str).unwrap_or("");
    let index = dictionary.iter().position(|t| if editing { id(t) == wanted_id } else { normalized(word(t)) == normalized_word });
    if editing && index.is_none() { return Err(CommandError::coded("Dictionary term not found.", "missing")); }
    // Project names don't count toward the limit. A word written or edited by hand does.
    let hand_written = dictionary.iter().filter(|t| !is_project_term(t)).count();
    if index.is_none_or(|i| is_project_term(&dictionary[i])) && hand_written >= HAND_WRITTEN_LIMIT {
        return Err(CommandError::coded("The dictionary holds up to 100 terms. Delete one before adding another.", "dictionary_full"));
    }
    let prior = index.map(|i| dictionary[i].clone());
    let old_aliases = prior.as_ref().map(misspellings).unwrap_or_default();
    let candidates = if editing { requested } else { [old_aliases.clone(), requested].concat() };
    let (mut aliases, mut seen) = (Vec::<String>::new(), HashSet::new());
    for value in candidates {
        let key = normalized(&value);
        if !key.is_empty() && key != normalized_word && seen.insert(key) { aliases.push(cleaned(&value)); }
    }
    let proposed: HashSet<String> = std::iter::once(normalized_word.clone()).chain(aliases.iter().map(|a| normalized(a))).collect();
    for (offset, other) in dictionary.iter().enumerate() {
        if Some(offset) != index && !is_project_term(other) && !proposed.is_disjoint(&keys(other)) {
            return Err(CommandError::coded("That word or misspelling already belongs to another dictionary term.", "conflict"));
        }
    }
    let was_project = prior.as_ref().is_some_and(is_project_term);
    let stored_word = if editing || was_project { written.clone() } else { prior.as_ref().map(|p| word(p).to_owned()).unwrap_or(written.clone()) };
    let term_id = prior.as_ref().map(|p| id(p).to_owned()).unwrap_or_else(new_id);
    let term = json!({"id": term_id, "word": stored_word, "misspellings": aliases}).as_object().cloned().expect("object");
    let old_keys: HashSet<String> = old_aliases.iter().map(|a| normalized(a)).collect();
    let added = aliases.iter().filter(|a| !old_keys.contains(&normalized(a))).count();
    let unchanged = prior.as_ref().is_some_and(|p| word(p) == stored_word && old_aliases == aliases);
    match index {
        Some(i) => dictionary[i] = term.clone(),
        None => { let at = dictionary.iter().position(is_project_term).unwrap_or(dictionary.len()); dictionary.insert(at, term.clone()); }
    }
    // A project name the hand-written word overlaps gives way to it.
    dictionary.retain(|other| !(is_project_term(other) && id(other) != term_id && proposed.contains(&normalized(word(other)))));
    if was_project {
        // An edited project name is the person's own word now, kept with theirs, ahead of the project names.
        if let Some(position) = dictionary.iter().position(|t| id(t) == term_id) {
            let edited = dictionary.remove(position);
            let at = dictionary.iter().position(is_project_term).unwrap_or(dictionary.len());
            dictionary.insert(at, edited);
        }
    }
    let outcome = if prior.is_none() { "created" } else if unchanged && !was_project { "unchanged" } else { "updated" };
    Ok(json!({"term": term, "added": added, "outcome": outcome}))
}

/// A project name that is removed stays removed: later scans skip it.
fn dismissed_after(store: &SettingsStore, removed: &[Term]) -> Option<Value> {
    let names: Vec<String> = removed.iter().filter(|t| is_project_term(t)).map(|t| normalized(word(t))).collect();
    if names.is_empty() { return None; }
    let mut state = store.saved_value("projectTerms").and_then(Value::as_object).cloned().unwrap_or_default();
    let mut dismissed: Vec<String> = Vec::new();
    for name in dismissed_names(store).into_iter().chain(names) { if !dismissed.contains(&name) { dismissed.push(name); } }
    let start = dismissed.len().saturating_sub(1_000);
    let mut kept = dismissed.split_off(start);
    kept.sort();
    state.insert("dismissed".into(), json!(kept));
    Some(Value::Object(state))
}

fn dismissed_names(store: &SettingsStore) -> Vec<String> {
    store.saved_value("projectTerms").and_then(|s| s.get("dismissed")).and_then(Value::as_array).into_iter().flatten()
        .filter_map(|v| v.as_str().map(str::to_owned)).collect()
}

/// The Dictionary with its project names replaced by `found` (most recent first): hand-written terms stay first and
/// untouched, a name already written by hand or dismissed is skipped, and names that stay keep their ids.
pub fn merging_project_terms(dictionary: &[Term], found: &[Found], dismissed: &HashSet<String>, limit: usize) -> Vec<Term> {
    let hand_written: Vec<Term> = dictionary.iter().filter(|t| !is_project_term(t)).cloned().collect();
    let ids: std::collections::HashMap<String, String> = dictionary.iter().filter(|t| is_project_term(t))
        .map(|t| (normalized(word(t)), id(t).to_owned())).collect();
    let mut taken: HashSet<String> = hand_written.iter().flat_map(keys).collect();
    let mut projects: Vec<Term> = Vec::new();
    for item in found {
        if projects.len() >= limit { break; }
        let written = cleaned(&item.name);
        let key = normalized(&written);
        if key.is_empty() || dismissed.contains(&key) || !taken.insert(key.clone()) { continue; }
        let id = ids.get(&key).cloned().unwrap_or_else(new_id);
        projects.push(json!({"id": id, "word": written, "misspellings": [], "source": PROJECT_SOURCE}).as_object().cloned().expect("object"));
    }
    [hand_written, projects].concat()
}

fn project_names_enabled(engine: &Engine) -> bool {
    engine.settings().get("dictionary_from_projects").and_then(Value::as_bool).unwrap_or(true)
}

/// Whether the daily scan is due: on, onboarded, and not scanned by this version within the last day.
pub fn project_scan_due(engine: &Engine) -> bool {
    if !project_names_enabled(engine) { return false; }
    let store = engine.settings.lock().unwrap();
    if !store.completed_onboarding() { return false; }
    let state = store.saved_value("projectTerms");
    let version = state.and_then(|s| s.get("version")).and_then(Value::as_str);
    match (version, state.and_then(|s| s.get("lastScan")).and_then(Value::as_f64)) {
        (Some(v), Some(last)) if v == env!("CARGO_PKG_VERSION") => super::now_seconds() - last >= PROJECT_SCAN_INTERVAL,
        _ => true,
    }
}

impl Library {
    /// Scans, then folds the names into the Dictionary. A scan already running finishes first.
    pub async fn scan_projects(&self, engine: &Arc<Engine>) -> CommandResult {
        let _running = self.project_scan.lock().await;
        let finder = self.project_finder.lock().unwrap().clone();
        let found = tokio::task::spawn_blocking(move || match finder {
            Some(find) => find(),
            None => match projects::home_directory() {
                Some(home) => {
                    let known = projects::agent_projects(&home, std::env::var_os("CODEX_HOME").map(Into::into), None);
                    projects::Scanner::new(home, known).scan()
                }
                None => vec![],
            },
        }).await.unwrap_or_default();
        // The setting may have been turned off while the scan ran.
        if !project_names_enabled(engine) { return Ok(json!({"added": 0, "total": 0})); }
        let result = transact(engine, |store| {
            let dictionary = loaded(store)?;
            let before: HashSet<String> = dictionary.iter().filter(|t| is_project_term(t)).map(|t| normalized(word(t))).collect();
            let dismissed: HashSet<String> = dismissed_names(store).into_iter().collect();
            let merged = merging_project_terms(&dictionary, &found, &dismissed, PROJECT_TERM_LIMIT);
            let projects: Vec<&Term> = merged.iter().filter(|t| is_project_term(t)).collect();
            let added = projects.iter().filter(|t| !before.contains(&normalized(word(t)))).count();
            let total = projects.len();
            let mut state = store.saved_value("projectTerms").and_then(Value::as_object).cloned().unwrap_or_default();
            state.insert("lastScan".into(), json!(super::now_seconds()));
            state.insert("version".into(), env!("CARGO_PKG_VERSION").into());
            Ok((json!({"added": added, "total": total}), vec![("dictionary", terms_value(&merged)), ("projectTerms", Value::Object(state))]))
        })?;
        engine.platform.emit(None, "dictionary-updated", Value::Null);
        Ok(result)
    }

    /// Proposes every correction in an edit of pasted text: the UI Automation watcher's way in.
    pub fn learn_from_edit(&self, engine: &Engine, inserted: &str, edited: &str, starts_sentence: bool) -> bool {
        let platform = engine.platform.clone();
        let pairs = corrections::corrections(inserted, edited, starts_sentence, &move |w| platform.is_ordinary_word(w));
        for pair in &pairs {
            let candidate = self.suggestions.lock().unwrap().propose(&pair.heard, &pair.corrected, SystemTime::now());
            if let Some(candidate) = candidate { self.learn_correction(engine, candidate); }
        }
        !pairs.is_empty()
    }

    /// Adds a corrected word to the Dictionary, with what was heard as its misspelling, and announces it so the
    /// notification can offer Undo. A word Sayzen already writes from the Dictionary isn't relearned, and one that
    /// clashes with another term is dropped. When the Dictionary is full the word waits among the suggestions.
    pub fn learn_correction(&self, engine: &Engine, candidate: CorrectionCandidate) {
        let learn = engine.settings().get("learn_corrections").and_then(Value::as_bool).unwrap_or(true);
        let heard_key = normalized(&candidate.heard_word);
        let declined = self.learned.lock().unwrap().declined.contains(&correction_key(&candidate.heard_word, &candidate.correct_word));
        let known = load(&engine.settings.lock().unwrap()).0.iter().any(|t| !is_project_term(t) && normalized(word(t)) == heard_key);
        if !learn || declined || known { self.suggestions.lock().unwrap().consume(&candidate.id); return; }
        let args = json!({"word": candidate.correct_word, "misspellings": [candidate.heard_word]});
        let outcome = transact(engine, |store| {
            let mut dictionary = loaded(store)?;
            let before = dictionary.clone();
            let result = mutate_term(&mut dictionary, false, &args)?;
            Ok(((result, before, dictionary.clone()), vec![("dictionary", terms_value(&dictionary))]))
        });
        match outcome {
            Ok((result, before, after)) => {
                self.suggestions.lock().unwrap().consume(&candidate.id);
                if result["outcome"] == "unchanged" { return; }
                let written = result["term"]["word"].as_str().unwrap_or(&candidate.correct_word).to_owned();
                {
                    let mut learned = self.learned.lock().unwrap();
                    let now = Instant::now();
                    learned.records.retain(|_, r| now.duration_since(r.at).as_secs() <= 600);
                    if learned.records.len() >= 16 {
                        if let Some(oldest) = learned.records.iter().min_by_key(|(_, r)| r.at).map(|(k, _)| k.clone()) { learned.records.remove(&oldest); }
                    }
                    learned.records.insert(candidate.id.clone(), Learned { word: written.clone(), heard: candidate.heard_word.clone(), before, after, at: now });
                }
                engine.platform.emit(None, "dictionary-updated", Value::Null);
                engine.platform.emit(None, "correction-learning:learned", json!({
                    "learnedId": candidate.id, "word": written, "heard": candidate.heard_word,
                    "spelling": if normalized(&written) == heard_key { "yes" } else { "no" },
                }));
            }
            Err(error) if error.code == "dictionary_full" => {
                engine.platform.emit(None, "correction-learning:suggestion", json!({
                    "candidateId": candidate.id, "heardWord": candidate.heard_word, "correctWord": candidate.correct_word,
                }));
            }
            Err(_) => self.suggestions.lock().unwrap().consume(&candidate.id),
        }
    }

    /// Undo for a learned word. If the Dictionary hasn't changed since, it goes back exactly as it was; otherwise only
    /// the heard spelling comes out, and the word too if learning created it and nothing else was added to it.

    pub fn undo_learned_correction(&self, engine: &Engine, learned_id: &str) -> bool {
        let record = {
            let mut learned = self.learned.lock().unwrap();
            let Some(record) = learned.records.remove(learned_id) else { return false };
            learned.declined.insert(correction_key(&record.heard, &record.word));
            record
        };
        let (key, heard) = (normalized(&record.word), normalized(&record.heard));
        let undone = transact(engine, |store| {
            let mut dictionary = loaded(store)?;
            if dictionary == record.after {
                dictionary = record.before.clone();
            } else if let Some(index) = dictionary.iter().position(|t| normalized(word(t)) == key) {
                let created = !record.before.iter().any(|t| normalized(word(t)) == key);
                let aliases: Vec<String> = misspellings(&dictionary[index]).into_iter().filter(|a| normalized(a) != heard).collect();
                if created && aliases.is_empty() { dictionary.remove(index); } else { dictionary[index].insert("misspellings".into(), json!(aliases)); }
            }
            Ok(((), vec![("dictionary", terms_value(&dictionary))]))
        });
        if undone.is_err() { return false; }
        engine.platform.emit(None, "dictionary-updated", Value::Null);
        true
    }

    fn accept_correction(&self, engine: &Engine, candidate_id: &str) -> CommandResult {
        let candidate = self.suggestions.lock().unwrap().candidate(candidate_id, SystemTime::now())
            .ok_or_else(|| CommandError::coded("This correction suggestion has expired.", "missing"))?;
        let args = json!({"word": candidate.correct_word, "misspellings": [candidate.heard_word]});
        let result = transact(engine, |store| {
            let mut dictionary = loaded(store)?;
            let result = mutate_term(&mut dictionary, false, &args)?;
            Ok((result, vec![("dictionary", terms_value(&dictionary))]))
        });
        match result {
            Ok(result) => {
                self.suggestions.lock().unwrap().consume(candidate_id);
                let outcome = result["outcome"].as_str().unwrap_or("updated");
                Ok(json!({"action": if outcome == "unchanged" { "already_exists" } else { outcome }, "entry": result["term"]}))
            }
            Err(error) if error.code == "conflict" => {
                self.suggestions.lock().unwrap().consume(candidate_id);
                let wanted: HashSet<String> = [normalized(&candidate.heard_word), normalized(&candidate.correct_word)].into();
                let dictionary = load(&engine.settings.lock().unwrap()).0;
                let conflict = dictionary.iter().find(|t| !wanted.is_disjoint(&keys(t))).map(|t| word(t).to_owned());
                Ok(json!({"action": "conflict", "conflictWord": conflict.unwrap_or(candidate.correct_word)}))
            }
            Err(error) => Err(error),
        }
    }
}

fn correction_key(heard: &str, word: &str) -> String { format!("{}\u{1F}{}", normalized(heard), normalized(word)) }

/// A word learned from an edit, with the Dictionary before and after, so Undo can take it out again.
pub struct Learned { word: String, heard: String, before: Vec<Term>, after: Vec<Term>, at: Instant }

#[derive(Default)]
pub struct LearnedCorrections {
    records: std::collections::HashMap<String, Learned>,
    /// Corrections taken back with Undo this session; the same edit doesn't teach them again.
    declined: HashSet<String>,
}

pub async fn invoke(engine: &Arc<Engine>, command: &str, args: &Value) -> Option<CommandResult> {
    let library = &engine.library;
    let text = |key: &str| args.get(key).and_then(Value::as_str).unwrap_or("").to_owned();
    Some(match command {
        "get_dictionary" => Ok(terms_value(&load(&engine.settings.lock().unwrap()).0)),
        "save_dictionary_term" | "update_dictionary_term" => transact(engine, |store| {
            let mut dictionary = loaded(store)?;
            let result = mutate_term(&mut dictionary, command == "update_dictionary_term", args)?;
            Ok((result, vec![("dictionary", terms_value(&dictionary))]))
        }),
        "delete_dictionary_term" => {
            let wanted = text("id");
            transact(engine, |store| {
                let mut dictionary = loaded(store)?;
                let removed: Vec<Term> = dictionary.iter().filter(|t| id(t) == wanted).cloned().collect();
                dictionary.retain(|t| id(t) != wanted);
                let mut values = vec![("dictionary", terms_value(&dictionary))];
                if let Some(state) = dismissed_after(store, &removed) { values.push(("projectTerms", state)); }
                Ok((Value::Null, values))
            })
        }
        "delete_all_dictionary_terms" => transact(engine, |store| {
            let dictionary = loaded(store)?;
            let mut values = vec![("dictionary", json!([]))];
            if let Some(state) = dismissed_after(store, &dictionary) { values.push(("projectTerms", state)); }
            Ok((Value::Null, values))
        }),
        "scan_project_terms" => {
            if !project_names_enabled(engine) { return Some(Err(CommandError::coded("Turn on project names first.", "disabled"))); }
            library.scan_projects(engine).await
        }
        "get_correction_suggestions" => Ok(Value::Array(library.suggestions.lock().unwrap().candidates(SystemTime::now()).into_iter().map(|c| json!({
            "candidateId": c.id, "heardWord": c.heard_word, "correctWord": c.correct_word,
            "created_at": super::iso8601(chrono::DateTime::<chrono::Utc>::from(c.created_at)),
        })).collect())),
        "accept_correction_suggestion" => library.accept_correction(engine, &text("candidateId")),
        "dismiss_correction_suggestion" => { library.suggestions.lock().unwrap().consume(&text("candidateId")); Ok(Value::Null) }
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn term(word: &str, misspellings: &[&str], project: bool) -> Term {
        let mut value = json!({"id": new_id(), "word": word, "misspellings": misspellings});
        if project { value["source"] = PROJECT_SOURCE.into(); }
        value.as_object().cloned().unwrap()
    }

    #[test]
    fn terms_merge_misspellings_and_refuse_conflicts() {
        let mut dictionary = vec![term("Sayzen", &["say zen"], false), term("Volplane", &[], true)];
        let result = mutate_term(&mut dictionary, false, &json!({"word": " sayzen ", "misspellings": ["Sazen", "say  zen"]})).unwrap();
        assert_eq!(result["outcome"], "updated");
        assert_eq!(result["term"]["word"], "Sayzen");
        assert_eq!(result["term"]["misspellings"], json!(["say zen", "Sazen"]));
        assert_eq!(result["added"], 1);
        let again = mutate_term(&mut dictionary, false, &json!({"word": "Sayzen", "misspellings": []})).unwrap();
        assert_eq!(again["outcome"], "unchanged");
        let clash = mutate_term(&mut dictionary, false, &json!({"word": "Other", "misspellings": ["sazen"]})).unwrap_err();
        assert_eq!(clash.code, "conflict");
        // A hand-written word replaces the project name it overlaps, ahead of the project names.
        mutate_term(&mut dictionary, false, &json!({"word": "Glide", "misspellings": ["volplane"]})).unwrap();
        assert_eq!(dictionary.iter().map(|t| word(t).to_owned()).collect::<Vec<_>>(), vec!["Sayzen", "Glide"]);
        assert_eq!(mutate_term(&mut dictionary, true, &json!({"id": "nope", "word": "x", "misspellings": []})).unwrap_err().code, "missing");
        assert_eq!(mutate_term(&mut dictionary, false, &json!({"word": "x", "misspellings": "y"})).unwrap_err().message, "Misspellings must be a list of words");
    }

    #[test]
    fn the_hand_written_limit_leaves_project_names_out() {
        let mut dictionary: Vec<Term> = (0..HAND_WRITTEN_LIMIT).map(|i| term(&format!("Word{i}"), &[], false)).collect();
        dictionary.push(term("Carvis", &[], true));
        assert_eq!(mutate_term(&mut dictionary, false, &json!({"word": "New", "misspellings": []})).unwrap_err().code, "dictionary_full");
        assert!(mutate_term(&mut dictionary, false, &json!({"word": "Word1", "misspellings": ["w one"]})).is_ok());
    }

    #[test]
    fn project_names_merge_after_hand_written_words() {
        let dictionary = vec![term("Sayzen", &[], false), term("Glide", &[], true)];
        let glide_id = id(&dictionary[1]).to_owned();
        let found = [Found { name: "sayzen".into(), last_used_ms: 3 }, Found { name: "Glide".into(), last_used_ms: 2 },
                     Found { name: "Carvis".into(), last_used_ms: 1 }];
        let merged = merging_project_terms(&dictionary, &found, &["carvis".to_owned()].into(), 200);
        assert_eq!(merged.len(), 2);
        assert_eq!(id(&merged[1]), glide_id);
        let vocabulary = vocabulary_of(&[term("FitLink", &[], true), term("Glide", &[], true), term("Ege", &["eh gay"], false)]);
        assert_eq!(vocabulary.iter().map(|v| (v.spoken.as_str(), v.written.as_str())).collect::<Vec<_>>(),
                   vec![("Ege", "Ege"), ("eh gay", "Ege"), ("FitLink", "FitLink"), ("", "Glide")]);
    }
}
