//! Settings, profile flags and the other things Sayzen keeps in `frontend-state.json`, in the same format as
//! the Mac engine (`AppBackend` in Sources/Sayzen/AppBackend.swift), so the pages read the same shapes.

use super::agents::AGENT_IDS;
use super::error::CommandError;
use serde_json::{json, Map, Value};
use std::fs;
use std::path::{Path, PathBuf};

/// Windows virtual-key codes used by the default shortcuts.
pub mod vk {
    pub const SPACE: i64 = 0x20;
    pub const RCONTROL: i64 = 0xA3;
    pub const RMENU: i64 = 0xA5;
    pub const V: i64 = 0x56;
}

/// The modifier bits a Windows binding's `required_flags` uses. The Mac stores NSEvent flags in the same field.
pub mod flags {
    pub const CONTROL: i64 = 1;
    pub const ALT: i64 = 2;
    pub const SHIFT: i64 = 4;
    pub const WIN: i64 = 8;
    /// `required_device_flags`: the right-hand key of a pair.
    pub const RIGHT_SIDE: i64 = 1;
}

pub const ACCENTS: [&str; 5] = ["iris", "ultramarine", "clay", "graphite", "rose"];
pub const HOTKEY_SLOTS: [&str; 6] = ["push_to_talk", "persistent", "command", "persistent_command", "paste_last", "annotate"];
pub const PULSE_CHOICES: [f64; 6] = [0.0, 15.0, 30.0, 60.0, 120.0, 240.0];
const BOOLEAN_PREFERENCES: [&str; 20] = [
    "annotate_enabled", "meetings_enabled", "meetings_keep_audio", "copy_to_clipboard", "mute_background", "live_words", "interaction_sounds", "launch_at_login", "show_in_topbar",
    "show_in_dock", "beta_features_enabled", "save_history", "dictionary_from_projects", "commands_see_screen",
    "learn_corrections", "approve_everything", "agent_worktrees", "keep_awake", "speak_replies", "notes_agent_access",
];

fn binding(keycode: i64, modifier: bool, activation: &str, required: i64, device: i64) -> Value {
    json!({ "primary_keycode": keycode, "primary_is_modifier": modifier, "required_flags": required,
            "required_device_flags": device, "activation": activation })
}

/// Dictation: hold Right Ctrl, or Right Ctrl + Space for hands-free. Commands: hold Right Alt, or tap it twice
/// for a hands-free conversation. A key typed straight after a held shortcut key is typing (AltGr+Q is @ on some
/// keyboard layouts), as on the Mac.
pub fn default_settings() -> Map<String, Value> {
    let value = json!({
        "annotate_enabled": true, "annotate_max_seconds": 180, "ui_language": "en", "appearance": "dark", "accent": "graphite", "microphone_mode": "system",
        "preferred_microphone_reference": null, "preferred_microphone_name": null, "show_virtual_microphones": false,
        "selected_languages": ["en"], "copy_to_clipboard": false, "mute_background": true, "live_words": true,
        "interaction_sounds": true, "floating_controls_vertical_offset": 0,
        // Kept for the Mac's shape only: Windows always shows its tray icon, and the taskbar button while the window is
        // open, so the pages hide these two switches there (General.tsx) and nothing on Windows reads them.
        "launch_at_login": false, "show_in_topbar": true, "show_in_dock": true,
        "beta_features_enabled": true, "dictionary_from_projects": true, "commands_see_screen": true, "learn_corrections": true,
        "approve_everything": false, "agent_worktrees": true, "keep_awake": true, "default_agent": null,
        "agent_finish_default": "pr", "agent_finish_rules": {}, "assistant_silence_minutes": 2, "wake_word": "agents",
        "notes_agent_access": false, "pulse_minutes": 60, "speak_replies": false, "pulse_runner": "sayzen",
        "recording_retention_days": 30,
        "hotkeys": {
            "push_to_talk": binding(vk::RCONTROL, true, "hold", 0, 0),
            "persistent": binding(vk::SPACE, false, "press", flags::CONTROL, flags::RIGHT_SIDE),
            "command": binding(vk::RMENU, true, "hold", 0, 0),
            "persistent_command": binding(vk::RMENU, true, "double_tap_toggle", 0, 0),
            // Alt+Shift+V types the last dictation again (Control-Option-V on the Mac; Ctrl+Alt is AltGr here).
            "annotate": binding(0x77, false, "press", flags::CONTROL | flags::SHIFT, 0),
            "paste_last": binding(vk::V, false, "press", flags::ALT | flags::SHIFT, 0),
            "enter_to_paste": true,
        },
    });
    match value { Value::Object(mut map) => { map.insert("meetings_enabled".into(),true.into());map.insert("meetings_keep_audio".into(),false.into());map.insert("meeting_apps".into(),json!({}));map }, _ => unreachable!() }
}

/// `SpokenLanguages`: Sayzen hears English, or any language the Whisper model knows when the person asks for that.
pub mod spoken_languages {
    use serde_json::Value;

    /// The choices: English, or whatever Whisper detects.
    pub const ALL: [&str; 2] = ["en", "any"];

    /// A saved selection as one of the two. Older saves listed English and Turkish: one with English (or with
    /// neither, which meant both) is English, and Turkish alone is any language.
    pub fn normalized(selection: &Value) -> [&'static str; 1] {
        let codes: Vec<&str> = match selection.as_array() {
            Some(list) if list.iter().all(Value::is_string) => list.iter().filter_map(Value::as_str).collect(),
            _ => Vec::new(),
        };
        if codes.contains(&"any") || (codes.contains(&"tr") && !codes.contains(&"en")) { ["any"] } else { ["en"] }
    }

    /// The language Whisper is told to hear: "en", or "auto" to detect it.
    pub fn whisper_language(selection: &Value) -> &'static str {
        if normalized(selection) == ["any"] { "auto" } else { "en" }
    }
}

/// What a settings change did besides changing settings, for the caller to follow up on.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Effects {
    pub retention_changed: bool,
    pub learn_corrections_off: bool,
    pub project_names_toggled: bool,
}

pub struct SettingsStore {
    path: PathBuf,
    /// The whole saved file, kept so keys this engine does not know yet survive a save.
    saved: Map<String, Value>,
    pub settings: Map<String, Value>,
    healthy: bool,
}

impl SettingsStore {
    pub fn open(directory: &Path) -> Self {
        let path = directory.join("frontend-state.json");
        // A first launch has no saved state, so onboarding hasn't happened. The flag goes out with the first save.
        let first_launch = matches!(fs::metadata(&path), Err(e) if e.kind() == std::io::ErrorKind::NotFound);
        let mut healthy = true;
        let saved = if first_launch {
            let mut map = Map::new();
            map.insert("completedOnboarding".into(), Value::Bool(false));
            map
        } else {
            match fs::read(&path).ok().and_then(|data| serde_json::from_slice::<Value>(&data).ok()) {
                Some(Value::Object(map)) => map,
                _ => { healthy = false; Map::new() }
            }
        };
        let mut settings = default_settings();
        if let Some(Value::Object(previous)) = saved.get("settings") {
            let defaults_hotkeys = settings.get("hotkeys").cloned();
            for (key, value) in previous { settings.insert(key.clone(), value.clone()); }
            if settings.get("default_agent").and_then(Value::as_str).is_some_and(|id| !AGENT_IDS.contains(&id)) {
                settings.insert("default_agent".into(), Value::Null);
            }
            if let (Some(Value::Object(mut hotkeys)), Some(Value::Object(previous_hotkeys))) = (defaults_hotkeys, previous.get("hotkeys")) {
                for (key, value) in previous_hotkeys { hotkeys.insert(key.clone(), value.clone()); }
                settings.insert("hotkeys".into(), Value::Object(hotkeys));
            }
        }
        if !settings.get("annotate_max_seconds").and_then(Value::as_i64).is_some_and(|s|[60,120,180,300].contains(&s)){settings.insert("annotate_max_seconds".into(),180.into());}
        // History saving is on until the person turns it off (`AppBackend.init`, from `keepHistory`, true by default).
        // The page reads a missing key as off, while History kept saving: it shows what actually happens instead.
        if !settings.get("save_history").is_some_and(Value::is_boolean) { settings.insert("save_history".into(), Value::Bool(true)); }
        // Sayzen speaks English only now: an older Turkish choice becomes English, and Turkish dictation any language.
        settings.insert("ui_language".into(), "en".into());
        let languages = spoken_languages::normalized(settings.get("selected_languages").unwrap_or(&Value::Null));
        settings.insert("selected_languages".into(), json!(languages));
        Self { path, saved, settings, healthy }
    }

    pub fn completed_onboarding(&self) -> bool {
        self.saved.get("completedOnboarding").and_then(Value::as_bool).unwrap_or(true)
    }

    pub fn saved_value(&self, key: &str) -> Option<&Value> { self.saved.get(key) }

    pub fn set_saved_value(&mut self, key: &str, value: Value) -> Result<(), CommandError> {
        self.set_saved_values(vec![(key, value)])
    }

    /// Saves several keys together, or none of them.
    pub fn set_saved_values(&mut self, values: Vec<(&str, Value)>) -> Result<(), CommandError> {
        let prior = self.saved.clone();
        for (key, value) in values { self.saved.insert(key.into(), value); }
        self.save().map_err(|error| { self.saved = prior; error })
    }

    /// Changes saved values and settings together and saves once, leaving both as they were if the change or the
    /// save fails (the Mac's `AppBackend.transaction`).
    pub fn transaction<T>(&mut self, change: impl FnOnce(&mut Map<String, Value>, &mut Map<String, Value>) -> Result<T, CommandError>) -> Result<T, CommandError> {
        let (prior_saved, prior_settings) = (self.saved.clone(), self.settings.clone());
        let result = change(&mut self.saved, &mut self.settings).and_then(|value| self.save().map(|_| value));
        if result.is_err() { self.saved = prior_saved; self.settings = prior_settings; }
        result
    }

    pub fn settings_value(&self) -> Value { Value::Object(self.settings.clone()) }

    pub fn save(&mut self) -> Result<(), CommandError> {
        if !self.healthy {
            return Err(CommandError::storage("Saved UI data could not be read. The existing file was preserved.", "corrupt_state"));
        }
        let mut next = self.saved.clone();
        next.insert("schemaVersion".into(), json!(2));
        next.insert("settings".into(), Value::Object(self.settings.clone()));
        let data = serde_json::to_vec(&Value::Object(next.clone()))
            .map_err(|error| CommandError::storage(error.to_string(), "encode"))?;
        write_atomic(&self.path, &data).map_err(|error| CommandError::storage(format!("Settings were not saved: {error}"), "write"))?;
        self.saved = next;
        Ok(())
    }

    /// Applies one change from Settings (`update_settings_intent`), saving it or leaving everything as it was.
    pub fn apply_intent(&mut self, intent: &Value, microphones: &[Value]) -> Result<Effects, CommandError> {
        let (prior, prior_saved) = (self.settings.clone(), self.saved.clone());
        let result = self.apply(intent, microphones).and_then(|effects| self.save().map(|_| effects));
        if result.is_err() { self.settings = prior; self.saved = prior_saved; }
        result
    }

    fn apply(&mut self, intent: &Value, microphones: &[Value]) -> Result<Effects, CommandError> {
        let mut effects = Effects::default();
        let required = |key: &str| -> Result<String, CommandError> {
            intent.get(key).and_then(Value::as_str).filter(|value| !value.is_empty()).map(str::to_owned)
                .ok_or_else(|| CommandError::invalid(format!("Missing {key}")))
        };
        let enabled = || intent.get("enabled").and_then(Value::as_bool).ok_or_else(|| CommandError::invalid("Missing enabled value"));
        let number = |key: &str| intent.get(key).and_then(Value::as_f64);
        let settings = &mut self.settings;
        match intent.get("type").and_then(Value::as_str).unwrap_or("") {
            "set_ui_language" => {
                if intent.get("language").and_then(Value::as_str) != Some("en") { return Err(CommandError::invalid("Sayzen's interface is in English only.")); }
                settings.insert("ui_language".into(), "en".into());
            }
            "set_appearance" => {
                let value = required("appearance")?;
                if !["dark", "light", "auto"].contains(&value.as_str()) { return Err(CommandError::invalid("Invalid appearance")); }
                settings.insert("appearance".into(), value.into());
            }
            "set_accent" => {
                let value = required("accent")?;
                if !ACCENTS.contains(&value.as_str()) { return Err(CommandError::invalid("Invalid accent")); }
                settings.insert("accent".into(), value.into());
            }
            "set_selected_languages" => {
                let choice = intent.get("languages").and_then(Value::as_array)
                    .and_then(|list| match list.as_slice() { [only] => only.as_str(), _ => None })
                    .filter(|code| spoken_languages::ALL.contains(code))
                    .ok_or_else(|| CommandError::invalid("Sayzen hears English, or any language its model knows."))?;
                settings.insert("selected_languages".into(), json!([choice]));
            }
            "select_system_microphone" | "select_auto_microphone" => {
                settings.insert("microphone_mode".into(), "system".into());
                settings.insert("preferred_microphone_reference".into(), Value::Null);
                settings.insert("preferred_microphone_name".into(), Value::Null);
            }
            "select_static_microphone" | "set_microphone" | "set_preferred_microphone" => {
                let reference = required("reference")?;
                let item = microphones.iter().find(|item| item.get("id").and_then(Value::as_str) == Some(reference.as_str()))
                    .ok_or_else(|| CommandError::coded("The selected microphone is unavailable.", "missing"))?;
                settings.insert("preferred_microphone_reference".into(), reference.into());
                settings.insert("preferred_microphone_name".into(), item.get("name").cloned().unwrap_or(Value::Null));
                settings.insert("microphone_mode".into(), "static".into());
            }
            "set_show_virtual_microphones" => { settings.insert("show_virtual_microphones".into(), enabled()?.into()); }
            "set_floating_controls_vertical_offset" => {
                let value = number("offset").filter(|value| value.is_finite()).ok_or_else(|| CommandError::invalid("Invalid overlay offset"))?;
                settings.insert("floating_controls_vertical_offset".into(), json!(value.round().clamp(0.0, 80.0)));
            }
            "set_annotate_length" => { let seconds=intent["seconds"].as_i64().filter(|s|[60,120,180,300].contains(s)).ok_or_else(||CommandError::invalid("Choose an annotation length."))?;settings.insert("annotate_max_seconds".into(),seconds.into()); }
            "set_meeting_policy" => {
                let service = required("service")?; let policy = required("policy")?;
                if super::meetings::model::service(&service).is_none() || !["ask","always","never"].contains(&policy.as_str()) { return Err(CommandError::invalid("Invalid meeting policy.")); }
                let policies = object_mut(settings, "meeting_apps");
                if policy == "ask" { policies.remove(&service); } else { policies.insert(service, policy.into()); }
            }
            "set_boolean_preference" => {
                let key = required("key")?;
                if !BOOLEAN_PREFERENCES.contains(&key.as_str()) { return Err(CommandError::invalid("Unknown preference")); }
                let on = enabled()?;
                settings.insert(key.clone(), on.into());
                if key == "learn_corrections" && !on { effects.learn_corrections_off = true; }
                if key == "dictionary_from_projects" {
                    effects.project_names_toggled = true;
                    // Turning project names off takes them out of the Dictionary; turning it on brings them back with a scan.
                    if !on {
                        if let Some(Value::Array(terms)) = self.saved.get_mut("dictionary") {
                            terms.retain(|term| term.get("source").and_then(Value::as_str) != Some("projects"));
                        }
                    }
                }
            }
            "set_hotkey" => {
                let slot = required("slot")?;
                validate_slot(&slot)?;
                let binding = valid_hotkey(intent.get("binding"))?;
                hotkeys_mut(settings).insert(slot, binding);
            }
            "reassign_hotkey" => {
                let (from, to) = (required("from")?, required("to")?);
                validate_slot(&from)?;
                validate_slot(&to)?;
                let binding = valid_hotkey(intent.get("binding"))?;
                let hotkeys = hotkeys_mut(settings);
                let previous = intent.get("from_binding").unwrap_or(&binding).clone();
                if from != to && same_hotkey(hotkeys.get(&from), Some(&previous)) { hotkeys.insert(from, Value::Null); }
                hotkeys.insert(to, binding);
            }
            "set_default_agent" => {
                let agent = intent.get("agent").cloned().unwrap_or(Value::Null);
                if !(agent.is_null() || agent.as_str().is_some_and(|id| AGENT_IDS.contains(&id))) {
                    return Err(CommandError::invalid("Choose Claude Code or Codex."));
                }
                settings.insert("default_agent".into(), agent);
            }
            "set_agent_finish_rule" => {
                let rule = required("rule")?;
                if super::agents::git::FinishRule::parse(&rule).is_none() { return Err(CommandError::invalid("Unknown rule.")); }
                match intent.get("repository").and_then(Value::as_str).filter(|path| !path.is_empty()) {
                    Some(path) => {
                        if !is_absolute_windows_path(path) || path.len() > 4096 { return Err(CommandError::invalid("Choose a project folder.")); }
                        // A rule belongs to the repository a folder is in: tasks look it up by that root.
                        let repository = super::agents::git::repository_root_near(path, super::agents::paths::HOST).unwrap_or_else(|| path.to_owned());
                        let rules = object_mut(settings, "agent_finish_rules");
                        rules.insert(repository, rule.into());
                        if rules.len() > 200 {
                            if let Some(first) = rules.keys().min().cloned() { rules.remove(&first); }
                        }
                    }
                    None => { settings.insert("agent_finish_default".into(), rule.into()); }
                }
            }
            "clear_agent_finish_rule" => {
                let repository = required("repository")?;
                object_mut(settings, "agent_finish_rules").remove(&repository);
            }
            "set_assistant_silence_minutes" => {
                let minutes = number("minutes").filter(|m| [1.0, 2.0, 5.0, 10.0].contains(m))
                    .ok_or_else(|| CommandError::invalid("Choose 1, 2, 5 or 10 minutes."))?;
                settings.insert("assistant_silence_minutes".into(), json!(minutes));
            }
            "set_pulse_minutes" => {
                let minutes = number("minutes").filter(|m| PULSE_CHOICES.contains(m))
                    .ok_or_else(|| CommandError::invalid("Choose off, 15, 30, 60, 120 or 240 minutes."))?;
                settings.insert("pulse_minutes".into(), json!(minutes));
            }
            "set_pulse_runner" => {
                let runner = required("runner")?;
                if !["sayzen", "claude", "codex"].contains(&runner.as_str()) { return Err(CommandError::invalid("Choose Sayzen, Claude Code or Codex.")); }
                settings.insert("pulse_runner".into(), runner.into());
            }
            "set_wake_word" => {
                let mode = required("mode")?;
                if !["off", "agents", "always"].contains(&mode.as_str()) { return Err(CommandError::invalid("Unknown wake word setting.")); }
                settings.insert("wake_word".into(), mode.into());
            }
            "set_recording_retention" => {
                let days = number("days").filter(|d| [-1.0, 0.0, 7.0, 30.0].contains(d)).ok_or_else(|| CommandError::invalid("Unknown retention."))?;
                settings.insert("recording_retention_days".into(), json!(days));
                effects.retention_changed = true;
            }
            "set_enter_to_paste" => { let on = enabled()?; hotkeys_mut(settings).insert("enter_to_paste".into(), on.into()); }
            _ => return Err(CommandError::coded("Unknown settings change", "unsupported")),
        }
        Ok(effects)
    }
}

fn object_mut<'a>(settings: &'a mut Map<String, Value>, key: &str) -> &'a mut Map<String, Value> {
    if !settings.get(key).is_some_and(Value::is_object) { settings.insert(key.into(), Value::Object(Map::new())); }
    settings.get_mut(key).and_then(Value::as_object_mut).expect("object just inserted")
}

fn hotkeys_mut(settings: &mut Map<String, Value>) -> &mut Map<String, Value> { object_mut(settings, "hotkeys") }

fn validate_slot(slot: &str) -> Result<(), CommandError> {
    if HOTKEY_SLOTS.contains(&slot) { Ok(()) } else { Err(CommandError::invalid("Invalid shortcut slot")) }
}

fn valid_hotkey(value: Option<&Value>) -> Result<Value, CommandError> {
    let Some(value) = value.filter(|v| !v.is_null()) else { return Ok(Value::Null) };
    let ok = value.get("primary_keycode").and_then(Value::as_i64).is_some_and(|code| (0..=65_535).contains(&code))
        && value.get("primary_is_modifier").is_some_and(Value::is_boolean)
        && value.get("required_flags").and_then(Value::as_i64).is_some_and(|flags| flags >= 0)
        && value.get("activation").and_then(Value::as_str).is_some_and(|a| ["press", "hold", "double_tap_hold", "double_tap_toggle"].contains(&a));
    if ok { Ok(value.clone()) } else { Err(CommandError::invalid("Invalid shortcut binding")) }
}

fn same_hotkey(left: Option<&Value>, right: Option<&Value>) -> bool {
    let (Some(left), Some(right)) = (left.filter(|v| v.is_object()), right.filter(|v| v.is_object())) else { return false };
    let field = |value: &Value, key: &str| value.get(key).cloned().unwrap_or(Value::Null);
    let device = |value: &Value| value.get("required_device_flags").and_then(Value::as_i64).unwrap_or(0);
    ["primary_keycode", "primary_is_modifier", "required_flags"].iter().all(|key| field(left, key) == field(right, key))
        && device(left) == device(right)
}

/// `C:\…` or `\\server\share\…`.
pub fn is_absolute_windows_path(path: &str) -> bool {
    let bytes = path.as_bytes();
    (bytes.len() >= 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && (bytes[2] == b'\\' || bytes[2] == b'/'))
        || path.starts_with("\\\\")
}

/// Writes through a temporary file in the same folder, then replaces the original.
pub fn write_atomic(path: &Path, data: &[u8]) -> std::io::Result<()> {
    if let Some(parent) = path.parent() { fs::create_dir_all(parent)?; }
    let temporary = path.with_extension(format!("tmp-{}", uuid::Uuid::new_v4()));
    {
        use std::io::Write;
        let mut file = fs::File::create(&temporary)?;
        file.write_all(data)?;
        file.sync_all()?;
    }
    fs::rename(&temporary, path).inspect_err(|_| { let _ = fs::remove_file(&temporary); })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> (tempdir::Dir, SettingsStore) {
        let dir = tempdir::Dir::new();
        let store = SettingsStore::open(dir.path());
        (dir, store)
    }

    mod tempdir {
        pub struct Dir(std::path::PathBuf);
        impl Dir {
            pub fn new() -> Self {
                let path = std::env::temp_dir().join(format!("sayzen-test-{}", uuid::Uuid::new_v4()));
                std::fs::create_dir_all(&path).unwrap();
                Self(path)
            }
            pub fn path(&self) -> &std::path::Path { &self.0 }
        }
        impl Drop for Dir { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); } }
    }

    #[test]
    fn first_launch_has_not_onboarded_and_saves_the_flag() {
        let (dir, mut store) = store();
        assert!(!store.completed_onboarding());
        store.set_saved_value("completedOnboarding", true.into()).unwrap();
        let reopened = SettingsStore::open(dir.path());
        assert!(reopened.completed_onboarding());
        assert_eq!(reopened.settings["accent"], "graphite");
    }

    #[test]
    fn spoken_languages_are_english_or_any() {
        let (dir, mut store) = store();
        assert_eq!(store.settings["selected_languages"], json!(["en"]));
        for wrong in [json!([]), json!(["tr"]), json!(["en", "any"]), json!(["de"]), json!("en"), json!([1])] {
            let error = store.apply_intent(&json!({"type": "set_selected_languages", "languages": wrong}), &[]).unwrap_err();
            assert_eq!(error.message, "Sayzen hears English, or any language its model knows.");
        }
        assert_eq!(store.settings["selected_languages"], json!(["en"]));
        store.apply_intent(&json!({"type": "set_selected_languages", "languages": ["any"]}), &[]).unwrap();
        assert_eq!(SettingsStore::open(dir.path()).settings["selected_languages"], json!(["any"]));
        store.apply_intent(&json!({"type": "set_selected_languages", "languages": ["en"]}), &[]).unwrap();
        assert_eq!(SettingsStore::open(dir.path()).settings["selected_languages"], json!(["en"]));
    }

    #[test]
    fn older_language_choices_are_normalized() {
        use spoken_languages::{normalized, whisper_language};
        for (saved, expected) in [(json!([]), "en"), (json!(["en"]), "en"), (json!(["en", "tr"]), "en"), (json!(["tr", "en"]), "en"),
                                  (json!(["tr"]), "any"), (json!(["any"]), "any"), (json!(["en", "any"]), "any"), (json!(null), "en"),
                                  (json!(["de"]), "en"), (json!(["tr", 1]), "en")] {
            assert_eq!(normalized(&saved), [expected], "{saved}");
            assert_eq!(whisper_language(&saved), if expected == "any" { "auto" } else { "en" }, "{saved}");
        }
        let dir = tempdir::Dir::new();
        let file = json!({"schemaVersion": 2, "completedOnboarding": true, "settings": {"ui_language": "tr", "selected_languages": ["tr"]}});
        std::fs::write(dir.path().join("frontend-state.json"), file.to_string()).unwrap();
        let store = SettingsStore::open(dir.path());
        assert_eq!((&store.settings["ui_language"], &store.settings["selected_languages"]), (&json!("en"), &json!(["any"])));
    }

    #[test]
    fn the_interface_is_english_only() {
        let (_dir, mut store) = store();
        let error = store.apply_intent(&json!({"type": "set_ui_language", "language": "tr"}), &[]).unwrap_err();
        assert_eq!((error.kind, error.code, error.message.as_str()), ("validation", "invalid", "Sayzen's interface is in English only."));
        assert!(store.apply_intent(&json!({"type": "set_ui_language"}), &[]).is_err());
        store.apply_intent(&json!({"type": "set_ui_language", "language": "en"}), &[]).unwrap();
        assert_eq!(store.settings["ui_language"], "en");
    }

    #[test]
    fn intents_validate_and_persist() {
        let (dir, mut store) = store();
        store.apply_intent(&json!({"type": "set_accent", "accent": "clay"}), &[]).unwrap();
        assert!(store.apply_intent(&json!({"type": "set_accent", "accent": "teal"}), &[]).is_err());
        store.apply_intent(&json!({"type": "set_selected_languages", "languages": ["any"]}), &[]).unwrap();
        let effects = store.apply_intent(&json!({"type": "set_recording_retention", "days": 7}), &[]).unwrap();
        assert!(effects.retention_changed);
        let reopened = SettingsStore::open(dir.path());
        assert_eq!(reopened.settings["accent"], "clay");
        assert_eq!(reopened.settings["selected_languages"], json!(["any"]));
        assert_eq!(reopened.settings["recording_retention_days"], json!(7.0));
    }

    #[test]
    fn reassigning_a_shortcut_clears_the_slot_it_came_from() {
        let (_dir, mut store) = store();
        let ctrl = store.settings["hotkeys"]["push_to_talk"].clone();
        store.apply_intent(&json!({"type": "reassign_hotkey", "from": "push_to_talk", "to": "command", "binding": ctrl}), &[]).unwrap();
        assert!(store.settings["hotkeys"]["push_to_talk"].is_null());
        assert_eq!(store.settings["hotkeys"]["command"]["primary_keycode"], vk::RCONTROL);
    }

    #[test]
    fn unknown_saved_keys_survive_a_save() {
        let dir = tempdir::Dir::new();
        fs::write(dir.path().join("frontend-state.json"), r#"{"completedOnboarding":true,"futureThing":{"a":1},"settings":{"accent":"rose"}}"#).unwrap();
        let mut store = SettingsStore::open(dir.path());
        assert_eq!(store.settings["accent"], "rose");
        store.apply_intent(&json!({"type": "set_appearance", "appearance": "light"}), &[]).unwrap();
        let saved: Value = serde_json::from_slice(&fs::read(dir.path().join("frontend-state.json")).unwrap()).unwrap();
        assert_eq!(saved["futureThing"]["a"], 1);
        assert_eq!(saved["settings"]["appearance"], "light");
    }

    #[test]
    fn unreadable_state_is_never_overwritten() {
        let dir = tempdir::Dir::new();
        fs::write(dir.path().join("frontend-state.json"), b"{not json").unwrap();
        let mut store = SettingsStore::open(dir.path());
        assert!(store.apply_intent(&json!({"type": "set_accent", "accent": "clay"}), &[]).is_err());
        assert_eq!(fs::read(dir.path().join("frontend-state.json")).unwrap(), b"{not json");
    }
}
