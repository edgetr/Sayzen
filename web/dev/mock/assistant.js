// Development only: simulated engine commands for Home's assistant. Shapes must match WebCoordinator+Autonomy.swift
// (homePayload, invokeHome) and AssistantSchedule.swift (payload).
// ?empty=1: no schedules, no activity. ?home=busy: the pulse looking and a chat being answered. ?home=nokey: no API key.
(() => {
  const params = new URLSearchParams(location.search);
  const empty = params.get("empty") === "1", mode = params.get("home") ?? "";
  const mock = window.__mock;
  const iso = ms => new Date(ms).toISOString();
  const ago = minutes => iso(Date.now() - minutes * 60000);
  const ahead = minutes => iso(Date.now() + minutes * 60000);

  const schedules = empty ? [] : [
    { id: "sc-email", title: "Important email", prompt: "Read my mail from the last day and tell me only what needs me.", repeat: { kind: "daily", time: "10:00", weekdays: [2, 3, 4, 5, 6] },
      enabled: true, createdAt: ago(60 * 24 * 6), lastRunAt: ago(60 * 6), lastOutcome: "done", lastResult: "Two emails need you.", nextRunAt: ahead(60 * 17 + 25) },
    { id: "sc-day", title: "My day", prompt: "Tell me what my day looks like.", repeat: { kind: "daily", time: "08:30", weekdays: [] },
      enabled: true, createdAt: ago(60 * 24 * 3), lastRunAt: ago(60 * 7.5), lastOutcome: "done", lastResult: "Three meetings today.", nextRunAt: ahead(60 * 16) },
    { id: "sc-deps", title: "Dependency check", prompt: "Check Volplane for outdated dependencies.", repeat: { kind: "daily", time: "09:00", weekdays: [2] },
      enabled: false, createdAt: ago(60 * 24 * 10), lastRunAt: ago(60 * 24 * 6), lastOutcome: "failed", lastResult: "run_command asks before it runs.", nextRunAt: null },
  ];
  const feed = empty ? [] : [
    { id: "f1", kind: "pulse", title: "", text: "**Design review in 25 minutes** with Selin and Mert, on Google Meet.\nCan replied about the Volplane invoice: he needs the PDF today.", outcome: "done", at: ago(7), read: false },
    { id: "f2", kind: "schedule", title: "Important email", scheduleId: "sc-email",
      text: "Two emails need you:\n\n- **Can Yılmaz**: needs the Volplane invoice as a PDF by tonight.\n- **GitHub**: the release workflow on edgetr/Sayzen failed on main.\n\nThe rest were newsletters and receipts.", outcome: "done", at: ago(60 * 6), read: true },
    { id: "f3", kind: "schedule", title: "My day", scheduleId: "sc-day", text: "Three meetings today: standup at 9:30, design review at 16:30, and a call with Deniz at 18:00. One reminder is overdue: renew the domain.", outcome: "done", at: ago(60 * 7.5), read: true },
    { id: "f4", kind: "pulse", title: "", text: "Claude Code finished **Write release notes for 0.5**; the pull request is open.", outcome: "done", at: ago(60 * 26), read: true },
  ];
  const state = {
    schedules, feed,
    pulse: { minutes: 60, lastAt: ago(14), nextAt: ahead(46), choices: [0, 15, 30, 60, 120, 240] },
    running: mode === "busy" ? "pulse" : null,
    chat: mode === "busy" ? { id: "chat-1", thinking: true, error: null, turns: [
      { said: "What's on my calendar tomorrow?", reply: "Tomorrow you have **standup at 9:30** and lunch with Deniz at 13:00. Nothing after 15:00.", actions: ["calendar"] },
      { said: "Find the Volplane invoice and draft a reply to Can with it attached", reply: "", pending: true, steps: [
        { id: "s1", name: "mcp__system__mail", status: "completed", arguments: { hours: 48 } },
        { id: "s2", name: "mcp__system__find_read_open", status: "running", arguments: { action: "find", path: "~/Documents", query: "Volplane invoice" } },
      ] },
    ] } : null,
    voice: null, speaking: false, hasKey: mode !== "nokey", canRunAlone: mode !== "nokey", approvalWaiting: false, storageFailure: false,
  };
  const payload = () => ({ ...state, schedules: [...state.schedules], feed: [...state.feed] });
  const changed = () => mock.emit("assistant-home-changed", payload());
  mock.state.setAssistantKeyPresence = hasKey => {
    if (state.hasKey === hasKey) return;
    state.hasKey = hasKey;
    changed();
  };

  /** A reply that streams in, as the engine sends it: steps first, then the words. */
  function answer(text) {
    const chat = state.chat ?? (state.chat = { id: `chat-${Date.now()}`, turns: [], thinking: false, error: null });
    const turn = { said: text, reply: "", pending: true, steps: [] };
    chat.turns.push(turn); chat.thinking = true; changed();
    const reply = /schedule|every/i.test(text)
      ? "Done: **Important email** now runs on weekdays at 10:00. Its result shows in the notch and here."
      : "Here's what I found: your **design review** is at 16:30 today, and Can is still waiting for the invoice. Want me to draft the reply?";
    setTimeout(() => { turn.steps = [{ id: "s1", name: "mcp__system__calendar", status: "running", arguments: { hours: 12 } }]; changed(); }, 400);
    setTimeout(() => { turn.steps[0].status = "completed"; changed(); }, 1100);
    const words = reply.split(" ");
    words.forEach((word, index) => setTimeout(() => { turn.reply += (index ? " " : "") + word; changed(); }, 1300 + index * 60));
    setTimeout(() => { delete turn.pending; chat.thinking = false; changed(); }, 1400 + words.length * 60);
  }

  mock.register({
    get_assistant_home: () => payload(),
    assistant_chat_send: ({ text }) => {
      if (!state.hasKey) throw { message: "Add an API key in Settings › AI to talk with Sayzen.", code: "missing_key" };
      if (!String(text ?? "").trim()) return payload();
      answer(String(text).trim()); return payload();
    },
    assistant_chat_new: () => { state.chat = null; changed(); return payload(); },
    save_assistant_schedule: ({ schedule }) => {
      if (!schedule?.prompt?.trim()) throw { message: "Say what to do, in at most 4000 characters." };
      const id = schedule.id ?? `sc-${Date.now()}`;
      const saved = { createdAt: iso(Date.now()), lastRunAt: null, lastOutcome: null, lastResult: null, ...state.schedules.find(item => item.id === id), ...schedule, id,
        title: schedule.title || schedule.prompt.slice(0, 80), nextRunAt: ahead(90) };
      state.schedules = [...state.schedules.filter(item => item.id !== id), saved]; changed(); return saved;
    },
    delete_assistant_schedule: ({ id }) => { state.schedules = state.schedules.filter(item => item.id !== id); changed(); return null; },
    set_assistant_schedule_enabled: ({ id, enabled }) => {
      state.schedules = state.schedules.map(item => item.id === id ? { ...item, enabled, nextRunAt: enabled ? ahead(90) : null } : item); changed(); return null;
    },
    run_assistant_schedule: ({ id }) => {
      if (state.running) throw { message: "Sayzen is already running something on its own. Try again when it's done.", code: "busy" };
      const schedule = state.schedules.find(item => item.id === id);
      state.running = id; changed();
      setTimeout(() => {
        state.running = null;
        state.feed = [{ id: `f-${Date.now()}`, kind: "schedule", title: schedule?.title ?? "", scheduleId: id, text: "Nothing new needs you since this morning.", outcome: "done", at: iso(Date.now()), read: false }, ...state.feed];
        changed();
      }, 2600);
      return null;
    },
    assistant_pulse_now: () => {
      if (state.running) throw { message: "Sayzen is already looking. Try again in a moment.", code: "busy" };
      state.running = "pulse"; changed();
      setTimeout(() => {
        state.running = null; state.pulse = { ...state.pulse, lastAt: iso(Date.now()), nextAt: ahead(state.pulse.minutes || 60) };
        state.feed = [{ id: `f-${Date.now()}`, kind: "pulse", title: "", text: "**Standup moved to 10:00** (Calendar). Nothing new in your mail.", outcome: "done", at: iso(Date.now()), read: false }, ...state.feed];
        changed();
      }, 2400);
      return null;
    },
    assistant_feed_read: () => { state.feed = state.feed.map(item => ({ ...item, read: true })); changed(); return null; },
    assistant_feed_remove: ({ id }) => { state.feed = state.feed.filter(item => item.id !== id); changed(); return null; },
    assistant_voice_toggle: () => {
      state.voice = state.voice ? null : { phase: "listening", thinking: false, reply: "", heard: "" }; changed(); return null;
    },
    assistant_speak_stop: () => null,
    assistant_speak_test: () => null,
    open_home: () => null,
  });
})();
