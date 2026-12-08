//! The Mac's explicit artwork URL command. An absent provider app is a successful null result.
use super::{error::CommandResult, Engine};
use base64::Engine as _;
use serde_json::Value;
use std::sync::Arc;
pub fn provider_name(value: &str) -> Option<&str> {
    let name = value.trim();
    (!name.is_empty()
        && name.chars().count() <= 60
        && !name.starts_with('.')
        && !name
            .chars()
            .any(|c| "/:\\".contains(c) || c.is_control() || ('\u{7f}'..='\u{9f}').contains(&c)))
    .then_some(name)
}
pub fn image_uri(bytes: &[u8]) -> Option<String> {
    let mime = if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        "image/png"
    } else if bytes.starts_with(&[255, 216, 255]) {
        "image/jpeg"
    } else if bytes.len() >= 12 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        "image/webp"
    } else {
        return None;
    };
    Some(format!(
        "data:{mime};base64,{}",
        base64::engine::general_purpose::STANDARD.encode(bytes)
    ))
}
pub async fn invoke(engine: &Arc<Engine>, command: &str, args: &Value) -> Option<CommandResult> {
    Some(match command {
        "get_provider_app_icon" => {
            let name = args["provider"]
                .as_str()
                .and_then(provider_name)
                .map(str::to_owned);
            let platform = engine.platform.clone();
            Ok(match name {
                Some(name) => tokio::task::spawn_blocking(move || {
                    platform
                        .installed_apps()
                        .into_iter()
                        .find(|a| a.name.eq_ignore_ascii_case(&name))
                        .and_then(|a| platform.app_icon(&a.exe))
                })
                .await
                .ok()
                .flatten()
                .map(Value::from)
                .unwrap_or(Value::Null),
                None => Value::Null,
            })
        }
        _ => return None,
    })
}
#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::{tests::engine, Surface};
    use serde_json::json;
    #[tokio::test]
    async fn artwork_and_provider_null_contract() {
        let (_, engine, dir) = engine();
        for args in [
            json!({}),
            json!({"provider":"missing"}),
            json!({"provider":"../unsafe"}),
        ] {
            assert_eq!(
                engine
                    .invoke("get_provider_app_icon", args, Surface::Main)
                    .await
                    .unwrap(),
                Value::Null
            );
        }
        assert!(image_uri(b"text").is_none());
        assert!(image_uri(b"\x89PNG\r\n\x1a\n")
            .unwrap()
            .starts_with("data:image/png;base64,"));
        std::fs::remove_dir_all(dir).unwrap();
    }
}
