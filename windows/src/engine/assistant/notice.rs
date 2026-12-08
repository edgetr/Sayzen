//! Native presentation identity fences late measurements and dismissals from the island page.
use serde_json::{json, Value};
use std::collections::VecDeque;
#[derive(Clone, Copy, PartialEq)]
enum Phase {
    Preparing,
    Shown,
    Leaving,
}
#[derive(Default)]
pub struct Notices {
    last: u64,
    current: Option<(Value, Phase)>,
    queue: VecDeque<Value>,
    available: bool,
    holding: bool,
    invalid: bool,
    events: Vec<(&'static str, Value)>,
}
impl Notices {
    pub fn submit(&mut self, mut notice: Value) -> Option<u64> {
        let task = notice["taskId"].as_str()?;
        if self.invalid
            || self.last >= 9_007_199_254_740_991
            || task.is_empty()
            || task.len() > 256
            || task.chars().any(|c| c.is_whitespace() || c.is_control())
            || !notice["line"].is_string()
            || !matches!(notice["outcome"].as_str(), Some("finished" | "error"))
            || !matches!(
                notice["agent"].as_str(),
                Some("sayzen" | "claude" | "codex" | "t3")
            )
        {
            return None;
        }
        self.last += 1;
        notice["id"] = self.last.into();
        self.queue.push_back(notice);
        Some(self.last)
    }
    pub fn availability(&mut self, available: bool, holding: bool) -> Option<Value> {
        self.available = available;
        if holding
            && !self.holding
            && self
                .current
                .as_ref()
                .is_some_and(|(_, p)| *p == Phase::Preparing)
        {
            if let Some((mut notice, _)) = self.current.take() {
                self.events.push(("island-notice-dismiss", json!({"id":notice["id"]})));
                if self.last < 9_007_199_254_740_991 {
                    self.last += 1;
                    notice["id"] = self.last.into();
                    self.queue.push_front(notice);
                }
            }
        }
        self.holding = holding;
        if !available { self.preempt(); }
        self.drain()
    }
    fn drain(&mut self) -> Option<Value> {
        if self.invalid || !self.available || self.holding || self.current.is_some() {
            return None;
        }
        let notice = self.queue.pop_front()?;
        self.current = Some((notice.clone(), Phase::Preparing));
        Some(json!({"notice":notice}))
    }
    fn matches(&self, id: u64) -> bool {
        self.current
            .as_ref()
            .is_some_and(|(v, _)| v["id"].as_u64() == Some(id))
            && !self.invalid
    }
    pub fn ready(&mut self, id: u64, height: f64) -> bool {
        if !self.matches(id)
            || !height.is_finite()
            || height <= 0.0
            || !self.available
            || self.holding
            || self.current.as_ref().unwrap().1 != Phase::Preparing
        {
            return false;
        }
        self.current.as_mut().unwrap().1 = Phase::Shown;
        true
    }
    pub fn leave(&mut self, id: u64) -> Option<Value> {
        if !self.matches(id) || self.current.as_ref()?.1 != Phase::Shown {
            return None;
        }
        self.current.as_mut()?.1 = Phase::Leaving;
        Some(json!({"id":id}))
    }
    pub fn ended(&mut self, id: u64) -> Option<Value> {
        if !self.matches(id) {
            return None;
        }
        self.current = None;
        self.drain()
    }
    pub fn resize(&self, id: u64, height: f64) -> bool {
        self.matches(id)
            && self.available
            && !self.holding
            && height.is_finite()
            && height > 0.0
            && self
                .current
                .as_ref()
                .is_some_and(|(_, p)| *p == Phase::Shown)
    }
    pub fn dismiss(&mut self, id: u64) -> Option<Value> {
        if !self.matches(id) {
            return None;
        }
        self.current = None;
        let payload = json!({"id":id});
        self.events.push(("island-notice-dismiss", payload.clone()));
        Some(payload)
    }
    pub fn preempt(&mut self) -> Option<Value> {
        let id = self.current.as_ref()?.0["id"].as_u64()?;
        self.available = false;
        self.dismiss(id)
    }
    pub fn continue_current(&mut self, id: u64, mut turns: Vec<Value>) -> Option<Value> {
        if !self.matches(id) || self.current.as_ref()?.1 != Phase::Shown {
            return None;
        }
        let notice = self.current.as_ref()?.0.clone();
        let mut found = false;
        for turn in &mut turns {
            if turn["card"]["id"].as_u64() == Some(id) {
                turn["card"] = notice.clone();
                found = true;
            }
        }
        if !found {
            turns.push(json!({"answer":"","card":notice}));
        }
        self.current = None;
        self.available = false;
        let payload = json!({"id":id,"turns":turns});
        self.events.push(("island-notice-continue", payload.clone()));
        Some(payload)
    }
    pub fn current(&self) -> Option<Value> { self.current.as_ref().map(|(v, _)| v.clone()) }
    pub fn take_events(&mut self) -> Vec<(&'static str, Value)> { std::mem::take(&mut self.events) }
    pub fn invalidate(&mut self) {
        self.preempt();
        self.invalid = true;
        self.current = None;
        self.queue.clear();
    }
}
