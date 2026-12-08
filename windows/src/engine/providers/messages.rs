//! The neutral conversation the callers pass in, checked before either provider sees it, as
//! `CommandToolContext.canonicalMessages` and `anthropicMessages` in Sources/Sayzen/CommandToolContext.swift do.
//!
//! A message is `{role, content}` with `content` a string or text blocks (a user's may carry base64 images); a
//! tool round is an assistant message with OpenAI-style `tool_calls` followed by one `{role: "tool"}` per call.

use super::client::ChatError;
use serde_json::{json, Map, Value};

pub fn canonical(messages: &[Value]) -> Result<Vec<Value>, ChatError> {
    let invalid = || ChatError::InvalidResponse;
    let mut pending: Vec<String> = Vec::new();
    let mut output = Vec::with_capacity(messages.len());
    for message in messages {
        let role = message.get("role").and_then(Value::as_str).ok_or_else(invalid)?;
        if let Some(calls) = message.get("tool_calls") {
            let calls = calls.as_array().ok_or_else(invalid)?;
            let content_empty = message.get("content").is_none_or(Value::is_null);
            if role != "assistant" || !pending.is_empty() || calls.is_empty() || !content_empty { return Err(invalid()); }
            let mut clean = Vec::new();
            for call in calls {
                let id = call.get("id").and_then(Value::as_str).filter(|id| !id.is_empty() && id.len() <= 256).ok_or_else(invalid)?;
                let function = call.get("function").filter(|_| call.get("type").and_then(Value::as_str) == Some("function")).ok_or_else(invalid)?;
                let name = function.get("name").and_then(Value::as_str).filter(|n| !n.is_empty() && n.len() <= 128).ok_or_else(invalid)?;
                let arguments = function.get("arguments").and_then(Value::as_str).ok_or_else(invalid)?;
                let parsed: Option<Value> = serde_json::from_str(arguments).ok();
                if !parsed.is_some_and(|value| value.is_object()) || pending.iter().any(|p| p == id) { return Err(invalid()); }
                pending.push(id.to_owned());
                clean.push(json!({"id": id, "type": "function", "function": {"name": name, "arguments": arguments}}));
            }
            output.push(json!({"role": "assistant", "content": null, "tool_calls": clean}));
            continue;
        }
        if role == "tool" {
            let id = message.get("tool_call_id").and_then(Value::as_str).ok_or_else(invalid)?;
            let content = message.get("content").and_then(Value::as_str).ok_or_else(invalid)?;
            if pending.first().map(String::as_str) != Some(id) { return Err(invalid()); }
            pending.remove(0);
            output.push(json!({"role": "tool", "tool_call_id": id, "content": content}));
            continue;
        }
        let content = message.get("content").ok_or_else(invalid)?;
        if !pending.is_empty() || !["user", "assistant", "system", "developer"].contains(&role) { return Err(invalid()); }
        match content {
            Value::String(_) => {}
            Value::Array(blocks) => {
                let valid = |block: &Value| match block.get("type").and_then(Value::as_str) {
                    Some("text") => block.get("text").is_some_and(Value::is_string),
                    Some("image") => role == "user" && block.get("source").is_some_and(Value::is_object),
                    _ => false,
                };
                if blocks.is_empty() || !blocks.iter().all(valid) { return Err(invalid()); }
            }
            _ => return Err(invalid()),
        }
        output.push(json!({"role": role, "content": content}));
    }
    if !pending.is_empty() { return Err(invalid()); }
    Ok(output)
}

/// The same conversation as the Messages API takes it: tool calls become `tool_use` blocks and consecutive results
/// one user message of `tool_result` blocks.
pub fn anthropic(messages: &[Value]) -> Result<Vec<Value>, ChatError> {
    let mut result: Vec<Value> = Vec::new();
    for message in canonical(messages)? {
        if let Some(calls) = message.get("tool_calls").and_then(Value::as_array) {
            let content = calls.iter().map(|call| {
                let input: Value = serde_json::from_str(call["function"]["arguments"].as_str().unwrap_or("{}")).unwrap_or_else(|_| json!({}));
                json!({"type": "tool_use", "id": call["id"], "name": call["function"]["name"], "input": input})
            }).collect::<Vec<_>>();
            result.push(json!({"role": "assistant", "content": content}));
        } else if message["role"] == "tool" {
            let block = json!({"type": "tool_result", "tool_use_id": message["tool_call_id"], "content": message["content"]});
            let joins = result.last().is_some_and(|last| last["role"] == "user"
                && last["content"].as_array().is_some_and(|blocks| blocks.iter().all(|b| b["type"] == "tool_result")));
            if joins {
                if let Some(blocks) = result.last_mut().and_then(|last| last["content"].as_array_mut()) { blocks.push(block); }
            } else {
                result.push(json!({"role": "user", "content": [block]}));
            }
        } else {
            result.push(message);
        }
    }
    Ok(result)
}

/// Whether a tool's result reports a failure, as both Swift clients' `isToolError` read it.
pub fn is_tool_error(result: &str) -> bool {
    let trimmed = result.trim();
    let lower = trimmed.to_lowercase();
    if lower.starts_with("error:") || lower.starts_with("tool reported an error:") { return true; }
    let Ok(Value::Object(object)) = serde_json::from_str::<Value>(trimmed) else { return false };
    if object.get("is_error") == Some(&Value::Bool(true)) || object.get("isError") == Some(&Value::Bool(true)) { return true; }
    matches!(object.get("error"), Some(error) if !error.is_null() && error != &Value::Bool(false))
}

/// A copy with every object's keys sorted, as `JSONSerialization`'s `.sortedKeys` writes request bodies: equal
/// requests are then equal bytes, which prompt caching and the tests rely on.
pub fn sorted(value: &Value) -> Value {
    match value {
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            Value::Object(keys.into_iter().map(|key| (key.clone(), sorted(&map[key]))).collect::<Map<_, _>>())
        }
        Value::Array(items) => Value::Array(items.iter().map(sorted).collect()),
        other => other.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn round() -> Vec<Value> {
        vec![
            json!({"role": "user", "content": "weather?"}),
            json!({"role": "assistant", "content": null, "tool_calls": [
                {"id": "a", "type": "function", "function": {"name": "web", "arguments": "{\"q\":\"x\"}"}},
                {"id": "b", "type": "function", "function": {"name": "web", "arguments": "{}"}}]}),
            json!({"role": "tool", "tool_call_id": "a", "content": "sunny"}),
            json!({"role": "tool", "tool_call_id": "b", "content": "Error: offline"}),
        ]
    }

    #[test]
    fn tool_rounds_become_tool_use_and_one_result_message() {
        let messages = anthropic(&round()).unwrap();
        assert_eq!(messages.len(), 3);
        assert_eq!(messages[1]["content"][0], json!({"type": "tool_use", "id": "a", "name": "web", "input": {"q": "x"}}));
        assert_eq!(messages[2]["content"].as_array().unwrap().len(), 2);
        assert_eq!(messages[2]["content"][1]["tool_use_id"], "b");
    }

    #[test]
    fn unpaired_or_malformed_rounds_are_refused() {
        let mut missing = round();
        missing.pop();
        assert!(canonical(&missing).is_err());
        let mut swapped = round();
        swapped.swap(2, 3);
        assert!(canonical(&swapped).is_err());
        assert!(canonical(&[json!({"role": "assistant", "content": [{"type": "image", "source": {}}]})]).is_err());
        assert!(canonical(&[json!({"role": "robot", "content": "x"})]).is_err());
        assert!(canonical(&[json!({"role": "user", "content": [{"type": "image", "source": {"type": "base64"}}, {"type": "text", "text": "x"}]})]).is_ok());
    }

    #[test]
    fn tool_errors_are_read_like_the_mac() {
        assert!(is_tool_error("  Error: no"));
        assert!(is_tool_error("Tool reported an error: x"));
        assert!(is_tool_error(r#"{"isError": true}"#));
        assert!(is_tool_error(r#"{"error": "boom"}"#));
        assert!(!is_tool_error(r#"{"error": null, "ok": 1}"#));
        assert!(!is_tool_error(r#"{"error": false}"#));
        assert!(!is_tool_error("fine"));
    }
}
