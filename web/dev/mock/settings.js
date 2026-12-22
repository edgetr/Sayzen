// Development only: simulated engine commands for the "settings" area. Shapes must match the Swift engine:
// AppBackend.swift (providers, model catalog, speech models, microphones, data locations), WebCoordinator.swift
// (hotkey capture), NativeHotkeys.swift (binding display and advisory). The agents are agents.js's, the microphone
// monitor onboarding.js's, History's commands library.js's.
// ?screen=settings/ai opens a section as the engine would, ?keys=0 starts without API keys. With ?onboarding=1 it is a
// new install: no keys, Parakeet selected and nothing downloaded (?model=ready: Small downloaded and in use;
// ?fail=model: the first download fails).
(() => {
  const params = new URLSearchParams(location.search);
  const windows = params.get("platform") === "windows";
  const mock = window.__mock;
  const state = mock.state;
  if (params.get("screen")) state.openScreen = params.get("screen");
  const settings = state.settings;
  if (settings) settings.save_history = true;

  // ── Microphones (MicrophoneDevices.list(includeVirtual:)): the system input first and always listed ──
  // ?mic=bluetooth makes the headset the Mac's input, as when AirPods connect.
  state.microphones = [
    { id: "BuiltInMicrophoneDevice", name: windows ? "Microphone Array" : "MacBook Pro Microphone", is_bluetooth: false, is_virtual: false },
    { id: "AirPodsPro-UID", name: "Ege's AirPods Pro", is_bluetooth: true, is_virtual: false },
    { id: "StudioDisplay-UID", name: "Studio Display Microphone", is_bluetooth: false, is_virtual: false },
    { id: "BlackHole2ch_UID", name: "BlackHole 2ch", is_bluetooth: false, is_virtual: true },
  ];
  const systemInput = params.get("mic") === "bluetooth" ? "AirPodsPro-UID" : "BuiltInMicrophoneDevice";
  const microphones = () => state.microphones
    .map(item => ({ ...item, is_default: item.id === systemInput }))
    .filter(item => settings.show_virtual_microphones || !item.is_virtual || item.is_default)
    .sort((left, right) => left.is_default === right.is_default ? left.name.localeCompare(right.name) : left.is_default ? -1 : 1);

  // ── Hotkeys: capture reads the next key in this page, as the native tap would ──
  const modifierCodes = { MetaLeft: [55, 0x100000, 0x8], MetaRight: [54, 0x100000, 0x10], AltLeft: [58, 0x80000, 0x20], AltRight: [61, 0x80000, 0x40],
    ShiftLeft: [56, 0x20000, 0x2], ShiftRight: [60, 0x20000, 0x4], ControlLeft: [59, 0x40000, 0x1], ControlRight: [62, 0x40000, 0x2000] };
  const keyCodes = { Space: 49, Enter: 36, Tab: 48, Backspace: 51, KeyA: 0, KeyS: 1, KeyD: 2, KeyF: 3, KeyH: 4, KeyG: 5, KeyZ: 6, KeyX: 7, KeyC: 8, KeyV: 9,
    KeyB: 11, KeyQ: 12, KeyW: 13, KeyE: 14, KeyR: 15, KeyY: 16, KeyT: 17, KeyO: 31, KeyU: 32, KeyI: 34, KeyP: 35, KeyL: 37, KeyJ: 38, KeyK: 40, KeyN: 45, KeyM: 46,
    F1: 122, F2: 120, F3: 99, F4: 118, F5: 96, F6: 97, F7: 98, F8: 100, F9: 101, F10: 109, F11: 103, F12: 111, ArrowLeft: 123, ArrowRight: 124, ArrowDown: 125, ArrowUp: 126 };
  const names = { 36: "Return", 48: "Tab", 49: "Spacebar", 51: "Delete", 53: "Esc", 54: "Right ⌘", 55: "⌘", 56: "⇧", 58: "⌥", 59: "⌃", 60: "Right ⇧",
    61: "Right ⌥", 62: "Right ⌃", 63: "Fn", 76: "Enter", 123: "←", 124: "→", 125: "↓", 126: "↑", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
    98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12" };
  if (windows) {
    Object.assign(modifierCodes, { ControlLeft: [0xA2, 1, 0], ControlRight: [0xA3, 1, 1], AltLeft: [0xA4, 2, 0], AltRight: [0xA5, 2, 1], ShiftLeft: [0xA0, 4, 0], ShiftRight: [0xA1, 4, 1], MetaLeft: [0x5B, 8, 0], MetaRight: [0x5C, 8, 1] });
    Object.assign(keyCodes, { Space: 0x20, Enter: 0x0D, Tab: 9, Backspace: 8, ArrowLeft: 0x25, ArrowUp: 0x26, ArrowRight: 0x27, ArrowDown: 0x28 });
    for (const key of Object.keys(keyCodes)) {
      if (key.startsWith("Key")) keyCodes[key] = key.charCodeAt(3);
      if (/^F\d+$/.test(key)) keyCodes[key] = 0x6F + Number(key.slice(1));
    }
  }
  const letters = Object.fromEntries(Object.entries(keyCodes).filter(([key]) => key.startsWith("Key")).map(([key, code]) => [code, key.slice(3)]));
  const display = binding => {
    if (!binding || typeof binding.primary_keycode !== "number") return ["", []];
    if (windows) {
      const code = binding.primary_keycode;
      const winNames = { 8: "Backspace", 9: "Tab", 13: "Enter", 27: "Esc", 19: "Pause", 20: "Caps Lock", 32: "Space", 33: "Page Up", 34: "Page Down", 35: "End", 36: "Home", 44: "Print Screen", 45: "Insert", 46: "Delete", 144: "Num Lock", 145: "Scroll Lock", 93: "Menu", 16: "Shift", 17: "Ctrl", 18: "Alt", 37: "←", 38: "↑", 39: "→", 40: "↓", 91: "Windows", 92: "Right Windows", 160: "Shift", 161: "Right Shift", 162: "Ctrl", 163: "Right Ctrl", 164: "Alt", 165: "Right Alt" };
      const label = code >= 1000 ? `Mouse ${code - 999}` : winNames[code] ?? (((code >= 65 && code <= 90) || (code >= 48 && code <= 57)) ? String.fromCharCode(code) : code >= 96 && code <= 105 ? `Num ${code - 96}` : code >= 112 && code <= 135 ? `F${code - 111}` : `Key ${code}`);
      return [label, [[1, "Ctrl"], [2, "Alt"], [4, "Shift"], [8, "Windows"]].filter(([flag]) => binding.required_flags & flag).map(([, name]) => binding.required_device_flags & 1 ? `Right ${name}` : name)];
    }
    const modifiers = [];
    for (const [flag, label, right, left] of [[0x40000, "⌃", 0x2000, 0x1], [0x80000, "⌥", 0x40, 0x20], [0x20000, "⇧", 0x4, 0x2], [0x100000, "⌘", 0x10, 0x8], [0x800000, "Fn", 0, 0]]) {
      if (!(binding.required_flags & flag)) continue;
      const device = binding.required_device_flags || 0;
      modifiers.push(right && device & right && !(device & left) ? `Right ${label}` : label);
    }
    const code = binding.primary_keycode;
    return [code >= 1000 ? `Mouse ${code - 999}` : names[code] ?? letters[code] ?? `Key ${code}`, modifiers];
  };
  let capture = null;
  const stopCapture = () => { if (capture) { window.removeEventListener("keydown", capture.down, true); window.removeEventListener("keyup", capture.up, true); capture = null; } };
  const startCapture = () => {
    stopCapture();
    const held = new Map();
    let candidate = null;
    const flagsOf = () => [...held.values()].reduce((sum, [, flag]) => sum | flag, 0);
    const deviceOf = () => [...held.values()].reduce((sum, [, , device]) => sum | device, 0);
    const send = binding => { mock.emit("hotkey-captured", { binding, display_primary: display(binding)[0], display_modifiers: display(binding)[1] }); };
    const down = event => {
      event.preventDefault(); event.stopPropagation();
      if (event.repeat) return;
      if (event.code === "Escape") { stopCapture(); mock.emit("hotkey-capture-cancelled", null); return; }
      const modifier = modifierCodes[event.code];
      if (modifier) {
        candidate = { activation: "press", primary_is_modifier: true, primary_keycode: modifier[0], required_flags: flagsOf(), required_device_flags: deviceOf() };
        held.set(event.code, modifier);
        return;
      }
      candidate = null;
      const code = keyCodes[event.code];
      if (code === undefined) return;
      send({ activation: "press", primary_is_modifier: false, primary_keycode: code, required_flags: flagsOf(), required_device_flags: deviceOf() });
    };
    const up = event => {
      event.preventDefault(); event.stopPropagation();
      const modifier = modifierCodes[event.code];
      if (modifier && candidate && candidate.primary_keycode === modifier[0]) { send(candidate); candidate = null; }
      held.delete(event.code);
    };
    window.addEventListener("keydown", down, true);
    window.addEventListener("keyup", up, true);
    capture = { down, up };
  };

  // ── AI providers (providerSettings, ModelCatalog.object) ──
  const onboarding = params.get("onboarding") === "1";
  const noKeys = params.get("keys") === "0" || onboarding;
  // Dictation cleanup (CleanupEngine, OnDeviceAvailability.payload): on this Mac by default. ?ondevice=unavailable is
  // Apple Intelligence turned off; ?ondevice=not_ready|device_not_eligible|unsupported_os names another reason.
  // Windows has only the provider.
  const onDeviceParam = params.get("ondevice");
  const onDevice = windows ? { available: false, reason: "unsupported_platform" }
    : !onDeviceParam || onDeviceParam === "available" ? { available: true, reason: null }
    : { available: false, reason: onDeviceParam === "unavailable" ? "not_enabled" : onDeviceParam };
  const provider = {
    cleanup_engine: windows ? "provider" : "on_device", on_device: onDevice,
    assistant_shared_model: true, assistant_orchestrator_provider: "anthropic", assistant_orchestrator_model: "latest:haiku", assistant_task_provider: "openai", assistant_task_model: "latest:luna",
    llm_provider: "anthropic", anthropic_model: "latest:haiku", openai_model: "latest:luna", openrouter_model: "openrouter/free",
    has_anthropic_key: !noKeys, has_openai_key: false, has_openrouter_key: !noKeys,
    whisper_model: "base", model_ready: true, model_status: "Whisper base · runs locally", available_models: [], key_status: "",
    whisper_preparing: false, whisper_download_progress: null,
    anthropic_reasoning: "medium", openai_reasoning: "medium",
  };
  // ReasoningEffort.anthropicLevels / openAILevels in Swift.
  const reasoningLevels = { anthropic_reasoning: ["low", "medium", "high", "xhigh", "max"], openai_reasoning: ["low", "medium", "high"] };
  const choice = (value, label, model_id = value) => ({ value, label, model_id });
  const catalogs = {
    anthropic: { featured: [choice("latest:fable", "Fable 5.2", "claude-fable-5-2"), choice("latest:opus", "Opus 5.6", "claude-opus-5-6"), choice("latest:sonnet", "Sonnet 5.6", "claude-sonnet-5-6"), choice("latest:haiku", "Haiku 5.5", "claude-haiku-5-5")],
      legacy: [choice("claude-sonnet-5-5", "Sonnet 5.5"), choice("claude-opus-5-5", "Opus 5.5"), choice("claude-fable-5-1", "Fable 5.1"), choice("claude-opus-5", "Opus 5"), choice("claude-sonnet-5", "Sonnet 5"), choice("claude-opus-4-6", "Opus 4.6"), choice("claude-sonnet-4-6", "Sonnet 4.6"), choice("claude-haiku-4-5-20251001", "Haiku 4.5")] },
    openai: { featured: [choice("latest:astra", "GPT-6 Astra", "gpt-6-astra"), choice("latest:sol", "GPT-6.1 Sol", "gpt-6.1-sol"), choice("latest:terra", "GPT-5.6 Terra", "gpt-5.6-terra"), choice("latest:luna", "GPT-6 Luna", "gpt-6-luna")],
      legacy: [choice("gpt-5.5-terra", "GPT-5.5 Terra"), choice("gpt-5-sol", "GPT-5 Sol"), choice("o4-mini", "o4 Mini")] },
    // With a key: the free router and the three most used models from OpenRouter's rankings.
    openrouter: { featured: [choice("openrouter/free", "Free models router"), choice("deepseek/deepseek-v4.1-flash", "DeepSeek: DeepSeek V4.1 Flash"), choice("anthropic/claude-sonnet-5.6", "Anthropic: Claude Sonnet 5.6"), choice("minimax/minimax-m3.1-flash", "MiniMax: MiniMax M3.1 Flash")], legacy: [] },
  };
  // ModelCatalogBuilder.fallback(for:): before a key, each provider's built-in list (OpenRouter: the free router and openRouterRecommended).
  const fallbacks = {
    anthropic: catalogs.anthropic.featured,
    openai: catalogs.openai.featured,
    openrouter: [choice("openrouter/free", "Free models router"), choice("anthropic/claude-sonnet-5.6", "Anthropic: Claude Sonnet 5.6"), choice("google/gemini-3.5-flash", "Google: Gemini 3.5 Flash"), choice("deepseek/deepseek-v4.1-flash", "DeepSeek: DeepSeek V4.1 Flash")],
  };
  // ModelCatalogBuilder.anthropicOlder.
  const anthropicOlder = [choice("claude-fable-5-1", "Fable 5.1"), choice("claude-opus-5-5", "Opus 5.5"), choice("claude-sonnet-5-5", "Sonnet 5.5"), choice("claude-haiku-4-5-20251001", "Haiku 4.5")];
  // OpenRouterDirectory: a sample of OpenRouter's public GET /api/v1/models list as [id, name, context_length, free, outputs text].
  const openRouterList = [
    ["openrouter/free", "Free Models Router", 200000, true, true],
    ["openrouter/auto", "Auto Router", 2000000, false, true],
    ["anthropic/claude-fable-5.2", "Anthropic: Claude Fable 5.2", 1000000, false, true],
    ["anthropic/claude-opus-5.6", "Anthropic: Claude Opus 5.6", 1000000, false, true],
    ["anthropic/claude-sonnet-5.6", "Anthropic: Claude Sonnet 5.6", 1000000, false, true],
    ["anthropic/claude-haiku-5.5", "Anthropic: Claude Haiku 5.5", 1000000, false, true],
    ["anthropic/claude-sonnet-5.6:batch", "Anthropic: Claude Sonnet 5.6 (batch)", 1000000, false, true],
    ["openai/gpt-6-astra", "OpenAI: GPT-6 Astra", 1050000, false, true],
    ["openai/gpt-6.1-sol", "OpenAI: GPT-6.1 Sol", 1050000, false, true],
    ["openai/gpt-5.6-terra", "OpenAI: GPT-5.6 Terra", 1050000, false, true],
    ["openai/gpt-6-luna", "OpenAI: GPT-6 Luna", 1050000, false, true],
    ["google/gemini-4-argon", "Google: Gemini 4 Argon", 1048576, false, true],
    ["google/gemini-3.8-flash", "Google: Gemini 3.8 Flash", 1048576, false, true],
    ["google/gemini-3.5-flash", "Google: Gemini 3.5 Flash", 1048576, false, true],
    ["google/gemma-4-31b-it:free", "Google: Gemma 4 31B (free)", 262144, true, true],
    ["deepseek/deepseek-v4.1-flash", "DeepSeek: DeepSeek V4.1 Flash", 1048576, false, true],
    ["deepseek/deepseek-v4-pro-0813", "DeepSeek: DeepSeek V4 Pro 0813", 1048576, false, true],
    ["minimax/minimax-m3.1-flash", "MiniMax: MiniMax M3.1 Flash", 1048576, false, true],
    ["moonshotai/kimi-k3", "MoonshotAI: Kimi K3", 1048576, false, true],
    ["x-ai/grok-4.7", "SpaceXAI: Grok 4.7", 500000, false, true],
    ["nvidia/nemotron-3-super-120b-a12b:free", "NVIDIA: Nemotron 3 Super (free)", 262144, true, true],
    ["recursive/flint-v1.0:free", "Recursive: Flint (free)", 262144, true, true],
    ["google/gemini-nano-banana-2.1", "Google: Nano Banana 2.1", 65536, false, true],
    ["black-forest-labs/flux-3", "Black Forest Labs: FLUX 3", null, false, false],
  ].map(([id, name, context_length, free, text]) => ({ id, name, context_length, free, text }));
  // ?openrouter=offline simulates a failed fetch of the list.
  let openRouterLoaded = params.get("openrouter") === "offline" ? null : false;
  // ModelCatalogBuilder.searchOpenRouter: every word in the name or ID; exact, then leading matches; base models before variants.
  const fold = text => text.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase();
  const searchOpenRouter = (query, limit = 40) => {
    const phrase = fold(query).split(/\s+/).filter(Boolean).join(" ");
    if (!phrase) return { models: [], total: 0 };
    const terms = phrase.split(" ");
    const after = (text, separator) => text.includes(separator) ? text.slice(text.indexOf(separator) + separator.length) : text;
    const found = openRouterList.filter(model => model.text).flatMap(model => {
      const id = fold(model.id), name = fold(model.name), haystack = `${id} ${name}`;
      if (!terms.every(term => haystack.includes(term))) return [];
      const rank = id === phrase || after(id, "/") === phrase ? 0
        : [id, name, after(id, "/"), after(name, ": ")].some(value => value.startsWith(phrase)) ? 1
        : haystack.includes(phrase) ? 2 : 3;
      return [{ model, rank, variant: model.id.includes(":") }];
    });
    found.sort((a, b) => a.rank - b.rank || Number(a.variant) - Number(b.variant) || a.model.name.localeCompare(b.model.name, undefined, { numeric: true }) || (a.model.id < b.model.id ? -1 : 1));
    return { models: found.slice(0, limit).map(({ model }) => ({ id: model.id, name: model.name, context_length: model.context_length, free: model.free })), total: found.length };
  };
  const requested = args => {
    const value = args.provider ?? provider.llm_provider;
    if (!["anthropic", "openai", "openrouter"].includes(value)) throw { message: "Choose Anthropic, OpenAI, or OpenRouter.", code: "invalid_provider" };
    return value;
  };
  const providerChanged = () => {
    mock.emit("sayzen-provider-settings-changed", { ...provider });
    mock.state.setAssistantKeyPresence?.(provider[`has_${provider.assistant_orchestrator_provider}_key`]);
  };

  // AppBackend.setComputerEnabled clears an old display preference when Screen Recording is unavailable.
  if (!windows) {
    let enabled = params.get("computer") === "on";
    settings.computer_enabled = enabled;
    if (params.get("computer") === "denied") state.permissions.accessibility = false;
    const status = () => ({
      enabled, accessibility: state.permissions.accessibility, screen: state.permissions.screen_recording,
      ready: provider[`has_${provider.assistant_orchestrator_provider}_key`],
    });
    mock.register({
      computer_status: status,
      computer_set_enabled: args => {
        if (typeof args.enabled !== "boolean") throw { message: "Choose whether to allow computer use." };
        enabled = args.enabled;
        settings.computer_enabled = enabled;
        if (enabled && !status().screen) settings.commands_see_screen = false;
        mock.emit("settings-changed", settings);
        return status();
      },
      // Simulate the response without opening anything outside this page.
      computer_try: () => {
        if (!enabled || !status().accessibility || !status().ready) throw { message: "Finish setting up computer use first." };
        return status();
      },
    });
  }
  const catalog = name => {
    const source = provider[`has_${name}_key`] ? catalogs[name] : { featured: fallbacks[name], legacy: name === "anthropic" ? anthropicOlder : [] };
    const selected = provider[`${name}_model`];
    const selected_label = name === "openrouter" && openRouterLoaded ? openRouterList.find(model => model.id === selected)?.name ?? null : null;
    return { ...source, allows_custom: name === "openrouter", selected, selected_label, fetched_at: provider[`has_${name}_key`] ? Date.now() - 3600_000 : null };
  };

  // ── Speech models (SpeechModelCatalog.offered, WhisperModelSelection) ──
  // Parakeet (English) first, then Whisper's (multilingual). ?whisper=none starts with nothing downloaded and
  // Parakeet selected, as a new install; ?whisper=removed has Base, the selected model, emptied in Finder
  // (AppModel.verifyWhisperFiles); ?speech=whisper has Tiny and Base on disk and Base in use, as an install from
  // before Parakeet; otherwise Parakeet and Base are on disk and Parakeet is in use.
  const parakeet = "parakeet-tdt-0.6b-v2";
  const known = [parakeet, "tiny", "base", "small", "large-v3-v20240930_626MB"];
  const engineName = id => id === parakeet ? "Parakeet" : "Whisper";
  const label = id => id === parakeet ? "Parakeet" : `Whisper ${id}`;
  const smallReady = onboarding && params.get("model") === "ready";
  const noWhisper = params.get("whisper") === "none" || (onboarding && !smallReady), removed = params.get("whisper") === "removed", olderInstall = params.get("speech") === "whisper";
  const downloaded = new Set(noWhisper ? [] : smallReady ? ["small"] : removed ? ["tiny"] : olderInstall ? ["tiny", "base"] : [parakeet, "base"]);
  const incomplete = new Set(removed ? ["base"] : []);
  let failNextDownload = params.get("fail") === "model";
  provider.whisper_model = smallReady ? "small" : removed || olderInstall ? "base" : parakeet;
  provider.model_status = `${label(provider.whisper_model)} · runs locally`;
  provider.recommended_whisper_model = parakeet;
  if (noWhisper) Object.assign(provider, { model_ready: false, model_status: "Parakeet is not loaded" });
  if (removed) Object.assign(provider, { model_ready: false, model_status: windows ? "Whisper base is no longer on this PC." : "Whisper base is no longer on this Mac." });
  // The engine's single answer: what is selected, what is being prepared, and what dictation uses.
  const whisper = { preparing: null, stage: "idle", progress: null, inUse: noWhisper || removed ? null : provider.whisper_model };
  const files = id => downloaded.has(id) ? "complete" : incomplete.has(id) ? "incomplete" : "missing";
  const syncProvider = () => {
    const selected = provider.whisper_model;
    // WhisperModelSelection.selectedState: a preparation that failed stays "failed" until another starts.
    const state = whisper.inUse === selected ? "ready" : whisper.preparing === selected ? whisper.stage : whisper.stage === "failed" ? "failed" : "idle";
    Object.assign(provider, {
      model_ready: whisper.inUse === selected, model_state: state, model_files: files(selected), incomplete_models: known.filter(id => incomplete.has(id)),
      model_progress: state === "downloading" ? whisper.progress : null, downloaded_models: known.filter(id => downloaded.has(id)),
      whisper_in_use: whisper.inUse === selected ? selected : null, whisper_preparing_model: whisper.preparing,
      whisper_preparing: whisper.preparing !== null, whisper_download_progress: state === "downloading" ? whisper.progress : null,
    });
  };
  const whisperModels = () => known.map(id => {
    const inUse = whisper.inUse === id && id === provider.whisper_model;
    const state = inUse ? "ready" : whisper.preparing === id ? whisper.stage : id === provider.whisper_model && whisper.stage === "failed" ? "failed" : "idle";
    return { id, family: id === parakeet ? "parakeet" : "whisper", languages: id === parakeet ? "english" : "multilingual",
      downloaded: downloaded.has(id), selected: id === provider.whisper_model, ready: inUse, in_use: inUse,
      state, progress: state === "downloading" ? whisper.progress : null, files: files(id) };
  });
  const whisperChanged = () => { syncProvider(); providerChanged(); };
  syncProvider();
  let preparation = null;
  const stopPreparation = () => { clearInterval(preparation); clearTimeout(preparation); preparation = null; };
  const prepare = () => {
    stopPreparation();
    const model = provider.whisper_model;
    whisper.inUse = null; whisper.preparing = model;
    if (downloaded.has(model)) {
      whisper.stage = "loading"; whisper.progress = null; provider.model_status = `Loading ${engineName(model)} on this ${windows ? "PC" : "Mac"}…`; whisperChanged();
      preparation = setTimeout(finish, 1200);
      return;
    }
    whisper.stage = "downloading"; whisper.progress = 0; provider.model_status = model === parakeet ? "Downloading Parakeet…" : `Downloading Whisper ${model}…`; whisperChanged();
    preparation = setInterval(() => {
      whisper.progress = Math.min(1, whisper.progress + 0.07);
      if (failNextDownload && whisper.progress > 0.45) {
        failNextDownload = false; stopPreparation(); whisper.preparing = null; whisper.stage = "failed"; whisper.progress = null;
        provider.model_status = `${engineName(model)} could not load. Try preparing the model again.`; whisperChanged(); return;
      }
      provider.model_status = `Downloading ${engineName(model)}… ${Math.round(whisper.progress * 100)}%`;
      whisperChanged();
      if (whisper.progress >= 1) {
        stopPreparation(); downloaded.add(model); incomplete.delete(model);
        whisper.stage = "loading"; whisper.progress = null; whisperChanged();
        preparation = setTimeout(finish, 600);
      }
    }, 350);
    function finish() {
      preparation = null; whisper.preparing = null; whisper.stage = "ready"; whisper.inUse = model;
      provider.model_status = `${label(model)} · runs locally`; whisperChanged();
    }
  };
  // AppModel.cancelWhisperPreparation: a cancelled download leaves nothing behind.
  const cancelPreparation = () => {
    if (!whisper.preparing) return;
    const model = whisper.preparing;
    stopPreparation(); whisper.preparing = null; whisper.stage = "idle"; whisper.progress = null;
    provider.model_status = `${engineName(model)} preparation cancelled`; whisperChanged();
  };

  mock.register({
    // start_mic_monitor and stop_mic_monitor are onboarding.js's (a voice-like signal, for its step and for Settings).
    get_microphone_list: () => microphones(),

    start_hotkey_capture: () => { startCapture(); return null; },
    stop_hotkey_capture: () => { stopCapture(); return null; },
    get_binding_display: ({ binding } = {}) => display(binding),
    get_binding_advisory: ({ binding } = {}) => {
      if (!binding) return null;
      if (windows) {
        if (binding.primary_is_modifier && !binding.required_flags && binding.primary_keycode !== 0xA3) return { kind: "bare_modifier" };
        if (!binding.primary_is_modifier && !binding.required_flags) return { kind: "os_shortcut", shortcut: `Unmodified ${display(binding)[0]}` };
        if (binding.required_flags === 8) return { kind: "os_shortcut", shortcut: `Windows ${display(binding)[0]}` };
        if (binding.primary_keycode === 9 && binding.required_flags === 2) return { kind: "os_shortcut", shortcut: "Alt Tab" };
        return null;
      }
      if (binding.primary_is_modifier && binding.required_flags === 0 && binding.primary_keycode !== 63) return { kind: "bare_modifier" };
      if (!binding.primary_is_modifier && binding.required_flags === 0) return { kind: "os_shortcut", shortcut: `Unmodified ${display(binding)[0]}` };
      if (binding.primary_keycode === 49 && binding.required_flags === 0x100000) return { kind: "os_shortcut", shortcut: "⌘ Space" };
      if (binding.primary_keycode === 48 && binding.required_flags === 0x100000) return { kind: "os_shortcut", shortcut: "⌘ Tab" };
      return null;
    },

    sayzen_get_provider_settings: () => { syncProvider(); return { ...provider, has_api_key: provider[`has_${provider.llm_provider}_key`] }; },
    sayzen_save_provider_settings: args => {
      const value = args.settings ?? args;
      if (value.llm_provider !== undefined) provider.llm_provider = requested({ provider: value.llm_provider });
      for (const name of ["anthropic", "openai", "openrouter"]) {
        const key = `${name}_model`;
        if (value[key] === undefined) continue;
        const trimmed = String(value[key]).trim();
        if (trimmed.length > 256 || (name === provider.llm_provider && !trimmed)) throw { message: "Enter a valid model ID for the selected provider.", code: "invalid_model" };
        provider[key] = trimmed;
      }
      if (value.cleanup_engine !== undefined) {
        if (!["on_device", "provider"].includes(value.cleanup_engine) || (windows && value.cleanup_engine !== "provider")) {
          throw { message: windows ? "Dictation cleanup on this PC uses your AI provider." : "Choose On this Mac or Your AI provider.", code: "invalid_cleanup_engine" };
        }
        provider.cleanup_engine = value.cleanup_engine;
      }
      if (value.assistant_shared_model !== undefined) provider.assistant_shared_model = value.assistant_shared_model === true;
      for (const role of ["orchestrator", "task"]) {
        for (const part of ["provider", "model"]) {
          const key = `assistant_${role}_${part}`;
          if (value[key] !== undefined) provider[key] = value[key];
        }
      }
      for (const [key, levels] of Object.entries(reasoningLevels)) {
        if (value[key] === undefined) continue;
        if (!levels.includes(value[key])) throw { message: "Choose a reasoning level.", code: "invalid_reasoning" };
        provider[key] = value[key];
      }
      mock.emit("settings-changed", settings); providerChanged();
      return { ...provider };
    },
    sayzen_save_key: args => {
      const name = requested(args);
      if (!String(args.apiKey ?? "").trim()) throw { message: "Enter an API key first." };
      provider[`has_${name}_key`] = true; providerChanged();
      return { ...provider };
    },
    sayzen_remove_key: args => { provider[`has_${requested(args)}_key`] = false; providerChanged(); return { ...provider }; },
    sayzen_get_model_catalog: async args => {
      const name = requested(args);
      if (args.refresh) {
        if (!provider[`has_${name}_key`]) throw { message: `Add a ${name} API key first.`, code: "missing_key" };
        await new Promise(resolve => setTimeout(resolve, 700));
      }
      return catalog(name);
    },
    sayzen_search_openrouter_models: async ({ query = "", refresh = false } = {}) => {
      if (String(query).length > 200) throw { message: "Shorten the search.", code: "invalid_query" };
      if (openRouterLoaded === null) throw { kind: "network", message: "OpenRouter's model list could not be loaded. Try again.", code: "catalog_unavailable" };
      if (!openRouterLoaded || refresh) { await new Promise(resolve => setTimeout(resolve, 600)); openRouterLoaded = true; }
      return searchOpenRouter(String(query));
    },
    sayzen_get_whisper_models: () => whisperModels(),
    sayzen_load_whisper: ({ model } = {}) => {
      if (model !== undefined) {
        if (!/^[a-zA-Z0-9_.-]{1,128}$/.test(model)) throw { message: "Invalid Whisper model name" };
        provider.whisper_model = model;
      }
      prepare();
      return { ...provider };
    },
    sayzen_cancel_whisper_download: () => { cancelPreparation(); return whisperModels(); },
    // Deleting the model in use unloads it; dictation moves to another downloaded model, or waits for a download.
    sayzen_delete_whisper_model: ({ model }) => {
      if (!known.includes(model)) throw { message: "Invalid Whisper model name" };
      if (whisper.preparing === model) throw { message: "Wait for the model to finish loading.", code: "model_busy" };
      const wasSelected = model === provider.whisper_model;
      if (whisper.inUse === model) whisper.inUse = null;
      downloaded.delete(model);
      const next = known.find(id => downloaded.has(id));
      if (wasSelected && next) { provider.whisper_model = next; prepare(); } else whisperChanged();
      return whisperModels();
    },

    // delete_all_history is library.js's, which holds the sessions it clears.
    get_storage_usage: () => ({ recordings: 41_820_160, history: 412_000, models: 629_145_600, worktrees: 0 }),
    get_data_locations: () => windows ? { data: "C:\\Users\\User\\AppData\\Local\\Sayzen", models: "C:\\Users\\User\\AppData\\Local\\Sayzen\\Models" } : ({ data: "/Users/ege/Library/Application Support/Sayzen", models: "/Users/ege/Library/Application Support/Sayzen/Models" }),
    reveal_data_location: ({ kind }) => { console.info("[dev engine] reveal", kind); return null; },
  });
})();
