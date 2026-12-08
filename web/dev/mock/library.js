// Development only: simulated engine commands for the "library" area: Dictionary, Snippets, Formatting and History.
// Shapes follow Sources/Sayzen/AppBackend.swift (dictionary, snippets, formatting, history, Wispr Flow import), FormattingRules.swift,
// CorrectionLearning.swift (suggestions) and WebCoordinator.swift (reply_agent_task_from_history).
// ?empty=1 starts with nothing saved, for checking empty states.
(() => {
  const empty = new URLSearchParams(location.search).get("empty") === "1";
  const fail = (message, code = "invalid") => { throw { message, code }; };
  const uuid = () => crypto.randomUUID().toUpperCase();
  const cleaned = text => String(text ?? "").split(/\s+/).filter(Boolean).join(" ").normalize("NFC");
  const normalized = text => cleaned(text).toLowerCase();
  const iso = date => date.toISOString().replace(/\.\d{3}Z$/, "Z");
  const ago = minutes => iso(new Date(Date.now() - minutes * 60000));

  // Dictionary: { id, word, misspellings, source? } (AppBackend.mutateTerm). Project names carry source "projects",
  // come after the hand-written words and don't count toward their limit of 100 (AppBackend "Project names").
  const projectNames = ["Volplane", "Glide", "FitLink", "Carvis", "Lattice", "Velox", "KeyboardControl"];
  const isProject = term => term.source === "projects";
  const dismissed = new Set();
  let dictionary = empty ? [] : [
    { id: uuid(), word: "Sayzen", misspellings: ["say zen", "Sazen"] },
    { id: uuid(), word: "Selin Aydın", misspellings: ["Selin Idin"] },
    { id: uuid(), word: "Kubernetes", misspellings: ["cooper netties"] },
    { id: uuid(), word: "macOS", misspellings: [] },
    { id: uuid(), word: "Beşiktaş", misspellings: ["Besiktas", "beshiktash"] },
    { id: uuid(), word: "WKWebView", misspellings: ["web kit web view"] },
    { id: uuid(), word: "OKR", misspellings: ["okay are"] },
    ...projectNames.slice(0, 5).map(word => ({ id: uuid(), word, misspellings: [], source: "projects" })),
  ];
  window.__mock.state.removeProjectTerms = () => { dictionary = dictionary.filter(term => !isProject(term)); };
  const projectTermsAt = () => { const index = dictionary.findIndex(isProject); return index < 0 ? dictionary.length : index; };
  /** AppBackend.mergingProjectTerms: hand-written words stay first; a name written by hand or dismissed is skipped. */
  function scanProjects(mock) {
    if (!window.__mock.state.settings?.dictionary_from_projects) fail("Turn on project names first.", "disabled");
    const handWritten = dictionary.filter(term => !isProject(term));
    const ids = new Map(dictionary.filter(isProject).map(term => [normalized(term.word), term.id]));
    const taken = new Set(handWritten.flatMap(term => [...keys(term)]));
    const projects = [];
    for (const word of projectNames) {
      const key = normalized(word);
      if (dismissed.has(key) || taken.has(key)) continue;
      taken.add(key); projects.push({ id: ids.get(key) ?? uuid(), word, misspellings: [], source: "projects" });
    }
    const added = projects.filter(term => !ids.has(normalized(term.word))).length;
    dictionary = [...handWritten, ...projects];
    mock.emit("dictionary-updated", null);
    return { added, total: projects.length };
  }
  const keys = term => new Set([normalized(term.word), ...term.misspellings.map(normalized)]);
  function mutateTerm(command, args) {
    const word = cleaned(args.word);
    if (!word) fail("Enter a word");
    if (!Array.isArray(args.misspellings)) fail("Misspellings must be a list of words");
    const editing = command === "update_dictionary_term";
    const index = dictionary.findIndex(term => editing ? term.id === args.id : normalized(term.word) === normalized(word));
    if (editing && index < 0) fail("Dictionary term not found.", "missing");
    const prior = index >= 0 ? dictionary[index] : null, wasProject = !!prior && isProject(prior);
    if ((!prior || wasProject) && dictionary.filter(term => !isProject(term)).length >= 100) fail("The dictionary holds up to 100 terms. Delete one before adding another.", "dictionary_full");
    const candidates = editing ? args.misspellings : [...(prior?.misspellings ?? []), ...args.misspellings];
    const aliases = [], seen = new Set();
    for (const value of candidates) {
      const key = normalized(value);
      if (key && key !== normalized(word) && !seen.has(key)) { seen.add(key); aliases.push(cleaned(value)); }
    }
    const proposed = new Set([normalized(word), ...aliases.map(normalized)]);
    dictionary.forEach((other, offset) => {
      if (offset !== index && !isProject(other) && [...keys(other)].some(key => proposed.has(key))) fail("That word or misspelling already belongs to another dictionary term.", "conflict");
    });
    const term = { id: prior?.id ?? uuid(), word: editing || wasProject ? word : prior?.word ?? word, misspellings: aliases };
    const unchanged = prior && !wasProject && prior.word === term.word && JSON.stringify(prior.misspellings) === JSON.stringify(aliases);
    // A hand-written word replaces the project names it overlaps; an edited project name joins the person's words.
    if (index >= 0) dictionary[index] = term;
    dictionary = dictionary.filter(other => other.id === term.id || !isProject(other) || !proposed.has(normalized(other.word)));
    const at = dictionary.findIndex(other => other.id === term.id);
    if (index < 0 || wasProject) { if (at >= 0) dictionary.splice(at, 1); dictionary.splice(projectTermsAt(), 0, term); }
    return { term, added: aliases.length - (prior?.misspellings.length ?? 0), outcome: !prior ? "created" : unchanged ? "unchanged" : "updated" };
  }

  // Correction suggestions learned from edits right after a paste (CorrectionLearning: pending for five minutes).
  const suggestions = empty ? [] : [
    { candidateId: uuid(), heardWord: "Kubernetis", correctWord: "Kubernetes", created_at: ago(2) },
    { candidateId: uuid(), heardWord: "Istanbull", correctWord: "Istanbul", created_at: ago(4) },
  ];

  // Snippets: { id, trigger, content } (AppBackend.mutateSnippet).
  let snippets = empty ? [] : [
    { id: uuid(), trigger: "my address", content: "Bağdat Caddesi 214/7, Kadıköy, İstanbul 34728" },
    { id: uuid(), trigger: "calendar link", content: "You can grab any free slot here: https://cal.com/ege/30min" },
    { id: uuid(), trigger: "sign off", content: "Thanks,\nEge" },
    { id: uuid(), trigger: "standup update", content: "Standup {sz.datetime} ({sz.timezone})\nYesterday:\nToday:\nBlockers:" },
    { id: uuid(), trigger: "quote that", content: "> {sz.clipboard}" },
  ];
  function mutateSnippet(command, args) {
    const trigger = cleaned(args.trigger), content = String(args.content ?? "").trim();
    if (!trigger || !content) fail("Enter a trigger phrase and snippet text.");
    const editing = command === "edit_snippet";
    const index = editing ? snippets.findIndex(item => item.id === args.id) : -1;
    if (editing && index < 0) fail("Snippet not found.", "missing");
    if (snippets.some((item, offset) => offset !== index && normalized(item.trigger) === normalized(trigger))) fail("A snippet already uses that trigger phrase.", "conflict");
    if (index >= 0) snippets[index] = { ...snippets[index], trigger, content };
    else snippets.push({ id: uuid(), trigger, content });
  }

  // Formatting (FormattingRules.swift, FormattingCatalog.swift and AppBackend.formattingApps). The catalog here
  // holds only the apps this mock "installs"; the Swift catalog is the full list.
  const kinds = ["email", "messages", "code", "notes"];
  const kindNames = { email: "Email", messages: "Messages", code: "Code", notes: "Notes and documents" };
  const catalog = {
    "com.apple.mail": "email", "com.microsoft.Outlook": "email", "com.tinyspeck.slackmacgap": "messages", "net.whatsapp.WhatsApp": "messages",
    "com.hnc.Discord": "messages", "com.apple.MobileSMS": "messages", "com.anthropic.claudefordesktop": "code", "com.openai.codex": "code",
    "com.t3tools.t3code": "code", "com.microsoft.VSCode": "code", "com.mitchellh.ghostty": "code", "com.apple.Terminal": "code",
    "com.apple.dt.Xcode": "code", "com.apple.Notes": "notes", "notion.id": "notes", "md.obsidian": "notes", "com.apple.iWork.Pages": "notes",
  };
  const appTarget = (value, label) => ({ kind: "app", identity: { platform: "macos", kind: "bundle_id", value }, label });
  let rules = [
    { id: "all-apps", name: "All apps", target: { kind: "all_apps" }, mode: "ai", style: "formal", custom_prompt: "", enabled: true },
    ...kinds.map(kind => ({ id: `category-${kind}`, name: kindNames[kind], target: { kind: "category", category: kind }, mode: "ai", style: kind === "messages" ? "casual" : "formal", custom_prompt: "", enabled: true })),
  ];
  if (!empty) rules.push(
    { id: uuid(), name: "WhatsApp", target: appTarget("net.whatsapp.WhatsApp", "WhatsApp"), category: "messages", custom: true, mode: "ai", style: "lowercase", custom_prompt: "Keep it short. No sign-off.", enabled: true },
    { id: uuid(), name: "Linear", target: appTarget("com.linear", "Linear"), category: "notes", custom: false, mode: "ai", style: "formal", custom_prompt: "", enabled: true },
  );
  const app = (value, name) => ({ identity: { platform: "macos", kind: "bundle_id", value }, id: value, bundle_id: value, name, icon_path: null, icon_url: null, catalog_category: catalog[value] ?? null });
  const installed = [
    app("com.apple.mail", "Mail"), app("com.apple.Notes", "Notes"), app("com.apple.MobileSMS", "Messages"), app("com.apple.Safari", "Safari"),
    app("com.google.Chrome", "Google Chrome"), app("com.tinyspeck.slackmacgap", "Slack"), app("net.whatsapp.WhatsApp", "WhatsApp"), app("com.hnc.Discord", "Discord"),
    app("com.microsoft.VSCode", "Visual Studio Code"), app("com.mitchellh.ghostty", "Ghostty"), app("com.apple.Terminal", "Terminal"), app("com.apple.dt.Xcode", "Xcode"),
    app("com.anthropic.claudefordesktop", "Claude"), app("com.openai.codex", "ChatGPT"), app("com.t3tools.t3code", "T3 Code"),
    app("notion.id", "Notion"), app("md.obsidian", "Obsidian"), app("com.apple.iWork.Pages", "Pages"), app("com.linear", "Linear"), app("com.spotify.client", "Spotify"),
  ].sort((a, b) => a.name.localeCompare(b.name));
  const placeKey = target => target?.kind === "app" ? `app:${target.identity.platform}:${target.identity.kind}:${target.identity.value}` : target?.kind === "site" ? `site:${target.host}` : null;
  const isBuiltIn = rule => rule.target.kind === "all_apps" || rule.target.kind === "category";
  function validScope(scope) {
    const label = cleaned(scope?.label);
    if (scope?.kind === "app" && scope.identity?.platform && scope.identity?.kind && scope.identity?.value) {
      return { kind: "app", identity: { platform: scope.identity.platform, kind: scope.identity.kind, value: scope.identity.value }, label: label || scope.identity.value };
    }
    if (scope?.kind === "site" && typeof scope.host === "string") {
      const host = scope.host.trim().toLowerCase();
      if (!host || /[/@?# ]/.test(host) || !/^[a-z0-9.-]+(:\d+)?$/.test(host)) fail("Enter a valid website host.");
      return { kind: "site", host: host.replace(/^www\./, ""), label: label || host };
    }
    fail("Invalid formatting application or website.");
  }
  function mutateRule(command, { id: ruleId, draft }) {
    if (!draft?.target || !["raw", "ai"].includes(draft.mode) || !["formal", "casual", "lowercase"].includes(draft.style) || typeof draft.enabled !== "boolean") fail("Invalid formatting rule.");
    const prompt = draft.custom_prompt ?? "";
    if ([...prompt].length > 500) fail("Extra instructions can be at most 500 characters.");
    const editing = command === "edit_formatting_rule", id = editing ? ruleId : uuid();
    const index = rules.findIndex(rule => rule.id === id);
    if (editing && index < 0) fail("Formatting rule not found.", "missing");
    const existing = index >= 0 ? rules[index] : null;
    const rule = { id, mode: draft.mode, style: draft.style, custom_prompt: draft.mode === "raw" ? "" : prompt.trim(), enabled: draft.enabled };
    const kind = draft.target.kind;
    if (kind === "all_apps" || kind === "category") {
      if (!existing || existing.target.kind !== kind || (kind === "category" && existing.target.category !== draft.target.category)) fail("Built-in formatting rules can be changed, but not added.", "built_in");
      Object.assign(rule, { name: existing.name, target: existing.target });
    } else if (kind === "app" || kind === "site") {
      const scope = validScope(draft.target), key = placeKey(scope);
      if (existing && placeKey(existing.target) !== key) fail("A rule's app can't be changed.");
      if (rules.some(other => other.id !== id && placeKey(other.target) === key)) fail("That app already has its own formatting.", "conflict");
      if (draft.category != null && !kinds.includes(draft.category)) fail("Invalid kind of app.");
      Object.assign(rule, { name: cleaned(draft.name ?? scope.label) || scope.label, target: scope, category: draft.category ?? null, custom: draft.custom ?? false, enabled: true });
    } else fail("Invalid formatting rule target.");
    if (index >= 0) rules[index] = rule; else rules.push(rule);
  }
  function formattingApps() {
    const rows = [], seen = new Set(), places = rules.filter(rule => !isBuiltIn(rule));
    const installedApp = id => installed.find(item => item.bundle_id === id);
    const appRow = (id, rule) => {
      const found = installedApp(id);
      if (seen.has(id) || !found) return;
      seen.add(id);
      rows.push({ key: `app:${id}`, kind: "app", identity: found.identity, host: null, name: found.name, icon_url: found.icon_url,
        category: rule ? rule.category : catalog[id] ?? null, catalog_category: catalog[id] ?? null, rule_id: rule?.id ?? null });
    };
    for (const id of Object.keys(catalog)) appRow(id, places.find(rule => rule.target.kind === "app" && rule.target.identity.value === id));
    for (const rule of places) {
      if (rule.target.kind === "app") appRow(rule.target.identity.value, rule);
      else rows.push({ key: `site:${rule.target.host}`, kind: "site", identity: null, host: rule.target.host, name: rule.name, icon_url: null, category: rule.category, catalog_category: null, rule_id: rule.id });
    }
    return rows.sort((a, b) => a.name.localeCompare(b.name));
  }

  // History: sessions built like AppBackend.historySession.
  const apps = ["Slack", "Mail", "Notes", "Visual Studio Code", "Google Chrome", "Messages", "Sayzen"];
  const dictations = [
    "Could we move the design review to Thursday at three? I'd like Selin to join too.",
    "Remind me to send the invoice to Deniz before Friday.",
    "The new onboarding flow tested well. People finished it in under two minutes and nobody got stuck on permissions.",
    "Let's keep the release notes short this time: three bullet points and a link to the changelog.",
    "Grocery list: oat milk, lemons, simit, and coffee beans.",
    "I'll be ten minutes late, start without me.",
    "Can you review the pull request for the history screen when you have a moment?",
    "Happy birthday Arda! Hope this year is a great one.",
  ];
  const commands = [
    ["What time is it in Tokyo?", "It's **4:24 PM** on Tuesday in Tokyo, six hours ahead of Istanbul."],
    ["Summarise the selected text in two bullet points.", "- The launch moves to **November 12** so the import flow can ship with it.\n- Support needs the new help articles a week before that."],
    ["Translate this to Spanish: see you tomorrow morning.", "Nos vemos mañana por la mañana."],
  ];
  // The engine sends each app's own icon (LocalAssetRegistry.applicationIcon); the mock draws a plain tile per app instead.
  const mockAppIcon = name => {
    const hue = [...name].reduce((sum, c) => sum + c.charCodeAt(0), 0) % 360;
    const svg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect x="2" y="2" width="28" height="28" rx="7" fill="hsl(${hue} 45% 55%)"/></svg>`;
    return `data:image/svg+xml,${encodeURIComponent(svg)}`;
  };
  const sessions = [];
  let minutes = 6;
  const total = empty ? 0 : 64;
  for (let index = 0; index < total; index++) {
    minutes += 9 + (index * 37) % 140;
    const id = uuid(), at = ago(minutes), turn = uuid();
    const command = index % 4 === 1, agent = index === 5, conversation = index % 9 === 2;
    const appName = apps[index % apps.length];
    const audio = index % 3 !== 2 ? `/recordings/${turn}.wav` : null;
    const entries = [];
    if (conversation) {
      // A hands-free conversation: each thing said keeps its own recording (AppBackend.kind "assistant").
      const said = [["Can you do some work in Sayzen and some work in Volplane? Actually, don't do the Volplane part.", "Started Polish the island in Sayzen with Claude Code; I left Volplane alone."],
        ["How is the Sayzen task going?", "It's on step 3 of 5, updating the island's tabs."], ["That's all, thanks.", "Sayzen is still being worked on. Talk soon."]];
      said.forEach(([question, answer], turnIndex) => {
        entries.push({ id: `${turn}-${turnIndex}-user`, role: "user", content: question, created_at: at, is_error: false, audio_path: `/recordings/${turn}-${turnIndex}.wav`, raw_content: null });
        // The first turn starts a task: its tool call carries the handoff (AppBackend.historySession).
        if (turnIndex === 0) entries.push({ id: `${turn}-${turnIndex}-tool`, role: "tool", content: "mcp__sayzen__agent_task", created_at: at, is_error: false, audio_path: null,
          raw_content: JSON.stringify({ id: "t1", name: "mcp__sayzen__agent_task", toolName: "agent_task", toolTitle: "Agent task", label: "Agent task", serverName: "Sayzen", serverId: "sayzen", status: "success",
            arguments: { op: "start", agent: "claude", project: "Sayzen", title: "Polish the island" },
            agentHandoff: { agent: "claude", taskId: "task-billing-1", title: "Polish the island", brief: "Polish the island's tabs in Sayzen.", op: "start" } }) });
        entries.push({ id: `${turn}-${turnIndex}-assistant`, role: "assistant", content: answer, created_at: at, is_error: false, audio_path: null, raw_content: null });
      });
    } else if (agent) {
      entries.push({ id: `${turn}-user`, role: "user", content: "Ask Claude to fix the failing date test in billing.", created_at: at, is_error: false, audio_path: audio, raw_content: null });
      entries.push({ id: `${turn}-assistant`, role: "assistant", content: "Fix the failing date test in the billing package.", created_at: at, is_error: false, audio_path: null,
        raw_content: JSON.stringify({ agentHandoff: { agent: "claude", taskId: "task-billing-1", title: "Fix the failing billing date test", brief: "Fix the failing date test in the billing package. It fails around month ends; keep the fix small and add a regression test.", op: "start" } }) });
      entries.push({ id: uuid(), role: "assistant", content: "Fixed: the test built dates in local time. It now uses UTC and a new case covers 31 January.", created_at: at, is_error: false, audio_path: null,
        raw_content: JSON.stringify({ agentResult: { agent: "claude", taskId: "task-billing-1", title: "Fix the failing billing date test", outcome: "finished", summary: true } }) });
    } else if (command) {
      const [question, answer] = commands[index % commands.length];
      entries.push({ id: `${turn}-user`, role: "user", content: question, created_at: at, is_error: false, audio_path: audio, raw_content: null });
      if (index % 8 === 1) {
        entries.push({ id: `${turn}-tool-1`, role: "tool", content: "Current time", created_at: at, is_error: false, audio_path: null,
          raw_content: JSON.stringify({ id: "1", name: "Current time", toolName: "current_time", toolTitle: "Current time", label: "Current time", serverName: "Sayzen", serverId: "builtin", status: "success", arguments: { timezone: "Asia/Tokyo" }, durationMs: 4, error: null }) });
      }
      entries.push({ id: `${turn}-assistant`, role: "assistant", content: answer, created_at: at, is_error: false, audio_path: null, raw_content: null });
    } else {
      const text = dictations[index % dictations.length];
      const raw = index % 5 === 0 ? text.replace(/[,.?!:]/g, "").replace(/^\w/, c => c.toLowerCase()).replace("I'd like", "uh I'd like") : null;
      entries.push({ id: `${turn}-user`, role: null, content: text, created_at: at, is_error: false, audio_path: audio, raw_content: raw });
    }
    sessions.push({ session: { id, created_at: at, mode: conversation ? "assistant" : command || agent ? "command" : "dictation", status: "completed", app_name: index % 6 === 3 ? "Sayzen" : appName, app_icon_path: index % 6 === 3 ? null : mockAppIcon(appName),
      audio_duration_ms: 2400 + (index * 911) % 9000 }, entries });
  }
  // ?history=running: the newest Command session is still working on a follow-up (AppModel.isRunningCommand).
  if (new URLSearchParams(location.search).get("history") === "running") {
    const running = sessions.find(item => item.session.mode === "command");
    if (running) running.session.running = true;
  }
  const search = query => sessions.filter(item => item.entries.some(entry => entry.content.toLowerCase().includes(query.toLowerCase())));
  const ofKind = (list, kind) => {
    if (kind == null) return list;
    if (!["dictation", "command", "assistant"].includes(kind)) fail("Unknown history kind.");
    return list.filter(item => item.session.mode === kind);
  };
  const findSession = id => sessions.find(item => item.session.id === id) ?? fail("Session not found", "missing");

  // A short tone, as base64 WAV, so the player has something to play.
  function toneWav(seconds = 2.4, rate = 8000) {
    const count = Math.floor(seconds * rate), buffer = new ArrayBuffer(44 + count * 2), view = new DataView(buffer);
    const text = (offset, value) => [...value].forEach((char, index) => view.setUint8(offset + index, char.charCodeAt(0)));
    text(0, "RIFF"); view.setUint32(4, 36 + count * 2, true); text(8, "WAVE"); text(12, "fmt "); view.setUint32(16, 16, true);
    view.setUint16(20, 1, true); view.setUint16(22, 1, true); view.setUint32(24, rate, true); view.setUint32(28, rate * 2, true);
    view.setUint16(32, 2, true); view.setUint16(34, 16, true); text(36, "data"); view.setUint32(40, count * 2, true);
    for (let index = 0; index < count; index++) {
      const t = index / rate, envelope = Math.min(1, t * 8, (seconds - t) * 8);
      view.setInt16(44 + index * 2, Math.sin(2 * Math.PI * (220 + 40 * Math.sin(t * 3)) * t) * 6000 * envelope, true);
    }
    let binary = "";
    new Uint8Array(buffer).forEach(byte => { binary += String.fromCharCode(byte); });
    return btoa(binary);
  }

  // Wispr Flow's local profile (LocalMigration payloads).
  const wispr = {
    dictionary: [{ phrase: "Figma", replacement: null }, { phrase: "Arda Yılmaz", replacement: null }, { phrase: "pee are", replacement: "PR" }, { phrase: "Sayzen", replacement: null }],
    snippets: [{ trigger: "zoom link", content: "https://zoom.us/j/5551234567" }, { trigger: "sign off", content: "Best,\nEge" }],
    warnings: [],
  };

  // The engine's replies cross the bridge as JSON, so every reply is a fresh copy.
  const handlers = {
    get_dictionary: () => dictionary,
    save_dictionary_term: args => mutateTerm("save_dictionary_term", args),
    update_dictionary_term: args => mutateTerm("update_dictionary_term", args),
    // A removed project name stays removed: later scans skip it.
    delete_dictionary_term: ({ id }) => {
      dictionary.filter(term => term.id === id && isProject(term)).forEach(term => dismissed.add(normalized(term.word)));
      dictionary = dictionary.filter(term => term.id !== id); return null;
    },
    delete_all_dictionary_terms: () => { dictionary.filter(isProject).forEach(term => dismissed.add(normalized(term.word))); dictionary = []; return null; },
    scan_project_terms: (_, mock) => new Promise(resolve => setTimeout(resolve, 600)).then(() => scanProjects(mock)),
    get_correction_suggestions: () => suggestions,
    dismiss_correction_suggestion: ({ candidateId }) => { const index = suggestions.findIndex(item => item.candidateId === candidateId); if (index >= 0) suggestions.splice(index, 1); return null; },
    accept_correction_suggestion: ({ candidateId }) => {
      const index = suggestions.findIndex(item => item.candidateId === candidateId);
      if (index < 0) fail("This correction suggestion has expired.", "missing");
      const [candidate] = suggestions.splice(index, 1);
      try {
        const result = mutateTerm("save_dictionary_term", { word: candidate.correctWord, misspellings: [candidate.heardWord] });
        return { action: result.outcome === "unchanged" ? "already_exists" : result.outcome, entry: result.term };
      } catch (error) {
        if (error.code !== "conflict") throw error;
        const conflict = dictionary.find(term => keys(term).has(normalized(candidate.heardWord)) || keys(term).has(normalized(candidate.correctWord)));
        return { action: "conflict", conflictWord: conflict?.word ?? candidate.correctWord };
      }
    },
    check_wisprflow_available: () => ({ available: !empty, dictionary_count: wispr.dictionary.length, snippets_count: wispr.snippets.length }),
    get_wisprflow_preview: () => empty ? fail("Wispr Flow is not installed on this Mac.", "source_missing") : wispr,
    import_wisprflow: ({ dictionaryPhrases, snippetTriggers }, mock) => {
      if (!Array.isArray(dictionaryPhrases) || !Array.isArray(snippetTriggers)) fail("Choose the dictionary entries and snippets to import.");
      let dictionaryImported = 0, snippetsImported = 0, dictionarySkipped = 0, snippetsSkipped = 0, dictionaryFull = 0;
      for (const item of wispr.dictionary.filter(entry => dictionaryPhrases.includes(entry.phrase))) {
        try {
          const replacement = cleaned(item.replacement ?? "");
          const result = mutateTerm("save_dictionary_term", { word: replacement || item.phrase, misspellings: replacement ? [item.phrase] : [] });
          if (result.outcome === "unchanged") dictionarySkipped++; else dictionaryImported++;
        } catch (error) { if (error.code === "dictionary_full") dictionaryFull++; else dictionarySkipped++; }
      }
      for (const item of wispr.snippets.filter(entry => snippetTriggers.includes(entry.trigger))) {
        if (snippets.some(existing => normalized(existing.trigger) === normalized(item.trigger))) { snippetsSkipped++; continue; }
        mutateSnippet("add_snippet", item); snippetsImported++;
      }
      return { dictionary_imported: dictionaryImported, snippets_imported: snippetsImported, dictionary_skipped: dictionarySkipped, dictionary_skipped_full: dictionaryFull, snippets_skipped: snippetsSkipped, warnings: [] };
    },

    get_snippets: () => snippets,
    add_snippet: args => { mutateSnippet("add_snippet", args); return null; },
    edit_snippet: args => { mutateSnippet("edit_snippet", args); return null; },
    delete_snippet: ({ id }) => { snippets = snippets.filter(item => item.id !== id); return null; },
    get_dynamic_tag_previews: () => ({
      "{sz.clipboard}": "The launch moves to November 12.",
      "{sz.datetime}": new Date().toLocaleString("en-US", { dateStyle: "medium", timeStyle: "short" }),
      "{sz.timezone}": "+03:00",
    }),

    get_formatting_rules: () => rules,
    add_formatting_rule: args => { mutateRule("add_formatting_rule", args); return null; },
    edit_formatting_rule: args => { mutateRule("edit_formatting_rule", args); return null; },
    delete_formatting_rule: ({ id }) => {
      const rule = rules.find(item => item.id === id) ?? fail("Formatting rule not found.", "missing");
      if (isBuiltIn(rule)) fail("Built-in formatting rules can be edited or disabled, but not deleted.", "built_in");
      rules = rules.filter(item => item.id !== id); return null;
    },
    get_formatting_place_options: () => empty ? { apps: [], sites: [] } : {
      apps: [
        { identity: installed.find(item => item.name === "Slack").identity, name: "Slack", uses: 41, last_used_at: ago(12) },
        { identity: installed.find(item => item.name === "Notes").identity, name: "Notes", uses: 18, last_used_at: ago(80) },
        { identity: installed.find(item => item.name === "Visual Studio Code").identity, name: "Visual Studio Code", uses: 9, last_used_at: ago(200) },
      ],
      sites: [{ host: "linear.app", uses: 12, last_used_at: ago(30) }, { host: "github.com", uses: 7, last_used_at: ago(300) }],
    },
    get_formatting_apps: () => formattingApps(),
    get_installed_app_options: () => installed,

    get_history: ({ page = 1, limit = 50, kind } = {}) => {
      page = Math.max(1, page); limit = Math.max(1, Math.min(200, limit));
      const list = ofKind(sessions, kind);
      const offset = Math.min((page - 1) * limit, list.length), end = Math.min(offset + limit, list.length);
      return { sessions: list.slice(offset, end), pagination: { has_more: end < list.length, page, limit, total: list.length } };
    },
    get_session_detail: ({ sessionId }) => findSession(sessionId),
    search_transcripts: ({ query = "", limit = 15, kind }) => ofKind(query.trim() ? search(query.trim()) : sessions, kind).slice(0, Math.max(1, Math.min(200, limit))),
    delete_history_session: ({ sessionId }, mock) => {
      const index = sessions.findIndex(item => item.session.id === sessionId);
      if (index >= 0) sessions.splice(index, 1);
      mock.emit("history-updated", null); return null;
    },
    delete_all_history: (_, mock) => { sessions.splice(0); mock.emit("history-updated", null); return null; },
    get_audio_data: ({ audioPath }) => {
      if (!audioPath || !sessions.some(item => item.entries.some(entry => entry.audio_path === audioPath))) fail("This recording is no longer available.", "missing");
      return toneWav();
    },
    download_audio: () => true,
    retranscribe_session: ({ sessionId }, mock) => { findSession(sessionId); mock.emit("history-updated", null); return null; },
    // AppBackend "stop_command_run": true when it stopped the session's running Command, false when nothing was running.
    stop_command_run: ({ sessionId }, mock) => {
      const item = sessions.find(value => value.session.id === sessionId);
      if (!item?.session.running) return false;
      item.session.running = false; mock.emit("history-updated", null); return true;
    },
    reply_agent_task_from_history: ({ sessionId, taskId, message }, mock) => {
      const item = findSession(sessionId);
      if (!message?.trim() || !item.entries.some(entry => entry.raw_content?.includes(`"taskId":"${taskId}"`))) fail("This task does not belong to the saved conversation.", "unsupported");
      const at = iso(new Date());
      item.entries.push({ id: uuid(), role: "user", content: message.trim(), created_at: at, is_error: false, audio_path: null, raw_content: null });
      item.entries.push({ id: uuid(), role: "assistant", content: message.trim(), created_at: at, is_error: false, audio_path: null,
        raw_content: JSON.stringify({ agentHandoff: { agent: "claude", taskId, title: "Fix the failing billing date test", brief: message.trim(), op: "reply" } }) });
      mock.emit("history-updated", null); return null;
    },
  };
  const copy = value => value === undefined || value === null ? null : JSON.parse(JSON.stringify(value));
  window.__mock.register(Object.fromEntries(Object.entries(handlers).map(([name, handler]) =>
    [name, async (args, mock) => copy(await handler(args, mock))])));

  // A suggestion arrives a while after the page opens, as the engine would after you fix a word it pasted.
  if (!empty) setTimeout(() => {
    const candidate = { candidateId: uuid(), heardWord: "Selim", correctWord: "Selin", created_at: iso(new Date()) };
    suggestions.unshift(candidate);
    window.__mock.emit("correction-learning:suggestion", { candidateId: candidate.candidateId, heardWord: candidate.heardWord, correctWord: candidate.correctWord });
  }, 20000);
})();
