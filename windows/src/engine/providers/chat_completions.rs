//! Chat Completions for OpenAI and OpenRouter: the request body and the stream's state, as `ChatCompletionClient`
//! and `ChatCompletionStreamState` in Sources/Sayzen/ChatCompletionClient.swift.

use super::client::{ChatError, Provider, ToolCall, Usage};
use super::sse::Event;
use base64::Engine as _;
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;

pub const MAX_COMPLETION_TOKENS: u32 = 16_000;

/// The system message is `system` then `context`, as one text. OpenAI caches a stable prefix by itself, so the part
/// that changes comes last; OpenRouter passes Anthropic's cache marker through on a system message's text parts, so
/// an Anthropic model there is told where that part begins.
pub fn system_message(provider: Provider, model: &str, system: &str, context: &str) -> Option<Value> {
    let text = format!("{system}{context}");
    if text.is_empty() { return None; }
    let anthropic = model.starts_with("anthropic/") || model.starts_with("~anthropic/");
    let parts = if provider == Provider::OpenRouter && anthropic { super::anthropic::system_blocks(system, context) } else { vec![] };
    Some(json!({"role": "system", "content": if parts.is_empty() { Value::String(text) } else { Value::Array(parts) }}))
}

/// Anthropic-shaped tool definitions (`name`, `description`, `input_schema`) as functions.
pub fn convert_tools(tools: &[Value]) -> Result<Vec<Value>, ChatError> {
    if tools.len() > 128 { return Err(ChatError::InvalidToolInput); }
    tools.iter().map(|tool| {
        let name = tool.get("name").and_then(Value::as_str).filter(|n| !n.is_empty()).ok_or(ChatError::InvalidToolInput)?;
        let schema = tool.get("input_schema").filter(|s| s.is_object()).ok_or(ChatError::InvalidToolInput)?;
        let mut function = Map::new();
        function.insert("name".into(), name.into());
        function.insert("parameters".into(), schema.clone());
        if let Some(description) = tool.get("description").and_then(Value::as_str) { function.insert("description".into(), description.into()); }
        Ok(json!({"type": "function", "function": function}))
    }).collect()
}

const IMAGE_TYPES: [&str; 4] = ["image/png", "image/jpeg", "image/gif", "image/webp"];

pub fn convert_messages(messages: &[Value]) -> Result<Vec<Value>, ChatError> {
    if messages.is_empty() { return Err(ChatError::InvalidResponse); }
    super::messages::canonical(messages)?.into_iter().map(|message| {
        if message["role"] == "tool" || message.get("tool_calls").is_some() { return Ok(message); }
        let role = message["role"].as_str().unwrap_or_default().to_owned();
        if let Some(text) = message["content"].as_str() { return Ok(json!({"role": role, "content": text})); }
        let blocks = message["content"].as_array().filter(|b| !b.is_empty()).ok_or(ChatError::InvalidResponse)?;
        let content = blocks.iter().map(|block| {
            if block["type"] == "text" {
                if let Some(text) = block["text"].as_str() { return Ok(json!({"type": "text", "text": text})); }
            }
            let source = &block["source"];
            let mime = source["media_type"].as_str().filter(|m| IMAGE_TYPES.contains(m));
            let encoded = source["data"].as_str().filter(|d| d.len() <= 7_000_000);
            let (true, true, Some(mime), Some(encoded)) = (role == "user", block["type"] == "image" && source["type"] == "base64", mime, encoded) else {
                return Err(ChatError::InvalidResponse);
            };
            let data = base64::engine::general_purpose::STANDARD.decode(encoded).map_err(|_| ChatError::InvalidResponse)?;
            if data.is_empty() || data.len() > 5_000_000 { return Err(ChatError::InvalidResponse); }
            Ok(json!({"type": "image_url", "image_url": {"url": format!("data:{mime};base64,{encoded}")}}))
        }).collect::<Result<Vec<_>, _>>()?;
        Ok(json!({"role": role, "content": content}))
    }).collect()
}

pub fn body(provider: Provider, model: &str, conversation: &[Value], tools: &[Value], effort: Option<&str>) -> Value {
    let mut payload = Map::new();
    payload.insert("model".into(), model.into());
    payload.insert("messages".into(), Value::Array(conversation.to_vec()));
    payload.insert("stream".into(), true.into());
    payload.insert("max_completion_tokens".into(), MAX_COMPLETION_TOKENS.into());
    if provider == Provider::OpenAI { payload.insert("store".into(), false.into()); }
    if let Some(effort) = effort { payload.insert("reasoning_effort".into(), effort.into()); }
    if !tools.is_empty() { payload.insert("tools".into(), Value::Array(tools.to_vec())); }
    super::messages::sorted(&Value::Object(payload))
}

#[derive(Default)]
struct PendingTool { id: String, name: String, arguments: String }

/// One streamed round. Reasoning is replayed to its provider, never shown as answer text.
#[derive(Default)]
pub struct State {
    pub text: String,
    pub completed: bool,
    finish_reason: Option<String>,
    tools: BTreeMap<u64, PendingTool>,
    reasoning_details: Vec<Map<String, Value>>,
    saw_reasoning_details: bool,
    reasoning_strings: BTreeMap<String, String>,
    received: usize,
    reasoning_bytes: usize,
    preserve_reasoning: bool,
    pub usage: Option<Usage>,
}

pub struct Round {
    /// The assistant message, replayed as it is in the next request.
    pub assistant: Value,
    pub tools: Vec<ToolCall>,
}

impl State {
    pub fn new(preserve_reasoning: bool) -> Self { Self { preserve_reasoning, ..Self::default() } }

    pub fn consume(&mut self, event: &Event) -> Result<Option<String>, ChatError> {
        if self.completed { return Err(ChatError::InvalidResponse); }
        if event.name == "error" { return Err(ChatError::StreamError); }
        if event.data.trim() == "[DONE]" {
            if self.finish_reason.is_none() { return Err(ChatError::InterruptedStream); }
            self.completed = true;
            return Ok(None);
        }
        self.received += event.data.len();
        if self.received > 8_000_000 { return Err(ChatError::ResponseTooLarge); }
        let value: Value = serde_json::from_str(&event.data).map_err(|_| ChatError::InvalidResponse)?;
        let Value::Object(value) = value else { return Err(ChatError::InvalidResponse) };
        if value.get("error").is_some_and(|e| !e.is_null()) { return Err(ChatError::StreamError); }
        // Usage arrives in a frame of its own, when the provider reports it (OpenRouter does, with the cost).
        if let Some(usage) = value.get("usage").filter(|u| u.is_object()) { self.usage = Some(Usage::from_chat_completions(usage)); }
        let choices = value.get("choices").and_then(Value::as_array).ok_or(ChatError::InvalidResponse)?;
        let mut fragment = String::new();
        for choice in choices.iter().filter(|c| c.get("index").and_then(Value::as_i64).unwrap_or(0) == 0) {
            let delta = choice.get("delta").and_then(Value::as_object).ok_or(ChatError::InvalidResponse)?;
            let string = |key: &str| delta.get(key).and_then(Value::as_str).unwrap_or("");
            let (content, refusal) = (string("content"), string("refusal"));
            let tool_deltas: &[Value] = delta.get("tool_calls").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
            let details: Vec<Map<String, Value>> = delta.get("reasoning_details").and_then(Value::as_array)
                .map(|list| list.iter().filter_map(|d| d.as_object().cloned()).collect()).unwrap_or_default();
            // OpenRouter's final accounting frame repeats finish_reason with an empty delta.
            if self.finish_reason.is_some() && (!content.is_empty() || !refusal.is_empty() || !tool_deltas.is_empty() || !details.is_empty()) {
                return Err(ChatError::InvalidResponse);
            }
            fragment.push_str(content);
            fragment.push_str(refusal);
            self.text.push_str(content);
            self.text.push_str(refusal);
            if self.text.len() > 1_000_000 { return Err(ChatError::ResponseTooLarge); }
            for item in tool_deltas {
                let index = item.get("index").and_then(Value::as_u64).filter(|i| *i < 12).ok_or(ChatError::InvalidToolInput)?;
                if item.get("type").is_some_and(|t| t != "function") { return Err(ChatError::InvalidToolInput); }
                let tool = self.tools.entry(index).or_default();
                if let Some(id) = item.get("id").and_then(Value::as_str) {
                    if !tool.id.is_empty() && tool.id != id { return Err(ChatError::InvalidToolInput); }
                    tool.id = id.to_owned();
                }
                if let Some(function) = item.get("function") {
                    tool.name.push_str(function.get("name").and_then(Value::as_str).unwrap_or(""));
                    tool.arguments.push_str(function.get("arguments").and_then(Value::as_str).unwrap_or(""));
                }
                if tool.id.len() > 256 || tool.name.len() > 128 || tool.arguments.len() > 512_000 { return Err(ChatError::ResponseTooLarge); }
            }
            if self.preserve_reasoning {
                if delta.contains_key("reasoning_details") { self.saw_reasoning_details = true; }
                self.reasoning_bytes += serde_json::to_vec(&details).map(|bytes| bytes.len()).unwrap_or(0);
                self.append_reasoning(details);
                for key in ["reasoning", "reasoning_content"] {
                    if let Some(text) = delta.get(key).and_then(Value::as_str) {
                        self.reasoning_strings.entry(key.to_owned()).or_default().push_str(text);
                        self.reasoning_bytes += text.len();
                    }
                }
                if self.reasoning_bytes > 1_000_000 { return Err(ChatError::ResponseTooLarge); }
            }
            if let Some(reason) = choice.get("finish_reason").and_then(Value::as_str) {
                if self.finish_reason.as_deref().is_some_and(|known| known != reason) { return Err(ChatError::InvalidResponse); }
                self.finish_reason = Some(reason.to_owned());
            }
        }
        Ok((!fragment.is_empty()).then_some(fragment))
    }

    /// Streaming indices can all be zero, so adjacent text or summary fragments of one logical block are joined;
    /// opaque encrypted blobs stay separate.
    fn append_reasoning(&mut self, fragments: Vec<Map<String, Value>>) {
        let compatible = |a: Option<&Value>, b: Option<&Value>| {
            let (a, b) = (a.and_then(Value::as_str).unwrap_or(""), b.and_then(Value::as_str).unwrap_or(""));
            a.is_empty() || b.is_empty() || a == b
        };
        for fragment in fragments {
            let kind = fragment.get("type").and_then(Value::as_str).unwrap_or("").to_owned();
            let joins = ["reasoning.text", "reasoning.summary"].contains(&kind.as_str()) && self.reasoning_details.last().is_some_and(|last| {
                last.get("type").and_then(Value::as_str) == Some(kind.as_str())
                    && compatible(last.get("id"), fragment.get("id")) && compatible(last.get("format"), fragment.get("format"))
            });
            let Some(last) = self.reasoning_details.last_mut().filter(|_| joins) else { self.reasoning_details.push(fragment); continue };
            let field = if kind == "reasoning.text" { "text" } else { "summary" };
            let joined = format!("{}{}", last.get(field).and_then(Value::as_str).unwrap_or(""), fragment.get(field).and_then(Value::as_str).unwrap_or(""));
            last.insert(field.into(), joined.into());
            for (key, value) in fragment {
                let empty = last.get(&key).is_none_or(|v| v.is_null() || v.as_str() == Some(""));
                if empty { last.insert(key, value); }
            }
        }
    }

    pub fn result(&self) -> Result<Round, ChatError> {
        if !self.completed { return Err(ChatError::InterruptedStream); }
        let finish = self.finish_reason.as_deref();
        if finish != Some("stop") && finish != Some("tool_calls") { return Err(ChatError::IncompleteResponse); }
        let tools = self.tools.values().map(|tool| {
            if tool.id.is_empty() || tool.name.is_empty() { return Err(ChatError::InvalidToolInput); }
            let arguments = if tool.arguments.trim().is_empty() { "{}".to_owned() } else { tool.arguments.clone() };
            let input: Value = serde_json::from_str(&arguments).map_err(|_| ChatError::InvalidToolInput)?;
            if !input.is_object() { return Err(ChatError::InvalidToolInput); }
            Ok(ToolCall { id: tool.id.clone(), name: tool.name.clone(), arguments, input })
        }).collect::<Result<Vec<_>, _>>()?;
        // OpenRouter documents a Gemini case: a valid encrypted tool round can end with stop and still continue.
        let encrypted_tool_stop = self.preserve_reasoning && finish == Some("stop") && !tools.is_empty()
            && self.reasoning_details.iter().any(|d| d.get("type").and_then(Value::as_str) == Some("reasoning.encrypted")
                && d.get("data").and_then(Value::as_str).is_some_and(|data| !data.is_empty()));
        if (finish == Some("tool_calls") || encrypted_tool_stop) == tools.is_empty() { return Err(ChatError::InvalidToolInput); }
        let mut assistant = Map::new();
        assistant.insert("role".into(), "assistant".into());
        assistant.insert("content".into(), if self.text.is_empty() { Value::Null } else { self.text.clone().into() });
        if !tools.is_empty() {
            let calls: Vec<Value> = tools.iter().map(|t| json!({"id": t.id, "type": "function", "function": {"name": t.name, "arguments": t.arguments}})).collect();
            assistant.insert("tool_calls".into(), calls.into());
        }
        if self.preserve_reasoning {
            if self.saw_reasoning_details {
                assistant.insert("reasoning_details".into(), Value::Array(self.reasoning_details.iter().cloned().map(Value::Object).collect()));
            }
            for (key, value) in &self.reasoning_strings { assistant.insert(key.clone(), value.clone().into()); }
        }
        Ok(Round { assistant: Value::Object(assistant), tools })
    }
}

impl Usage {
    fn from_chat_completions(usage: &Value) -> Self {
        let number = |value: &Value| value.as_u64().unwrap_or(0);
        let cached = number(&usage["prompt_tokens_details"]["cached_tokens"]);
        Self {
            input_tokens: number(&usage["prompt_tokens"]).saturating_sub(cached),
            cache_read_input_tokens: cached,
            cache_creation_input_tokens: number(&usage["prompt_tokens_details"]["cache_write_tokens"]),
            output_tokens: number(&usage["completion_tokens"]),
            cost_usd: usage.get("cost").and_then(Value::as_f64),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::providers::sse::Decoder;

    fn run(state: &mut State, text: &str) -> Result<String, ChatError> {
        let mut decoder = Decoder::default();
        let mut events = decoder.feed(text.as_bytes())?;
        events.extend(decoder.finish()?);
        let mut shown = String::new();
        for event in events { if let Some(text) = state.consume(&event)? { shown += &text; } }
        Ok(shown)
    }

    #[test]
    fn text_and_a_split_tool_call_are_reassembled() {
        let stream = r#"data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Looking"}}]}

data: {"choices":[{"index":0,"delta":{"content":" it up.","tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"web_search","arguments":"{\"q\":"}}]}}]}

data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"rain\"}"}}]}}]}

data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

data: {"choices":[],"usage":{"prompt_tokens":120,"completion_tokens":30,"prompt_tokens_details":{"cached_tokens":100},"cost":0.00042}}

data: [DONE]

"#;
        let mut state = State::new(false);
        assert_eq!(run(&mut state, stream).unwrap(), "Looking it up.");
        let round = state.result().unwrap();
        assert_eq!(round.tools[0].input, json!({"q": "rain"}));
        assert_eq!(round.assistant, json!({"role": "assistant", "content": "Looking it up.",
            "tool_calls": [{"id": "call_1", "type": "function", "function": {"name": "web_search", "arguments": "{\"q\":\"rain\"}"}}]}));
        assert_eq!(state.usage, Some(Usage { input_tokens: 20, cache_read_input_tokens: 100, cache_creation_input_tokens: 0, output_tokens: 30, cost_usd: Some(0.00042) }));
    }

    #[test]
    fn a_stream_without_a_finish_or_cut_by_length_fails() {
        let mut state = State::new(false);
        assert!(matches!(run(&mut state, "data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\ndata: [DONE]\n\n"), Err(ChatError::InterruptedStream)));
        let mut state = State::new(false);
        run(&mut state, "data: {\"choices\":[{\"delta\":{\"content\":\"a\"},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n").unwrap();
        assert!(matches!(state.result(), Err(ChatError::IncompleteResponse)));
        let mut state = State::new(false);
        assert!(matches!(run(&mut state, "data: {\"error\":{\"message\":\"x\"}}\n\n"), Err(ChatError::StreamError)));
    }

    #[test]
    fn openrouter_reasoning_is_joined_and_replayed_but_never_shown() {
        let stream = r#"data: {"choices":[{"index":0,"delta":{"reasoning":"Hm","reasoning_details":[{"type":"reasoning.text","text":"Hm","index":0}]}}]}

data: {"choices":[{"index":0,"delta":{"reasoning":"m.","reasoning_details":[{"type":"reasoning.text","text":"m.","index":0,"signature":"s"}]}}]}

data: {"choices":[{"index":0,"delta":{"content":"Yes."},"finish_reason":"stop"}]}

data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: [DONE]

"#;
        let mut state = State::new(true);
        assert_eq!(run(&mut state, stream).unwrap(), "Yes.");
        let round = state.result().unwrap();
        assert_eq!(round.assistant["reasoning_details"], json!([{"type": "reasoning.text", "text": "Hmm.", "index": 0, "signature": "s"}]));
        assert_eq!(round.assistant["reasoning"], "Hmm.");
    }

    #[test]
    fn bodies_match_the_mac() {
        let conversation = vec![system_message(Provider::OpenAI, "gpt-6-luna", "Be brief.", " Now: noon").unwrap(), json!({"role": "user", "content": "hi"})];
        let openai = body(Provider::OpenAI, "gpt-6-luna", &conversation, &[], Some("medium"));
        assert_eq!(openai, json!({"model": "gpt-6-luna", "stream": true, "max_completion_tokens": 16000, "store": false, "reasoning_effort": "medium",
            "messages": [{"role": "system", "content": "Be brief. Now: noon"}, {"role": "user", "content": "hi"}]}));
        let routed = system_message(Provider::OpenRouter, "anthropic/claude-sonnet-5.5", "Stable", "Changes").unwrap();
        assert_eq!(routed["content"][0]["cache_control"], json!({"type": "ephemeral"}));
        assert_eq!(system_message(Provider::OpenRouter, "google/gemini-3.5-flash", "Stable", "").unwrap()["content"], "Stable");
        let tools = convert_tools(&[json!({"name": "web", "description": "Search", "input_schema": {"type": "object"}})]).unwrap();
        assert_eq!(tools[0], json!({"type": "function", "function": {"name": "web", "description": "Search", "parameters": {"type": "object"}}}));
        let openrouter = body(Provider::OpenRouter, "openrouter/free", &conversation, &tools, None);
        assert!(openrouter.get("store").is_none() && openrouter.get("reasoning_effort").is_none() && openrouter["tools"].is_array());
    }

    #[test]
    fn pictures_become_data_urls_for_users_only() {
        let picture = json!({"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "iVBORw0KGgo="}});
        let converted = convert_messages(&[json!({"role": "user", "content": [picture, {"type": "text", "text": "what is this"}]})]).unwrap();
        assert_eq!(converted[0]["content"][0], json!({"type": "image_url", "image_url": {"url": "data:image/png;base64,iVBORw0KGgo="}}));
        let svg = json!({"type": "image", "source": {"type": "base64", "media_type": "image/svg+xml", "data": "PHN2Zz4="}});
        assert!(convert_messages(&[json!({"role": "user", "content": [svg]})]).is_err());
        assert!(convert_messages(&[]).is_err());
    }
}
