//! Retains ordinary command text while pruning older tool envelopes (CommandConversationContext).
use serde_json::{json, Value};
#[derive(Clone, Default)]
pub struct Turn {
    pub question: String,
    pub answer: String,
    pub tools: Vec<Value>,
    pub context_present: bool,
}
pub fn request(text: &str, selected: &str) -> String {
    if selected.is_empty() {
        text.into()
    } else {
        format!(
            "Selected text (context):\n<selection>\n{}\n</selection>\n\nRequest: {text}",
            selected.chars().take(32000).collect::<String>()
        )
    }
}
pub fn messages(prior: &[Turn], content: Value) -> Vec<Value> {
    let marked = prior.iter().rposition(|t| t.context_present);
    let threshold = prior.len().saturating_sub(2);
    let mut messages = vec![];
    for (i, t) in prior.iter().enumerate() {
        messages.push(json!({"role":"user","content":t.question}));
        if i >= threshold || Some(i) == marked {
            messages.extend(t.tools.clone());
        }
        if !t.answer.trim().is_empty() {
            messages.push(json!({"role":"assistant","content":t.answer}));
        }
    }
    messages.push(json!({"role":"user","content":content}));
    messages
}
pub fn append(mut prior: Vec<Turn>, turn: Turn) -> Vec<Turn> {
    let marked = prior.iter().rposition(|t| t.context_present);
    prior.push(turn);
    let threshold = prior.len().saturating_sub(2);
    for (i, t) in prior.iter_mut().enumerate().take(threshold) {
        if Some(i) != marked {
            t.tools.clear();
        }
    }
    prior
}
pub const CANCELLATION: &str =
    "You cancelled that before any tool ran. I'll only answer what you ask next.";
pub fn cancelled(pending: Option<&str>, audio: &str, latest: Option<&str>) -> Option<Turn> {
    let pending = pending.unwrap_or("").trim();
    let request = if pending.is_empty() {
        audio.trim()
    } else {
        pending
    };
    if request.is_empty() || latest == Some(request) {
        None
    } else {
        Some(Turn {
            question: request.into(),
            answer: CANCELLATION.into(),
            ..Turn::default()
        })
    }
}
