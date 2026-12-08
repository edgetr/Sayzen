//! Tool cards are built from MCP result envelopes, not arbitrary JSON, as on the Mac
//! (Sources/Sayzen/ToolCardPayload.swift). Local records are translated only where a card has honest semantics.

use serde_json::{json, Map, Value};

pub fn make(server_id: &str, tool_name: &str, result: &str, is_error: bool) -> Value {
    let parsed: Option<Value> = serde_json::from_str(result).ok();
    if let Some(Value::Object(mut envelope)) = parsed.clone().filter(is_envelope) {
        if is_error { envelope.insert("isError".into(), true.into()); }
        return Value::Object(envelope);
    }
    let mut envelope = Map::new();
    envelope.insert("content".into(), json!([{"type": "text", "text": result}]));
    if let Some(parsed) = &parsed { envelope.insert("structuredContent".into(), parsed.clone()); }
    if is_error {
        envelope.insert("isError".into(), true.into());
        return Value::Object(envelope);
    }
    let records = || parsed.as_ref().and_then(Value::as_array).filter(|rows| rows.iter().all(Value::is_object));
    match (server_id, tool_name) {
        ("sayzen", "search_history") => if let Some(records) = records() {
            let items: Vec<Value> = records.iter().filter_map(history_item).collect();
            if !items.is_empty() { attach(&mut envelope, Value::Array(records.clone()), Value::Array(items), "messages", "list", "Saved history", "Sayzen"); }
        },
        ("system", "clipboard_history") => if let Some(records) = records() {
            let items: Vec<Value> = records.iter().filter_map(clipboard_item).collect();
            if !items.is_empty() { attach(&mut envelope, Value::Array(records.clone()), Value::Array(items), "messages", "list", "Clipboard history", "Sayzen"); }
        },
        ("web", "youtube_summary") => if let Some(record) = parsed.as_ref().filter(|p| p.is_object()) {
            if let Some(item) = video_item(record) { attach(&mut envelope, record.clone(), item, "media", "detail", "YouTube", "YouTube"); }
        },
        _ => {}
    }
    Value::Object(envelope)
}

fn is_envelope(value: &Value) -> bool {
    let Some(object) = value.as_object() else { return false };
    if object.contains_key("structuredContent") || object.contains_key("_meta") || object.get("isError").is_some_and(Value::is_boolean) { return true; }
    object.get("content").and_then(Value::as_array)
        .is_some_and(|content| content.iter().all(|item| item.get("type").is_some_and(Value::is_string)))
}

fn attach(envelope: &mut Map<String, Value>, original: Value, items: Value, kind: &str, shape: &str, title: &str, provider: &str) {
    envelope.insert("structuredContent".into(), json!({"result": original, "items": items}));
    envelope.insert("_meta".into(), json!({"com.sayzen/card": {"kind": kind, "shape": shape, "at": "/items", "title": title, "provider": provider}}));
}

fn text(value: Option<&Value>, limit: usize) -> Option<String> {
    let cleaned = value?.as_str()?.trim();
    (!cleaned.is_empty()).then(|| cleaned.chars().take(limit).collect())
}

fn history_item(record: &Value) -> Option<Value> {
    let snippet = text(record.get("transcript"), 500).or_else(|| text(record.get("answer"), 500))?;
    let mut item = json!({"from": "Local history", "snippet": snippet});
    if let Some(answer) = text(record.get("answer"), 2000) { item["body"] = json!([answer]); }
    if let Some(date) = text(record.get("date"), 100) { item["at"] = date.into(); }
    Some(item)
}

fn clipboard_item(record: &Value) -> Option<Value> {
    let copied = text(record.get("text"), 500);
    let files: Vec<String> = record.get("files").and_then(Value::as_array).into_iter().flatten().filter_map(|file| {
        text(file.get("name"), 200).or_else(|| file.get("path").and_then(Value::as_str)
            .and_then(|p| text(Some(&Value::from(p.rsplit(['/', '\\']).next().unwrap_or(p))), 200)))
    }).collect();
    let image_label = record.get("image").filter(|i| i.is_object()).map(|image| {
        match (image.get("width").and_then(Value::as_i64), image.get("height").and_then(Value::as_i64)) {
            (Some(w), Some(h)) if w > 0 && h > 0 => format!("Copied image · {w} × {h}"),
            _ => "Copied image".to_owned(),
        }
    });
    let snippet = copied.or_else(|| (!files.is_empty()).then(|| files.join(", ").chars().take(500).collect())).or(image_label)?;
    let mut item = json!({"from": "Clipboard", "snippet": snippet});
    if let Some(content) = text(record.get("text"), 2000) { item["body"] = json!([content]); }
    if let Some(date) = text(record.get("copied_at"), 100) { item["at"] = date.into(); }
    if !files.is_empty() { item["attachments"] = files.iter().take(10).map(|name| json!({"name": name})).collect(); }
    Some(item)
}

fn video_item(record: &Value) -> Option<Value> {
    let raw = record.get("url")?.as_str()?;
    let rest = raw.strip_prefix("https://")?;
    let authority = rest.split(['/', '?', '#']).next()?;
    if authority.contains('@') { return None; }
    let host = authority.split(':').next()?.to_lowercase();
    if !["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"].contains(&host.as_str()) { return None; }
    let after = &rest[authority.len()..];
    let path = after.split(['?', '#']).next().unwrap_or("");
    let id = if host == "youtu.be" {
        path.split('/').find(|p| !p.is_empty()).map(str::to_owned)
    } else {
        after.split_once('?').map(|(_, q)| q.split('#').next().unwrap_or(""))
            .and_then(|query| query.split('&').find_map(|pair| pair.strip_prefix("v=").map(str::to_owned)))
    };
    let title = text(record.get("title"), 500)
        .or_else(|| id.as_ref().and_then(|id| text(Some(&Value::from(format!("YouTube video {id}"))), 500)))
        .unwrap_or_else(|| "YouTube video".into());
    let mut item = json!({"kind": "video", "title": title, "url": raw});
    if let Some(id) = id.filter(|i| !i.is_empty()) { item["id"] = id.chars().take(2000).collect::<String>().into(); }
    if let Some(status) = text(record.get("caption_status"), 300) { item["subtitle"] = status.into(); }
    Some(item)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn envelopes_pass_through_and_text_is_wrapped() {
        let envelope = make("x", "y", r#"{"content":[{"type":"text","text":"hi"}]}"#, true);
        assert_eq!(envelope["isError"], true);
        let plain = make("x", "y", "done", false);
        assert_eq!(plain, json!({"content": [{"type": "text", "text": "done"}]}));
        let history = make("sayzen", "search_history", r#"[{"transcript":"hello","date":"2026-10-31"}]"#, false);
        assert_eq!(history["structuredContent"]["items"][0]["snippet"], "hello");
        assert_eq!(history["_meta"]["com.sayzen/card"]["title"], "Saved history");
        let video = make("web", "youtube_summary", r#"{"url":"https://www.youtube.com/watch?v=abc&t=1"}"#, false);
        assert_eq!(video["structuredContent"]["items"]["id"], "abc");
    }
}
