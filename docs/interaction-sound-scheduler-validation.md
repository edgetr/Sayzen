# Delayed interaction cue scheduling

A dated record from 2026-10-21, not current rules; see AGENTS.md.

`InteractionSoundScheduler` schedules independent MainActor cue closures after unsigned millisecond delays. Enqueueing a later cue does not cancel an older one. The caller checks interaction preferences before enqueueing; only explicit `cancelAll` invalidates pending work. A generation fence and task cancellation check make even a successfully resumed cancellation-ignoring sleeper inert after shutdown. The full UInt64 millisecond range converts through seconds and remainder without overflowing an Int64 millisecond value.

Four headless fixtures passed in the integrated run, using injected continuations instead of real time or audio output: independent deadlines/new enqueues; a resumed old sleeper cancelled before callback with a new generation; all-cue shutdown; and UInt64.max/sleeper failure. These tests instantiate no `AVAudioPlayer`, microphone or native window.

Read-only integration review confirmed `InteractionSoundPlayer.play(afterMilliseconds:)` enqueues delayed cues independently and `stopAll` cancels pending work before clearing players. The coordinator checks preferences before enqueueing and fences recording callbacks/synchronization on shutdown. These scheduler fixtures establish neither physical playback nor real-device timing acceptance.
