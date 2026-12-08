// Development only: simulated engine commands for the "agents" area, for the Agents screen and Settings › Agents
// alike. Shapes must match AgentRuntime.swift (get_agents → snapshot(), connect, disconnect and update_agent_config →
// that agent's row, get_agent_tasks → presented rows, agents-changed and agent-task-updated events).
// ?empty=1: no tasks, Claude Code signed out, Codex and T3 Code not installed (T3 Code with no Homebrew: its page opens).
// ?agents=missing|signedout: Claude Code not installed, or installed and signed out.
(() => {
  const params = new URLSearchParams(location.search);
  const empty = params.get("empty") === "1";
  const now = () => Date.now();
  const minutes = value => now() - value * 60000;
  const claudeStatus = params.get("agents") === "missing" ? "missing" : empty || params.get("agents") === "signedout" ? "signedOut" : "ready";
  const absent = empty ? "missing" : "ready";
  // AgentRuntime's stored settings for one agent.
  const config = connected => ({ connected, enabled: true, permission: "project", permissionMode: null, model: null, reasoning: null, defaultProject: null, askBeforeStart: true, showNotices: true });
  // `cliDefault` is the mode the agent's own CLI is set to (AgentPermissionMode in AgentPermissions.swift): what it
  // follows until a mode is chosen here.
  const agents = {
    claude: { id: "claude", name: "Claude Code", appName: "Claude", status: claudeStatus, binarySource: "path", binaryPath: claudeStatus === "missing" ? undefined : "/Users/you/.local/bin/claude",
      account: claudeStatus === "ready" ? "you@example.com" : undefined, plan: claudeStatus === "ready" ? "max" : undefined, installCommand: "curl -fsSL https://claude.ai/install.sh | bash",
      models: [{ value: "claude-fable-5-1", label: "Claude Fable 5.1" }, { value: "claude-opus-5-5", label: "Claude Opus 5.5" }, { value: "claude-sonnet-5-5", label: "Claude Sonnet 5.5" }, { value: "claude-haiku-5-5", label: "Claude Haiku 5.5" }],
      reasoningLevels: ["low", "medium", "high", "xhigh", "max"], config: config(claudeStatus === "ready"), cliDefault: "auto", permissionModes: ["auto", "manual", "acceptEdits", "plan", "bypass"] },
    codex: { id: "codex", name: "Codex", appName: "Codex", status: absent, binarySource: "path", binaryPath: empty ? undefined : "/opt/homebrew/bin/codex",
      account: empty ? undefined : "you@example.com", plan: empty ? undefined : "plus", installCommand: "npm install -g @openai/codex",
      models: [{ value: "gpt-6-astra-codex", label: "GPT-6 Astra Codex" }, { value: "gpt-6.1-sol", label: "GPT-6.1 Sol" }],
      reasoningLevels: ["minimal", "low", "medium", "high", "xhigh"], config: config(false), cliDefault: "approveForMe", permissionModes: ["ask", "approveForMe", "full"] },
    // T3 Code signs in to its own providers and keeps its own models and permissions: found means ready, and none are
    // offered here. Without Homebrew, Install opens its download page.
    t3: { id: "t3", name: "T3 Code", appName: "T3 Code", status: absent, binarySource: "path", binaryPath: empty ? undefined : "/Users/you/.t3/bin/t3",
      ...(empty ? { installUrl: "https://t3.codes" } : { installCommand: "brew install --cask t3-code && open -a \"T3 Code\"" }),
      models: [], reasoningLevels: [], config: config(!empty), cliDefault: "", permissionModes: [] },
  };
  const usage = { claude: { fiveHour: 18, weekly: 42 }, codex: { fiveHour: 6, weekly: 21 } };
  // AgentRuntime.snapshot(): one row per agent, with its settings and the permission mode they resolve to.
  const row = id => {
    const { cliDefault, ...agent } = agents[id];
    const mode = agent.config.permissionMode ?? (agent.config.permission === "full" ? (id === "claude" ? "bypass" : "full") : cliDefault);
    return { ...agent, config: { ...agent.config }, connected: agent.config.connected, permissionMode: mode };
  };
  const snapshot = () => ["claude", "codex", "t3"].map(row);
  const agentsChanged = mock => mock.emit("agents-changed", snapshot());
  const agentID = value => { if (!agents[value]) throw { kind: "agent", code: "invalid_request", message: "Unknown agent." }; return value; };

  const step = (title, status) => ({ id: title, title, status });
  const tasks = empty ? [] : [
    { id: "t-live", agent: "claude", title: "Fix the failing date test in billing", project: "/Users/you/Code/billing", status: "working", createdAtMs: minutes(3.2), runStartedAtMs: minutes(3.2), updatedAtMs: now(),
      canOpen: true, openUrl: "claude://resume/t-live", model: "opus", reasoning: "high", activity: { code: "running_commands", tool: "Bash" }, sessionId: "8C3F2A10-0000-4000-8000-000000000001",
      steps: [step("Read the failing test", "completed"), step("Find the date parser", "in_progress"), step("Fix the parser", "pending"), step("Run the suite", "pending"), step("Summarize", "pending")] },
    { id: "t-live-2", agent: "codex", title: "Add a dark mode toggle to the docs site", project: "/Users/you/Code/docs", status: "starting", createdAtMs: minutes(0.4), runStartedAtMs: minutes(0.4), updatedAtMs: now() - 1000,
      canOpen: false, model: null, reasoning: null, activity: { code: "thinking" }, steps: [] },
    // A T3 Code thread waiting for an answer in T3 Code; T3 Code made its branch and opened its pull request.
    { id: "t-t3", agent: "t3", title: "Move the settings to the new store", project: "/Users/you/Code/sayzen", status: "working", createdAtMs: minutes(7.5), runStartedAtMs: minutes(7.5), updatedAtMs: now() - 200,
      canOpen: true, openUrl: "t3code://threads/env-1/thread-1", threadId: "thread-1", t3Branch: "sayzen/move-the-settings-to-the-new-store-3f2a1b", model: null, reasoning: null,
      activity: { code: "waiting_in_t3" }, pullRequest: "https://github.com/you/sayzen/pull/42", steps: [] },
    { id: "t-t3-done", agent: "t3", title: "Tidy the release script", project: "/Users/you/Code/sayzen", status: "done", createdAtMs: minutes(180), runStartedAtMs: minutes(180), finishedAtMs: minutes(171), updatedAtMs: minutes(171),
      canOpen: true, openUrl: "t3code://threads/env-1/thread-0", threadId: "thread-0", finalText: "Split release.mjs into build, sign and publish steps; the dry run still passes.", activity: null, steps: [] },
    { id: "t-queued", agent: "claude", title: "Update the pricing page copy", project: "/Users/you/Code/site", status: "queued", createdAtMs: minutes(0.2), updatedAtMs: now() - 500,
      canOpen: false, model: null, reasoning: null, activity: null, steps: [] },
    // The task History's saved Command handed off (library.js, "task-billing-1"): replying there continues it.
    { id: "task-billing-1", agent: "claude", title: "Fix the failing billing date test", project: "/Users/you/Code/billing", status: "done", createdAtMs: minutes(330), runStartedAtMs: minutes(330), finishedAtMs: minutes(322), updatedAtMs: minutes(322),
      canOpen: true, openUrl: "claude://resume/task-billing-1", finalText: "Fixed: the test built dates in local time. It now uses UTC and a new case covers 31 January.", activity: null, model: null, reasoning: null, steps: [] },
    { id: "t-done", agent: "claude", title: "Write release notes for 0.5", project: "/Users/you/Code/sayzen", status: "done", createdAtMs: minutes(95), runStartedAtMs: minutes(95), finishedAtMs: minutes(88), updatedAtMs: minutes(88),
      canOpen: true, openUrl: "claude://resume/t-done", finalText: "Drafted release notes for 0.5 in CHANGELOG.md: the new main window, agent tasks in the island and faster dictation.", activity: null, costUsd: 0.42, sessionId: "8C3F2A10-0000-4000-8000-000000000002",
      steps: [step("Collect merged changes", "completed"), step("Draft notes", "completed"), step("Edit", "completed")] },
    { id: "t-failed", agent: "codex", title: "Upgrade the Postgres driver", project: "/Users/you/Code/api", status: "failed", createdAtMs: minutes(300), runStartedAtMs: minutes(300), finishedAtMs: minutes(296), updatedAtMs: minutes(296),
      canOpen: false, finalText: "The agent stopped: the usage limit for this window was reached.", errorKind: "rateLimited", activity: null, steps: [] },
    { id: "t-stopped", agent: "claude", title: "Rename the settings module", project: "/Users/you/Code/sayzen", status: "interrupted", createdAtMs: minutes(1500), runStartedAtMs: minutes(1500), finishedAtMs: minutes(1497), updatedAtMs: minutes(1497),
      canOpen: true, openUrl: "claude://resume/t-stopped", finalText: "Agent task stopped by the user.", activity: null, steps: [] },
  ];
  const running = task => ["queued", "starting", "working"].includes(task.status);
  const progress = steps => {
    if (!steps || steps.length < 2) return null;
    const done = steps.filter(item => item.status === "completed").length, active = steps.findIndex(item => item.status === "in_progress");
    return { current: Math.min(steps.length, active >= 0 ? active + 1 : done + 1), done, total: steps.length };
  };
  const billing = task => {
    const plan = agents[task.agent]?.plan || "";
    if (plan && usage[task.agent]) return { ...usage[task.agent], kind: "subscription" };
    if (!plan && typeof task.costUsd === "number") return { kind: "api", costUsd: task.costUsd };
    return null;
  };
  // AgentRuntime.presented(_:)
  const presented = task => ({ ...task, progress: progress(task.steps), billing: billing(task) });
  const find = id => { const task = tasks.find(item => item.id === id); if (!task) throw { message: "Task not found.", code: "not_found" }; return task; };
  const emitTask = (mock, task) => mock.emit("agent-task-updated", presented(task));

  // The live task moves through its plan so the screen can be watched updating.
  const activities = ["reading_files", "searching_files", "editing_files", "running_commands", "thinking"];
  setInterval(() => {
    const task = tasks.find(item => item.id === "t-live" && running(item));
    if (!task) return;
    const index = task.steps.findIndex(item => item.status === "in_progress");
    if (Math.random() < 0.35 && index >= 0 && index < task.steps.length - 2) { task.steps[index].status = "completed"; task.steps[index + 1].status = "in_progress"; }
    task.activity = { code: activities[Math.floor(Math.random() * activities.length)] };
    task.updatedAtMs = now(); usage.claude.fiveHour = Math.min(99, usage.claude.fiveHour + 1);
    emitTask(window.__mock, task);
  }, 4000);

  window.__mock.register({
    get_agents: () => snapshot(),
    refresh_agents: ({ agent } = {}) => { if (agent) agentID(agent); return snapshot(); },
    connect_agent: ({ agent }, mock) => {
      const id = agentID(agent);
      if (agents[id].status !== "ready") throw { kind: "agent", code: agents[id].status === "missing" ? "not_installed" : "sign_in_needed", message: "Sign in to the agent before connecting it." };
      agents[id].config.connected = true; agents[id].config.enabled = true; agentsChanged(mock);
      return row(id);
    },
    disconnect_agent: ({ agent }, mock) => { const id = agentID(agent); agents[id].config.connected = false; agentsChanged(mock); return row(id); },
    update_agent_config: ({ agent, patch }, mock) => {
      const id = agentID(agent);
      if (!patch || typeof patch !== "object") throw { kind: "agent", code: "invalid_request", message: "Agent settings need a patch object." };
      const allowed = ["connected", "enabled", "permission", "permissionMode", "model", "reasoning", "defaultProject", "askBeforeStart", "showNotices"];
      for (const [key, value] of Object.entries(patch)) {
        if (!allowed.includes(key)) throw { kind: "agent", code: "invalid_request", message: "Unknown agent setting." };
        if (key === "permissionMode" && value !== null && !agents[id].permissionModes.includes(value)) throw { kind: "agent", code: "invalid_request", message: "Unknown permission mode." };
        if (key === "reasoning" && value !== null && !agents[id].reasoningLevels.includes(value)) throw { kind: "agent", code: "invalid_request", message: "Unknown reasoning level." };
        agents[id].config[key] = value === "" ? null : value;
      }
      agentsChanged(mock);
      return row(id);
    },
    pick_agent_project_folder: () => "/Users/you/Code/sayzen",
    // AgentProjectCatalog entries, newest first: where Claude Code and Codex last worked, with the agents' own
    // default projects among them (ownProjects in AgentRuntime.swift). ?empty=1: none yet.
    get_agent_projects: () => {
      const found = empty ? [] : [
        { path: "/Users/you/Code/sayzen", name: "sayzen", lastUsedMs: minutes(12) },
        { path: "/Users/you/Code/site", name: "site", lastUsedMs: minutes(90) },
        { path: "/Users/you/Code/billing-api", name: "billing-api", lastUsedMs: minutes(60 * 26) },
        { path: "/Users/you/Work/acme/site", name: "site", lastUsedMs: minutes(60 * 24 * 4) },
        { path: "/Users/you/Code/dotfiles", name: "dotfiles", lastUsedMs: minutes(60 * 24 * 9) },
      ];
      for (const agent of Object.values(agents)) {
        const path = agent.config.defaultProject;
        if (path && !found.some(project => project.path === path)) found.push({ path, name: path.split("/").filter(Boolean).pop(), lastUsedMs: 0 });
      }
      return found;
    },
    // Both only open Terminal (or the agent's download page): nothing changes until the person has finished there.
    sign_in_agent: ({ agent }) => {
      const id = agentID(agent);
      if (agents[id].status === "missing") throw { kind: "agent", code: "not_installed", message: "The agent is not installed." };
      console.info("[dev engine] Terminal opens the sign-in for", id); return null;
    },
    install_agent: ({ agent }) => { const id = agentID(agent); console.info("[dev engine] install", agents[id].installCommand ?? agents[id].installUrl); return null; },
    get_agent_tasks: () => [...tasks].sort((a, b) => b.updatedAtMs - a.updatedAtMs).map(presented),
    stop_agent_task: ({ taskId }, mock) => {
      const task = find(taskId);
      // AgentRuntime.stopTask: a T3 Code thread is opened in T3 Code and stopped there.
      if (task.agent === "t3" && running(task) && task.threadId) { console.info("[dev engine] open", task.openUrl); throw { message: "Sayzen can't stop T3 Code tasks. It opened the task in T3 Code: stop it there.", code: "stop_in_app" }; }
      if (running(task)) Object.assign(task, { status: "interrupted", finalText: "Agent task stopped by the user.", finishedAtMs: now(), updatedAtMs: now(), activity: null, errorKind: "interrupted" });
      emitTask(mock, task); return null;
    },
    delete_agent_task: ({ taskId }, mock) => {
      const task = find(taskId);
      if (running(task)) throw { message: "Stop the task before deleting it.", code: "invalid_request" };
      tasks.splice(tasks.indexOf(task), 1);
      mock.emit("agent-task-deleted", { id: taskId }); return null;
    },
    open_agent_task: ({ taskId }) => { const task = find(taskId); if (!task.openUrl) throw { message: "This task has no app link yet.", code: "not_resumable" }; console.info("[dev engine] open", task.openUrl); return null; },
    // AgentRuntime.runOptions: the agent's models (with the configured and the task's own one kept even when unlisted),
    // the reasoning levels, and what the task's next turn uses (its own choice, else the agent's settings, else null).
    get_agent_task_run_options: ({ taskId }) => runOptions(find(taskId)),
    set_agent_task_run: ({ taskId, model, reasoning }, mock) => {
      const task = find(taskId), agent = agents[task.agent];
      if (model != null && !runOptions(task).models.some(item => item.value === model)) throw { kind: "agent", code: "invalid_request", message: `${agent.name} has no model ${model}.` };
      if (reasoning != null && !agent.reasoningLevels.includes(reasoning)) throw { kind: "agent", code: "invalid_request", message: "Unknown reasoning level." };
      Object.assign(task, { model: model ?? null, reasoning: reasoning ?? null });
      emitTask(mock, task); return runOptions(task);
    },
    // reply_agent_task_from_history is library.js's: the reply is written into the saved conversation it came from.
  });
  function runOptions(task) {
    const agent = agents[task.agent], models = [...agent.models];
    for (const value of [agent.config.model, task.model]) if (value && !models.some(item => item.value === value)) models.push({ value, label: value });
    return { models, reasoningLevels: agent.reasoningLevels, model: task.model ?? agent.config.model ?? null, reasoning: task.reasoning ?? agent.config.reasoning ?? null };
  }
})();
