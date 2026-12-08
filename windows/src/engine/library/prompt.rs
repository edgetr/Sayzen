//! The AI cleanup's instructions for one dictation. They live with the cleanup request in
//! `providers::formatting`, where tests compare them word for word with the Mac's (Sources/Sayzen/FormattingPrompt.swift).

pub use crate::engine::providers::formatting::{style_instruction, system};
