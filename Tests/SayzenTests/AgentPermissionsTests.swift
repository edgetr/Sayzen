import XCTest
@testable import Sayzen

final class AgentPermissionsTests: XCTestCase {
    private func home(claude: String?, codex: String?) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-home-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        if let claude { try claude.write(to: root.appendingPathComponent(".claude/settings.json"), atomically: true, encoding: .utf8) }
        if let codex { try codex.write(to: root.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8) }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testAgentsGetOnlyWhatTheyNeedFromTheEnvironment() {
        let shell = ["HOME": "/Users/me", "PATH": "/usr/bin", "LC_ALL": "en_US.UTF-8", "SSH_AUTH_SOCK": "/tmp/agent",
                     "AWS_SECRET_ACCESS_KEY": "aws", "OPENAI_API_KEY": "sk-openai", "GITHUB_TOKEN": "ghp", "OPENROUTER_API_KEY": "or",
                     "ANTHROPIC_API_KEY": "sk-ant", "CLAUDE_CONFIG_DIR": "/c", "CODEX_HOME": "/x"]
        let claude = AgentEnvironment.filtered(shell, extraPrefixes: ["CLAUDE_"], removing: ["ANTHROPIC_API_KEY"])
        XCTAssertEqual(Set(claude.keys), ["HOME", "PATH", "LC_ALL", "SSH_AUTH_SOCK", "CLAUDE_CONFIG_DIR"])
        let codex = AgentEnvironment.filtered(shell, extraPrefixes: ["CODEX_"], removing: [])
        XCTAssertEqual(Set(codex.keys), ["HOME", "PATH", "LC_ALL", "SSH_AUTH_SOCK", "CODEX_HOME"])
    }

    func testModesStartFromTheCLIsOwnDefaults() throws {
        let full = try home(claude: #"{"permissions":{"defaultMode":"bypassPermissions"}}"#, codex: "model = \"x\"\nsandbox_mode = \"danger-full-access\"\napproval_policy = \"never\"\n[profiles.a]\napproval_policy = \"on-request\"\n")
        XCTAssertEqual(AgentPermissionMode.resolve(agent: "claude", settings: [:], home: full), "bypass")
        XCTAssertEqual(AgentPermissionMode.resolve(agent: "codex", settings: [:], home: full), "full")
        let cautious = try home(claude: #"{"permissions":{"defaultMode":"acceptEdits"}}"#, codex: "approval_policy = \"on-request\"\napprovals_reviewer = \"user\"\n")
        XCTAssertEqual(AgentPermissionMode.resolve(agent: "claude", settings: [:], home: cautious), "acceptEdits")
        XCTAssertEqual(AgentPermissionMode.resolve(agent: "codex", settings: [:], home: cautious), "ask")
        // A comment after a quoted value, or single quotes, must not turn the person's "ask" into the looser default.
        let commented = try home(claude: nil, codex: "approvals_reviewer = \"user\" # mine\n")
        XCTAssertEqual(AgentPermissionMode.resolve(agent: "codex", settings: [:], home: commented), "ask")
        let single = try home(claude: nil, codex: "approval_policy = 'untrusted'\nmodel = gpt # plain\n")
        XCTAssertEqual(AgentPermissionMode.resolve(agent: "codex", settings: [:], home: single), "ask")
        XCTAssertEqual(AgentPermissionMode.topLevelTOML("model = gpt # plain\nname = \"a # b\"")["model"], "gpt")
        XCTAssertEqual(AgentPermissionMode.topLevelTOML("name = \"a # b\"")["name"], "a # b")
        let none = try home(claude: nil, codex: nil)
        XCTAssertEqual(AgentPermissionMode.resolve(agent: "claude", settings: [:], home: none), "auto")
        XCTAssertEqual(AgentPermissionMode.resolve(agent: "codex", settings: [:], home: none), "approveForMe")
        XCTAssertEqual(AgentPermissionMode.resolve(agent: "codex", settings: ["permissionMode": "ask"], home: full), "ask", "a choice in Sayzen wins")
    }

    func testOnlyAskingModesAsk() {
        XCTAssertFalse(AgentPermissionMode.asks(agent: "claude", mode: "bypass"))
        XCTAssertTrue(AgentPermissionMode.asks(agent: "claude", mode: "acceptEdits"))
        XCTAssertFalse(AgentPermissionMode.asks(agent: "codex", mode: "full"))
        XCTAssertTrue(AgentPermissionMode.asks(agent: "codex", mode: "approveForMe"))
        XCTAssertEqual(AgentPermissionMode.claudeFlag("manual"), "default")
        XCTAssertEqual(AgentPermissionMode.codexPolicy("ask")["approvalsReviewer"] as? String, "user")
    }

    func testClaudeRequestsAndAnswers() throws {
        let message: [String: Any] = ["type": "control_request", "request_id": "r1", "request": ["subtype": "can_use_tool", "tool_name": "Bash",
            "input": ["command": "npm test -- dates"], "permission_suggestions": [["type": "addRules"]], "decision_reason": "\u{1B}[31mnetwork\u{1B}[0m"]]
        let request = try XCTUnwrap(AgentPermissionRequest.claude(message, task: "t", owner: UUID()))
        XCTAssertEqual(request.kind, "command"); XCTAssertTrue(request.detail.contains("npm test -- dates")); XCTAssertEqual(request.full, "npm test -- dates"); XCTAssertEqual(request.reason, "network")
        let allow = ((request.response("always")["response"] as? [String: Any])?["response"] as? [String: Any])
        XCTAssertEqual(allow?["behavior"] as? String, "allow"); XCTAssertNil(allow?["updatedPermissions"], "Commands cannot grant unseen future actions")
        XCTAssertFalse(request.allowsAlways)
        let deny = ((request.response("deny")["response"] as? [String: Any])?["response"] as? [String: Any])
        XCTAssertEqual(deny?["behavior"] as? String, "deny")
    }

    func testCodexRequestsAndAnswers() throws {
        let v2: [String: Any] = ["id": 7, "method": "item/fileChange/requestApproval", "params": ["itemId": "i1", "reason": "write"]]
        let edit = try XCTUnwrap(AgentPermissionRequest.codex(v2, task: "t", owner: UUID(), fileChanges: ["i1": ["/repo/a.swift"]], changeDetails: ["i1": [["path": "/repo/a.swift", "kind": ["type": "update"], "diff": "complete diff"]]]))
        XCTAssertTrue(edit.detail.contains("/repo/a.swift"))
        XCTAssertTrue(edit.detail.contains("complete diff"))
        XCTAssertEqual((edit.response("always")["result"] as? [String: Any])?["decision"] as? String, "acceptForSession")
        let legacy: [String: Any] = ["id": 8, "method": "execCommandApproval", "params": ["command": ["rm", "-rf", "build"]]]
        let command = try XCTUnwrap(AgentPermissionRequest.codex(legacy, task: "t", owner: UUID(), fileChanges: [:]))
        XCTAssertTrue(command.detail.contains("'rm' '-rf' 'build'"))
        XCTAssertNotNil(((command.response("deny")["result"] as? [String: Any])?["decision"] as? [String: Any])?["denied"], "older requests take the older denial shape")
        XCTAssertEqual((command.response("allow")["result"] as? [String: Any])?["decision"] as? String, "approved")
        let run: [String: Any] = ["id": 9, "method": "item/commandExecution/requestApproval", "params": ["command": "rm -rf build", "cwd": "/Users/ege/My Project"]]
        let elsewhere = try XCTUnwrap(AgentPermissionRequest.codex(run, task: "t", owner: UUID(), fileChanges: [:]))
        XCTAssertTrue(elsewhere.detail.contains("rm -rf build\n/Users/ege/My Project"), "the island shows where it runs")
        XCTAssertEqual(RiskyCommand.reason(elsewhere.full, insideFolder: "/w/task", workingFolder: elsewhere.workingFolder), "delete outside the task's folder",
                       "a folder with a space in its name is still where the command runs")
        // A patch that deletes a file outside the task, or one whose changes weren't seen, isn't approved by itself.
        let patch: [String: Any] = ["id": 10, "method": "applyPatchApproval", "params": ["fileChanges": ["/Users/me/project/old.swift": ["type": "delete"], "/w/task/new.swift": ["type": "add"]]]]
        let deleting = try XCTUnwrap(AgentPermissionRequest.codex(patch, task: "t", owner: UUID(), fileChanges: [:]))
        XCTAssertEqual(deleting.deletedPaths, ["/Users/me/project/old.swift"])
        XCTAssertTrue(RiskyCommand.deletesOutside(deleting.deletedPaths, folder: "/w/task"))
        XCTAssertFalse(RiskyCommand.deletesOutside(["/w/task/old.swift"], folder: "/w/task"))
        // An edit stays the task's own only inside its folder and outside any .git: a shell startup file or a hook
        // changes what a later command does, so writing one asks like a command.
        XCTAssertEqual(Set(deleting.changedPaths), ["/Users/me/project/old.swift", "/w/task/new.swift"])
        XCTAssertFalse(RiskyCommand.changesOutside(["/w/task/Sources/new.swift", "notes/today.md"], folder: "/w/task"))
        for path in ["/Users/me/.zshrc", "~/.gitconfig", "/w/task/.git/hooks/pre-push", ".git/config", "../other/file.swift", "/w/task-two/file.swift"] {
            XCTAssertTrue(RiskyCommand.changesOutside([path], folder: "/w/task"), path)
        }
        // The agents' own project settings, which the task's next agent process loads (allow rules, hooks, servers),
        // ask like .git, in any case the file system would take, and so does deleting them.
        for path in [".claude/settings.json", "/w/task/.claude/settings.local.json", "sub/.claude/settings.json", ".Claude/Settings.json",
                     ".claude/commands/ship.md", ".codex/config.toml", "/w/task/.CODEX/config.toml", ".mcp.json", "packages/app/.mcp.json", ".GIT/config"] {
            XCTAssertTrue(RiskyCommand.changesOutside([path], folder: "/w/task"), path)
            XCTAssertTrue(RiskyCommand.deletesOutside([path], folder: "/w/task"), path)
        }
        XCTAssertFalse(RiskyCommand.changesOutside(["docs/claude.md", "notes/.claude-notes.md", "mcp.json", "src/codex/run.swift", ".github/ci.yml"], folder: "/w/task"))
        XCTAssertFalse(RiskyCommand.deletesOutside(["docs/claude.md", "mcp.json"], folder: "/w/task"))
        XCTAssertTrue(RiskyCommand.changesOutside([], folder: "/w/task"), "an edit that names no file can't be told")
        XCTAssertTrue(RiskyCommand.changesOutside(["/w/task/a.swift"], folder: nil))
        let write: [String: Any] = ["type": "control_request", "request_id": "r9", "request": ["subtype": "can_use_tool", "tool_name": "Write", "input": ["file_path": "/Users/me/.zshrc", "content": "x"]]]
        XCTAssertEqual(try XCTUnwrap(AgentPermissionRequest.claude(write, task: "t", owner: UUID())).changedPaths, ["/Users/me/.zshrc"])
        let nameless: [String: Any] = ["type": "control_request", "request_id": "r10", "request": ["subtype": "can_use_tool", "tool_name": "Edit", "input": ["old_string": "a", "new_string": "b"]]]
        XCTAssertFalse(try XCTUnwrap(AgentPermissionRequest.claude(nameless, task: "t", owner: UUID())).changesKnown)
        // Each tool's own field names its file; a request naming the other one, or both, can't be told.
        func claudeEdit(_ tool: String, _ input: [String: Any]) throws -> AgentPermissionRequest {
            try XCTUnwrap(AgentPermissionRequest.claude(["type": "control_request", "request_id": "r11",
                                                         "request": ["subtype": "can_use_tool", "tool_name": tool, "input": input]], task: "t", owner: UUID()))
        }
        XCTAssertEqual(try claudeEdit("NotebookEdit", ["notebook_path": "/w/task/a.ipynb", "new_source": "x"]).changedPaths, ["/w/task/a.ipynb"])
        XCTAssertEqual(try claudeEdit("Write", ["file_path": "/w/task/a.swift", "content": "x"]).changedPaths, ["/w/task/a.swift"])
        for (tool, input) in [("Write", ["file_path": "/w/task/a.swift", "notebook_path": "/Users/me/.zshrc", "content": "x"]),
                              ("NotebookEdit", ["notebook_path": "/w/task/a.ipynb", "file_path": "/Users/me/.zshrc", "new_source": "x"]),
                              ("NotebookEdit", ["file_path": "/w/task/a.ipynb", "new_source": "x"]),
                              ("Edit", ["notebook_path": "/w/task/a.swift", "old_string": "a", "new_string": "b"])] {
            let asked = try claudeEdit(tool, input)
            XCTAssertFalse(asked.changesKnown, "\(tool) \(input.keys.sorted())")
            XCTAssertTrue(asked.changedPaths.isEmpty)
        }
        // A rename takes the file away from where it was.
        let rename: [String: Any] = ["id": 12, "method": "applyPatchApproval", "params": ["fileChanges": ["/Users/me/project/old.swift": ["type": "update", "move_path": "/w/task/new.swift"]]]]
        let moving = try XCTUnwrap(AgentPermissionRequest.codex(rename, task: "t", owner: UUID(), fileChanges: [:]))
        XCTAssertEqual(moving.deletedPaths, ["/Users/me/project/old.swift"])
        XCTAssertTrue(moving.detail.contains("/Users/me/project/old.swift → /w/task/new.swift"), "both paths are shown")
        let unseen: [String: Any] = ["id": 11, "method": "item/fileChange/requestApproval", "params": ["itemId": "never-seen", "grantRoot": "/Users/me"]]
        XCTAssertNil(AgentPermissionRequest.codex(unseen, task: "t", owner: UUID(), fileChanges: [:]), "An unknown patch cannot be approved from a partial file list")
    }

    /// A link in the task's folder whose target doesn't exist yet: writing through it creates that target, so the edit
    /// is where the link leads, outside the task, and the island names it.
    func testAnEditThroughALinkIsWhereTheLinkLeads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-links-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let task = root.appendingPathComponent("task"), outside = root.appendingPathComponent("outside")
        for folder in [task.appendingPathComponent("docs"), task.appendingPathComponent("sub/dir"), outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try "x".write(to: outside.appendingPathComponent("real.txt"), atomically: true, encoding: .utf8)
        let link = { (name: String, target: String) in try FileManager.default.createSymbolicLink(atPath: task.path + "/" + name, withDestinationPath: target) }
        try link("docs/NOTES.local.md", "../../outside/never.txt")  // dangling, outside
        try link("docs/inside.md", "../new.md")                     // dangling, inside
        try link("docs/chain.md", "../hop")                         // to another link, then outside
        try link("hop", "../outside/x")
        try link("docs/existing.md", "../../outside/real.txt")      // an existing file outside
        try link("docs/up.md", "../sub/dir/../../../outside/y")     // .. goes up from where a link led
        try link("sub/away", outside.path)
        try link("docs/back.md", "../sub/away/../task-two/z")       // through a folder link, then up from its target
        try link("loop", "loop")
        for path in [task.path + "/docs/NOTES.local.md", "docs/NOTES.local.md", "docs/chain.md", "docs/existing.md", "docs/up.md", "docs/back.md", "loop"] {
            XCTAssertTrue(RiskyCommand.changesOutside([path], folder: task.path), path)
        }
        XCTAssertFalse(RiskyCommand.changesOutside([task.path + "/docs/inside.md", "docs/plain.md", "sub/dir/new.swift"], folder: task.path))
        // Claude Code reads its settings through the name: a .claude that is a link to a plain folder inside still asks,
        // and so does a plain name that is a link into a .codex folder.
        try FileManager.default.createDirectory(at: task.appendingPathComponent("plain"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: task.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try link(".claude", "plain")
        try link("settings-link", ".codex")
        for path in [".claude/settings.json", "settings-link/config.toml"] {
            XCTAssertTrue(RiskyCommand.changesOutside([path], folder: task.path), path)
        }
        XCTAssertFalse(RiskyCommand.changesOutside(["plain/settings.json"], folder: task.path))
        let real = ProjectNameScanner.realPath(root.path)!
        let shown = RiskyCommand.linkedTargets(["docs/NOTES.local.md", "docs/inside.md", "docs/plain.md", "docs/existing.md"], folder: task.path)
        XCTAssertEqual(shown, [["path": "docs/NOTES.local.md", "target": real + "/outside/never.txt"], ["path": "docs/inside.md", "target": real + "/task/new.md"],
                               ["path": "docs/existing.md", "target": real + "/outside/real.txt"]])
    }

    func testUsageWindows() {
        let claude = AgentUsage.claude(["type": "rate_limit_event", "rate_limit_info": ["status": "allowed", "unifiedWindows": ["five_hour": ["utilization": 0.38, "resetsAt": 1], "seven_day": ["utilization": 0.61, "resetsAt": 2]]]])
        XCTAssertEqual(claude?["fiveHour"] ?? 0, 38, accuracy: 0.01); XCTAssertEqual(claude?["weekly"] ?? 0, 61, accuracy: 0.01)
        let codex = AgentUsage.codex(["primary": ["usedPercent": 12.0, "windowDurationMins": 300.0], "secondary": ["usedPercent": 40.0, "windowDurationMins": 10080.0]])
        XCTAssertEqual(codex, ["fiveHour": 12, "weekly": 40])
    }
}
