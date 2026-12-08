# Recording pipeline verification

The Rust engine now carries `InsertionTarget { window, field }` from recording start through dictation and Commands Paste. `window` is the foreground HWND; `field` is an opaque UI Automation runtime ID, kept only for this turn. No field contents are captured for identity. Unknown identity, password state, editability or focus refuses insertion and uses the existing clipboard fallback and `text-copied` notice. Sayzen's own editor is fenced too.

`Platform::insert_target` accepts that target and a shared `Cancellation`; the async owner cancels it on drop, and operation replacement cancels it synchronously. Native insertion checks after preparation, before clipboard mutation, and immediately before SendInput. Input already submitted to Windows cannot be recalled.

`Platform::read_field(target, deadline)` checks focus, editability, password state and identity before `CurrentValue`. Its 40-second deadline includes initial paste discovery. Only dictation starts correction learning. The unguarded value reader is test-only.

Clipboard copy and insertion share a real hidden owner window. Replacement and rollback HGLOBAL buffers are allocated before clearing. Failed publication restores prior contents and returns failure; formats that cannot be safely preserved refuse before clearing. The transaction test injects publication failure. An OS failure during rollback is returned too; Windows provides no atomic replace-all-formats transaction. Privacy exclusion formats are written on durable copies as well as temporary paste leases.

History access and append prune already loaded recordings, and startup installs a six-hour pruning task, matching `WebCoordinator.swift`. Text remains. Zero days means forever; negative means never, matching the existing settings contract.

Whisper uses a four-slot queue with nonblocking admission. Every recording transcription carries a cancellation identity. Aborting live/final transcription cancels that identity; obsolete queued work is skipped and running inference gets `FullParams::set_abort_callback_safe`. Queue-full load/unload requests report failure rather than leaving preparation stuck or deleting a loaded model. `whisper.rs` now delegates to `speech.rs`'s retained context/state owner through a concrete synchronous cancellation callback. Both context and state construction failures retry CPU; a 24,000-sample silent warm-up completes before readiness, and the actual backend is reported. The two inference implementations are unified. See [`cpu-speech-verification.md`](cpu-speech-verification.md) for the silent laptop results and remaining acceptance.

## Automated evidence

Run from `windows/`:

- `cargo test`: 271 engine tests, including seven new regression tests.
- `cargo check --target x86_64-pc-windows-msvc --no-default-features`: UIA and clipboard shell type-check; excludes whisper.cpp.
- A temporary Mac harness also type-checks the actual `speech.rs` and `whisper.rs` with whisper-rs 0.16 and raw API enabled. This checks inference and callback types, not Windows GPU behavior.

The six defect-focused regression tests are `insertion_refuses_a_changed_window_or_field`, `failed_publication_restores_previous_contents`, `watcher_refuses_other_fields_and_expired_reads`, `cancelled_blocking_insertion_has_no_side_effects`, `retention_prunes_loaded_history_before_reads_and_appends`, and `obsolete_jobs_are_skipped_and_queue_is_bounded`. An additional pipeline test, `dictation_keeps_its_starting_field_through_transcription`, verifies capture-to-fallback behavior. Each of the six defect-focused tests was checked with its corresponding guard/rollback disabled, then restored and run green. This is mutation evidence, not a claim that new API-dependent tests compiled unchanged at the review commit.

## Laptop acceptance (silent)

Use audio files as pipeline input; do not play sounds or speech through speakers.

1. Begin dictation in Notepad, switch to another app before transcription finishes: no typing; clipboard holds transcript and the notice appears. Repeat with two fields in the same browser window, then Commands Paste. Test the unchanged original field and Sayzen's own editor as positive controls.
2. Try a password field and a UIA provider without runtime identity: no typed text and no correction value read. With a normal field, correct a dictated word, then switch fields with identical text: only the original focused field can teach. Confirm reads end at 40 seconds.
3. Copy existing Unicode/rich text, then invoke Sayzen Copy and fallback. Confirm correct text and clipboard privacy/history exclusions. Hold the clipboard open in a test process to force contention: old contents survive and the call reports failure. Inject a SetClipboardData failure in a debug build to verify rollback. Unsupported bitmap/metafile formats should refuse without erasing them.
4. Cancel while clipboard acquisition/preparation is blocked; release the blocker: no late paste or clipboard replacement. Repeat Commands Paste and rapid replacement/cancellation.
5. Keep Sayzen running while audio becomes older than retention. Open History and append another recording; expired files disappear while text stays. Verify the periodic prune at the six-hour boundary. Never keeps no new audio; Forever keeps it.
6. With the speech feature enabled, queue repeated live/final transcriptions, cancel and restart rapidly. Confirm obsolete queued jobs skip, active CPU/GPU inference aborts, queue admission remains bounded, and the latest valid job completes. Check model load/unload under queue saturation and CPU fallback, plus dynamic GPU backend loading alongside the laptop agent's changes.

## API references

- [Microsoft OpenClipboard](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-openclipboard): a null HWND followed by EmptyClipboard causes SetClipboardData failure.
- [Microsoft SetClipboardData](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setclipboarddata): owner requirement, movable memory, and ownership transfer only after success.
- [Microsoft GetRuntimeId](https://learn.microsoft.com/en-us/windows/win32/api/uiautomationclient/nf-uiautomationclient-iuiautomationelement-getruntimeid): opaque desktop-local identity, reusable over time; kept only within a turn here.
- [Microsoft CurrentIsPassword](https://learn.microsoft.com/en-us/windows/win32/api/uiautomationclient/nf-uiautomationclient-iuiautomationelement-get_currentispassword): secure-field property.
- [Microsoft SendInput](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-sendinput): returned input count, held-key interference and UIPI limits.
- [whisper-rs 0.16 abort callback](https://docs.rs/whisper-rs/0.16.0/whisper_rs/struct.FullParams.html#method.set_abort_callback_safe): a closure returning true aborts inference.
