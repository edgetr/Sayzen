//! Snippets and Commands' presets, with the Mac's rules (AppBackend.swift: `mutateSnippet`, `mutateCommandPreset`).
//! Both live in `frontend-state.json`: snippets as on the Mac, presets under `commandPresets` (the Mac keeps them in
//! its settings.json). The chosen preset is for this session, as on the Mac.

use super::vocabulary::Snippet;
use super::{cleaned, new_id, normalized, transact, Library};
use crate::engine::error::{CommandError, CommandResult};
use crate::engine::settings::SettingsStore;
use crate::engine::Engine;
use serde_json::{json, Value};

const DEFAULT_PRESETS: [(&str, &str); 4] = [
    ("Ask anything", "Answer the user's question clearly and concisely."),
    ("Make it professional", "Rewrite the user's text in a polished, professional tone. Return only the rewritten text."),
    ("Summarize", "Summarize the user's text. Keep the key facts and decisions."),
    ("Translate to English", "Translate the user's text to natural English. Return only the translation."),
];

/// The built-in presets, each with an id made once per launch until a change saves them.
pub fn default_presets() -> Vec<Preset> {
    DEFAULT_PRESETS.iter().map(|(title, prompt)| Preset { id: new_id(), title: (*title).into(), prompt: (*prompt).into() }).collect()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Preset { pub id: String, pub title: String, pub prompt: String }

fn same_id(a: &str, b: &str) -> bool { a.eq_ignore_ascii_case(b) }

/// The saved snippets, and whether every one was readable. Unreadable ones are never saved over.
fn load(store: &SettingsStore) -> (Vec<Snippet>, bool) {
    let Some(stored) = store.saved_value("snippets").and_then(Value::as_array) else { return (vec![], true) };
    let snippets: Vec<Snippet> = stored.iter().filter_map(|item| {
        let id = item.get("id")?.as_str().filter(|i| uuid::Uuid::parse_str(i).is_ok())?;
        Some(Snippet { id: id.to_uppercase(), trigger: item.get("trigger")?.as_str()?.into(), content: item.get("content")?.as_str()?.into() })
    }).collect();
    let healthy = snippets.len() == stored.len();
    (snippets, healthy)
}

/// The saved snippets for a change, refused when one couldn't be read.
pub fn snippets_from(store: &SettingsStore) -> Result<Vec<Snippet>, CommandError> {
    match load(store) {
        (snippets, true) => Ok(snippets),
        _ => Err(CommandError::storage("Saved UI data could not be read. The existing file was preserved.", "corrupt_state")),
    }
}

pub fn snippets(engine: &Engine) -> Vec<Snippet> { load(&engine.settings.lock().unwrap()).0 }

pub fn snippets_value(snippets: &[Snippet]) -> Value {
    Value::Array(snippets.iter().map(|s| json!({"id": s.id, "trigger": s.trigger, "content": s.content})).collect())
}

pub fn mutate_snippet(snippets: &mut Vec<Snippet>, editing: bool, args: &Value) -> Result<(), CommandError> {
    let trigger = cleaned(args.get("trigger").and_then(Value::as_str).unwrap_or(""));
    let content = args.get("content").and_then(Value::as_str).unwrap_or("").trim().to_owned();
    if trigger.is_empty() || content.is_empty() { return Err(CommandError::invalid("Enter a trigger phrase and snippet text.")); }
    let wanted = args.get("id").and_then(Value::as_str).unwrap_or("");
    let index = if editing { snippets.iter().position(|s| same_id(&s.id, wanted)) } else { None };
    if editing && index.is_none() { return Err(CommandError::coded("Snippet not found.", "missing")); }
    let key = normalized(&trigger);
    if snippets.iter().enumerate().any(|(offset, s)| Some(offset) != index && normalized(&s.trigger) == key) {
        return Err(CommandError::coded("A snippet already uses that trigger phrase.", "conflict"));
    }
    match index {
        Some(i) => { snippets[i].trigger = trigger; snippets[i].content = content; }
        None => snippets.push(Snippet { id: new_id(), trigger, content }),
    }
    Ok(())
}

impl Library {
    fn presets(&self, store: &SettingsStore) -> Vec<Preset> {
        let Some(stored) = store.saved_value("commandPresets").and_then(Value::as_array) else { return self.default_presets.clone() };
        stored.iter().filter_map(|item| Some(Preset {
            id: item.get("id")?.as_str()?.into(), title: item.get("title")?.as_str()?.into(), prompt: item.get("prompt")?.as_str()?.into(),
        })).collect()
    }

    fn presets_value(&self, engine: &Engine) -> Value {
        let presets = self.presets(&engine.settings.lock().unwrap());
        let active = self.active_preset.lock().unwrap().clone().filter(|id| presets.iter().any(|p| same_id(&p.id, id)));
        json!({"presets": presets.iter().map(|p| json!({"id": p.id, "title": p.title, "prompt": p.prompt})).collect::<Vec<_>>(), "active_id": active})
    }

    /// The chosen preset's instructions join every ask until it is cleared.
    pub fn active_preset_prompt(&self, engine: &Engine) -> Option<String> {
        let id = self.active_preset.lock().unwrap().clone()?;
        self.presets(&engine.settings.lock().unwrap()).into_iter().find(|p| same_id(&p.id, &id)).map(|p| p.prompt)
    }
}

fn presets_saved(presets: &[Preset]) -> Value {
    Value::Array(presets.iter().map(|p| json!({"id": p.id, "title": p.title, "prompt": p.prompt})).collect())
}

fn mutate_preset(presets: &mut Vec<Preset>, args: &Value) -> Result<(), CommandError> {
    let title = cleaned(args.get("title").and_then(Value::as_str).unwrap_or(""));
    let prompt = args.get("prompt").and_then(Value::as_str).unwrap_or("").trim().to_owned();
    if title.is_empty() || prompt.is_empty() { return Err(CommandError::invalid("Enter a name and instructions for the command.")); }
    if title.chars().count() > 120 || prompt.chars().count() > 8_000 { return Err(CommandError::coded("The command is too long.", "too_long")); }
    let index = match args.get("id").and_then(Value::as_str) {
        Some(id) => Some(presets.iter().position(|p| same_id(&p.id, id)).ok_or_else(|| CommandError::coded("Command not found.", "missing"))?),
        None => None,
    };
    let key = normalized(&title);
    if presets.iter().enumerate().any(|(offset, p)| Some(offset) != index && normalized(&p.title) == key) {
        return Err(CommandError::coded("A command already has that name.", "conflict"));
    }
    match index {
        Some(i) => { presets[i].title = title; presets[i].prompt = prompt; }
        None => presets.push(Preset { id: new_id(), title, prompt }),
    }
    Ok(())
}

pub fn invoke(engine: &Engine, command: &str, args: &Value) -> Option<CommandResult> {
    let library = &engine.library;
    let id = args.get("id").and_then(Value::as_str).unwrap_or("").to_owned();
    let changed = || { engine.platform.emit(None, "command-presets-changed", Value::Null); Ok(library.presets_value(engine)) };
    Some(match command {
        "get_snippets" => Ok(snippets_value(&snippets(engine))),
        "add_snippet" | "edit_snippet" => transact(engine, |store| {
            let mut snippets = snippets_from(store)?;
            mutate_snippet(&mut snippets, command == "edit_snippet", args)?;
            Ok((Value::Null, vec![("snippets", snippets_value(&snippets))]))
        }),
        "delete_snippet" => transact(engine, |store| {
            let mut snippets = snippets_from(store)?;
            snippets.retain(|s| !same_id(&s.id, &id));
            Ok((Value::Null, vec![("snippets", snippets_value(&snippets))]))
        }),
        "get_command_presets" => Ok(library.presets_value(engine)),
        "save_command_preset" => transact(engine, |store| {
            let mut presets = library.presets(store);
            mutate_preset(&mut presets, args)?;
            Ok(((), vec![("commandPresets", presets_saved(&presets))]))
        }).and_then(|_| changed()),
        "delete_command_preset" => transact(engine, |store| {
            let mut presets = library.presets(store);
            if !presets.iter().any(|p| same_id(&p.id, &id)) { return Err(CommandError::coded("Command not found.", "missing")); }
            presets.retain(|p| !same_id(&p.id, &id));
            Ok(((), vec![("commandPresets", presets_saved(&presets))]))
        }).and_then(|_| {
            let mut active = library.active_preset.lock().unwrap();
            if active.as_deref().is_some_and(|a| same_id(a, &id)) { *active = None; }
            drop(active);
            changed()
        }),
        "set_active_command_preset" => {
            match args.get("id").and_then(Value::as_str) {
                Some(id) => {
                    let presets = library.presets(&engine.settings.lock().unwrap());
                    let Some(preset) = presets.iter().find(|p| same_id(&p.id, id)) else {
                        return Some(Err(CommandError::coded("Command not found.", "missing")));
                    };
                    *library.active_preset.lock().unwrap() = Some(preset.id.clone());
                }
                None => *library.active_preset.lock().unwrap() = None,
            }
            changed()
        }
        _ => return None,
    })
}
