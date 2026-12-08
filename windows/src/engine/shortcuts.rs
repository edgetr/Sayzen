//! Deterministic Windows shortcut reducer. Timing follows NativeHotkeyReducer in Swift.
use super::settings::flags;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
#[derive(Debug, Clone, PartialEq)]
pub enum Action {
    Start { slot: String, persistent: bool },
    Stop,
    StopSlot(String),
    Cancel,
    Promote(String),
    /// Esc taken for a conversation on screen while nothing else is busy.
    Escape,
    EscapeKey,
    Captured(Value),
    CaptureCancelled,
    /// Type the last dictation again (`paste_last`), only between recordings.
    PasteLast,
    Annotate,
}
#[derive(Default, Debug)]
pub struct Outcome {
    pub actions: Vec<Action>,
    pub swallow: bool,
}
#[derive(Clone)]
struct Binding {
    key: u32,
    flags: i64,
    right: bool,
    modifier: bool,
    activation: String,
    slot: String,
}
impl Binding {
    fn double(&self) -> bool {
        self.activation.starts_with("double_tap_")
    }
    fn persistent(&self) -> bool {
        self.slot == "persistent"
            || self.slot == "persistent_command"
            || self.activation == "double_tap_toggle"
    }
}
pub fn modifier(key: u32) -> i64 {
    match key {
        0x10 | 0xA0 | 0xA1 => flags::SHIFT,
        0x11 | 0xA2 | 0xA3 => flags::CONTROL,
        0x12 | 0xA4 | 0xA5 => flags::ALT,
        0x5B | 0x5C => flags::WIN,
        _ => 0,
    }
}
#[derive(Default)]
pub struct Matcher {
    bindings: Vec<Binding>,
    held: HashSet<u32>,
    suppressed: HashSet<u32>,
    owner: Option<(Binding, u64)>,
    grace: Option<u64>,
    taps: HashMap<String, u64>,
    downs: HashMap<String, u64>,
    pub capturing: bool,
    candidate: Option<Value>,
    pub active: bool,
    /// Esc belongs to a conversation on screen (`conversationTakesEscape`), even with no session active.
    pub escape: bool,
}
impl Matcher {
    pub fn set_session(&mut self, active: bool) {
        self.active = active;
        if !active {
            self.owner = None;
            self.grace = None;
        }
    }
    pub fn set_escape(&mut self, on: bool) { self.escape = on; }
    pub fn configure(&mut self, settings: &Value) {
        // A session under way stays the keyboard's: the recorder sends it again only when it changes, so a setting
        // changed during a hands-free recording or a shown answer must not drop it.
        let (escape, active) = (self.escape, self.active);
        *self = Self { escape, active, ..Self::default() };
        let values = settings.get("hotkeys").unwrap_or(settings);
        for slot in super::settings::HOTKEY_SLOTS {
            let b = &values[slot];
            if let Some(key) = b["primary_keycode"].as_u64().filter(|v| *v < 255) {
                self.bindings.push(Binding {
                    key: key as u32,
                    flags: b["required_flags"].as_i64().unwrap_or(0),
                    right: b["required_device_flags"].as_i64().unwrap_or(0) & flags::RIGHT_SIDE
                        != 0,
                    modifier: b["primary_is_modifier"].as_bool().unwrap_or(false),
                    activation: b["activation"].as_str().unwrap_or("press").into(),
                    slot: slot.into(),
                });
            }
        }
    }
    pub fn capture(&mut self, enabled: bool) {
        self.held.clear();
        self.owner = None;
        self.grace = None;
        self.taps.clear();
        self.downs.clear();
        self.candidate = None;
        self.capturing = enabled;
    }
    /// Poll only while a shortcut decision has a live deadline. Held recordings
    /// and hands-free sessions themselves do not need periodic keyboard work.
    pub fn needs_timer(&self, now: u64) -> bool {
        self.grace.is_some()
            || self.owner.as_ref().is_some_and(|(_, t)| now.saturating_sub(*t) <= 600)
            || self.taps.values().any(|t| now.saturating_sub(*t) <= 450)
            || self.downs.values().any(|t| now.saturating_sub(*t) <= 250)
    }
    pub fn tick(&mut self, now: u64) -> Outcome {
        let mut o = Outcome::default();
        if self.grace.is_some_and(|t| now.saturating_sub(t) > 450) {
            self.owner = None;
            self.grace = None;
            self.active = false;
            o.actions.push(Action::Cancel);
        }
        o
    }
    pub fn event(&mut self, key: u32, down: bool, now: u64, injected: bool) -> Outcome {
        if injected {
            return Outcome::default();
        }
        let mut o = self.tick(now);
        let changed = if down {
            self.held.insert(key)
        } else {
            self.held.remove(&key)
        };
        o.swallow = self.suppressed.contains(&key);
        if !down {
            self.suppressed.remove(&key);
        }
        if !changed {
            return o;
        }
        let mut actual = self.held.iter().fold(0, |f, k| f | modifier(*k));
        // AltGr is LCtrl + RAlt (Microsoft PowerToys documentation). Ignore its Ctrl for RAlt matching only.
        if key == 0xA5 && self.held.contains(&0xA2) && !self.held.contains(&0xA3) {
            actual &= !flags::CONTROL;
        }
        if self.capturing {
            o.swallow = true;
            if down {
                self.suppressed.insert(key);
                if key == 0x1B {
                    self.capturing = false;
                    o.actions.push(Action::CaptureCancelled);
                    return o;
                }
                let b = json!({"primary_keycode":key,"primary_is_modifier":modifier(key)!=0,"required_flags":actual & !modifier(key),"required_device_flags":if self.held.iter().any(|k| [0xA1,0xA3,0xA5,0x5C].contains(k)) {1} else {0},"activation":"press"});
                if modifier(key) != 0 {
                    self.candidate = Some(b)
                } else {
                    self.candidate = None;
                    o.actions.push(Action::Captured(b));
                }
            } else if self
                .candidate
                .as_ref()
                .is_some_and(|b| b["primary_keycode"] == key)
            {
                o.actions
                    .push(Action::Captured(self.candidate.take().unwrap()));
            }
            return o;
        }
        if down && key == 0x1B && self.active {
            self.owner = None;
            self.grace = None;
            self.active = false;
            o.actions.push(Action::EscapeKey);
            o.swallow = true;
            self.suppressed.insert(key);
            return o;
        }
        // Unmodified only: Ctrl+Shift+Esc still opens Task Manager.
        if down && key == 0x1B && !self.active && self.escape && actual == 0 {
            o.actions.push(Action::Escape);
            o.swallow = true;
            self.suppressed.insert(key);
            return o;
        }
        if down && key == 0x0D && self.active && actual == 0 {
            self.owner = None;
            self.active = false;
            o.actions.push(Action::Stop);
            o.swallow = true;
            self.suppressed.insert(key);
            return o;
        }
        if !down && self.owner.as_ref().is_some_and(|(b, _)| b.key == key) {
            let (b, t) = self.owner.as_ref().unwrap();
            if now.saturating_sub(*t) <= 250
                && self.bindings.iter().any(|x| x.key == b.key && x.double())
            {
                self.grace = Some(now);
            } else {
                self.owner = None;
                self.active = false;
                o.actions.push(Action::Stop);
            }
        }
        // Releasing a required modifier ends a held chord, even while its primary key is down.
        if self.owner.as_ref().is_some_and(|(b, _)| {
            b.key != key
                && ({
                    let mut current = actual;
                    if b.key == 0xA5 && self.held.contains(&0xA2) && !self.held.contains(&0xA3) {
                        current &= !flags::CONTROL;
                    }
                    current
                } & !if b.modifier { modifier(b.key) } else { 0 })
                    != b.flags
        }) {
            self.owner = None;
            self.grace = None;
            self.active = false;
            o.actions.push(Action::Stop);
        }
        let matches: Vec<_> = self
            .bindings
            .iter()
            .filter(|b| {
                b.key == key
                    && (actual & !if b.modifier { modifier(key) } else { 0 }) == b.flags
                    && (!b.right
                        || (if b.modifier {
                            [0xA1, 0xA3, 0xA5, 0x5C].contains(&key)
                        } else {
                            self.held.iter().any(|k| {
                                [0xA1, 0xA3, 0xA5, 0x5C].contains(k) && modifier(*k) & b.flags != 0
                            })
                        }))
            })
            .cloned()
            .collect();
        if down && matches.is_empty() {
            self.taps.clear();
            self.downs.clear();
            if self.owner.as_ref().is_some_and(|(b, t)| {
                b.modifier && self.grace.is_none() && now.saturating_sub(*t) <= 600
            }) {
                self.owner = None;
                self.active = false;
                o.actions.push(Action::Cancel);
            }
            return o;
        }
        if down {
            self.taps
                .retain(|slot, _| matches.iter().any(|b| &b.slot == slot));
            for b in &matches {
                if b.double() {
                    if self
                        .taps
                        .remove(&b.slot)
                        .is_some_and(|t| now.saturating_sub(t) <= 450)
                    {
                        self.downs.remove(&b.slot);
                        self.activate(b.clone(), now, &mut o);
                        return o;
                    }
                    self.downs.insert(b.slot.clone(), now);
                }
            }
            if let Some(b) = matches.iter().find(|b| !b.double()) {
                self.activate(b.clone(), now, &mut o);
            }
        } else {
            for b in &matches {
                if b.double()
                    && self
                        .downs
                        .remove(&b.slot)
                        .is_some_and(|t| now.saturating_sub(t) <= 250)
                {
                    self.taps.insert(b.slot.clone(), now);
                }
            }
        }
        // Windows modifier downs must reach the layout for AltGr and ordinary Ctrl chords. Never synthesize replay.
        if modifier(key) == 0 && !matches.is_empty() {
            o.swallow = true;
            if down {
                self.suppressed.insert(key);
            }
        }
        o
    }
    fn activate(&mut self, b: Binding, now: u64, o: &mut Outcome) {
        if b.slot == "annotate" { o.actions.push(Action::Annotate); return; }
        if b.slot == "paste_last" {
            if !self.active { o.actions.push(Action::PasteLast); }
            return;
        }
        if b.persistent() {
            if let Some((owner, t)) = &self.owner {
                if owner.slot == "push_to_talk"
                    && b.slot == "persistent"
                    && now.saturating_sub(*t) > 600
                {
                    return;
                }
            }
            if self.owner.take().is_some() {
                o.actions.push(Action::Promote(b.slot.clone()));
                self.active = true;
            } else if self.active {
                o.actions.push(Action::StopSlot(b.slot.clone()));
                self.active = false;
            } else {
                o.actions.push(Action::Start {
                    slot: b.slot.clone(),
                    persistent: true,
                });
                self.active = true;
            }
            self.grace = None;
        } else if !self.active {
            self.owner = Some((b.clone(), now));
            self.grace = None;
            self.active = true;
            o.actions.push(Action::Start {
                slot: b.slot,
                persistent: false,
            });
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn matcher() -> Matcher {
        let mut m = Matcher::default();
        m.configure(&Value::Object(super::super::settings::default_settings()));
        m
    }
    #[test]
    fn alt_shift_v_pastes_the_last_dictation_only_between_recordings() {
        let mut m = matcher();
        m.event(0xA4, true, 0, false);
        m.event(0xA0, true, 10, false);
        let pressed = m.event(0x56, true, 20, false);
        assert_eq!(pressed.actions, vec![Action::PasteLast]);
        assert!(pressed.swallow, "the V never reaches the app in front");
        m.event(0x56, false, 30, false);
        m.event(0xA0, false, 40, false);
        m.event(0xA4, false, 50, false);
        assert!(m.event(0x56, true, 60, false).actions.is_empty(), "V alone is typing");
        m.event(0x56, false, 70, false);
        m.set_session(true);
        m.event(0xA4, true, 100, false);
        m.event(0xA0, true, 110, false);
        assert!(m.event(0x56, true, 120, false).actions.is_empty(), "nothing while a recording runs");
    }
    #[test]
    fn timer_follows_pending_decisions() {
        let mut m = matcher();
        assert!(!m.needs_timer(0));
        m.event(0xA3, true, 0, false);
        assert!(m.needs_timer(600));
        assert!(!m.needs_timer(601));
        m.event(0xA3, false, 700, false);
        assert!(!m.needs_timer(700));
        m.event(0xA5, true, 800, false);
        m.event(0xA5, false, 850, false);
        assert!(m.needs_timer(1301));
        assert_eq!(m.tick(1301).actions, vec![Action::Cancel]);
        assert!(!m.needs_timer(1301));
        m.event(0xA5, true, 1400, false);
        m.event(0xA5, false, 1450, false);
        m.event(0xA5, true, 1500, false);
        assert!(!m.needs_timer(1500)); // hands-free needs no keyboard timer
        m.capture(true);
        assert!(!m.needs_timer(1500));
    }
    #[test]
    fn hold_and_repeat() {
        let mut m = matcher();
        assert_eq!(m.event(0xA3, true, 0, false).actions.len(), 1);
        assert!(m.event(0xA3, true, 10, false).actions.is_empty());
        assert_eq!(m.event(0xA3, false, 700, false).actions, vec![Action::Stop]);
    }
    #[test]
    fn altgr_typing_cancels_without_swallow() {
        let mut m = matcher();
        m.event(0xA2, true, 0, false);
        assert!(!m.event(0xA5, true, 1, false).swallow);
        let o = m.event(0x51, true, 90, false);
        assert_eq!(o.actions, vec![Action::Cancel]);
        assert!(!o.swallow);
        assert!(m.event(0xA5, false, 100, false).actions.is_empty());
    }
    #[test]
    fn injected_is_ignored() {
        let mut m = matcher();
        assert!(m.event(0xA3, true, 0, true).actions.is_empty());
    }
    #[test]
    fn double_tap_promotes_and_expiry_cancels() {
        let mut m = matcher();
        m.event(0xA5, true, 0, false);
        m.event(0xA5, false, 50, false);
        assert_eq!(
            m.event(0xA5, true, 200, false).actions,
            vec![Action::Promote("persistent_command".into())]
        );
        let mut m = matcher();
        m.event(0xA5, true, 0, false);
        m.event(0xA5, false, 50, false);
        assert_eq!(m.tick(501).actions, vec![Action::Cancel]);
    }
    #[test]
    fn chord_and_late_chord() {
        let mut m = matcher();
        m.event(0xA3, true, 0, false);
        assert_eq!(
            m.event(0x20, true, 200, false).actions,
            vec![Action::Promote("persistent".into())]
        );
        let mut m = matcher();
        m.event(0xA3, true, 0, false);
        assert!(m.event(0x20, true, 700, false).actions.is_empty());
    }
    #[test]
    fn left_ctrl_is_not_right_ctrl_chord() {
        let mut m = matcher();
        m.event(0xA2, true, 0, false);
        assert!(m.event(0x20, true, 100, false).actions.is_empty());
    }
    #[test]
    fn early_typing_does_not_seed_a_double_tap() {
        let mut m = matcher();
        m.event(0xA5, true, 0, false);
        m.event(0x51, true, 50, false);
        m.event(0xA5, false, 100, false);
        assert!(matches!(
            &m.event(0xA5, true, 200, false).actions[..],
            [Action::Start {
                persistent: false,
                ..
            }]
        ));
    }
    #[test]
    fn late_typing_keeps_hold() {
        let mut m = matcher();
        m.event(0xA3, true, 0, false);
        assert!(m.event(0x43, true, 601, false).actions.is_empty());
        assert_eq!(m.event(0xA3, false, 700, false).actions, vec![Action::Stop]);
    }
    #[test]
    fn injected_release_cannot_end_capture() {
        let mut m = matcher();
        m.event(0xA3, true, 0, false);
        assert!(m.event(0xA3, false, 800, true).actions.is_empty());
        assert_eq!(m.event(0xA3, false, 801, false).actions, vec![Action::Stop]);
    }
    #[test]
    fn capture_records_right_modifier_chord() {
        let mut m = matcher();
        m.capture(true);
        m.event(0xA3, true, 0, false);
        let o = m.event(0x4B, true, 20, false);
        let Action::Captured(b) = &o.actions[0] else {
            panic!("Missing captured binding")
        };
        assert_eq!(b["required_flags"], flags::CONTROL);
        assert_eq!(b["required_device_flags"], 1);
        assert!(o.swallow);
    }
    #[test]
    fn enter_stops_and_escape_cancels() {
        let mut m = matcher();
        m.active = true;
        assert_eq!(m.event(0x0D, true, 0, false).actions, vec![Action::Stop]);
        m.active = true;
        assert_eq!(m.event(0x1B, true, 10, false).actions, vec![Action::EscapeKey]);
    }
    #[test]
    fn a_conversation_takes_plain_escape_only() {
        let mut m = matcher();
        assert!(m.event(0x1B, true, 0, false).actions.is_empty());
        m.event(0x1B, false, 5, false);
        m.set_escape(true);
        let o = m.event(0x1B, true, 10, false);
        assert_eq!(o.actions, vec![Action::Escape]);
        assert!(o.swallow);
        m.event(0x1B, false, 20, false);
        // With Ctrl held, Esc goes through.
        m.event(0xA2, true, 30, false);
        assert!(m.event(0x1B, true, 40, false).actions.is_empty());
        m.event(0x1B, false, 50, false);
        m.event(0xA2, false, 60, false);
        // A session's own Esc still cancels it; reconfiguring keeps the flag.
        m.configure(&Value::Object(super::super::settings::default_settings()));
        m.active = true;
        assert_eq!(m.event(0x1B, true, 70, false).actions, vec![Action::EscapeKey]);
    }
    #[test]
    fn a_settings_change_keeps_the_session() {
        let mut m = matcher();
        m.set_session(true);
        m.configure(&Value::Object(super::super::settings::default_settings()));
        assert!(m.active, "Esc and Enter still belong to the recording");
        assert_eq!(m.event(0x1B, true, 10, false).actions, vec![Action::EscapeKey]);
        m.set_session(false);
        m.configure(&Value::Object(super::super::settings::default_settings()));
        assert!(!m.active);
    }
    #[test]
    fn capture_escape() {
        let mut m = matcher();
        m.capture(true);
        assert_eq!(
            m.event(0x1B, true, 0, false).actions,
            vec![Action::CaptureCancelled]
        );
    }
}
