import Foundation

/// The pulse and schedules run through a connected coding agent instead of Sayzen's own tools when the person picks
/// one (Settings › Assistant › "Runs with"): the agent already has their connectors and MCP servers (Claude Code sees
/// their claude.ai connectors). Each run is one headless call on a small model chosen here, not by the person (Claude
/// Code on Haiku 5.5, Codex on GPT-6 Luna), with the person's own configuration: their permission rules, approvals
/// and hooks apply as they set them, as in any run of theirs.
extension AgentRuntime {
    /// The agents that can run Sayzen's quiet work, and the model each uses for it.
    static let quietModels: [String: String] = ["claude": "claude-haiku-5-5", "codex": "gpt-6-luna"]

    /// Connected agents (installed, signed in, connected and on) that could run the pulse and schedules.
    func quietRunners() async -> [String] {
        let connected = Self.quietModels.keys.sorted().filter { isConnected($0) }
        try? await refreshAgents(connected.filter { agentStatus($0) == nil })
        return connected.filter { isConnected($0) && agentStatus($0) == "ready" }
    }

    /// One read-only run: the prompt in, the agent's final message out.
    func quietRun(agent: String, prompt: String, timeout: TimeInterval) async throws -> String {
        guard let model = Self.quietModels[agent] else { throw AgentRuntimeError.failure("invalid_request", "That agent can't run Sayzen's own work.") }
        guard await quietRunners().contains(agent), let executable = agentExecutable(agent) else {
            throw AgentRuntimeError.failure("not_connected", "\(agent == "claude" ? "Claude Code" : "Codex") isn't connected, so Sayzen couldn't run this with it.")
        }
        // An empty folder of its own, made for this run and removed after it: no project's instructions or files come
        // into it, and nothing a run leaves behind (a CLAUDE.md, say) is there for the next one.
        let run = try takeQuietFolder()
        defer { releaseQuietFolder(run) }
        let folder = run.folder
        switch agent {
        case "claude":
            let result = try await owned { try await LocalProcess.run(executable.path, ["-p", "--model", model, "--output-format", "json", "--no-session-persistence"],
                                                                    input: prompt, directory: folder.path, timeout: timeout, outputLimit: 512_000, environmentPrefixes: ["CLAUDE_"]) }
            if result.timedOut { throw AgentRuntimeError.failure("timeout", "Claude Code took too long.") }
            guard let data = result.output.data(using: .utf8), let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AgentRuntimeError.failure("agent_failed", "Claude Code didn't answer (exit \(result.status)).")
            }
            let text = (reply["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if reply["is_error"] as? Bool == true || text.isEmpty { throw AgentRuntimeError.failure("agent_failed", text.isEmpty ? "Claude Code didn't answer." : String(text.prefix(300))) }
            return text
        default:
            // Codex writes its answer beside the folder it works in, not into it.
            let answer = run.root.appendingPathComponent("answer.txt")
            let result = try await owned { try await LocalProcess.run(executable.path, ["exec", "--model", model, "--skip-git-repo-check", "--ephemeral", "--color", "never", "-o", answer.path, "-"],
                                                                    input: prompt, directory: folder.path, timeout: timeout, outputLimit: 64_000, environmentPrefixes: ["CODEX_"]) }
            if result.timedOut { throw AgentRuntimeError.failure("timeout", "Codex took too long.") }
            let text = ((try? String(contentsOf: answer, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if result.status != 0 || text.isEmpty { throw AgentRuntimeError.failure("agent_failed", "Codex didn't answer (exit \(result.status)).") }
            return text
        }
    }

    /// A quiet run's own place under `Quiet/`: `Quiet/<slot>/Quiet` is the empty folder the agent starts in. Slots are
    /// small numbers taken again once free, so the agents see the same few paths however many runs there are (Claude
    /// Code keeps a record of every folder it was started in).
    struct QuietFolder { let slot: Int; let root: URL; let folder: URL }

    func takeQuietFolder() throws -> QuietFolder {
        let files = FileManager.default
        // With no run under way, nothing under Quiet/ is anyone's: what a crash, a quit or an earlier version of Sayzen
        // left there goes, so it can't reach this run from a folder above it.
        if quietSlots.isEmpty { try? files.removeItem(at: quietFolder) }
        let slot = (1...).first { !quietSlots.contains($0) } ?? 1
        let root = quietFolder.appendingPathComponent(String(slot), isDirectory: true), folder = root.appendingPathComponent("Quiet", isDirectory: true)
        try? files.removeItem(at: root)
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        quietSlots.insert(slot)
        return QuietFolder(slot: slot, root: root, folder: folder)
    }

    func releaseQuietFolder(_ run: QuietFolder) {
        quietSlots.remove(run.slot)
        try? FileManager.default.removeItem(at: run.root)
    }

    /// Runs a quiet process as a task Sayzen owns, so quitting stops it (and the process group it leads) too.
    private func owned<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let id = UUID(), task = Task { try await work() }
        quietTasks[id] = { task.cancel() }
        defer { quietTasks[id] = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// What the agent is told besides Sayzen's own instructions for the run.
    static func quietInstructions(agent: String) -> String {
        let name = agent == "claude" ? "Claude Code" : "Codex"
        return """
        You are running headless inside \(name) on behalf of Sayzen, the user's Mac assistant; nobody is watching. Sayzen's own tools named above (mcp__system__…, mcp__sayzen__…) aren't available here: use the read-only tools you have instead, above all the user's connectors and MCP servers (mail, calendars, documents, issue trackers, chat). Only look: never edit or create files, run commands that change anything, send, post, create or delete. Your final message is exactly what Sayzen shows the user, and nothing else.
        """
    }
}
