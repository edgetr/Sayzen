use serde_json::{json, Value};
use std::fmt;

/// An error a page receives through `window.__sayzenReject`, in the shape the Mac engine sends
/// (`LocalCommandError` in Sources/Sayzen/AppBackend.swift).
#[derive(Debug, Clone)]
pub struct CommandError {
    pub message: String,
    pub kind: &'static str,
    pub code: &'static str,
    pub retryable: bool,
}

impl CommandError {
    pub fn invalid(message: impl Into<String>) -> Self {
        Self { message: message.into(), kind: "validation", code: "invalid", retryable: false }
    }
    pub fn coded(message: impl Into<String>, code: &'static str) -> Self {
        Self { message: message.into(), kind: "validation", code, retryable: false }
    }
    pub fn storage(message: impl Into<String>, code: &'static str) -> Self {
        Self { message: message.into(), kind: "storage", code, retryable: false }
    }
    pub fn forbidden(message: impl Into<String>) -> Self {
        Self { message: message.into(), kind: "validation", code: "forbidden", retryable: false }
    }
    /// A command the Windows engine does not have yet. Pages show the message like any other failure.
    pub fn not_ported(command: &str) -> Self {
        Self { message: format!("{command} is not available on Windows yet."), kind: "system", code: "not_ported", retryable: false }
    }
    pub fn payload(&self) -> Value {
        json!({ "kind": self.kind, "code": self.code, "message": self.message, "retryable": self.retryable })
    }
}

impl fmt::Display for CommandError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.write_str(&self.message) }
}

impl std::error::Error for CommandError {}

pub type CommandResult = Result<Value, CommandError>;
