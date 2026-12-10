Read this before changing engine code (`Sources/Sayzen/`, `windows/`), the bridge, surfaces, the overlay contract, agents, updates, or any engine command or event. Part of the rules in [`AGENTS.md`](../../AGENTS.md).

## Architecture

```text
React pages (web/src)  ── window.sayzen.invoke/listen (public/sayzen-bridge.js) ──>  WKWebView message handler
  WebCoordinator.swift  (routes commands by surface, owns windows, the island, pill and toasts)
    AppBackend.swift    (settings, history, dictionary, snippets, formatting, providers, analytics)
    AppModel.swift      (recording, transcription, Commands, agent handoffs)
    SpeechModels.swift, ParakeetService.swift  (the selected speech model, Parakeet or Whisper, behind every transcription)
    OnDeviceCleanup.swift, OnDeviceCleanupPrompt.swift  (dictation cleanup with Apple's on-device model: pieces, checks, fallback)
    AssistantConversation.swift, ConversationAudio.swift, WakeWord.swift  (conversations: spoken, typed on Home, or Sayzen's own)
    WebCoordinator+Autonomy.swift, AssistantAutonomy.swift, AssistantSchedule.swift  (Home's chat, schedules, the pulse, Activity)
    NotesStore.swift, WebCoordinator+Notes.swift  (Notes: the sealed store, its commands and tools, each note's chat)
    NotesAgentAccess.swift, NotesMCPServer.swift, WebCoordinator+NotesAccess.swift  (`Sayzen mcp` for coding agents, and the socket the app serves notes on)
    Meetings.swift, MeetingDetection.swift, MeetingCapture.swift, MeetingNotes.swift, WebCoordinator+Meetings.swift  (Meetings: recognising calls, the offer, two-track recording with a process tap, transcription, the meeting note)
    Annotate.swift, AnnotateSession.swift, AnnotateCapture.swift, AnnotateInk.swift, WebCoordinator+Annotate.swift  (Annotate: ink, frame keeping and picking, compositing, the recording, ScreenCaptureKit, the ink window, sending, copying, saving)
    MacInfo.swift       (read-only Calendar and Reminders through EventKit, and Mail.app through AppleScript)
    SpeechOutput.swift  (answers read aloud with the system's voices)
    AgentRuntime.swift  (Claude Code and Codex as child processes; permissions, plans, usage, the queue)
    T3CodeAgent.swift, AgentKind.swift  (T3 Code through its `t3` CLI: thread start, send and show)
    GitWorkspace.swift  (task branches and worktrees, delivery, RiskyCommand)
    MacActions.swift    (shell commands, AppleScript and Shortcuts for the assistant)
    MCPRuntime.swift    (built-in tools and the user's MCP servers; approvals)
    Connections.swift, OAuth.swift, GoogleConnections.swift, WebCoordinator+Connections.swift  (Settings › Connections: catalog, browser sign-in, Google's APIs)
    Account.swift, ConvexRelay.swift, WebCoordinator+Account.swift  (the optional account: Clerk sign-in, the sealed session, the pages' WebSocket relay to Convex, shared notes' copies)
    BuiltinTools.swift, Providers.swift, ChatCompletionClient.swift, AppUpdater.swift
    LicenceNotices.swift  (reads bundled LICENSE, NOTICE and THIRD_PARTY_NOTICES.md for `get_licence_notice`, main window only)
    Credentials.swift   (API keys and the history key, sealed under the master key in the macOS Keychain)
```

- **Shared notes:** the main window's `ConvexReactClient` (`web/src/lib/shared.tsx`) talks to Convex through the engine: its WebSocket is `RelaySocket` (`web/src/lib/relaySocket.ts`), whose frames the engine forwards over its own `wss://` connection, and its token is a placeholder the engine swaps for the real id_token on the way out (`docs/ACCOUNT.md`). The open shared note syncs as ProseMirror steps (`prosemirror-sync`); `SharedSync` keeps each copy on this Mac up to date through `notes_sync_shared`.
- **Surfaces:** each page is a surface (`main`, `overlay`, `command`, `toast`). Approvals and agent permission answers are accepted only from the island (`command`). Tool and MCP configuration, which can start programs, is accepted only from `main`. Pages can't send the island's confirm, decline or notice events; only native can.
- **Overlay contract:** native pushes a snapshot to the island and pill through `window.SayzenOverlayAdapter.apply(...)` (`web/src/overlay/native.ts`). It includes the theme and accent, the system's glass look, agents working (elapsed time, plan progress, usage or cost, app icon URL) and any agent permission waiting.
- **Agents:** Claude Code and Codex run in owned process groups (`OwnedProcess.swift`) with an allowlisted environment (`AgentEnvironment`). They, and MCP servers, are found and run with the PATH the person's terminal has: Sayzen reads it from their login shell (`$SHELL -ilc`, 5 s limit) and `launchctl` in the background (`LoginShellPath.swift`), as T3 Code does, so it runs the same `claude` and `codex` as Terminal. The Claude app's own copy of Claude Code is the last fallback. Permission modes mirror each CLI:
  - Claude: auto, manual, accept edits, plan, bypass.
  - Codex: ask, approve for me, full.

  Each defaults to the CLI's own setting. In the modes that ask, requests wait in the island. With Approve everything on, tasks run in Claude's manual and Codex's ask mode, so every request reaches Sayzen, which answers all but the risky ones. Agent tasks may never push, merge or open pull requests themselves: Sayzen delivers a finished task's work (`GitWorkspace.finish`). Sayzen's own git commands, and gh's, run with hooks and the file-system monitor off (`GitWorkspace.ownSettings`), so nothing a task wrote in its worktree runs as the person when its work is delivered; the Git LFS files a task changed are pushed by delivery itself. Claude Code run headless skips its own trust question, so a task loads a repository's own Claude settings (hooks, allow rules) only where Claude Code itself recorded that the person trusted that checkout; elsewhere only the person's own settings apply (`--setting-sources`, `ClaudeTrust.swift`). T3 Code runs the agent itself: Sayzen starts a thread (`t3 thread start`, in T3's own worktree when task worktrees are on), follows it with `t3 thread show`, and replies with `t3 thread send`. Its permission requests, stopping and discarding happen in T3 Code; Sayzen opens the thread there (`t3code://threads/<environment>/<thread>`), and its own delivery (commit, push, PR) doesn't apply.
- **Updates:** `AppUpdater` uses Sparkle with Sayzen's own user driver (`InAppUserDriver`), so Sparkle's window never opens. Updates download quietly once found; the sidebar then shows Update (hover for the notes), which restarts into the new version. If Sparkle can't download by itself, Update downloads first and the button shows the progress. Check for Updates… and Settings › About › Check now show Checking, then Up to date or the update, in the same place. The feed is the `appcast.xml` attached to the latest release in `edgetr/Sayzen`; a `SUFeedURL` in the defaults is used only when it is `test-update.mjs`'s own `http://127.0.0.1:8765/appcast.xml` (`AppUpdater.feedURL`). Each release's entry carries the notes of the last eight releases, each under `<h2>Sayzen x.y.z</h2>` (`scripts/release.mjs`), and Sayzen shows only those newer than the installed version, so someone who skipped releases reads them all. Each update is verified against `SUPublicEDKey`; the private key is in the login Keychain as `generate_keys --account sayzen`. Losing that key ends updates, so never rotate it casually.

## Two engines

- **One contract:** the Swift engine (`Sources/Sayzen`) and the Rust engine (`windows/`) answer the same commands with the same shapes and send the same events, so the shared pages work on both. The Swift `case "command":` is the reference; the dev mock follows it too.
- **Same contract, Mac first for now (owner, 2026-11-10):** a feature or fix that touches engine behaviour lands in the Swift engine; its Windows half is written down under "Behind the Mac" in `docs/WINDOWS-PORT.md` in the same PR (what changed, where in the Swift code), so the port can catch up from that list. Shared pages must keep working against the Windows engine as it is: a page change that needs a new command or field degrades quietly without it. Mac-only features (EventKit, Mail.app, AppleScript, Shortcuts, the notch) are left out on Windows rather than imitated.
- **Same rules:** the security invariants below hold on Windows with Windows mechanisms (DPAPI instead of the Keychain, job objects instead of process groups, UI Automation instead of Accessibility). Where one has no Windows equivalent, the port says what it does instead before shipping it.
- **No Windows test machine (since 2026-12-08):** Mert's LEGION_5_PRO left with Mert. Windows engine changes are checked with `cd windows && cargo test` on the Mac and are reported as not run on Windows until a Windows machine is set up. When one is, test speech by feeding audio files into the pipeline.
