// Development only: simulated engine commands for the "commands" area. Shapes must match the Swift engine:
// AppBackend.swift (get_command_presets, save_command_preset, delete_command_preset, set_active_command_preset)
// and MCPRuntime.swift (list_mcp_servers and the server/tool commands), and Settings › Connections
// (WebCoordinator+Connections.swift connectionsPayload). ?empty=1 starts with no presets or servers;
// ?connect=fail makes a sign-in fail, ?connect=elsewhere makes a connector added by address sign in on another site
// (Sayzen asks first), ?google=0 is a build without Google's sign-in client, ?google=expired needs a fresh Gmail sign-in,
// ?config=broken a malformed mcp.json,
// ?runtime=missing a computer without uv or Bun for building a server.
(() => {
  const empty = new URLSearchParams(location.search).get("empty") === "1";
  const id = () => crypto.randomUUID().toUpperCase();
  const normalized = text => text.split(/\s+/).filter(Boolean).join(" ").toLowerCase();

  const presets = empty ? [] : [
    { id: id(), title: "Ask anything", prompt: "Answer the user's question clearly and concisely." },
    { id: id(), title: "Make it professional", prompt: "Rewrite the user's text in a polished, professional tone. Return only the rewritten text." },
    { id: id(), title: "Summarize", prompt: "Summarize the user's text. Keep the key facts and decisions." },
    { id: id(), title: "Translate to English", prompt: "Translate the user's text to natural English. Return only the translation." },
  ];
  let activeID = null;
  const presetState = () => ({ presets: presets.map(preset => ({ ...preset })), active_id: activeID });

  const schema = { type: "object", properties: {} };
  // The tools Settings lists, as the engine registers them (BuiltinTools.swift, WebCoordinator+Autonomy.swift,
  // NotesTools in NotesStore.swift), each with its default approval. assistant_task and agent_task are registered
  // too but not listed in Settings (listedInSettings: false), so they aren't here.
  const builtins = [
    ["web", "web_search", "Web search", "Search public web pages for a query and return result titles, snippets, URLs, and readable text."],
    ["web", "fetch_url", "Read a page", "Read a public webpage and return its readable text with source URL."],
    ["web", "deep_research", "Deep research", "Investigate a public-web question with several complementary searches and source pages."],
    ["web", "youtube_summary", "Summarize a YouTube video", "Read public YouTube video metadata and available caption tracks."],
    ["system", "utilities", "Apps, math and dates", "List or open installed Mac apps, calculate arithmetic, or get the current date and time."],
    ["system", "find_read_open", "Files and apps", "Find files in a named folder, read a text file, or open a file, folder or URL."],
    ["system", "clipboard_history", "Search clipboard history", "Find text, file URLs and image previews copied earlier today."],
    ["system", "run_command", "Run a command", "Run a shell command on this Mac with the user's terminal PATH (zsh)."],
    ["system", "run_script", "Run a script", "Run AppleScript (default) or JavaScript for Automation to control Mac apps."],
    ["system", "calendar", "Read your calendar", "Read Calendar events from now to hours ahead. Read only.", "auto"],
    ["system", "reminders", "Read your reminders", "Read Reminders not yet done. Read only.", "auto"],
    ["system", "mail", "Read your mail", "Read messages received in Mail.app's inboxes. Read only.", "auto"],
    ["system", "shortcuts", "Shortcuts", "List the user's Shortcuts or run one by its exact name with optional text input."],
    // MCPRuntime: the copied picture is looked at without an approval step until Settings says otherwise.
    ["sayzen", "analyze_image", "Analyze image", "Inspect the picture the user copied to the clipboard. Call it only when the request refers to something they copied.", "auto"],
    ["sayzen", "search_history", "Search your history", "Search this app's saved local transcripts and answers."],
    ["sayzen", "search_docs", "Search documentation", "Search Sayzen's public documentation and read matching pages."],
    // Listing runs at once; making, changing, deleting or running one asks every time (AssistantAutonomy.approvalContext).
    ["sayzen", "schedule", "Schedules", "Manage what Sayzen does on its own at set times: list, create, update, delete, run."],
    ["sayzen", "notes_search", "Search your notes", "Search the user's notes in Sayzen's Notes for words in the title or text.", "auto"],
    ["sayzen", "notes_read", "Read a note", "Read one of the user's notes in full, as Markdown, by its id.", "auto"],
    ["sayzen", "notes_create", "Take a note", "Create a new note in Sayzen's Notes.", "auto"],
    ["sayzen", "notes_append", "Add to a note", "Add Markdown to the end of an existing note. The user can undo it.", "auto"],
    ["sayzen", "notes_edit", "Edit a note", "Replace a note's whole text, and optionally its title. What it was is kept so the user can undo."],
  ].map(([server, name, title, description, approval = "ask"]) => ({ server, name, title, description, enabled: true, approval }));
  // Choices this person made in Settings: arithmetic and dates never ask, and deep research is off.
  builtins.find(tool => tool.name === "utilities").approval = "auto";
  builtins.find(tool => tool.name === "deep_research").enabled = false;

  const servers = empty ? [] : [
    { id: "linear", name: "Linear", command: "", args: [], env: {}, url: "https://mcp.linear.app/mcp", enabled: true, failure: null, connection: "linear", oauth: true, signIn: true,
      tool_approval: { list_issues: "auto", create_issue: "ask" }, tool_enabled: {},
      tools: [["list_issues", "List issues", "List issues in a team or project."], ["create_issue", "Create issue", "Create a new issue."], ["update_issue", "Update issue", "Change an issue's status, assignee or title."]] },
    { id: "filesystem", name: "Filesystem", command: "npx", args: ["-y", "@modelcontextprotocol/server-filesystem", "~/Documents"], env: {}, url: null, enabled: true, failure: null,
      tool_approval: { delete_file: "deny" }, tool_enabled: { move_file: false },
      tools: [["read_file", "Read file", "Read a file's contents."], ["write_file", "Write file", "Create or overwrite a file."], ["move_file", "Move file", "Move or rename a file."], ["delete_file", "Delete file", "Delete a file."]] },
    { id: "postgres", name: "Postgres", command: "uvx", args: ["mcp-server-postgres", "postgresql://localhost/app"], env: {}, url: null, enabled: true,
      failure: "spawn uvx ENOENT: the command was not found on PATH.", tool_approval: {}, tool_enabled: {}, tools: [] },
  ];

  // MCPRuntime.snapshot()
  const snapshot = () => {
    const listed = [], tools = [];
    for (const server of servers) {
      listed.push({ id: server.id, name: server.name, command: server.command, args: server.args, env: server.env, enabled: server.enabled,
        server_type: server.url ? "streamable_http" : "stdio", url: server.url, headers: server.headers || {}, working_directory: server.cwd ?? null, read_only: false, unsupported_reason: null,
        tool_approval: server.connection ? { ...Object.fromEntries(server.tools.map(([name]) => [name, server.readOnly?.includes(name) ? "auto" : "ask"])), ...server.tool_approval } : server.tool_approval,
        tool_enabled: server.tool_enabled,
        instructions: "", folder: server.folder ?? null, last_failure: server.failure ? { kind: "unclassified", detail: server.failure, code: "connection_failed" } : null,
        status: !server.enabled ? "disabled" : server.signIn ? "sign_in" : server.failure ? "error" : "enabled", connection: server.connection ?? null, oauth: !!server.oauth });
      if (!server.enabled || server.failure) continue;
      for (const [name, title, description] of server.tools) {
        tools.push({ name, title, description, inputSchema: schema, server_id: server.id, server_name: server.name, enabled: server.tool_enabled[name] !== false,
          available: true, user_toggleable: true, server_instructions: "", read_only: !!server.readOnly?.includes(name) });
      }
    }
    for (const server of ["sayzen", "system", "web"]) {
      listed.push({ id: server, name: server === "sayzen" ? "Sayzen" : server[0].toUpperCase() + server.slice(1), server_type: "builtin", enabled: true, read_only: true,
        tool_approval: Object.fromEntries(builtins.filter(tool => tool.server === server).map(tool => [tool.name, tool.approval])) });
    }
    for (const tool of builtins) tools.push({ server_id: tool.server, server_name: tool.server, name: tool.name, title: tool.title, description: tool.description, inputSchema: schema, enabled: tool.enabled, available: true, user_toggleable: true,
      connection: tool.server === "system" && macConnection[tool.name] || null });
    return { servers: listed, tools, allow_all_tools: allowAllTools, tool_options: { ...toolOptions }, connection_order: [...connectionOrder] };
  };
  // ConnectionCatalog.entries, in the same order.
  const windows = new URLSearchParams(location.search).get("platform") === "windows";
  const catalog = [
    ["apple-calendar", "Calendar", "mac", "mail"], ["apple-reminders", "Reminders", "mac", "mail"], ["apple-mail", "Mail", "mac", "mail"],
    ["gmail", "Gmail", "google", "mail"], ["google-calendar", "Google Calendar", "google", "mail"], ["google-drive", "Google Drive", "google", "files"],
    ["notion", "Notion", "remote", "files"], ["linear", "Linear", "remote", "work"], ["atlassian", "Jira and Confluence", "remote", "work"], ["todoist", "Todoist", "remote", "work"],
    ["intercom", "Intercom", "remote", "work"], ["zapier", "Zapier", "remote", "work"], ["figma", "Figma", "remote", "design"], ["canva", "Canva", "remote", "design"],
    ["webflow", "Webflow", "remote", "design"], ["vercel", "Vercel", "remote", "developer"], ["sentry", "Sentry", "remote", "developer"], ["supabase", "Supabase", "remote", "developer"],
    ["stripe", "Stripe", "remote", "business"], ["paypal", "PayPal", "remote", "business"],
  ];
  if (windows) {
    for (let i = catalog.length - 1; i >= 0; i--) if (catalog[i][2] === "mac") catalog.splice(i, 1);
    // The Mac-only tools are left out of the Windows engine (windows/src/engine/tools/builtin.rs).
    for (let i = builtins.length - 1; i >= 0; i--) if (["calendar", "reminders", "mail", "run_script", "shortcuts"].includes(builtins[i].name)) builtins.splice(i, 1);
  }
  const macConnection = { calendar: "apple-calendar", reminders: "apple-reminders", mail: "apple-mail" };
  const remoteTools = {
    gmail: [["search_mail", "Search mail", true], ["read_mail", "Read a message", true], ["create_draft", "Write a draft", false]],
    "google-calendar": [["list_events", "List events", true], ["create_event", "Create an event", false]],
    "google-drive": [["search_files", "Search files", true], ["read_file", "Read a file", true]],
    notion: [["notion-search", "Search", true], ["notion-fetch", "Fetch a page", true], ["notion-create-pages", "Create pages", false], ["notion-update-page", "Update a page", false]],
  };
  const connectionOrder = empty ? [] : windows ? ["notion", "linear"] : ["apple-calendar", "notion", "linear", "apple-mail"];
  const accounts = { notion: "can@example.com", gmail: "you@gmail.com", "google-calendar": "you@gmail.com", "google-drive": "you@gmail.com" };
  if (!empty) servers.unshift({ id: "notion", name: "Notion", command: "", args: [], env: {}, url: "https://mcp.notion.com/mcp", enabled: true, failure: null, connection: "notion", oauth: true,
    tool_approval: {}, tool_enabled: {}, readOnly: ["notion-search", "notion-fetch"], tools: remoteTools.notion.map(([name, title]) => [name, title, title + "."]) });
  const connecting = new Set();
  const params = new URLSearchParams(location.search);
  const serversRoot = "/Users/you/Library/Application Support/Sayzen/MCP/servers";
  const awaitingAccess = new Set(["apple-calendar"]);
  const googleReady = params.get("google") !== "0";
  if (!empty && params.get("google") === "expired") {
    servers.unshift({ id: "gmail", name: "Gmail", command: "", args: [], env: {}, url: "https://gmail.googleapis.com", enabled: true, connection: "gmail", oauth: true, signIn: true,
      tool_approval: {}, tool_enabled: {}, readOnly: ["search_mail", "read_mail"], tools: remoteTools.gmail.map(([name, title]) => [name, title, title + "."]) });
  }
  /** connectionsPayload() */
  const connectionsPayload = () => {
    const listing = snapshot();
    const system = listing.servers.find(server => server.id === "system")?.tool_approval ?? {};
    const items = catalog.map(([id, name, kind, category]) => {
      const item = { id, name, kind, category, site: "https://example.com", connecting: connecting.has(id) };
      if (kind === "mac") {
        const tool = builtins.find(entry => entry.server === "system" && macConnection[entry.name] === id);
        return { ...item, connected: true, enabled: tool.enabled, can_request_access: awaitingAccess.has(id), status: tool.enabled ? (awaitingAccess.has(id) || id === "apple-reminders" ? "needs_access" : "enabled") : "disabled",
          tools: listing.tools.filter(entry => entry.connection === id), approval: { [tool.name]: system[tool.name] } };
      }
      if (kind === "google") item.available = googleReady;
      const server = listing.servers.find(entry => entry.connection === id);
      if (!server) return { ...item, connected: false };
      return { ...item, connected: true, server, enabled: server.enabled, status: server.status, approval: server.tool_approval, account: accounts[id] ?? null,
        url: server.url, tools: listing.tools.filter(entry => entry.server_id === server.id) };
    });
    for (const server of listing.servers.filter(entry => entry.server_type !== "builtin" && (!entry.connection || entry.connection === "custom"))) {
      items.push({ id: `server:${server.id}`, name: server.name, kind: "custom", category: "custom", connected: true, server, enabled: server.enabled, status: server.status, url: server.url,
        connecting: connecting.has(`server:${server.id}`), account: null, approval: server.tool_approval, tools: listing.tools.filter(entry => entry.server_id === server.id) });
    }
    return { connections: items, order: [...connectionOrder], google_ready: googleReady, configuration_error: params.get("config") === "broken" ? "MCP configuration: Expected an mcpServers object." : null };
  };
  const connectionsChanged = mock => { mock.emit("connections-changed", null); return connectionsPayload(); };
  /** The browser sign-in: a few seconds, then connected (or failed, with ?connect=fail). */
  const signIn = (id, mock, finish) => new Promise((resolve, reject) => {
    connecting.add(id); mock.emit("connections-changed", null);
    const timer = setTimeout(() => {
      connecting.delete(id);
      if (params.get("connect") === "fail") { mock.emit("connections-changed", null); reject({ message: "The service didn't finish the sign-in: invalid_grant.", code: "connection_exchange" }); return; }
      finish(); const orderKey = id.startsWith("op:") ? null : id; if (orderKey && !connectionOrder.includes(orderKey)) connectionOrder.push(orderKey);
      resolve(connectionsChanged(mock));
    }, 2600);
    cancels.set(id, () => { clearTimeout(timer); connecting.delete(id); mock.emit("connections-changed", null); reject({ message: "Sign-in was cancelled.", code: "connection_cancelled" }); });
  });
  const cancels = new Map();

  // MCPToolOptions in Swift: only these choices are accepted.
  let allowAllTools = false;
  const toolOptions = { search_pages: 3, page_characters: 10000, searches_per_answer: 0 };
  const optionChoices = { search_pages: [1, 2, 3, 4, 5], page_characters: [5000, 10000, 20000], searches_per_answer: [0, 1, 2, 3, 5] };
  const changed = mock => { mock.emit("mcp-servers-changed", {}); return snapshot(); };
  const slug = value => (value.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "") || "server").slice(0, 40);

  window.__mock.register({
    get_command_presets: () => presetState(),
    save_command_preset: ({ id: presetID, title = "", prompt = "" }, mock) => {
      title = title.split(/\s+/).filter(Boolean).join(" "); prompt = prompt.trim();
      if (!title || !prompt) throw { message: "Enter a name and instructions for the command." };
      const index = presetID ? presets.findIndex(preset => preset.id === presetID) : -1;
      if (presetID && index < 0) throw { message: "Command not found.", code: "missing" };
      if (presets.some((preset, i) => i !== index && normalized(preset.title) === normalized(title))) throw { message: "A command already has that name.", code: "conflict" };
      if (index >= 0) Object.assign(presets[index], { title, prompt }); else presets.push({ id: id(), title, prompt });
      mock.emit("command-presets-changed", null); return presetState();
    },
    delete_command_preset: ({ id: presetID }, mock) => {
      const index = presets.findIndex(preset => preset.id === presetID);
      if (index < 0) throw { message: "Command not found.", code: "missing" };
      presets.splice(index, 1); if (activeID === presetID) activeID = null;
      mock.emit("command-presets-changed", null); return presetState();
    },
    set_active_command_preset: ({ id: presetID }, mock) => {
      if (presetID != null && !presets.some(preset => preset.id === presetID)) throw { message: "Command not found.", code: "missing" };
      activeID = presetID ?? null; mock.emit("command-presets-changed", null); return presetState();
    },

    list_mcp_servers: () => snapshot(),
    get_mcp_config_path: () => "/Users/you/Library/Application Support/Sayzen/MCP/mcp.json",
    save_mcp_server: ({ server }, mock) => {
      if (!server) throw { message: "Missing server." };
      const serverID = server.id || slug(server.name || "server");
      if (["sayzen", "system", "web"].includes(serverID) || !/^[A-Za-z0-9_-]{1,80}$/.test(serverID)) throw { message: "Use a unique server identifier containing letters, numbers, hyphens or underscores." };
      if (!server.url && !server.command) throw { message: "A command or URL is required." };
      const existing = servers.find(item => item.id === serverID);
      const next = { id: serverID, name: server.name || serverID, command: server.command || "", args: server.args || [], env: server.env || {}, url: server.url || null, headers: server.headers || {},
        enabled: server.enabled ?? true, tool_approval: server.tool_approval || existing?.tool_approval || {}, tool_enabled: server.tool_enabled || existing?.tool_enabled || {},
        failure: null, tools: existing?.tools?.length ? existing.tools : [["ping", "Ping", "Check that the server answers."], ["search", "Search", "Search the server's data."]] };
      if (existing) Object.assign(existing, next); else servers.push(next);
      return changed(mock);
    },
    delete_mcp_server: ({ id: serverID }, mock) => { const index = servers.findIndex(item => item.id === serverID); if (index >= 0) servers.splice(index, 1); return changed(mock); },
    refresh_mcp_server_tools: ({ id: serverID }) => {
      const server = servers.find(item => item.id === serverID);
      if (server?.failure) throw { message: server.failure };
      return snapshot();
    },
    // A malformed mcp.json (?config=broken) still can't be read; otherwise the listing as it is now.
    reload_mcp_config: () => { if (params.get("config") === "broken") throw { message: "MCP configuration: Expected an mcpServers object." }; return snapshot(); },
    open_mcp_config_file: () => { console.info("[dev engine] open mcp.json"); return null; },
    // Building a server of your own (MCPRuntime.probe and scaffold). ?runtime=missing: neither uv nor Bun is installed.
    mcp_servers_root: () => serversRoot,
    pick_mcp_servers_root: () => "/Users/you/Code/mcp",
    probe_server_runtime: ({ runtime }) => {
      if (!["uv", "bun", "python3", "node"].includes(runtime)) return { installations: [], install_command: "" };
      const installed = params.get("runtime") !== "missing" && ["uv", "bun"].includes(runtime);
      return { runtime, installations: installed ? [{ path: `/opt/homebrew/bin/${runtime}`, version: "Installed", source: "PATH" }] : [],
        install_command: runtime === "uv" ? "brew install uv" : runtime === "bun" ? "brew install oven-sh/bun/bun" : `brew install ${runtime === "node" ? "node" : "python"}` };
    },
    scaffold_mcp_server: ({ name, runtime, executable, root }, mock) => {
      if (!name) throw { message: "MCP configuration: Missing name." };
      if (!["uv", "bun"].includes(runtime) || !executable || params.get("runtime") === "missing") throw { message: "The configured MCP executable is unavailable." };
      const base = root || serversRoot, filename = runtime === "uv" ? "server.py" : "index.ts";
      let serverID = slug(name);
      for (let number = 2; servers.some(item => item.id === serverID); number++) serverID = `${slug(name)}-${number}`;
      const folder = `${base}/${serverID}`;
      servers.push({ id: serverID, name, command: executable, args: runtime === "uv" ? ["run", "--no-project", `${folder}/${filename}`] : ["run", `${folder}/${filename}`], env: {}, url: null,
        enabled: true, failure: null, folder, cwd: folder, tool_approval: {}, tool_enabled: {}, tools: [] });
      changed(mock);
      return { id: serverID, name, folder, runtime,
        handoff_prompt: `Add MCP tools to ${filename} in ${folder}. Keep stdout exclusively newline-delimited JSON-RPC. Implement each tool in tools/list and tools/call. Then refresh tools in Sayzen.` };
    },
    // MCPRuntime.ownFolder: only a folder of the server's own; Sayzen's MCP folder isn't one.
    open_mcp_server_folder: ({ id: serverID }) => {
      const server = servers.find(item => item.id === serverID);
      if (!server?.folder) throw { message: "This MCP tool is disabled or unavailable." };
      console.info("[dev engine] show in Finder", server.folder); return null;
    },
    import_mcp_config_folder: (_, mock) => {
      // An imported server's folder is the one its config file was in.
      if (!servers.some(item => item.id === "github")) servers.push({ id: "github", name: "GitHub", command: "npx", args: ["-y", "@modelcontextprotocol/server-github"], env: { GITHUB_TOKEN: "…" }, url: null, enabled: true, failure: null, folder: "/Users/you/Code/tools", tool_approval: {}, tool_enabled: {}, tools: [["search_repositories", "Search repositories", "Search GitHub repositories."], ["create_pull_request", "Create pull request", "Open a pull request."]] });
      return changed(mock);
    },
    update_mcp_tool_approval_policy: ({ serverId, toolName, policy }, mock) => {
      if (!["ask", "auto", "deny"].includes(policy)) throw { message: "Unknown approval policy." };
      const server = servers.find(item => item.id === serverId), builtin = builtins.find(tool => tool.server === serverId && tool.name === toolName);
      if (server) server.tool_approval[toolName] = policy; else if (builtin) builtin.approval = policy; else throw { message: "Unavailable." };
      return changed(mock);
    },
    update_mcp_tool_settings: ({ allowAllTools: allow, options = {} }, mock) => {
      if (allow !== undefined && typeof allow !== "boolean") throw { message: "MCP configuration: Missing allow value." };
      for (const [key, value] of Object.entries(options)) if (!optionChoices[key]?.includes(value)) throw { message: "MCP configuration: Unknown tool option." };
      if (allow !== undefined) allowAllTools = allow;
      Object.assign(toolOptions, options);
      return changed(mock);
    },
    get_connections: () => connectionsPayload(),
    connect: ({ id: key }, mock) => {
      const entry = catalog.find(([id]) => id === key);
      if (!entry) throw { message: "Sayzen doesn't know this connection.", code: "connection_unknown" };
      const [, name, kind] = entry;
      if (kind === "mac") {
        awaitingAccess.delete(key);
        builtins.find(tool => tool.server === "system" && macConnection[tool.name] === key).enabled = true;
        if (!connectionOrder.includes(key)) connectionOrder.push(key);
        return connectionsChanged(mock);
      }
      if (kind === "google" && !googleReady) throw { message: "This build of Sayzen has no Google sign-in yet.", code: "connection_no_google" };
      if (connecting.has(key)) throw { message: "Sayzen is already waiting for this sign-in in your browser.", code: "connection_busy" };
      return signIn(key, mock, () => {
        const existing = servers.find(server => server.connection === key);
        if (existing) { existing.signIn = false; return; }
        const tools = remoteTools[key] ?? [["search", "Search", true], ["fetch", "Fetch", true], ["create", "Create", false]];
        // Like MCPRuntime.saveConnection: the catalog's server takes the next free id beside the person's own.
        let serverID = key;
        for (let number = 2; servers.some(server => server.id === serverID); number++) serverID = `${key}-${number}`;
        servers.push({ id: serverID, name, command: "", args: [], env: {}, url: `https://mcp.${key}.com/mcp`, enabled: true, failure: null, connection: key, oauth: true,
          tool_approval: {}, tool_enabled: {}, readOnly: tools.filter(tool => tool[2]).map(tool => tool[0]), tools: tools.map(([toolName, title]) => [toolName, title, title + "."]) });
      });
    },
    connect_by_address: ({ url, name, replacing, operation, trusted_sign_in: trusted }, mock) => {
      // Like the engine: HTTPS (or plain HTTP to this Mac itself), and no name or password in the address.
      let parsed = null; try { parsed = new URL(url ?? ""); } catch { parsed = null; }
      const secure = parsed && (parsed.protocol === "https:" || (parsed.protocol === "http:" && ["127.0.0.1", "localhost", "[::1]"].includes(parsed.hostname)));
      if (!secure || parsed.username || parsed.password) throw { message: "Use the connector's HTTPS address, like https://example.com/mcp.", code: "connection_address" };
      const replaced = replacing?.replace(/^server:/, "");
      const key = operation ? `op:${operation}` : `server:${replaced ?? slug(name || "connector")}`;
      // ?connect=elsewhere: the connector names another site's sign-in (OAuth.signInByAddress). After discovery the
      // engine asks first, and goes on only with a yes naming that same issuer and those hosts.
      const sign = { connector: parsed.hostname, issuer: "https://auth.example.net", hosts: ["auth.example.net"] };
      const agreed = trusted?.issuer === sign.issuer && Array.isArray(trusted?.hosts) && trusted.hosts.length === sign.hosts.length && sign.hosts.every(host => trusted.hosts.includes(host));
      if (params.get("connect") === "elsewhere" && !agreed && !sign.hosts.includes(parsed.hostname)) {
        if (connecting.has(key)) throw { message: "Sayzen is already waiting for this sign-in in your browser.", code: "connection_busy" };
        connecting.add(key); mock.emit("connections-changed", null);
        return new Promise((_, reject) => setTimeout(() => {
          connecting.delete(key); mock.emit("connections-changed", null);
          reject({ kind: "connection", code: "connection_elsewhere", retryable: false, detail: sign,
            message: `This connector, at ${sign.connector}, signs you in through ${sign.hosts.join(" and ")}. Continue only if you trust ${sign.connector} with that account.` });
        }, 700));
      }
      return signIn(key, mock, () => {
        // Like MCPRuntime.saveConnection: the id is chosen once the sign-in is done, so two at once never share one;
        // only `replacing` reuses a server.
        const existing = replaced ? servers.find(server => server.id === replaced) : null;
        if (existing) { existing.signIn = false; return; }
        const base = slug(name || "connector"); let serverID = base;
        for (let number = 2; servers.some(server => server.id === serverID) || ["sayzen", "system", "web"].includes(serverID); number++) serverID = `${base}-${number}`;
        if (!connectionOrder.includes(`server:${serverID}`)) connectionOrder.push(`server:${serverID}`);
        servers.push({ id: serverID, name, command: "", args: [], env: {}, url, enabled: true, failure: null, connection: "custom", oauth: true, tool_approval: {}, tool_enabled: {},
          readOnly: ["lookup"], tools: [["lookup", "Look up", "Look something up."], ["write", "Write", "Write something."]] });
      });
    },
    refresh_connection: ({ id: key }) => {
      const server = servers.find(item => key.startsWith("server:") ? item.id === key.slice(7) : item.connection === key);
      if (!server) throw { message: "This connection isn't set up.", code: "connection_unknown" };
      if (server.failure) throw { message: server.failure, code: "connection_failed" };
      return connectionsPayload();
    },
    cancel_connect: ({ id: key }) => { cancels.get(key)?.(); cancels.delete(key); return connectionsPayload(); },
    disconnect: ({ id: key }, mock) => {
      // Like the engine: a sign-in still waiting for this connection is cancelled first, so it can't bring it back.
      cancels.get(key)?.(); cancels.delete(key);
      const mac = builtins.find(tool => tool.server === "system" && macConnection[tool.name] === key);
      if (mac) mac.enabled = false;
      const index = servers.findIndex(server => key.startsWith("server:") ? server.id === key.slice(7) && (!server.connection || server.connection === "custom") : server.connection === key);
      if (index >= 0) servers.splice(index, 1);
      const at = connectionOrder.indexOf(key); if (at >= 0 && !mac) connectionOrder.splice(at, 1);
      mock.emit("mcp-servers-changed", {}); return connectionsChanged(mock);
    },
    set_connection_enabled: ({ id: key, enabled }, mock) => {
      const mac = builtins.find(tool => tool.server === "system" && macConnection[tool.name] === key);
      if (mac) mac.enabled = enabled;
      else {
        const server = servers.find(item => key.startsWith("server:") ? item.id === key.slice(7) : item.connection === key);
        if (!server) throw { message: "This connection isn't set up.", code: "connection_unknown" };
        server.enabled = enabled;
      }
      return connectionsChanged(mock);
    },
    reorder_connections: ({ order }, mock) => { connectionOrder.splice(0, connectionOrder.length, ...order); return connectionsChanged(mock); },
    open_connection_site: () => null,
    update_mcp_tool_enabled: ({ serverId, toolName, enabled }, mock) => {
      if (typeof enabled !== "boolean") throw { message: "Missing enabled value." };
      const server = servers.find(item => item.id === serverId), builtin = builtins.find(tool => tool.server === serverId && tool.name === toolName);
      if (server) server.tool_enabled[toolName] = enabled; else if (builtin) builtin.enabled = enabled; else throw { message: "Unavailable." };
      return changed(mock);
    },
  });
})();
