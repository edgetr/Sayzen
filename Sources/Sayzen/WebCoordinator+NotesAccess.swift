import Foundation

// Settings › Agents › "Let coding agents read your notes" (NotesAgentAccess.swift, docs/NOTES.md "Coding agents"):
// the socket follows the setting, the page shows who read and how to add `Sayzen mcp` to an agent, and Add to
// Claude Code / Add to Codex runs that agent's own `mcp add`.

extension WebCoordinator {
    static let notesAccessCommands: Set<String> = ["notes_access_status", "notes_access_add"]

    func startNotesAccess() {
        notesAccess.onChange = { [weak self] in
            guard let self, self.main.isLoaded else { return }
            self.main.emit("notes-access-changed", self.notesAccessStatus(refreshAgents: false))
        }
        applyNotesAccess(backend.settings)
    }

    /// Opens the socket while the setting is on. Tests and fixtures never open one.
    func applyNotesAccess(_ settings: [String: Any]) {
        notesAccess.apply(enabled: model.allowsSystemIntegration && settings["notes_agent_access"] as? Bool == true)
    }

    /// The executable an agent runs: this app's own, with `mcp`.
    var notesAccessExecutable: String { Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? ProcessInfo.processInfo.arguments[0] }

    func notesAccessStatus(refreshAgents: Bool = true) -> [String: Any] {
        let executable = notesAccessExecutable
        let agentsPayload = NotesAccessAgentSnapshot.payload(cached: &notesAccess.statusAgents, refresh: refreshAgents) { id in
            agents.agentExecutable(id) != nil
        }
        return ["enabled": backend.settings["notes_agent_access"] as? Bool == true, "listening": notesAccess.listening,
                "error": notesAccess.failure as Any? ?? NSNull(), "server_name": NotesAgentAccess.serverName,
                "command": NotesAgentAccess.command(executable: executable),
                "placement_problem": NotesAgentAccess.placementProblem(executable: executable) as Any? ?? NSNull(),
                "agents": agentsPayload, "clients": notesAccess.readsPayload]
    }

    func invokeNotesAccess(_ name: String, args: [String: Any], surface: WebSurface) async throws -> Any? {
        // It concerns private notes and starts programs: only the main window.
        guard surface === main else { throw LocalCommandError(message: "Notes access is set up in the main window.", code: "forbidden") }
        switch name {
        case "notes_access_status": return notesAccessStatus()
        default: return try await addNotesAccess(agent: args["agent"] as? String ?? "")
        }
    }

    /// Registers `Sayzen mcp` with the person's Claude Code or Codex through that CLI's own `mcp add`, run like the
    /// agents themselves (own process group, allowlisted environment, the terminal's PATH). `{agent, ok, already, message}`.
    func addNotesAccess(agent: String) async throws -> [String: Any] {
        let executable = notesAccessExecutable
        guard let arguments = NotesAgentAccess.registration(agent: agent, executable: executable) else {
            throw LocalCommandError(message: "Choose Claude Code or Codex.", kind: "notes", code: "invalid")
        }
        if NotesAgentAccess.placementProblem(executable: executable) != nil {
            throw LocalCommandError(message: "Move Sayzen to your Applications folder and open it from there first.", kind: "notes", code: "notes_access_location")
        }
        guard let cli = agents.agentExecutable(agent) else {
            throw LocalCommandError(message: "\(agent == "claude" ? "Claude Code" : "Codex") isn't installed.", kind: "notes", code: "agent_missing")
        }
        let result = try await LocalProcess.run(cli.path, arguments, directory: FileManager.default.homeDirectoryForCurrentUser.path, timeout: 30,
                                                outputLimit: 16_000, environmentPrefixes: [agent == "claude" ? "CLAUDE_" : "CODEX_"])
        return Self.registrationOutcome(agent: agent, result)
    }

    /// The CLI's answer in words. Claude Code refuses a name it already has ("… already exists in user config"); that
    /// is the person's existing entry, left as it is.
    static func registrationOutcome(agent: String, _ result: LocalProcess.Result) -> [String: Any] {
        let said = (result.output + "\n" + result.errors).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let message = String((said.last ?? "").prefix(300))
        if result.status == 0, !result.timedOut { return ["agent": agent, "ok": true, "already": false, "message": message] }
        if said.contains(where: { $0.localizedCaseInsensitiveContains("already exists") }) { return ["agent": agent, "ok": true, "already": true, "message": message] }
        let failure = result.timedOut ? "It didn't answer in time." : message.isEmpty ? "It stopped with code \(result.status)." : message
        return ["agent": agent, "ok": false, "already": false, "message": failure]
    }
}

/// Event snapshots do not walk PATH on every agent read. Explicit status requests still discover installs at once.
@MainActor enum NotesAccessAgentSnapshot {
    static func payload(cached: inout [[String: Any]]?, refresh: Bool, installed: (String) -> Bool) -> [[String: Any]] {
        if !refresh, let cached { return cached }
        let result: [[String: Any]] = [("claude", "Claude Code"), ("codex", "Codex")].map { id, name in
            ["id": id, "name": name, "installed": installed(id)]
        }
        cached = result
        return result
    }
}
