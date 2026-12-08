# T3 Code voice control from Sayzen

Research date: 2026-10-22. Research only. No integration, settings change, sign-in, credential inspection, or provider task was performed. Existing unrelated changes were preserved. Sayzen references are from checkout `257b872`; upstream links are pinned to `8d3b061121fe65669d5d43d011b48cd3027a4108` and may differ from the installed app.

## Conclusion

**Yes, feasible:** “Fix this using T3 [Code], GPT 6.1 Sol, medium reasoning” can launch a real T3 Code thread with that selection. The official `t3_thread_launch` accepts `message`, `projectId`, `workspaceStrategy`, and `modelSelection`. The explicit selection overrides the caller/project default, and the result returns actual `modelSelection`, `threadId`, and `runId`. This selects the running model rather than merely naming one in a prompt. [Launch documentation](https://github.com/pingdotgg/t3code/blob/8d3b061121fe65669d5d43d011b48cd3027a4108/docs/orchestration-v2/orchestrator-mcp-server.md#t3_thread_launch), [declaration](https://github.com/pingdotgg/t3code/blob/8d3b061121fe65669d5d43d011b48cd3027a4108/apps/server/src/mcp/toolkits/project/tools.ts), [handler](https://github.com/pingdotgg/t3code/blob/8d3b061121fe65669d5d43d011b48cd3027a4108/apps/server/src/mcp/toolkits/project/handlers.ts). The parent verified the declaration and handler; research independently inspected the live tool descriptor.

**This is not already verified working from Sayzen.** Agent-side access to T3 tools does not establish an outside Sayzen connection.

## Existing Sayzen path — verified in source

- Speech becomes command text, then the command model receives available tools and dispatches calls. Existing speech/tool plumbing can be reused. [`AppModel.swift:665-676`](../../Sources/Sayzen/AppModel.swift), [`AppModel.swift:772-804`](../../Sources/Sayzen/AppModel.swift), [`WebCoordinator.swift:144-160`](../../Sources/Sayzen/WebCoordinator.swift).
- The built-in agent tool targets only direct Claude Code/Codex integrations. It exposes task model/reasoning, but no T3 destination, provider-instance selection, or speed option. [`AgentRuntime.swift:94-95`](../../Sources/Sayzen/AgentRuntime.swift), [`AgentToolDefinition.swift:23-67`](../../Sources/Sayzen/AgentToolDefinition.swift).
- HTTP MCP already supports initialization, discovery, tool calls, protocol negotiation, and MCP session headers. Its authentication headers are static; a 401 simply throws. OAuth setup is explicitly outside the current runtime. **The main direct-connection gap is the OAuth lifecycle.** [`MCPRuntime.swift:194-255`](../../Sources/Sayzen/MCPRuntime.swift), [`MCPRuntime.swift:301-337`](../../Sources/Sayzen/MCPRuntime.swift), [`mcp-runtime-contract.md:102`](../mcp-runtime-contract.md).

## External connection prerequisites — verified upstream

T3 supports outside HTTP MCP clients at the environment's `/mcp` URL, copied through **Settings → Connections → Copy MCP URL**. Localhost works for local clients; remote access needs an appropriate HTTPS/T3 Connect route. OAuth is required for the documented connection. Read-only consent is the default; starting threads needs an operating grant with a permission ceiling. That grant covers all projects. Sign-ins last 30 days and can be revoked in Connections. [Official outside-agent guide](https://github.com/pingdotgg/t3code/blob/8d3b061121fe65669d5d43d011b48cd3027a4108/docs/user/outside-agents.md).

Native clients use authorization code with PKCE and a loopback callback, approved by the owner. No client secret is needed. These `mcp-client` sessions authorize `/mcp`, not general HTTP/WebSocket RPC. [Authentication boundary](https://github.com/pingdotgg/t3code/blob/8d3b061121fe65669d5d43d011b48cd3027a4108/docs/internals/environment-auth.md#L30-L54).

An outside client has no implicit current thread: resolve the project explicitly and launch a top-level thread. `delegate_task` requires an agent already running inside T3. Retain the launch's thread ID for subsequent `t3_thread_send` calls. [Invocation context](https://github.com/pingdotgg/t3code/blob/8d3b061121fe65669d5d43d011b48cd3027a4108/apps/server/src/mcp/McpInvocationContext.ts#L42-L53), [launch/send documentation](https://github.com/pingdotgg/t3code/blob/8d3b061121fe65669d5d43d011b48cd3027a4108/docs/orchestration-v2/orchestrator-mcp-server.md).

## Current catalog — parent-observed, not execution acceptance

- `codex`: `gpt-6.1-sol` offers `reasoningEffort` = `low`, `medium`, `high`, `xhigh`, `max`, `ultra`; `serviceTier` = `default`, `priority`.
- **ChatGPT - Personal** is a separate Codex instance: same reasoning choices for that model, no advertised `serviceTier`.
- Claude is available; Opus 5.5 advertises `effort` and boolean `fastMode`. Other models differ.
- Cursor, Grok, Antigravity, Muse and Pi are disabled; OpenCode's executable is missing. The parent also found no `t3` executable on this shell's PATH.

Use the live `orchestrator_capabilities` catalog for exact instance/model/option IDs; its abbreviated model list supports `search`. [Official catalog contract](https://github.com/pingdotgg/t3code/blob/8d3b061121fe65669d5d43d011b48cd3027a4108/apps/server/src/mcp/toolkits/orchestrator/tools.ts#L53-L60). These observations do not prove provider execution or an outside connection.

## Pragmatic proposed approach — unimplemented

Reuse Sayzen's MCP/tool path. Recognize “T3”/“T3 Code,” resolve a named or saved T3 project, and validate spoken model/reasoning against that exact provider instance. Pass a complete task with the selected text/error: “this” does not automatically transfer context. Sayzen already captures selected text. [`AppModel.swift:655-676`](../../Sources/Sayzen/AppModel.swift).

Then call `t3_thread_launch` with explicit project/workspace and, for the example:

```json
"modelSelection": {
  "instanceId": "codex",
  "model": "gpt-6.1-sol",
  "options": [{ "id": "reasoningEffort", "value": "medium" }]
}
```

For an explicit “fast,” the proposed mapping is Codex `serviceTier: priority` or Claude `fastMode: true`, when advertised. Keep reasoning separate; do not silently switch accounts or promise latency. Preserve returned IDs and actual selection. Launch has no retry key, so inspect existing threads after an ambiguous response before retrying. [Launch behavior](https://github.com/pingdotgg/t3code/blob/8d3b061121fe65669d5d43d011b48cd3027a4108/docs/orchestration-v2/orchestrator-mcp-server.md#t3_thread_launch).

Two connection routes merit evaluation: native OAuth/PKCE with secure token storage, or a small prototype through Sayzen's existing stdio support and an OAuth-capable remote-MCP bridge. The parent inspected [`mcp-remote`](https://github.com/punkpeye/mcp-remote), whose author documents stdio-to-remote MCP with OAuth. **That bridge is third-party, uninstalled, and unverified against T3/Sayzen; it is a conditional prototype route, not a proven connection.**

No voice-to-T3 launch, OAuth journey, provider execution, speed behavior, or revocation/reconnect flow was tested. The supported launch interface establishes feasibility; the external connection and end-to-end behavior remain to be implemented and validated.
