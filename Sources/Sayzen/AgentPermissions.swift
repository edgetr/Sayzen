import Foundation

/// How much Claude Code or Codex may do without asking, using each CLI's own modes. Sayzen starts from whatever
/// the person set in the CLI itself, and in the modes that ask, the request comes to the island to answer.
enum AgentPermissionMode {
    static let claude = ["auto", "manual", "acceptEdits", "plan", "bypass"]
    static let codex = ["ask", "approveForMe", "full"]

    /// T3 Code has none here: its threads ask in T3 Code, by T3 Code's own settings.
    static func modes(for agent: String) -> [String] { agent == "claude" ? claude : agent == "codex" ? codex : [] }

    /// The mode for this agent: the one chosen in Sayzen, else the older full/project switch, else the CLI's default.
    static func resolve(agent: String, settings: [String: Any], home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        guard !modes(for: agent).isEmpty else { return "" }
        if let chosen = settings["permissionMode"] as? String, modes(for: agent).contains(chosen) { return chosen }
        if settings["permission"] as? String == "full" { return agent == "claude" ? "bypass" : "full" }
        return cliDefault(agent: agent, home: home)
    }

    /// Whether requests in this mode come to the person; in the others the agent decides alone.
    static func asks(agent: String, mode: String) -> Bool { agent == "claude" ? mode != "bypass" : mode != "full" }

    static func claudeFlag(_ mode: String) -> String {
        switch mode {
        case "manual": return "default"
        case "acceptEdits": return "acceptEdits"
        case "plan": return "plan"
        case "bypass": return "bypassPermissions"
        default: return "auto"
        }
    }

    /// Codex thread settings: sandbox, approval policy and who reviews approvals.
    static func codexPolicy(_ mode: String) -> [String: Any] {
        switch mode {
        case "full": return ["sandbox": "danger-full-access", "approvalPolicy": "never"]
        case "ask": return ["sandbox": "workspace-write", "approvalPolicy": "on-request", "approvalsReviewer": "user"]
        default: return ["sandbox": "workspace-write", "approvalPolicy": "on-request", "approvalsReviewer": "auto_review"]
        }
    }

    /// What the person configured in the CLI: Claude's permissions.defaultMode, Codex's approval policy and sandbox.
    static func cliDefault(agent: String, home: URL) -> String {
        if agent == "claude" {
            let file = home.appendingPathComponent(".claude/settings.json")
            let settings = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: Any]
            switch (settings?["permissions"] as? [String: Any])?["defaultMode"] as? String {
            case "bypassPermissions": return "bypass"
            case "acceptEdits": return "acceptEdits"
            case "plan": return "plan"
            case "default": return "manual"
            default: return "auto"
            }
        }
        let text = (try? String(contentsOf: home.appendingPathComponent(".codex/config.toml"), encoding: .utf8)) ?? ""
        let top = topLevelTOML(text)
        if top["approval_policy"] == "never" && top["sandbox_mode"] == "danger-full-access" { return "full" }
        if top["approvals_reviewer"] == "user" || top["approval_policy"] == "untrusted" { return "ask" }
        return "approveForMe"
    }

    /// Simple `key = "value"` pairs before the first table; enough for the three settings read here.
    static func topLevelTOML(_ text: String) -> [String: String] {
        var values: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { break }
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            // A quoted value ends at its closing quote, whatever follows it (`"user" # mine`, `'user'`); read whole,
            // it matched nothing and the looser default applied.
            if let quote = value.first, quote == "\"" || quote == "'" {
                let rest = value.dropFirst()
                value = String(rest[..<(rest.firstIndex(of: quote) ?? rest.endIndex)])
            } else if let hash = value.firstIndex(of: "#") {
                value = String(value[..<hash]).trimmingCharacters(in: .whitespaces)
            }
            values[key] = value
        }
        return values
    }
}

/// One request from a running agent that waits for the person: what it wants, and how to answer it.
struct AgentPermissionRequest {
    let id: String
    let taskID: String
    let owner: UUID
    let agent: String
    /// command, edit or tool: decides the island's wording.
    let kind: String
    /// The exact command, file or tool input being asked about, as the island shows it.
    let detail: String
    let reason: String
    let tool: String
    var allowsAlways: Bool
    /// How the answer goes back: a Claude control request id or a Codex JSON-RPC request id and method.
    let reply: Reply
    /// The command or input in the form a safety check reads; display detail retains every argument separately.
    var full: String = ""
    /// The folder a command runs in, when the agent says (Codex does): what a safety check resolves paths against.
    var workingFolder: String?
    /// Files a patch deletes, and whether its changes could be told at all (a patch Sayzen saw no item for can't).
    var deletedPaths: [String] = []
    var changesKnown = true
    /// Every file an edit writes, a rename's destination included: what decides whether it stays inside the task.
    var changedPaths: [String] = []
    /// Those of them a link sends elsewhere, each with where it really writes (`RiskyCommand.linkedTargets`).
    var throughLinks: [[String: String]] = []

    enum Reply {
        case claude(requestID: String, input: [String: Any], suggestions: Any?)
        case codex(requestID: Any, method: String)
    }

    var summary: [String: Any] {
        ["id": id, "taskId": taskID, "agent": agent, "kind": kind, "detail": detail, "reason": reason, "tool": tool, "allowsAlways": allowsAlways, "throughLinks": throughLinks]
    }

    /// Claude Code asks with a `can_use_tool` control request.
    static func claude(_ message: [String: Any], task: String, owner: UUID) -> AgentPermissionRequest? {
        guard message["type"] as? String == "control_request", let requestID = message["request_id"] as? String,
              let request = message["request"] as? [String: Any], request["subtype"] as? String == "can_use_tool" else { return nil }
        let tool = request["tool_name"] as? String ?? "tool"
        guard let input = request["input"] as? [String: Any], JSONSerialization.isValidJSONObject(input) else { return nil }
        let kind: String
        switch tool {
        case "Bash": guard input["command"] is String else { return nil }; kind = "command"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": kind = "edit"
        default: kind = "tool"
        }
        var shown: [String: Any] = ["input": input]
        if let suggestions = request["permission_suggestions"] { shown["permission_suggestions"] = suggestions }
        guard let detail = describe(shown) else { return nil }
        let reason = clean(text(request["decision_reason"] ?? request["blocked_path"]))
        var asked = AgentPermissionRequest(id: UUID().uuidString, taskID: task, owner: owner, agent: "claude", kind: kind, detail: detail, reason: reason,
            tool: tool, allowsAlways: kind == "edit" && request["permission_suggestions"] != nil, reply: .claude(requestID: requestID, input: input, suggestions: request["permission_suggestions"]), full: tool == "Bash" ? text(input["command"]) : detail)
        if kind == "edit" {
            // Edit, MultiEdit and Write name their file as file_path, NotebookEdit as notebook_path. A request that
            // names the other one too (or only it) can't be told: which file the tool writes is not Sayzen's guess.
            let (named, other) = tool == "NotebookEdit" ? ("notebook_path", "file_path") : ("file_path", "notebook_path")
            if input[other] == nil, let path = input[named] as? String, !path.isEmpty { asked.changedPaths = [path] } else { asked.changesKnown = false }
        }
        return asked
    }

    /// Codex asks with JSON-RPC requests: v2 command and file-change approvals, and the older exec/patch forms.
    static func codex(_ message: [String: Any], task: String, owner: UUID, fileChanges: [String: [String]], deletions: [String: [String]] = [:], changeDetails: [String: [[String: Any]]] = [:]) -> AgentPermissionRequest? {
        guard let requestID = message["id"], let method = message["method"] as? String else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]
        let kind: String, detail: String
        var command: String?, deleted: [String] = [], changed: [String] = []
        switch method {
        case "item/commandExecution/requestApproval":
            guard params["command"] is String else { return nil }
            command = text(params["command"])
            kind = "command"; detail = command! + (params["cwd"].map { "\n\(text($0))" } ?? "")
        case "execCommandApproval":
            guard let argv = params["command"] as? [String], !argv.isEmpty else { return nil }
            command = argv.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
            kind = "command"; detail = command!
        case "item/fileChange/requestApproval":
            guard let paths = fileChanges[text(params["itemId"])], !paths.isEmpty, paths.allSatisfy({ !$0.isEmpty }) else { return nil }
            guard let changes = changeDetails[text(params["itemId"])], changes.count == paths.count,
                  let renderedChanges = describe(["changes": changes]) else { return nil }
            kind = "edit"; detail = renderedChanges
            deleted = deletions[text(params["itemId"])] ?? []
            changed = changes.flatMap { change in [change["path"] as? String, Self.movedTo(change)].compactMap { $0 } }
        case "applyPatchApproval":
            guard let changes = params["fileChanges"] as? [String: Any], !changes.isEmpty,
                  changes.allSatisfy({ !$0.key.isEmpty && $0.value is [String: Any] }) else { return nil }
            // A rename shows both paths: where the file was and where it goes.
            kind = "edit"; detail = changes.keys.sorted().map { path in Self.movedTo(changes[path]).map { "\(path) → \($0)" } ?? path }.joined(separator: "\n")
            deleted = changes.compactMap { path, change in Self.isDeletion(change) ? path : nil }
            changed = changes.flatMap { path, change in [path, Self.movedTo(change)].compactMap { $0 } }
        default: return nil
        }
        guard let shown = describe(params) else { return nil }
        let cwd = params["cwd"].map(text).flatMap { $0.isEmpty ? nil : $0 }
        return AgentPermissionRequest(id: UUID().uuidString, taskID: task, owner: owner, agent: "codex", kind: kind, detail: detail + "\n" + shown,
            reason: clean(text(params["reason"])), tool: kind, allowsAlways: kind == "edit", reply: .codex(requestID: requestID, method: method),
            full: command ?? detail, workingFolder: command == nil ? nil : cwd, deletedPaths: deleted, changedPaths: changed)
    }

    /// The message that answers this request. `decision` is allow, always or deny.
    func response(_ decision: String) -> [String: Any] {
        let decision = decision == "always" && !allowsAlways ? "allow" : decision
        switch reply {
        case let .claude(requestID, input, suggestions):
            var answer: [String: Any]
            if decision == "deny" { answer = ["behavior": "deny", "message": "The person declined this in Sayzen."] }
            else {
                answer = ["behavior": "allow", "updatedInput": input]
                if decision == "always", let suggestions { answer["updatedPermissions"] = suggestions }
            }
            return ["type": "control_response", "response": ["subtype": "success", "request_id": requestID, "response": answer]]
        case let .codex(requestID, method):
            let legacy = method == "execCommandApproval" || method == "applyPatchApproval"
            let value: Any
            switch decision {
            case "allow": value = legacy ? "approved" : "accept"
            case "always": value = legacy ? "approved_for_session" : "acceptForSession"
            default: value = legacy ? ["denied": ["rejection": "The person declined this in Sayzen."]] as [String: Any] : "decline"
            }
            return ["id": requestID, "result": ["decision": value]]
        }
    }

    /// Declines a request nobody can answer (the agent asks in a mode that should not ask, or the island is gone).
    static func refusal(for message: [String: Any], agent: String) -> [String: Any]? {
        if agent == "claude", message["type"] as? String == "control_request", let requestID = message["request_id"] as? String {
            return ["type": "control_response", "response": ["subtype": "success", "request_id": requestID, "response": ["behavior": "deny", "message": "Sayzen runs this task in the background and cannot approve requests."]]]
        }
        guard agent == "codex", let requestID = message["id"], let method = message["method"] as? String else { return nil }
        switch method {
        case "item/tool/requestUserInput": return ["id": requestID, "result": ["answers": [String: Any]()]]
        case "execCommandApproval", "applyPatchApproval": return ["id": requestID, "result": ["decision": ["denied": ["rejection": "Sayzen cannot approve this request."]]]]
        case _ where method.contains("requestApproval"): return ["id": requestID, "result": ["decision": "decline"]]
        default: return ["id": requestID, "error": ["code": -32601, "message": "This background agent client does not support that request."]]
        }
    }

    /// A patch change that removes its file: `{"type": "delete"}`, `{"kind": {"type": "delete"}}` or `{"delete": …}`,
    /// or moves it away (a rename, `move_path`): the file at its path is gone either way.
    static func isDeletion(_ change: Any?) -> Bool {
        guard let change = change as? [String: Any] else { return false }
        if change["delete"] != nil || change["type"] as? String == "delete" || change["kind"] as? String == "delete" { return true }
        if movedTo(change) != nil { return true }
        return (change["kind"] as? [String: Any])?["type"] as? String == "delete"
    }

    /// Where a renamed file goes, in any of the shapes Codex sends.
    static func movedTo(_ change: Any?) -> String? {
        guard let change = change as? [String: Any] else { return nil }
        let nested = [change, change["kind"] as? [String: Any] ?? [:], change["update"] as? [String: Any] ?? [:]]
        return nested.lazy.compactMap { ($0["move_path"] ?? $0["movePath"]) as? String }.first { !$0.isEmpty }
    }

    private static func text(_ value: Any?) -> String {
        if let value = value as? String { return value }
        if let value = value as? [String] { return value.joined(separator: " ") }
        return ""
    }
    private static func describe(_ input: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(input), let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
    /// Terminal colour codes and control characters are stripped before anything is shown.
    private static func clean(_ value: String) -> String {
        let stripped = value.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        return String(String(stripped.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\n" }).prefix(500))
    }
}

/// The agent's account usage as the notch shows it: subscription windows used (percent), or what the run cost.
enum AgentUsage {
    /// Claude Code's `rate_limit_event`: unified 5-hour and 7-day windows, utilization 0…1.
    static func claude(_ message: [String: Any]) -> [String: Double]? {
        guard message["type"] as? String == "rate_limit_event", let info = message["rate_limit_info"] as? [String: Any] else { return nil }
        var result: [String: Double] = [:]
        if let windows = info["unifiedWindows"] as? [String: Any] {
            if let value = (windows["five_hour"] as? [String: Any])?["utilization"] as? Double { result["fiveHour"] = value * 100 }
            if let value = (windows["seven_day"] as? [String: Any])?["utilization"] as? Double { result["weekly"] = value * 100 }
        }
        if result.isEmpty, let utilization = info["utilization"] as? Double {
            switch info["rateLimitType"] as? String {
            case "five_hour": result["fiveHour"] = utilization * 100
            case "seven_day": result["weekly"] = utilization * 100
            default: break
            }
        }
        return result.isEmpty ? nil : result
    }

    /// Codex's rate-limit snapshot: the primary (5-hour) and secondary (weekly) windows, used percent.
    static func codex(_ snapshot: [String: Any]?) -> [String: Double]? {
        guard let snapshot else { return nil }
        var result: [String: Double] = [:]
        for key in ["primary", "secondary"] {
            guard let window = snapshot[key] as? [String: Any], let used = window["usedPercent"] as? Double else { continue }
            let minutes = window["windowDurationMins"] as? Double
            result[minutes.map { $0 <= 360 } ?? (key == "primary") ? "fiveHour" : "weekly"] = used
        }
        return result.isEmpty ? nil : result
    }
}
