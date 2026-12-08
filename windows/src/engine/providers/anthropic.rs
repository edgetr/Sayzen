//! The Messages API: the request body with its prompt-cache markers, and the stream's state, as
//! `AnthropicPromptCache`, `AnthropicStreamState` and `AnthropicToolStreamState` in Sources/Sayzen/Providers.swift.

use super::client::{ChatError, ToolCall, Usage};
use super::reasoning::Levels;
use super::sse::Event;
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet};

pub const MAX_TOKENS: u32 = 16_000;
const MARKABLE: [&str; 5] = ["text", "image", "document", "tool_use", "tool_result"];

fn marker() -> Value { json!({"type": "ephemeral"}) }

/// Prompt caching. A request is read from cache up to each `cache_control` marker when everything before it (tools,
/// then system, then messages) matches an earlier request's, so the markers go at the end of what repeats: the last
/// tool, the end of the system prompt's stable part, and the newest message. That is three of the four a request
/// may carry. The TTL is the default five minutes, so a lone request pays only the 1.25× write.
pub fn body(model: &str, system: &str, system_context: &str, messages: &[Value], tools: &[Value], cache_messages: bool, levels: &Levels) -> Value {
    let mut payload = Map::new();
    payload.insert("model".into(), model.into());
    payload.insert("max_tokens".into(), MAX_TOKENS.into());
    payload.insert("stream".into(), true.into());
    payload.insert("messages".into(), Value::Array(if cache_messages { marking_last_block(messages) } else { messages.to_vec() }));
    let blocks = system_blocks(system, system_context);
    if !blocks.is_empty() { payload.insert("system".into(), Value::Array(blocks)); }
    if !tools.is_empty() { payload.insert("tools".into(), Value::Array(marking_last(tools))); }
    if let Some(effort) = levels.anthropic_effort(model) { payload.insert("output_config".into(), json!({"effort": effort})); }
    super::messages::sorted(&Value::Object(payload))
}

/// The stable part with the marker, then the context as its own block. A blank part joins the other, since the API
/// refuses an empty text block.
pub fn system_blocks(stable: &str, context: &str) -> Vec<Value> {
    let blank = |text: &str| text.trim().is_empty();
    let joined = format!("{stable}{context}");
    match (blank(stable), blank(context)) {
        (true, true) => vec![],
        (true, false) => vec![json!({"type": "text", "text": joined})],
        (false, true) => vec![json!({"type": "text", "text": joined, "cache_control": marker()})],
        (false, false) => vec![json!({"type": "text", "text": stable, "cache_control": marker()}), json!({"type": "text", "text": context})],
    }
}

fn marking_last(tools: &[Value]) -> Vec<Value> {
    let mut tools = tools.to_vec();
    if let Some(Value::Object(last)) = tools.last_mut() { last.insert("cache_control".into(), marker()); }
    tools
}

/// Marks this request's copy only: the conversation kept for the next round stays unmarked, so the marker moves.
fn marking_last_block(messages: &[Value]) -> Vec<Value> {
    let mut messages = messages.to_vec();
    let Some(last) = messages.last_mut() else { return messages };
    match last.get_mut("content") {
        Some(Value::String(text)) if !text.is_empty() => {
            let text = std::mem::take(text);
            last["content"] = json!([{"type": "text", "text": text, "cache_control": marker()}]);
        }
        Some(Value::Array(blocks)) => {
            if let Some(Value::Object(block)) = blocks.last_mut() {
                if block.get("type").and_then(Value::as_str).is_some_and(|kind| MARKABLE.contains(&kind)) {
                    block.insert("cache_control".into(), marker());
                }
            }
        }
        _ => {}
    }
    messages
}

impl Usage {
    /// From the stream's message_start and message_delta. Cache writes and reads are counted apart: input_tokens is
    /// only what was neither.
    fn merge_anthropic(&mut self, event: &Value) {
        let Some(usage) = event.get("message").and_then(|m| m.get("usage")).or_else(|| event.get("usage")) else { return };
        let read = |key: &str| usage.get(key).and_then(Value::as_u64);
        if let Some(value) = read("input_tokens") { self.input_tokens = value; }
        if let Some(value) = read("cache_creation_input_tokens") { self.cache_creation_input_tokens = value; }
        if let Some(value) = read("cache_read_input_tokens") { self.cache_read_input_tokens = value; }
        if let Some(value) = read("output_tokens") { self.output_tokens = value; }
    }
}

fn parse(event: &Event) -> Result<(Value, String), ChatError> {
    let value: Value = serde_json::from_str(&event.data).map_err(|_| ChatError::InvalidResponse)?;
    let kind = value.get("type").and_then(Value::as_str).ok_or(ChatError::InvalidResponse)?.to_owned();
    Ok((value, kind))
}

/// One plain answer: text only (`AnthropicStreamState`).
#[derive(Default)]
pub struct TextState {
    pub text: String,
    pub completed: bool,
    pub usage: Usage,
}

impl TextState {
    pub fn consume(&mut self, event: &Event) -> Result<Option<String>, ChatError> {
        let (value, kind) = parse(event)?;
        if self.completed { return Err(ChatError::InvalidResponse); }
        if kind == "error" || event.name == "error" { return Err(ChatError::StreamError); }
        if kind == "message_start" || kind == "message_delta" { self.usage.merge_anthropic(&value); }
        if kind == "message_stop" { self.completed = true; return Ok(None); }
        if kind == "content_block_delta" {
            let delta = &value["delta"];
            if delta["type"] == "text_delta" {
                if let Some(fragment) = delta["text"].as_str() {
                    self.text.push_str(fragment);
                    return Ok(Some(fragment.to_owned()));
                }
            }
        }
        Ok(None)
    }

    pub fn result(&self) -> Result<String, ChatError> {
        if !self.completed { return Err(ChatError::InterruptedStream); }
        if self.text.trim().is_empty() { return Err(ChatError::EmptyResponse); }
        Ok(self.text.clone())
    }
}

/// A round that may call tools. It keeps complete content (thinking with its signature, citations) for the next
/// round; only text is returned for display.
#[derive(Default)]
pub struct ToolState {
    blocks: BTreeMap<u64, Map<String, Value>>,
    open: BTreeSet<u64>,
    partial: BTreeMap<u64, String>,
    finalized: BTreeMap<u64, String>,
    pub completed: bool,
    stop_reason: Option<String>,
    pub usage: Usage,
}

pub struct Round {
    /// The assistant's content blocks, replayed as they are in the next request.
    pub content: Vec<Value>,
    pub tools: Vec<ToolCall>,
}

impl ToolState {
    pub fn consume(&mut self, event: &Event) -> Result<Option<String>, ChatError> {
        if self.completed { return Err(ChatError::InvalidResponse); }
        let (value, kind) = parse(event)?;
        if event.name == "error" || kind == "error" { return Err(ChatError::StreamError); }
        let index = value.get("index").and_then(Value::as_u64);
        match kind.as_str() {
            "content_block_start" => {
                let index = index.filter(|i| !self.blocks.contains_key(i)).ok_or(ChatError::InvalidResponse)?;
                let block = value.get("content_block").and_then(Value::as_object).filter(|b| b.get("type").is_some_and(Value::is_string))
                    .ok_or(ChatError::InvalidResponse)?.clone();
                let text = (block["type"] == "text").then(|| block.get("text").and_then(Value::as_str).map(str::to_owned)).flatten();
                self.blocks.insert(index, block);
                self.open.insert(index);
                return Ok(text);
            }
            "content_block_delta" => {
                let index = index.filter(|i| self.open.contains(i)).ok_or(ChatError::InvalidResponse)?;
                let delta = value.get("delta").filter(|d| d.get("type").is_some_and(Value::is_string)).ok_or(ChatError::InvalidResponse)?;
                let block = self.blocks.get_mut(&index).ok_or(ChatError::InvalidResponse)?;
                let block_type = block.get("type").and_then(Value::as_str).unwrap_or("").to_owned();
                let append = |block: &mut Map<String, Value>, key: &str, text: &str| {
                    let joined = format!("{}{text}", block.get(key).and_then(Value::as_str).unwrap_or(""));
                    block.insert(key.into(), joined.into());
                };
                match delta["type"].as_str().unwrap_or("") {
                    "text_delta" => {
                        let text = delta["text"].as_str().filter(|_| block_type == "text").ok_or(ChatError::InvalidResponse)?;
                        append(block, "text", text);
                        return Ok(Some(text.to_owned()));
                    }
                    "input_json_delta" => {
                        let fragment = delta["partial_json"].as_str().filter(|_| block_type == "tool_use").ok_or(ChatError::InvalidToolInput)?;
                        let input = self.partial.entry(index).or_default();
                        input.push_str(fragment);
                        if input.len() > 4 * 1024 * 1024 { return Err(ChatError::InvalidToolInput); }
                    }
                    "thinking_delta" => {
                        let text = delta["thinking"].as_str().filter(|_| block_type == "thinking").ok_or(ChatError::InvalidResponse)?;
                        append(block, "thinking", text);
                    }
                    "signature_delta" => {
                        let signature = delta["signature"].as_str().filter(|_| block_type == "thinking").ok_or(ChatError::InvalidResponse)?;
                        append(block, "signature", signature);
                    }
                    "citations_delta" => {
                        if let Some(citation) = delta.get("citation") {
                            let citations = block.entry("citations").or_insert_with(|| Value::Array(vec![]));
                            if !citations.is_array() { *citations = Value::Array(vec![]); }
                            if let Value::Array(list) = citations { list.push(citation.clone()); }
                        }
                    }
                    _ => {}
                }
            }
            "content_block_stop" => {
                let index = index.filter(|i| self.open.remove(i)).ok_or(ChatError::InvalidResponse)?;
                let block = self.blocks.get_mut(&index).ok_or(ChatError::InvalidResponse)?;
                if block["type"] == "tool_use" {
                    if let Some(mut partial) = self.partial.remove(&index) {
                        // A tool without arguments (end_conversation) streams one empty fragment: its input is {}.
                        if partial.trim().is_empty() { partial = "{}".into(); }
                        let input: Value = serde_json::from_str(&partial).map_err(|_| ChatError::InvalidToolInput)?;
                        if !input.is_object() { return Err(ChatError::InvalidToolInput); }
                        block.insert("input".into(), input);
                        self.finalized.insert(index, partial);
                    }
                    let named = |key: &str| block.get(key).and_then(Value::as_str).is_some_and(|v| !v.is_empty());
                    if !named("id") || !named("name") || !block.get("input").is_some_and(Value::is_object) { return Err(ChatError::InvalidToolInput); }
                }
            }
            "message_start" => self.usage.merge_anthropic(&value),
            "message_delta" => {
                self.usage.merge_anthropic(&value);
                if let Some(reason) = value["delta"]["stop_reason"].as_str() { self.stop_reason = Some(reason.to_owned()); }
            }
            "message_stop" => {
                if !self.open.is_empty() { return Err(ChatError::InvalidToolInput); }
                self.completed = true;
            }
            _ => {}
        }
        Ok(None)
    }

    pub fn result(&self) -> Result<Round, ChatError> {
        if !self.completed { return Err(ChatError::InterruptedStream); }
        let content: Vec<Value> = self.blocks.values().cloned().map(Value::Object).collect();
        let tools: Vec<ToolCall> = self.blocks.iter().filter(|(_, block)| block["type"] == "tool_use").filter_map(|(index, block)| {
            let input = block.get("input").filter(|v| v.is_object())?.clone();
            Some(ToolCall {
                id: block.get("id")?.as_str()?.to_owned(),
                name: block.get("name")?.as_str()?.to_owned(),
                arguments: self.finalized.get(index).cloned().unwrap_or_else(|| serde_json::to_string(&super::messages::sorted(&input)).unwrap_or_default()),
                input,
            })
        }).collect();
        let tool_stop = self.stop_reason.as_deref() == Some("tool_use");
        if tools.is_empty() == tool_stop { return Err(ChatError::InvalidToolInput); }
        Ok(Round { content, tools })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::providers::sse::Decoder;

    fn events(text: &str) -> Vec<Event> {
        let mut decoder = Decoder::default();
        let mut events = decoder.feed(text.as_bytes()).unwrap();
        events.extend(decoder.finish().unwrap());
        events
    }

    /// A recorded tool round: thinking with its signature, a sentence, then a tool call streamed in pieces.
    const TOOL_ROUND: &str = r#"event: message_start
data: {"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":12,"cache_creation_input_tokens":900,"cache_read_input_tokens":0,"output_tokens":1}}}

event: content_block_start
data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}

event: content_block_delta
data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Need the web."}}

event: content_block_delta
data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig=="}}

event: content_block_stop
data: {"type":"content_block_stop","index":0}

event: content_block_start
data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}

event: content_block_delta
data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Let me check."}}

event: content_block_stop
data: {"type":"content_block_stop","index":1}

event: content_block_start
data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_1","name":"web_search","input":{}}}

event: content_block_delta
data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"query\": \"Ist"}}

event: content_block_delta
data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"anbul\"}"}}

event: content_block_stop
data: {"type":"content_block_stop","index":2}

event: message_delta
data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":40}}

event: message_stop
data: {"type":"message_stop"}

"#;

    #[test]
    fn a_tool_round_keeps_thinking_and_returns_only_text() {
        let mut state = ToolState::default();
        let mut shown = String::new();
        for event in events(TOOL_ROUND) {
            if let Some(text) = state.consume(&event).unwrap() { shown += &text; }
        }
        assert_eq!(shown, "Let me check.");
        let round = state.result().unwrap();
        assert_eq!(round.content[0], json!({"type": "thinking", "thinking": "Need the web.", "signature": "sig=="}));
        assert_eq!(round.tools.len(), 1);
        assert_eq!(round.tools[0].input, json!({"query": "Istanbul"}));
        assert_eq!(round.tools[0].arguments, "{\"query\": \"Istanbul\"}");
        assert_eq!(state.usage, Usage { input_tokens: 12, cache_creation_input_tokens: 900, cache_read_input_tokens: 0, output_tokens: 40, cost_usd: None });
    }

    #[test]
    fn a_tool_without_arguments_has_empty_input_and_mismatched_stops_are_refused() {
        let round = TOOL_ROUND.replace(r#"{\"query\": \"Ist"#, "").replace(r#"anbul\"}"#, "");
        let mut state = ToolState::default();
        for event in events(&round) { state.consume(&event).unwrap(); }
        assert_eq!(state.result().unwrap().tools[0].input, json!({}));

        let wrong_stop = TOOL_ROUND.replace(r#""stop_reason":"tool_use""#, r#""stop_reason":"end_turn""#);
        let mut state = ToolState::default();
        for event in events(&wrong_stop) { state.consume(&event).unwrap(); }
        assert!(matches!(state.result(), Err(ChatError::InvalidToolInput)));
    }

    #[test]
    fn an_unfinished_or_failing_stream_is_an_error() {
        let mut state = ToolState::default();
        for event in events(TOOL_ROUND).into_iter().take(5) { state.consume(&event).unwrap(); }
        assert!(matches!(state.result(), Err(ChatError::InterruptedStream)));
        let mut text = TextState::default();
        let error = events("event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\"}}\n\n");
        assert!(matches!(text.consume(&error[0]), Err(ChatError::StreamError)));
    }

    #[test]
    fn the_body_marks_the_last_tool_the_stable_system_and_the_newest_message() {
        let messages = vec![json!({"role": "user", "content": "first"}), json!({"role": "assistant", "content": "ok"}), json!({"role": "user", "content": "second"})];
        let tools = vec![json!({"name": "a", "input_schema": {"type": "object"}}), json!({"name": "b", "input_schema": {"type": "object"}})];
        let body = body("claude-haiku-5-5", "Be brief.", "Time: noon", &messages, &tools, true, &Levels::default());
        assert_eq!(body, json!({
            "max_tokens": 16000, "model": "claude-haiku-5-5", "stream": true,
            "output_config": {"effort": "medium"},
            "system": [{"type": "text", "text": "Be brief.", "cache_control": {"type": "ephemeral"}}, {"type": "text", "text": "Time: noon"}],
            "tools": [{"name": "a", "input_schema": {"type": "object"}}, {"name": "b", "input_schema": {"type": "object"}, "cache_control": {"type": "ephemeral"}}],
            "messages": [{"role": "user", "content": "first"}, {"role": "assistant", "content": "ok"},
                         {"role": "user", "content": [{"type": "text", "text": "second", "cache_control": {"type": "ephemeral"}}]}],
        }));
        // Keys are sorted, so equal requests are equal bytes.
        assert!(serde_json::to_string(&body).unwrap().starts_with("{\"max_tokens\":16000,\"messages\":"));
    }

    #[test]
    fn a_plain_prompt_is_not_marked_and_an_old_model_gets_no_effort() {
        let body = body("claude-3-5-haiku-latest", "", "", &[json!({"role": "user", "content": "hi"})], &[], false, &Levels::default());
        assert_eq!(body, json!({"max_tokens": 16000, "model": "claude-3-5-haiku-latest", "stream": true, "messages": [{"role": "user", "content": "hi"}]}));
        assert_eq!(system_blocks("", "ctx"), vec![json!({"type": "text", "text": "ctx"})]);
        assert_eq!(system_blocks("base", "  "), vec![json!({"type": "text", "text": "base  ", "cache_control": {"type": "ephemeral"}})]);
    }
}
