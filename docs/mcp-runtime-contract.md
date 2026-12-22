# Sayzen MCP runtime

`Sources/Sayzen/MCPRuntime.swift` supplies real MCP connections and the native contract for Settings › Connections (the person's own servers and each service's remote MCP server) and for the built-in tools listed under Commands › Tools. It uses only the current Sayzen profile. No Codex, Claude Desktop or other existing MCP configuration is searched, imported or rewritten automatically.

## Native integration

```swift
let runtime = MCPRuntime(directory: profileDirectory)
runtime.eventSink = { event, payload in
    // Broadcast to the island and the main window.
}
let response = try await runtime.invoke(command, args: arguments)
// nil means an unrelated command; nonnil is the native result.
let definitions = try await runtime.toolDefinitions()
// definitions use Anthropic's {name,description,input_schema} shape.
let result = try await runtime.callTool(name: qualifiedName, arguments: input)
```

Before a provider tool call, set `currentToolCallID` to its actual provider ID. Approval events use that value for `toolCallId`; `requestId` remains a separate fresh UUID. `toolMetadata(name:)` returns `serverId`, `serverName`, `toolName`, `toolTitle` and the qualified `name` for tool cards.

Call `shutdown()` on app exit. It cancels pending approvals, closes active transports, and stops the profile's config watcher. Reconfiguration closes the prior server connection; an old call cannot be redirected to a replacement server.

Native builtins register actual handlers through:

```swift
runtime.registerBuiltin(
    server: "system", name: "utilities", title: "Apps, math and dates",
    description: "...", inputSchema: ["type": "object", "properties": [:]]
) { arguments in
    // Return the actual local result or throw; never fabricate a receipt.
}
```

Builtins enter the same enabled/approval controls and tool definitions, and `list_mcp_servers` lists the ones Settings shows (its `tools`, under the server ids `web`, `system` and `sayzen`).

## Commands

| Command | Arguments / result |
|---|---|
| `list_mcp_servers` | `{servers,tools}` with exact server IDs and discovered tool metadata |
| `save_mcp_server` | `{server:{id,name,command,args,env,working_directory?,url?,headers?,enabled?,tool_approval?,tool_enabled?}}`; persists, discovers tools, returns inventory |
| `delete_mcp_server` | `{id}`; removes profile entry and closes connection; never deletes source files |
| `refresh_mcp_server_tools` | `{id}`; restarts connection, performs fresh initialization and discovery |
| `update_mcp_tool_approval_policy` | `{serverId,toolName,policy:"ask"|"auto"|"deny"}` |
| `update_mcp_tool_enabled` | `{serverId,toolName,enabled}` |
| `respond_mcp_tool_approval` | `{requestId,decision:"allow_once"|"always_allow"|"deny"}` |
| `get_mcp_config_path` | Profile-local config path |
| `open_mcp_config_file` | Opens that file with the user's associated editor |
| `reload_mcp_config` | Reloads profile config, closes prior sessions, refreshes enabled servers |
| `import_mcp_config_folder` | Explicit folder/file picker, or `{path}` for an explicitly selected source; reads `mcp.json`, copies definitions into profile; duplicate IDs receive numeric suffixes |
| `open_mcp_server_folder` | `{id}`; opens the server's own folder (the listing's `folder`: where it was built or imported, or its working directory; never Sayzen's `MCP` folder, which is `null` there) |
| `mcp_servers_root` | Default profile `MCP/servers` path |
| `pick_mcp_servers_root` | User folder picker for a new scaffold |
| `probe_server_runtime` | `{runtime:"uv"|"bun"|"python3"|"node"}`; returns existing executable paths plus an installation command as text; never runs the installer |
| `scaffold_mcp_server` | `{name,runtime:"uv"|"bun",executable,root?}`; creates a new dependency-free empty server and config, returns `{id,name,folder,runtime,handoff_prompt}` |

The builtin groups are:

- Web: `web_search`, `fetch_url`, `youtube_summary`, `deep_research`.
- System: `utilities`, `find_read_open`, `clipboard_history`; `calendar`, `reminders` and `mail` (read-only, `MacInfo.swift`); `run_command`, `run_script` and `shortcuts` (`MacActions.swift`, which always ask).
- Sayzen (server id `sayzen`, exported as `mcp__sayzen__<tool>`): `analyze_image`, `search_history`, `search_docs`, the agent tool `agent_task`, `assistant_task` (the orchestrator's task threads; not listed in Settings), `schedule`, and the notes tools `notes_search`, `notes_read`, `notes_create`, `notes_append` and `notes_edit` ([`NOTES.md`](NOTES.md)).

The custom-server list identifies stdio entries by `server_type:"stdio"`; HTTP entries report `streamable_http`. Both are edited in Settings › Connections (a program's command, arguments and environment; a URL's address and headers) or in the config file.

## Configuration and execution

Configuration lives at `<profile>/MCP/mcp.json`, with owner-only directory mode 0700 and file mode 0600. The standard `mcpServers` object accepts stdio commands or Streamable HTTP endpoints. Relative executable paths and working directories resolve against the imported config's directory. Commands execute directly with argv, never through a shell. Only ordinary HOME/user/locale/PATH variables are inherited; additional environment values must be explicitly configured.

```json
{
  "mcpServers": {
    "my-server": {
      "command": "/absolute/path/to/executable",
      "args": ["/absolute/path/to/server.py"],
      "env": {},
      "working_directory": "/absolute/path/to/project",
      "tool_approval": {"lookup": "ask"}
    },
    "my-http-server": {
      "type": "streamableHttp",
      "url": "http://127.0.0.1:8765/mcp",
      "headers": {},
      "enabled": true
    }
  }
}
```

A directory watcher detects atomic config replacement and normal edits. Normalized-content digests prevent the app's own saves from needlessly terminating calls. Invalid external edits preserve the existing file, mark configuration unhealthy, and block overwriting it through another UI mutation. Fixing the file or explicitly reloading recovers it. Editing server source itself requires the connection's Refresh tools action in Settings › Connections to restart and rediscover that process.

Scaffolding writes Python stdlib or Bun source implementing `initialize`, `ping`, and an intentionally empty `tools/list`. It installs no SDKs/packages. The returned handoff prompt describes where to add real tools; discovery and execution use the normal runtime after the user implements them.

## Wire protocol and boundaries

The client initializes with protocol 2025-11-25, accepts supported negotiated versions through 2024-11-05, then sends `notifications/initialized`. Stdio uses newline-delimited UTF-8 JSON-RPC. Streamable HTTP supports JSON or SSE POST responses, MCP session IDs, negotiated-version headers, notifications and explicit cancellation; redirects are refused so configured authentication headers cannot be forwarded elsewhere. These mechanisms follow the [MCP transport](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports), [lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle) and [tools](https://modelcontextprotocol.io/specification/2025-11-25/server/tools) contracts.

Tool discovery follows cursors, rejects cycles/duplicate names/invalid object schemas, and caps discovery at 1000 tools/100 pages. Qualified exported names remain within Anthropic's 64-character limit; transformed/truncated names carry a stable digest to prevent collisions. Custom MCP calls return the genuine result envelope serialized as valid JSON, retaining `content`, `structuredContent`, `_meta` card hints, `isError`, and any other returned result fields. The recovered frontend receives that parsed envelope, so structured cards keep their original contract. Anthropic receives the same genuine JSON text and classifies `isError:true` as a tool failure. Binary resource/image content remains structured JSON rather than being silently described as an analyzed image.

Defaults are 30 seconds per request and 60 seconds per approval, configurable for owned tests and clamped 0.1..120 seconds. Stdout messages and HTTP response bodies are capped 4 MiB; a stdio request has a 32 MiB total traffic budget. Arguments are capped 1 MiB and returned result text 128,000 characters. Custom result JSON also has a 512,000-byte bound; oversized results fail rather than becoming truncated invalid JSON. Stdio requests write on a dedicated queue so a child that stops reading cannot block the UI. Timeouts/cancellation stop the owned server process; optional HTTP session deletion has its own 1-second budget. No stderr diagnostics, request headers, keys or environment values are logged by this runtime.

Approval policy is enforced inside `callTool`, not merely represented in UI. Ask requires an attached event sink, emits the exact `command-tool-approval-requested` payload, then waits for the matching decision. Missing UI, stale decision, denial, cancellation, timeout, changed/disabled server or changed tool availability prevents dispatch. Builtins recheck enabled/deny state after an approval completes and immediately before calling their handler, so a pending approval cannot override a later disable. Always allow persists only that tool's policy. A builtin whose approval context sets `alwaysAsks` (a write to a shared note, a schedule change) asks every time: neither "Run tools without asking", "Approve everything" nor the tool's own policy skips it (Never still refuses), its payload has `allowsAlwaysAllow: false` and a `subject` (what it acts on, as the engine holds it), and its context's validator runs again just before the handler. In an unattended operation (`unattendedOperations`) the bulk switches don't apply: each tool keeps its own policy, and one that would ask is refused (`unattended`). Server requests for unadvertised client capabilities (sampling/elicitation/roots) are refused; this runtime does not execute arbitrary reverse-direction requests. Legacy HTTP+SSE transport, automatic SSE resumption after a broken POST stream, and MCP task/resource/prompt APIs are outside this tools-only implementation.

Signing in to a server is not this runtime's work but it carries the result: `OAuth.swift` and `Connections.swift` do the browser sign-in (discovery, registration, PKCE) and keep the tokens sealed in `ConnectionVault`. A server saved with `oauth: true` has each request carry `Authorization: Bearer <access token>`, only to an HTTPS address (or this Mac itself). A 401 asks once for a refreshed token and tries again; a second 401 means the person has to sign in again.

## Validation

`MCPRuntimeTests.swift` uses only fresh temporary profiles and owned Python fixture processes. Coverage includes stdio handshake/order, paginated discovery, persistent session reuse, Unicode/multiline content, real tool errors, profile persistence, file permissions, HTTP JSON and SSE responses, session/version headers, approval provider-ID matching, always/deny policy, approval cancellation and stale decisions, process cancellation/restart, timeout, response-size rejection, explicit import collision handling, external atomic config reload, corrupt-file preservation and actual builtin readiness. No real user MCP server, remote account, provider key or private configuration is invoked.
