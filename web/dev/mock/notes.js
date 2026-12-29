// Development only: simulated engine commands for Notes. Shapes must match NotesStore.swift and
// WebCoordinator+Notes.swift (docs/NOTES.md): notes_list, notes_get, notes_create, notes_update, notes_delete,
// notes_ask, notes_stop, notes_undo, dictation_toggle; events notes-changed and notes-chat-changed.
// ?notes=empty (or ?empty=1): no notes. ?notes=long: the open note is a long one. ?notes=nokey (or ?home=nokey):
// no API key, so the ask box explains. ?screen=notes opens the screen; ?screen=notes/<id> a note (n-plan, n-groceries…).
(() => {
  const params = new URLSearchParams(location.search);
  const mode = params.get("notes") ?? "";
  const empty = mode === "empty" || params.get("empty") === "1";
  const hasKey = !(mode === "nokey" || params.get("home") === "nokey");
  const mock = window.__mock;
  const now = Date.now();
  const ago = minutes => now - minutes * 60_000;

  const plan = [
    "## Goal", "", "Ship Notes in **1.2**: write, ask Sayzen, and start work from a note.", "",
    "## Open questions", "", "- Do meeting notes keep the whole transcript?", "- Where does a shared note live? See [the sync sketch](https://example.com/sync).", "",
    "## This week", "", "- [x] Store notes sealed on this Mac", "- [ ] Ask box with dictation", "- [ ] Undo for Sayzen's edits", "",
    "> Keep it calm: the note is the loud thing, not the chrome.", "",
    "```swift", "let note = try store.create(title: \"Plan\", body: nil, kind: nil, source: \"person\")", "```",
  ].join("\n");
  const long = Array.from({ length: 14 }, (_, index) => [
    `## Part ${index + 1}: ${["Research", "Interviews", "Design", "Build", "Test", "Launch", "Follow-up"][index % 7]}`, "",
    "Sayzen keeps every note on this Mac, sealed with the same key as History. Writing in a note never needs a key; asking Sayzen does. "
      + "A longer paragraph here makes sure the editor wraps and the ask box stays at the bottom of the window while the note scrolls under it.", "",
    `- [${index % 3 === 0 ? "x" : " "}] Check item ${index + 1}`, `- [ ] Follow up on part ${index + 1}`, "",
  ].join("\n")).join("\n");

  // A meeting's note as Meetings.swift writes it (MeetingRecord.value): the provider's note, and the transcript.
  const review = [
    "## Summary", "", "Selin and Mert reviewed the island's new meeting states. The offer stays a card with buttons only, and the recording marker keeps to the notch.", "",
    "## Decisions", "", "- The offer never takes Return or Esc.", "- No status dots: the marker says Recording in words.", "",
    "## Action items", "", "- [ ] Selin: new marks for the marker (by Friday)", "- [ ] You: send Codex the two island bugs", "",
    "## Open questions", "", "- Should a browser call name its tab?",
  ].join("\n");
  const said = [
    ["them", "Okay, can everyone see my screen? This is the island when a call starts."],
    ["you", "Yes. The offer is a card with Record, Not now, and Always or Never for the app."],
    ["them", "Good. It shouldn't take the Return key, people type in the call's chat."],
    ["you", "Agreed, buttons only. And while it records, the marker just says Recording with the time."],
    ["them", "No dots anywhere, please. Words only."],
    ["you", "Right. Two bugs I saw: the marker flickers on an external display, and Stop is hard to reach."],
    ["them", "Can you send those to Codex? I'll do new marks for the marker by Friday."],
    ["you", "Will do. Should a browser call name its tab?"],
    ["them", "Let's leave that open for now."],
  ];
  const reviewMeeting = {
    version: 1, service: "zoom", service_name: "Zoom", app: "us.zoom.xos", app_name: "zoom.us", page: null,
    started_at: ago(60 * 27), ended_at: ago(60 * 26 + 18), duration_ms: 42 * 60_000, event_title: "Design review", attendees: ["Selin Kaya", "Mert Demir"],
    ended_by: "call_ended", summary: { engine: "provider", model: "claude-haiku-5-5" }, audio: { kept: false, file: null }, them_heard: true,
    transcript: said.map(([speaker, text], index) => ({ speaker, start: index * 14.5 + 3, end: index * 14.5 + 12, text })),
  };
  // An annotation saved to Notes (AnnotateSession.swift): the summary and what was said; frames sealed beside it.
  const annotation = [
    "The Save button should use the accent colour like the others, and its panel should slide instead of jumping, on the settings page too.", "",
    "## What was said", "", "- **0:01** This button here is the wrong colour, it should be the accent like the others.",
    "- **0:08** And when I click it, the panel jumps up instead of sliding.", "- **0:15** Same thing on the settings page, this one here.", "",
    "## Frames", "", "1. 0:06, drawn on", "2. 0:12, pause in the talk", "3. 0:17, drawn on",
  ].join("\n");
  const note = (id, title, body, kind, minutes, extra = {}) => ({
    id, title, body, kind, created_at: ago(minutes + 600), updated_at: ago(minutes), meeting: null, shared: null, chat: [], versions: [], ...extra,
  });
  const notes = empty ? [] : [
    note("n-plan", mode === "long" ? "Notes launch, in detail" : "Notes launch plan", mode === "long" ? plan + "\n\n" + long : plan, "note", 4, {
      chat: [
        { said: "Turn the open questions into a short list for Mert", reply: "Added a **Questions for Mert** list at the end of the note.", edited: true, failed: false, at: ago(30) },
        { said: "What's still open this week?", reply: "Two things: the ask box with dictation, and Undo for Sayzen's edits.", edited: false, failed: false, at: ago(8) },
      ],
    }),
    note("n-groceries", "Groceries", "- [ ] oat milk\n- [ ] lemons\n- [x] coffee beans", "sayzen", 55),
    note("n-review", "Design review", review, "meeting", 60 * 26, { meeting: reviewMeeting }),
    note("n-annotation", "Save button colour and panel slide", annotation, "note", 20, { annotation: { count: 3, duration_ms: 21_400, frames: "3f0c.enc" } }),
    note("n-empty", "", "", "note", 60 * 24 * 3),
  ];
  const state = { notes, live: {}, tasks: {} };
  const find = id => {
    const found = state.notes.find(item => item.id === id);
    if (!found) throw { message: "That note no longer exists.", code: "not_found", kind: "notes" };
    return found;
  };
  const plain = markdown => markdown.split("\n").filter(line => line.trim() && !line.startsWith("```"))
    .map(line => line.replace(/^(#{1,6}\s+|>\s*|[-*+]\s+\[[ xX]\]\s+|[-*+]\s+|\d+[.)]\s+)/, "").replace(/\[([^\]]*)\]\([^)]*\)/g, "$1").replace(/[*_`~]/g, "").trim())
    .join(" ").slice(0, 160);
  const item = n => ({ id: n.id, title: n.title, kind: n.kind, updated_at: n.updated_at, created_at: n.created_at, preview: plain(n.body), shared: n.shared });
  const canUndo = n => { const last = n.versions.at(-1); return !!last && last.after_body === n.body && last.after_title === n.title; };
  const payload = n => ({ ...item(n), body: n.body, meeting: n.meeting, shared: n.shared, shared_by: n.shared_by ?? null, annotation: n.annotation ?? null, can_undo: canUndo(n) });
  const thread = n => {
    const live = state.live[n.id];
    const chat = [...n.chat.slice(-40), ...(live ? [{ said: live.said, reply: live.reply, pending: true, steps: live.steps }] : [])];
    return { id: n.id, chat, thinking: !!live, error: null, tasks: state.tasks[n.id] ?? [], can_undo: canUndo(n), has_key: hasKey, approval_waiting: false };
  };
  const full = n => ({ ...payload(n), ...thread(n) });
  const changed = (id, source) => mock.emit("notes-changed", { id, source });
  // Shared notes (account.js) reach the same notes.
  mock.state.notes = { state, note, find, payload, changed };
  const chatChanged = n => mock.emit("notes-chat-changed", thread(n));
  const sayzenEdit = (n, body) => {
    const at = Math.max(Date.now(), n.updated_at + 1);
    n.versions.push({ before_title: n.title, before_body: n.body, after_title: n.title, after_body: body, at });
    n.versions = n.versions.slice(-20); n.body = body; n.updated_at = at;
  };
  const search = query => {
    const words = query.toLowerCase().normalize("NFD").replace(/\p{M}/gu, "").split(/\s+/).filter(Boolean);
    const fold = text => text.toLowerCase().normalize("NFD").replace(/\p{M}/gu, "");
    // NotesStore.search: a meeting's transcript is searched with its text.
    const spoken = n => (n.meeting?.transcript ?? []).map(turn => turn.text).join(" ");
    return state.notes.filter(n => words.every(word => fold(n.title).includes(word) || fold(n.body + " " + spoken(n)).includes(word)));
  };

  /** Sayzen answering in a note: a step, the edit when one was asked for, then the words. */
  function answer(n, said) {
    const edits = /add|turn|make|write|fix|section|list/i.test(said);
    const tasks = /codex|claude|task/i.test(said);
    const live = state.live[n.id] = { said, reply: "", steps: [] };
    chatChanged(n);
    const step = { id: `s${Date.now()}`, name: tasks ? "mcp__sayzen__assistant_task" : edits ? "mcp__sayzen__notes_edit" : "mcp__sayzen__notes_read", status: "running", arguments: { id: n.id } };
    setTimeout(() => { live.steps = [step]; chatChanged(n); }, 350);
    setTimeout(() => {
      step.status = "completed";
      if (edits && state.live[n.id] === live) { sayzenEdit(n, `${n.body.replace(/\s+$/, "")}\n\n## Summary\n\nNotes ships in 1.2 with dictation in the ask box and Undo for Sayzen's edits.`); changed(n.id, "sayzen"); }
      if (tasks && state.live[n.id] === live) {
        const list = state.tasks[n.id] ??= [];
        list.push({ id: `t${Date.now()}`, number: list.length + 1, title: "Ask box with dictation", status: "running", reply: "" });
        setTimeout(() => { list.at(-1).status = "completed"; list.at(-1).reply = "Codex opened a pull request: **Add the ask box's microphone**."; chatChanged(n); }, 4000);
      }
      chatChanged(n);
    }, 1300);
    const reply = tasks ? "Started a task for Codex: **Ask box with dictation**. I'll keep it here." : edits ? "Added a **Summary** section at the end." : "Two things are still open: the ask box with dictation, and Undo for Sayzen's edits.";
    const words = reply.split(" ");
    words.forEach((word, index) => setTimeout(() => { if (state.live[n.id] !== live) return; live.reply += (index ? " " : "") + word; chatChanged(n); }, 1500 + index * 55));
    setTimeout(() => {
      if (state.live[n.id] !== live) return;
      delete state.live[n.id];
      n.chat.push({ said, reply: live.reply, edited: edits, failed: false, at: Date.now() });
      chatChanged(n);
    }, 1600 + words.length * 55);
  }

  let recording = false;
  mock.register({
    notes_list: ({ query } = {}) => {
      if (typeof query === "string" && query.length > 500) throw { message: "That search is too long." };
      const list = query?.trim() ? search(query) : [...state.notes].sort((a, b) => b.updated_at - a.updated_at);
      return list.map(item);
    },
    notes_meeting_bodies: ({ ids } = {}) => {
      if (!Array.isArray(ids) || !ids.length || ids.length > 12 || ids.some(id => typeof id !== "string" || !id || id.length > 100)) {
        throw { message: "Choose up to 12 meeting notes.", code: "invalid", kind: "notes" };
      }
      return state.notes.filter(n => n.kind === "meeting" && ids.includes(n.id))
        .map(({ id, updated_at, body }) => ({ id, updated_at, body }));
    },
    notes_copy_follow_ups: ({ id, updated_at, text }) => {
      const n = find(id);
      if (n.kind !== "meeting" || n.shared || n.shared_by || n.updated_at !== updated_at) {
        throw { kind: "notes", code: "conflict", message: "The note changed." };
      }
      const [header, ...rows] = text.split("\n");
      if (header !== "Follow-ups from Sayzen" || !rows.length || rows.length > 100 || new TextEncoder().encode(text).length > 32768 ||
          rows.some(row => !row.startsWith("- [ ] ") || !row.slice(6).trim() || row[6] === " " || row.endsWith(" ") || /[\x00-\x1f\x7f-\x9f\u2028\u2029]/.test(row))) {
        throw { kind: "notes", code: "invalid", message: "Invalid follow-ups." };
      }
      return true; // The simulator never touches the system clipboard.
    },
    notes_get: ({ id }) => full(find(id)),
    notes_create: ({ title, body, kind } = {}) => {
      if (kind != null && !["note", "meeting", "sayzen"].includes(kind)) throw { message: "A note is a note, a meeting or one Sayzen took." };
      const n = note(`n-${Date.now()}`, (title ?? "").trim(), body ?? "", kind ?? "note", 0);
      n.created_at = n.updated_at = Date.now();
      state.notes.push(n); changed(n.id, "person"); return full(n);
    },
    notes_update: ({ id, title, body, base_updated_at }) => {
      const n = find(id);
      if (base_updated_at != null && base_updated_at !== n.updated_at && n.versions.at(-1)?.at === n.updated_at) throw { message: "Sayzen changed this note while you were typing.", code: "conflict", kind: "notes" };
      if (typeof title === "string") n.title = title.replace(/\s+/g, " ").trim();
      if (typeof body === "string") n.body = body;
      n.updated_at = Math.max(Date.now(), n.updated_at + 1);
      // A shared note's text reaches the (simulated) sharing server, as the synced editor sends it.
      mock.state.onNoteSaved?.(n);
      changed(id, "person"); return payload(n);
    },
    notes_delete: ({ id }) => { find(id); delete state.live[id]; state.notes = state.notes.filter(n => n.id !== id); changed(id, "person"); return null; },
    notes_ask: ({ id, text }) => {
      const n = find(id);
      if (!hasKey) throw { message: "Add an API key in Settings › AI to ask Sayzen about your notes.", code: "missing_key", kind: "provider" };
      if (!String(text ?? "").trim()) throw { message: "Say what Sayzen should do." };
      answer(n, String(text).trim());
      return thread(n);
    },
    notes_stop: ({ id }) => {
      const n = find(id);
      delete state.live[id];
      for (const task of state.tasks[id] ?? []) if (["queued", "running", "waiting", "delegated"].includes(task.status)) task.status = "stopped";
      chatChanged(n); return thread(n);
    },
    notes_undo: ({ id }) => {
      const n = find(id);
      if (!canUndo(n)) throw { message: "There's no change of Sayzen's to undo." };
      const version = n.versions.pop();
      n.title = version.before_title; n.body = version.before_body; n.updated_at = Math.max(Date.now(), n.updated_at + 1);
      changed(id, "person"); return full(n);
    },
    // WebCoordinator "dictation_toggle": dictation as the shortcut starts it. Here it listens for 2.5 s, writes for
    // a moment, then types a sentence into the focused field, as dictation into Sayzen's window does.
    dictation_toggle: () => {
      const finish = () => {
        recording = false;
        mock.emit("recording-state", { recording: false });
        mock.emit("overlay-visual-transition", { mode: "dictation", phase: "processing" });
        setTimeout(() => {
          mock.emit("dictation-text", { text: "Add a short summary at the top" });
          mock.emit("overlay-visual-transition", { mode: "dictation", phase: "idle" });
        }, 700);
      };
      if (recording) { clearTimeout(state.dictation); finish(); return null; }
      recording = true;
      mock.emit("recording-state", { recording: true });
      mock.emit("overlay-visual-transition", { mode: "dictation", phase: "recording" });
      state.dictation = setTimeout(finish, 2500);
      return null;
    },
  });
})();

// Coding agents reading notes (NotesAgentAccess.swift, WebCoordinator+NotesAccess.swift): notes_access_status,
// notes_access_add and the notes-access-changed event. ?agentnotes=on: turned on. ?agentnotes=read: on, and Claude
// Code and Codex have read notes. ?agentnotes=fail: on, and adding to an agent fails. ?agentnotes=moved: on, but Sayzen
// runs from a disk image, so it can't be added. ?empty=1: Codex isn't installed.
(() => {
  const params = new URLSearchParams(location.search);
  const mode = params.get("agentnotes") ?? "";
  const mock = window.__mock;
  const executable = mode === "moved" ? "/Volumes/Sayzen/Sayzen.app/Contents/MacOS/Sayzen" : "/Applications/Sayzen.app/Contents/MacOS/Sayzen";
  const clients = mode === "read" ? [{ name: "Claude Code", reads: 7, last_at: Date.now() - 40_000 }, { name: "Codex", reads: 2, last_at: Date.now() - 3 * 3_600_000 }] : [];
  const added = new Set();
  const status = () => {
    const enabled = Boolean(mock.state.settings?.notes_agent_access);
    return {
      enabled, listening: enabled, error: null, server_name: "sayzen-notes", command: `${executable} mcp`,
      placement_problem: mode === "moved" ? "volume" : null,
      agents: [{ id: "claude", name: "Claude Code", installed: true }, { id: "codex", name: "Codex", installed: params.get("empty") !== "1" }],
      // Reads since Sayzen opened stay listed after it is turned off.
      clients,
    };
  };
  mock.state.notesAccessChanged = () => mock.emit("notes-access-changed", status());
  mock.register({
    notes_access_status: () => status(),
    notes_access_add: ({ agent }) => new Promise((resolve, reject) => setTimeout(() => {
      if (agent !== "claude" && agent !== "codex") return reject({ message: "Choose Claude Code or Codex.", kind: "notes", code: "invalid" });
      if (mode === "moved") return reject({ message: "Move Sayzen to your Applications folder and open it from there first.", kind: "notes", code: "notes_access_location" });
      if (mode === "fail") return resolve({ agent, ok: false, already: false, message: "Error: EACCES: permission denied, open '/Users/you/.claude.json'" });
      // Claude Code refuses a name it already has; Codex writes it again.
      if (agent === "claude" && added.has(agent)) return resolve({ agent, ok: true, already: true, message: "MCP server sayzen-notes already exists in user config" });
      added.add(agent);
      resolve({ agent, ok: true, already: false, message: agent === "claude" ? "File modified: /Users/you/.claude.json" : "Added global MCP server 'sayzen-notes'." });
    }, 600)),
  });
})();
