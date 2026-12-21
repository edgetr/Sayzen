// Development only: simulated engine commands shared by the whole app (settings, profile, permissions, window).
// Shapes follow Sources/Sayzen/AppBackend.swift and WebCoordinator.swift.
(() => {
  const params = new URLSearchParams(location.search);
  const windows = params.get("platform") === "windows";
  const theme = params.get("theme");
  const binding = (keycode, modifier, activation = "hold", flags = 0, deviceFlags = 0) =>
    ({ activation, primary_is_modifier: modifier, primary_keycode: keycode, required_device_flags: deviceFlags, required_flags: flags });

  const settings = {
    appearance: theme === "light" || theme === "dark" ? theme : "auto",
    accent: new URLSearchParams(location.search).get("accent") || "graphite",
    ui_language: "en",
    selected_languages: ["en"],
    microphone_mode: "system",
    preferred_microphone_reference: null,
    preferred_microphone_name: null,
    show_virtual_microphones: false,
    floating_controls_vertical_offset: 0,
    copy_to_clipboard: false,
    mute_background: true,
    live_words: true,
    interaction_sounds: true,
    launch_at_login: false,
    show_in_dock: true,
    show_in_topbar: true,
    beta_features_enabled: true,
    save_history: true,
    dictionary_from_projects: true,
    commands_see_screen: windows || params.get("pictures") === "1",
    learn_corrections: true,
    approve_everything: false,
    agent_worktrees: true,
    keep_awake: true,
    default_agent: null,
    agent_finish_default: "pr",
    agent_finish_rules: {},
    assistant_silence_minutes: 2,
    wake_word: "agents",
    pulse_minutes: 60,
    pulse_runner: "sayzen",
    speak_replies: false,
    notes_agent_access: params.get("agentnotes") ? true : false,
    meetings_enabled: true,
    meetings_keep_audio: false,
    meeting_apps: params.get("meeting") ? { zoom: "always", discord: "never" } : {},
    annotate_enabled: params.get("annotate") !== "off",
    annotate_max_seconds: 180,
    recording_retention_days: 30,
    hotkeys: {
      push_to_talk: windows ? binding(0xA3, true) : binding(63, true),
      persistent: windows ? binding(0x20, false, "press", 1, 1) : binding(49, false, "press", 8388608),
      command: windows ? binding(0xA5, true) : binding(54, true),
      persistent_command: windows ? binding(0xA5, true, "double_tap_toggle") : binding(54, true, "double_tap_toggle"),
      paste_last: windows ? binding(0x56, false, "press", 6) : binding(9, false, "press", 0xC0000),
      // Control-Option-A on the Mac, Ctrl+Shift+F8 on Windows (windows/src/engine/settings.rs).
      annotate: windows ? binding(0x77, false, "press", 5) : binding(0, false, "press", 0xC0000),
      enter_to_paste: true,
    },
  };
  if (params.get("shortcuts") === "none") {
    settings.hotkeys.push_to_talk = null;
    settings.hotkeys.persistent = null;
    settings.hotkeys.persistent_command = null;
  }
  if (!windows && params.get("shortcuts") === "custom") {
    settings.hotkeys.persistent = binding(49, false, "press", 0xC0000);
  }
  const state = window.__mock.state;
  state.settings = settings;
  const onboarding = params.get("onboarding") === "1";
  state.profile = { first_name: "Ege", last_name: "Süren", has_completed_onboarding: !onboarding };
  // ?storage=settings|history|keychain: saved data that couldn't be read at launch (AppBackend.storageProblems);
  // ?storage=profile: get_profile fails for the first two seconds (Try again then works).
  const storage = params.get("storage");
  const settingsProblem = { part: "settings", files: ["frontend-state.json", "settings.json"], cause: "unreadable" };
  const historyProblem = { part: "history", files: ["history.enc"], cause: storage === "keychain" ? "keychain" : "unreadable" };
  state.storageProblems = storage === "settings" ? [settingsProblem] : storage === "history" || storage === "keychain" ? [historyProblem] : storage === "both" ? [settingsProblem, historyProblem] : [];
  const profileFailsUntil = storage === "profile" ? Date.now() + 2000 : 0;
  // Permissions: everything allowed, except in onboarding, which starts with nothing (?granted=1: everything).
  // ?screenrecording=0 starts without Screen Recording, the optional permission Commands use to see the screen.
  // Windows asks only for the microphone.
  const allGranted = params.get("granted") === "1" || !onboarding;
  state.permissions = { microphone: allGranted, accessibility: windows || allGranted, input_monitoring: windows || allGranted,
    screen_recording: (windows || allGranted) && params.get("screenrecording") !== "0" };
  // macOS lets the person decide; the simulation "allows" it a moment later, as if they flipped the switch.
  const grantLater = key => { setTimeout(() => { state.permissions[key] = true; }, 1400); return false; };
  // ?update=1 is one release ahead; ?update=1&behind=2 spans two, each under its version.
  const notes = [
    ...(params.get("behind") === "2" ? [{ kind: "version", text: "1.0.2" }, { kind: "heading", text: "Agents" }, { kind: "item", text: "Delete finished tasks." }, { kind: "version", text: "1.0.1" }] : []),
    { kind: "heading", text: "Dictation" },
    { kind: "item", text: "Words you fix by hand are added to your Dictionary." },
    { kind: "item", text: "Say “enter” in more ways to finish a recording." },
    { kind: "heading", text: "Formatting" },
    { kind: "item", text: "Email, chat and coding apps are set up out of the box." },
    { kind: "text", text: "Updates install themselves after you choose Update." },
  ];
  // UpdateAvailability.Status.payload. ?update=1: downloaded quietly, Update restarts. ?update=download: found but
  // not downloaded, Update downloads with progress first. ?update=fail: the download fails. ?update=later: found 3 s
  // after launch. Without ?update, Check now answers "Up to date"; with one, it finds it.
  const none = { phase: "idle", available: false, version: null, notes: [], progress: null, message: null };
  const offer = phase => ({ ...none, phase, available: true, version: params.get("behind") === "2" ? "1.0.2" : "1.0.1", notes });
  const kind = params.get("update");
  state.update = kind === "1" ? offer("ready") : kind === "download" || kind === "fail" ? offer("available") : none;
  const showUpdate = next => { state.update = next; window.__mock.emit("update-status-changed", next); };
  if (kind === "later") setTimeout(() => showUpdate(offer("ready")), 3000);

  const changed = mock => { mock.emit("settings-changed", settings); return settings; };
  // SystemGlass.payload in Swift, for ?glass=clear|tinted|solid|contrast (glass-looks.js, loaded before this file).
  const glassLooks = globalThis.SAYZEN_GLASS_LOOKS;
  const booleanKeys = ["copy_to_clipboard", "mute_background", "live_words", "interaction_sounds", "launch_at_login", "show_in_topbar", "show_in_dock", "beta_features_enabled", "save_history", "dictionary_from_projects", "commands_see_screen", "learn_corrections", "approve_everything", "agent_worktrees", "keep_awake", "speak_replies", "notes_agent_access", "meetings_enabled", "meetings_keep_audio", "annotate_enabled"];

  window.__mock.register({
    get_settings: () => settings,
    update_settings_intent: ({ intent }, mock) => {
      if (!intent || typeof intent !== "object") throw { message: "Missing settings change" };
      switch (intent.type) {
        case "set_ui_language":
          if (intent.language !== "en") throw { message: "Sayzen's interface is in English only.", kind: "invalid" };
          settings.ui_language = "en"; break;
        case "set_accent":
          if (!["graphite", "ultramarine", "clay", "iris", "rose"].includes(intent.accent)) throw { message: "Invalid accent" };
          settings.accent = intent.accent; break;
        case "set_appearance":
          if (!["dark", "light", "auto"].includes(intent.appearance)) throw { message: "Invalid appearance" };
          settings.appearance = intent.appearance; break;
        case "set_selected_languages":
          if (intent.languages?.length !== 1 || !["en", "any"].includes(intent.languages[0])) throw { message: "Sayzen hears English, or any language its model knows.", kind: "invalid" };
          settings.selected_languages = [intent.languages[0]]; break;
        case "select_system_microphone":
        case "select_auto_microphone":
          settings.microphone_mode = "system"; settings.preferred_microphone_reference = null; settings.preferred_microphone_name = null; break;
        case "select_static_microphone": {
          const item = (state.microphones || []).find(mic => mic.id === intent.reference);
          if (!item) throw { message: "The selected microphone is unavailable.", code: "missing" };
          settings.microphone_mode = "static"; settings.preferred_microphone_reference = item.id; settings.preferred_microphone_name = item.name; break;
        }
        case "set_show_virtual_microphones": settings.show_virtual_microphones = !!intent.enabled; break;
        case "set_floating_controls_vertical_offset": settings.floating_controls_vertical_offset = Math.min(80, Math.max(0, Math.round(intent.offset))); break;
        case "set_boolean_preference":
          if (!booleanKeys.includes(intent.key)) throw { message: "Unknown preference" };
          if (intent.key === "commands_see_screen" && intent.enabled && settings.computer_enabled) {
            throw { message: "Turn off Computer use before enabling automatic screenshots.", code: "invalid" };
          }
          settings[intent.key] = !!intent.enabled;
          // AppBackend: turning project names off takes them out of the Dictionary (library.js).
          if (intent.key === "dictionary_from_projects") { if (!settings[intent.key]) state.removeProjectTerms?.(); mock.emit("dictionary-updated", null); }
          // WebCoordinator+NotesAccess.swift: the socket follows the setting (notes.js).
          if (intent.key === "notes_agent_access") setTimeout(() => state.notesAccessChanged?.(), 0);
          if (intent.key.startsWith("meetings_")) setTimeout(() => state.meetingsChanged?.(), 0);
          if (intent.key.startsWith("annotate_")) setTimeout(() => state.annotateChanged?.(), 0);
          break;
        // AppBackend.apply: a known service, ask (stored as absent), always or never (meetings.js).
        case "set_meeting_policy": {
          if (!(state.meetingServices ?? []).some(service => service.id === intent.service) || !["ask", "always", "never"].includes(intent.policy)) throw { message: "Choose ask, always or never for a meeting app." };
          const policies = { ...settings.meeting_apps };
          if (intent.policy === "ask") delete policies[intent.service]; else policies[intent.service] = intent.policy;
          settings.meeting_apps = policies; break;
        }
        // AppBackend.apply: 1, 2, 3 or 5 minutes (annotate.js).
        case "set_annotate_length":
          if (![60, 120, 180, 300].includes(intent.seconds)) throw { message: "Choose 1, 2, 3 or 5 minutes." };
          settings.annotate_max_seconds = intent.seconds; setTimeout(() => state.annotateChanged?.(), 0); break;
        case "set_hotkey": settings.hotkeys[intent.slot] = intent.binding; break;
        case "reassign_hotkey": settings.hotkeys[intent.from] = null; settings.hotkeys[intent.to] = intent.binding; break;
        case "set_enter_to_paste": settings.hotkeys.enter_to_paste = !!intent.enabled; break;
        // AppBackend.apply in Swift: the same choices are accepted.
        case "set_default_agent":
          if (![null, "claude", "codex"].includes(intent.agent ?? null)) throw { message: "Choose Claude Code or Codex." };
          settings.default_agent = intent.agent ?? null; break;
        case "set_agent_finish_rule":
          if (!["pr", "push", "main", "local"].includes(intent.rule)) throw { message: "Unknown rule." };
          if (intent.repository) settings.agent_finish_rules = { ...settings.agent_finish_rules, [intent.repository]: intent.rule };
          else settings.agent_finish_default = intent.rule;
          break;
        case "clear_agent_finish_rule": { const rules = { ...settings.agent_finish_rules }; delete rules[intent.repository]; settings.agent_finish_rules = rules; break; }
        case "set_assistant_silence_minutes":
          if (![1, 2, 5, 10].includes(intent.minutes)) throw { message: "Choose 1, 2, 5 or 10 minutes." };
          settings.assistant_silence_minutes = intent.minutes; break;
        case "set_pulse_minutes":
          if (![0, 15, 30, 60, 120, 240].includes(intent.minutes)) throw { message: "Choose off, 15, 30, 60, 120 or 240 minutes." };
          settings.pulse_minutes = intent.minutes; break;
        case "set_pulse_runner":
          if (!["sayzen", "claude", "codex"].includes(intent.runner)) throw { message: "Choose Sayzen, Claude Code or Codex." };
          settings.pulse_runner = intent.runner; break;
        case "set_wake_word":
          if (!["off", "agents", "always"].includes(intent.mode)) throw { message: "Unknown wake word setting." };
          settings.wake_word = intent.mode; break;
        case "set_recording_retention":
          if (![-1, 0, 7, 30].includes(intent.days)) throw { message: "Unknown retention." };
          settings.recording_retention_days = intent.days; break;
        default: throw { message: `Unknown settings change ${intent.type}` };
      }
      return changed(mock);
    },
    get_profile: () => {
      if (Date.now() < profileFailsUntil) throw { message: "Sayzen is still starting.", code: "unavailable" };
      return { ...state.profile, storage_problems: state.storageProblems };
    },
    storage_reveal: ({ part }) => {
      if (!state.storageProblems.some(problem => problem.part === part)) throw { message: "That file is no longer there.", kind: "storage", code: "not_found" };
      console.info("[dev engine] Finder shows", part); return null;
    },
    storage_start_over: ({ part }, mock) => {
      const problem = state.storageProblems.find(item => item.part === part);
      if (problem?.cause === "keychain") throw { message: "Sayzen couldn't get its key from the Keychain. Quit and reopen Sayzen, and allow it to use its Keychain item.", kind: "storage", code: "keychain" };
      if (!["settings", "history"].includes(part)) throw { message: "Unknown saved data.", kind: "storage", code: "invalid" };
      state.storageProblems = state.storageProblems.filter(item => item.part !== part);
      mock.emit("profile-changed", null); return null;
    },
    complete_onboarding: (_, mock) => { state.profile.has_completed_onboarding = true; mock.emit("profile-changed", null); return null; },
    reset_onboarding: (_, mock) => { state.profile.has_completed_onboarding = false; mock.emit("profile-changed", null); return null; },
    // ?listener=0 keeps the shortcut listener off.
    mark_onboarding_reached_tryit: () => ({ hotkey_listener_ready: params.get("listener") !== "0" && state.permissions.accessibility && state.permissions.input_monitoring }),
    // AppBackend "check_permissions" and "request_*_permission": each request answers whether it is allowed now.
    check_permissions: () => {
      const { microphone, accessibility, input_monitoring, screen_recording } = state.permissions;
      return { microphone, accessibility, microphone_granted: microphone, accessibility_granted: accessibility,
        microphone_denied: windows && !microphone, input_monitoring, screen_recording };
    },
    request_microphone_permission: () => grantLater("microphone"),
    request_accessibility_permission: (_, mock) => {
      if (state.permissions.accessibility) return true;
      if (params.get("access") !== "stale") setTimeout(() => {
        state.permissions.accessibility = true;
        mock.emit("mac-access-changed", null);
      }, 1400);
      return false;
    },
    request_input_monitoring_permission: () => grantLater("input_monitoring"),
    request_screen_recording_permission: () => grantLater("screen_recording"),
    take_open_screen: () => { const value = state.openScreen ?? null; state.openScreen = null; return value; },
    app_version: () => "0.1.0",
    // WebCoordinator "get_licence_notice" (LicenceNotices.read): bundled LICENSE, NOTICE and THIRD_PARTY_NOTICES.md.
    get_licence_notice: ({ document } = {}) => {
      const files = {
        notice: {
          filename: "NOTICE",
          text: [
            "Sayzen",
            "Copyright 2026 Gökay Ege Süren and contributors",
            "",
            "This product is licensed under the Apache License, Version 2.0 (see LICENSE).",
            "It includes third-party software under their own licences; see",
            "THIRD_PARTY_NOTICES.md.",
            "",
            "Trademarks",
            "----------",
            "\"Sayzen\" and the Sayzen icon are trademarks of Gökay Ege Süren.",
          ].join("\n"),
        },
        license: {
          filename: "LICENSE",
          text: [
            "                                 Apache License",
            "                           Version 2.0, January 2004",
            "                        http://www.apache.org/licenses/",
            "",
            "   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION",
            "",
            "   (Dev mock preview — the packaged app bundles the full LICENSE file.)",
          ].join("\n"),
        },
        third_party: {
          filename: "THIRD_PARTY_NOTICES.md",
          text: [
            "# Third-party notices",
            "",
            "Sayzen is licensed under the Apache License 2.0 (see `LICENSE`). It includes or links the third-party components below, each under its own licence.",
            "",
            "| Ecosystem | Component | Version | Licence |",
            "| --- | --- | --- | --- |",
            "| Swift (Mac app) | argmax-oss-swift | 1.1.1 | MIT |",
            "| Swift (Mac app) | fluidaudio | 0.18.0 | Apache-2.0 |",
            "| Swift (Mac app) | sparkle | 2.10.0 | MIT and others |",
            "| Web (React UI) | react | 19.2.4 | MIT |",
            "| Web (React UI) | @fontsource-variable/geist | 5.2.8 | OFL-1.1 |",
            "",
            "(Dev mock preview — the packaged app bundles the full THIRD_PARTY_NOTICES.md file.)",
          ].join("\n"),
        },
      };
      const entry = files[document];
      if (!entry) throw { kind: "notices", code: "invalid_document", message: "Unknown licence document.", retryable: false };
      return { document, ...entry };
    },
    // WebCoordinator "get_update_status", "check_for_updates_now" and "install_update"; see ?update above.
    get_update_status: () => state.update,
    check_for_updates_now: () => {
      const found = kind ? offer(kind === "1" || kind === "later" ? "ready" : "available") : null;
      showUpdate({ ...none, phase: "checking" });
      setTimeout(() => {
        showUpdate(found ?? { ...none, phase: "current" });
        if (!found) setTimeout(() => state.update.phase === "current" && showUpdate(none), 4000);
      }, 1200);
      return null;
    },
    install_update: () => {
      const current = state.update;
      if (current.phase === "ready") { showUpdate({ ...current, phase: "installing" }); setTimeout(() => showUpdate(none), 2500); return null; }
      let progress = 0;
      const tick = setInterval(() => {
        progress = Math.min(1, progress + 0.12);
        if (kind === "fail" && progress > 0.5) { clearInterval(tick); showUpdate({ ...current, phase: "failed", progress: null, message: "The download stopped." }); return; }
        showUpdate({ ...current, phase: progress < 1 ? "downloading" : "installing", progress: progress < 1 ? progress : null });
        if (progress >= 1) { clearInterval(tick); setTimeout(() => showUpdate(none), 2500); }
      }, 250);
      showUpdate({ ...current, phase: "downloading", progress: 0 });
      return null;
    },
    app_restart: () => null,
    window_start_drag: () => null,
    window_set_theme: () => null,
    window_set_background: () => null,
    // WebCoordinator "get_system_glass": System Settings' Liquid Glass slider, Reduce Transparency and Increase
    // Contrast. ?glass=… picks one (clear by default, as on a new Mac). A browser can't show native glass, so
    // "native" is false unless ?native=1, which leaves the sidebar see-through to check the page's side of it.
    get_system_glass: () => ({ native: params.get("native") === "1", look: glassLooks[params.get("glass")] || glassLooks.clear }),
    // Where the page asks native to put the glass behind the sidebar.
    window_glass: args => { state.windowGlass = args; return null; },
    clipboard_write_text: () => null,
    dictation_unplaced: (_args) => null, // { text, secret?: boolean }; the native engine conceals secret fallbacks.
    open_external: ({ url }) => { console.info("[dev engine] open", url); return null; },
    // WebCoordinator "get_fn_key_usage" (FnKeyUsage.payload). ?fn=nothing|input|emoji|dictation picks the
    // "Press 🌐 key to" setting; by default it is unset (the system default), as on a new Mac.
    get_fn_key_usage: () => {
      if (windows) return { usage: "do_nothing", fn_shortcut: false, conflict: false, listener_ready: params.get("listener") !== "0" };
      const usage = { nothing: "do_nothing", input: "change_input_source", emoji: "emoji_and_symbols", dictation: "start_dictation" }[params.get("fn")] ?? "system_default";
      const fn_shortcut = ["push_to_talk", "persistent", "command", "persistent_command"].some(slot => settings.hotkeys[slot]?.primary_keycode === 63);
      const listener_ready = params.get("listener") !== "0" && state.permissions.accessibility && state.permissions.input_monitoring;
      // NativeHotkeys.reinstallCarbon: simulate successful registration of eligible combinations.
      const ready = binding => !!binding && (listener_ready || (!binding.primary_is_modifier
        && binding.primary_keycode < 128 && binding.required_flags !== 0
        && !(binding.required_flags & 0x800000) && !(binding.required_device_flags & 0x207F)));
      return { usage, fn_shortcut, conflict: fn_shortcut && usage !== "do_nothing", listener_ready,
        accessibility: state.permissions.accessibility, input_monitoring: state.permissions.input_monitoring,
        push_to_talk_ready: ready(settings.hotkeys.push_to_talk), persistent_ready: ready(settings.hotkeys.persistent),
        command_ready: ready(settings.hotkeys.command), persistent_command_ready: ready(settings.hotkeys.persistent_command) };
    },
  });
})();
