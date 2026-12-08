# What the interface still lacks

What Sayzen's interface doesn't do yet, with the engine commands and events each item uses, in priority order.
Nothing is listed now: every gap found so far has been built. Add new ones here as they are found.

How to write an item:

- **Commands** are `invoke(name, args)` calls through `window.sayzen` (`web/src/lib/bridge.ts`). The Swift side is
  `Sources/Sayzen/AppBackend.swift`, `WebCoordinator.swift`, `MCPRuntime.swift` and `AgentRuntime.swift`.
- **Events** arrive through `listen(name, handler)`.
- **Priority**: **P0** = needed to use the app at all; **P1** = expected for daily use; **P2** = nice to have.
- One row per gap, under the screen it belongs to: | Missing | Commands / events | Priority |.

## Notifications

The toast page shows: no speech, dictation failed, still working, copied to clipboard (no text box to paste into, or
the paste failed), add a word to the dictionary, no transcription model / model still loading, microphone access
refused, microphone did not start or started too slowly, the microphone stopped partway, sent only silence, is off
because the lid is closed, or is a Bluetooth headset at call quality (`MicrophoneWatch.swift`), the 10-minute limit
coming up and what happened when it stopped the recording, and shortcuts not listening (no Accessibility).
New ones need a native trigger (`ToastNotice` in `Sources/Sayzen/ToastSurface.swift`) and words in
`i18n/*/overlay.json` under `toast`.
