//! Clipboard entries are process-local, bounded, and expire at local midnight.
use chrono::{DateTime, Local};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
#[derive(Clone, Default)]
pub struct Item { pub text: Option<String>, pub files: Vec<String>, pub image: Option<super::recording::ScreenPicture>, pub image_metadata: Option<Value> }
/// Microsoft documents the first two formats; KeePass documents Clipboard Viewer Ignore.
/// https://learn.microsoft.com/en-us/windows/win32/dataxchg/clipboard-formats
/// https://keepass.info/help/kb/faq.html#clip
pub fn private(formats: &HashMap<String, Vec<u8>>) -> bool {
    formats.contains_key("ExcludeClipboardContentFromMonitorProcessing") || formats.contains_key("Clipboard Viewer Ignore") ||
    formats.get("CanIncludeInClipboardHistory").is_some_and(|v| v.len() < 4 || v[..4] == [0,0,0,0])
}
#[derive(Default)]
pub struct History { entries: VecDeque<(DateTime<Local>, Item)> }
impl History {
    pub fn observe(&mut self, formats: &HashMap<String, Vec<u8>>, mut item: Item) {
        self.expire();
        if private(formats) { return; }
        item.text = item.text.filter(|s| !s.is_empty() && s.len() <= 128_000);
        item.files.truncate(20);
        if item.text.is_none() && item.files.is_empty() && item.image.is_none() { return; }
        // History keeps only the preview, never the full copied picture.
        if let Some(image) = &mut item.image {
            use base64::Engine;
            if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(&image.data) {
                if bytes.len()>=24 { item.image_metadata=Some(json!({"width":u32::from_be_bytes(bytes[16..20].try_into().unwrap()),"height":u32::from_be_bytes(bytes[20..24].try_into().unwrap()),"source_type":"PNG","source_bytes":bytes.len()})); }
            }
            image.data.clear();
        }
        self.entries.push_front((Local::now(), item)); self.entries.truncate(50);
    }
    fn expire(&mut self) { let today = Local::now().date_naive(); self.entries.retain(|(date, _)| date.date_naive() == today); }
    pub fn records(&mut self, query: &str) -> Value {
        self.expire(); let mut rows = Vec::new(); let mut thumbnails = 0;
        for (date, item) in &self.entries {
            let searchable = format!("{} {} {}", item.text.as_deref().unwrap_or(""), item.files.join(" "), if item.image.is_some() {"image picture screenshot"} else {""});
            if !searchable.to_lowercase().contains(&query.to_lowercase()) { continue; }
            let mut row = json!({"copied_at":date.to_rfc3339_opts(chrono::SecondsFormat::Secs,true)}); let mut kinds = vec![];
            if let Some(text) = &item.text { kinds.push("text"); row["text"] = text.chars().take(8000).collect::<String>().into(); row["text_truncated"] = (text.chars().count()>8000).into(); }
            if !item.files.is_empty() { kinds.push("files"); row["files"] = json!(item.files.iter().map(|path| json!({"path":path,"name":path.rsplit(['/', '\\']).next().unwrap_or(path)})).collect::<Vec<_>>()); }
            if let Some(image) = &item.image { kinds.push("image"); row["image"] = item.image_metadata.clone().unwrap_or_else(||json!({}));
                if thumbnails < 3 { row["image"]["thumbnail_base64"] = image.thumbnail.split_once(",").map(|(_,b)|b).unwrap_or("").into(); row["image"]["thumbnail_mime"] = image.media_type.clone().into(); thumbnails += 1; }
            }
            row["kinds"] = json!(kinds); rows.push(row);
            if serde_json::to_vec(&rows).unwrap_or_default().len() > 100_000 { rows.pop(); break; }
            if rows.len() == 20 { break; }
        } json!(rows)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::{tests::engine, Platform};
    #[test]
    fn fake_platform_filters_secrets_transients_and_bounds_history() {
        let (platform, _, dir) = engine();
        let mut history = platform.clipboard.lock().unwrap();
        for formats in [HashMap::from([("ExcludeClipboardContentFromMonitorProcessing".into(),vec![])]),HashMap::from([("CanIncludeInClipboardHistory".into(),vec![0,0,0,0])]),HashMap::from([("Clipboard Viewer Ignore".into(),vec![])])] {
            history.observe(&formats,Item{text:Some("secret".into()),..Default::default()});
        }
        assert_eq!(history.records(""),json!([]));
        for i in 0..60 { history.observe(&HashMap::new(),Item{text:Some(format!("copied {i}")),..Default::default()}); }
        assert_eq!(history.entries.len(),50); drop(history);
        let records = platform.clipboard_records(""); assert_eq!(records.as_array().unwrap().len(),20);
        assert_eq!(records[0]["text"],"copied 59"); assert_eq!(records[0]["kinds"],json!(["text"]));
        assert_eq!(platform.clipboard_records("copied 0"),json!([])); assert!(platform.clipboard_image().is_none());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
