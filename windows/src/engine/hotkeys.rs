//! How a shortcut reads in Settings (`get_binding_display`, `get_binding_advisory`), with Windows key names.
//! The binding's shape is the Mac's: `primary_keycode` is a Windows virtual-key code, `required_flags` uses
//! [`super::settings::flags`], and `required_device_flags` marks the right-hand key.

use super::settings::flags;
use serde_json::{json, Value};

pub struct Binding { pub keycode: i64, pub modifier: bool, pub flags: i64, pub device: i64 }

impl Binding {
    pub fn parse(raw: &Value) -> Option<Self> {
        Some(Self {
            keycode: raw.get("primary_keycode")?.as_i64()?,
            modifier: raw.get("primary_is_modifier")?.as_bool()?,
            flags: raw.get("required_flags").and_then(Value::as_i64).unwrap_or(0),
            device: raw.get("required_device_flags").and_then(Value::as_i64).unwrap_or(0),
        })
    }
}

/// The name of a Windows virtual key, or `None` for a key whose label depends on the keyboard layout.
pub fn key_name(code: i64) -> Option<String> {
    let name = match code {
        0x08 => "Backspace", 0x09 => "Tab", 0x0D => "Enter", 0x13 => "Pause", 0x14 => "Caps Lock", 0x1B => "Esc",
        0x20 => "Space", 0x21 => "Page Up", 0x22 => "Page Down", 0x23 => "End", 0x24 => "Home",
        0x25 => "←", 0x26 => "↑", 0x27 => "→", 0x28 => "↓", 0x2C => "Print Screen", 0x2D => "Insert", 0x2E => "Delete",
        0x5B => "Windows", 0x5C => "Right Windows", 0x5D => "Menu",
        0x90 => "Num Lock", 0x91 => "Scroll Lock",
        0xA0 => "Shift", 0xA1 => "Right Shift", 0xA2 => "Ctrl", 0xA3 => "Right Ctrl", 0xA4 => "Alt", 0xA5 => "Right Alt",
        0x10 => "Shift", 0x11 => "Ctrl", 0x12 => "Alt",
        _ => {
            return match code {
                0x30..=0x39 | 0x41..=0x5A => char::from_u32(code as u32).map(String::from),
                0x60..=0x69 => Some(format!("Num {}", code - 0x60)),
                0x70..=0x87 => Some(format!("F{}", code - 0x6F)),
                _ => None,
            }
        }
    };
    Some(name.to_owned())
}

/// `[label, [modifier, …]]`, as the Mac's `NativeHotkeys.bindingDisplay`.
pub fn display(raw: &Value) -> Value {
    let Some(binding) = Binding::parse(raw) else { return json!(["", []]) };
    let right = binding.device & flags::RIGHT_SIDE != 0;
    let mut modifiers = Vec::new();
    for (flag, label) in [(flags::CONTROL, "Ctrl"), (flags::ALT, "Alt"), (flags::SHIFT, "Shift"), (flags::WIN, "Windows")] {
        if binding.flags & flag != 0 { modifiers.push(if right { format!("Right {label}") } else { label.to_owned() }); }
    }
    let label = if binding.keycode >= 1000 {
        format!("Mouse {}", binding.keycode - 999)
    } else {
        key_name(binding.keycode).unwrap_or_else(|| format!("Key {}", binding.keycode))
    };
    json!([label, modifiers])
}

/// A warning for shortcuts that get in the way of typing or of Windows, as the Mac's `bindingAdvisory`.
/// Right Ctrl alone, dictation's default, is the one bare modifier that needs none (fn on the Mac).
pub fn advisory(raw: &Value) -> Value {
    let Some(binding) = Binding::parse(raw) else { return Value::Null };
    if binding.modifier && binding.flags == 0 && binding.keycode != 0xA3 { return json!({ "kind": "bare_modifier" }); }
    if !binding.modifier && binding.flags == 0 {
        return json!({ "kind": "os_shortcut", "shortcut": format!("Unmodified {}", display(raw)[0].as_str().unwrap_or("")) });
    }
    if binding.flags == flags::WIN { return json!({ "kind": "os_shortcut", "shortcut": format!("Windows {}", display(raw)[0].as_str().unwrap_or("")) }); }
    if binding.keycode == 0x09 && binding.flags == flags::ALT { return json!({ "kind": "os_shortcut", "shortcut": "Alt Tab" }); }
    Value::Null
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::settings::default_settings;

    #[test]
    fn defaults_read_in_windows_words() {
        let hotkeys = &default_settings()["hotkeys"];
        assert_eq!(display(&hotkeys["push_to_talk"]), json!(["Right Ctrl", []]));
        assert_eq!(display(&hotkeys["persistent"]), json!(["Space", ["Right Ctrl"]]));
        assert_eq!(display(&hotkeys["command"]), json!(["Right Alt", []]));
        assert!(advisory(&hotkeys["push_to_talk"]).is_null());
        assert_eq!(advisory(&hotkeys["command"])["kind"], "bare_modifier");
    }

    #[test]
    fn letters_and_function_keys_have_names() {
        let binding = |code: i64, flag: i64| json!({"primary_keycode": code, "primary_is_modifier": false, "required_flags": flag, "activation": "press"});
        assert_eq!(display(&binding(0x44, flags::CONTROL | flags::SHIFT)), json!(["D", ["Ctrl", "Shift"]]));
        assert_eq!(display(&binding(0x7B, 0)), json!(["F12", []]));
        assert_eq!(advisory(&binding(0x7B, 0))["shortcut"], "Unmodified F12");
        assert_eq!(advisory(&binding(0x09, flags::ALT))["shortcut"], "Alt Tab");
    }
}
