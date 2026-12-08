//! Learning from corrections (`CorrectionLearning.observeInsertion`): after a dictation is pasted, the focused field is
//! read every 200 ms (`Platform::read_field`, UI Automation on Windows), for at most 40 s and only while the same
//! field keeps focus, never a password field, to see whether the person retyped words inside the inserted text. The
//! field's text stays in memory for that comparison only; just the corrected word and what was heard reach the
//! Dictionary (`Library::learn_from_edit`). Assistant answers aren't watched.

use crate::engine::library::corrections::CorrectionObservation;
use crate::engine::Engine;
use serde_json::Value;
use std::sync::Arc;
use std::time::{Duration, Instant};
use uuid::Uuid;

/// Watches the text just pasted. The paste lands a moment after Ctrl+V, and some apps describe their text box only
/// once they have it, so this first waits (up to 2.5 s) for the focused field to hold the inserted text.
pub(super) fn observe(engine: &Arc<Engine>, operation: Uuid, inserted: String, target: super::super::InsertionTarget) {
    if inserted.is_empty() || !engine.settings().get("learn_corrections").and_then(Value::as_bool).unwrap_or(true) { return; }
    let generation = {
        let model = engine.recording.model.lock().unwrap();
        if model.operation != operation { return; }
        model.watch
    };
    let deadline = Instant::now() + Duration::from_secs(40);
    let owner = engine.clone();
    tokio::spawn(async move {
        let current = |engine: &Engine| engine.recording.model.lock().unwrap().watch == generation;
        let mut found = None;
        for _ in 0..25 {
            tokio::time::sleep(Duration::from_millis(100)).await;
            if !current(&owner) || Instant::now() >= deadline { return; }
            // A field that can't be read yet is asked again, as on the Mac: right after a paste it often can't.
            let Some(field) = read(&owner, &target, deadline).await else { continue };
            if let Some(observation) = CorrectionObservation::locate(&inserted, &field.value, field.caret, Instant::now()) {
                found = Some((field.owner, observation));
                break;
            }
        }
        let Some((field_owner, mut observation)) = found else { return };
        while observation.is_active() {
            tokio::time::sleep(Duration::from_millis(200)).await;
            if !current(&owner) || Instant::now() >= deadline { return; }
            let field = read(&owner, &target, deadline).await;
            let matches = field.as_ref().is_some_and(|f| f.owner == field_owner);
            let Some(edited) = observation.update(field.as_ref().map(|f| f.value.as_str()), matches, Instant::now()) else { continue };
            if owner.library.learn_from_edit(&owner, &observation.inserted_text, &edited, observation.starts_sentence()) { break; }
        }
    });
}

async fn read(engine: &Arc<Engine>, target: &super::super::InsertionTarget, deadline: Instant) -> Option<super::FocusedField> {
    let platform = engine.platform.clone();
    let target = target.clone();
    tokio::task::spawn_blocking(move || platform.read_field(&target, deadline)).await.ok().flatten()
}
