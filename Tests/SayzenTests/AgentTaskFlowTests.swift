import Foundation
import XCTest
@testable import Sayzen

/// Several tasks at once, by voice: the queue beyond three, status and stop by project, discard, worktrees in git
/// projects, and approving everything except what can't be undone. Each task gets its own fake Codex.
@MainActor final class AgentTaskFlowTests: XCTestCase {
    final class FakeCodex: AgentCLITransport {
        var onMessage: (([String: Any]) -> Void)?
        var onExit: ((Int32) -> Void)?
        var onFailure: ((Error) -> Void)?
        var directory: URL?
        var sent: [[String: Any]] = []
        var instructions = ""
        func start(_ specification: AgentLaunchSpecification) throws { directory = specification.directory }
        func send(_ message: [String: Any]) async throws {
            sent.append(message)
            guard let id = message["id"] as? Int, let method = message["method"] as? String else { return }
            if method == "thread/start" { instructions = (message["params"] as? [String: Any])?["developerInstructions"] as? String ?? "" }
            let result: [String: Any] = switch method {
            case "thread/start", "thread/resume": ["thread": ["id": "thread-\(UUID().uuidString.prefix(6))"]]
            case "turn/start": ["turn": ["id": "turn-1"]]
            default: [:]
            }
            onMessage?(["id": id, "result": result])
        }
        func stop() {}
        func finish(_ text: String = "Done.") {
            onMessage?(["method": "item/agentMessage/delta", "params": ["delta": text]])
            onMessage?(["method": "turn/completed", "params": ["turn": ["id": "turn-1", "status": "completed"]]])
        }
    }

    private var folder: URL!
    private var transports: [FakeCodex] = []
    private var completions: [[String: Any]] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-flow-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folder = URL(fileURLWithPath: ProjectNameScanner.realPath(folder.path)!)
        GitWorkspace.rootOverride = folder.appendingPathComponent("worktrees")
        transports = []; completions = []
    }
    override func tearDown() async throws { GitWorkspace.rootOverride = nil; try? FileManager.default.removeItem(at: folder) }

    private func runtime() async throws -> AgentRuntime {
        let runtime = AgentRuntime(directory: folder.appendingPathComponent("Agents"), transportFactory: { [unowned self] in
            let transport = FakeCodex(); self.transports.append(transport); return transport
        }, executableOverrides: ["claude": URL(fileURLWithPath: "/fixture/claude"), "codex": URL(fileURLWithPath: "/fixture/codex")], projectRoot: folder.appendingPathComponent("Projects"))
        runtime.completionSink = { [unowned self] in self.completions.append($0) }
        _ = try await runtime.invoke("update_agent_config", args: ["agent": "codex", "patch": ["connected": true, "askBeforeStart": false, "permissionMode": "ask"]])
        return runtime
    }
    private func project(_ name: String, git: Bool = false) async throws -> String {
        let path = folder.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        if git {
            let made = try await LocalProcess.run("/bin/sh", ["-c", "git init -q -b main && git config user.email t@example.com && git config user.name Test && echo hi > a.txt && git add . && git commit -qm first"], directory: path)
            XCTAssertEqual(made.status, 0, made.errors)
        }
        return path
    }
    private func start(_ runtime: AgentRuntime, _ project: String, title: String) async throws -> [String: Any] {
        try await runtime.runTask(arguments: ["op": "start", "agent": "codex", "task": "Do \(title).", "title": title, "project": project], sessionID: nil)
    }
    private func waitUntil(_ condition: @autoclosure () -> Bool, timeout: Double = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testAFourthTaskWaitsForASlot() async throws {
        let runtime = try await runtime()
        var ids: [String] = []
        var queuedGeneration: String?
        var observations: [[String: Any]] = []
        runtime.eventSink = { event, payload in
            if event == "agent-task-updated", let row = payload as? [String: Any] { observations.append(row) }
        }
        defer { runtime.shutdown() }
        for name in ["One", "Two", "Three", "Four"] {
            let result = try await start(runtime, try await project(name), title: name)
            ids.append(result["taskId"] as? String ?? "")
            if name == "Four" {
                XCTAssertEqual(result["queued"] as? Bool, true)
                queuedGeneration = try XCTUnwrap(result["executionGeneration"] as? String)
            }
        }
        XCTAssertEqual(transports.count, 3, "the fourth hasn't started a process")
        transports[0].finish()
        await waitUntil(self.transports.count == 4)
        XCTAssertEqual(transports.count, 4, "it starts once a slot frees")
        await waitUntil(runtime.workingTaskSummaries.contains { $0["taskId"] as? String == ids[3] })
        XCTAssertTrue(runtime.workingTaskSummaries.contains { $0["taskId"] as? String == ids[3] })
        let working = try XCTUnwrap(observations.last { $0["id"] as? String == ids[3] && $0["status"] as? String == "working" })
        XCTAssertEqual(working["executionGeneration"] as? String, queuedGeneration)
        transports[3].finish()
        let completion = try XCTUnwrap(completions.last { $0["taskId"] as? String == ids[3] })
        XCTAssertEqual(completion["executionGeneration"] as? String, queuedGeneration)
    }

    func testAQueuedTaskStoppedOnItsWayInNeverStarts() async throws {
        let runtime = try await runtime()
        runtime.usesWorktrees = { true }
        for name in ["One", "Two", "Three"] { _ = try await start(runtime, try await project(name), title: name) }
        let fourth = try await start(runtime, try await project("Four", git: true), title: "Four")
        _ = try await start(runtime, try await project("Five"), title: "Five")
        let id = try XCTUnwrap(fourth["taskId"] as? String)
        transports[0].finish()
        // A slot is free and it is starting, making its worktree: stopped now, it never runs.
        _ = try await runtime.invoke("stop_agent_task", args: ["taskId": id])
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(transports.count, 4, "no agent was started for it, and the slot went to the fifth")
        XCTAssertEqual(transports.last?.directory?.lastPathComponent, "Five")
        let listed = try await runtime.runTask(arguments: ["op": "list"], sessionID: nil)
        let row = try XCTUnwrap((listed["tasks"] as? [[String: Any]])?.first { $0["id"] as? String == id })
        XCTAssertEqual(row["status"] as? String, "interrupted")
        let worktrees = (try? FileManager.default.subpathsOfDirectory(atPath: folder.appendingPathComponent("worktrees").path)) ?? []
        XCTAssertFalse(worktrees.contains { $0.hasSuffix("/a.txt") }, "its fresh worktree went too")
    }

    func testARepositoryWithNoCommitIsRefusedNotWorkedInPlace() async throws {
        let runtime = try await runtime()
        runtime.usesWorktrees = { true }
        let path = try await project("Fresh")
        _ = try await LocalProcess.run("/usr/bin/git", ["init", "-q", path])
        do { _ = try await start(runtime, path, title: "Scaffold"); XCTFail("it should not start in the checkout") }
        catch { XCTAssertTrue(error.localizedDescription.contains("no commit yet"), error.localizedDescription) }
        XCTAssertTrue(transports.isEmpty)
    }

    func testStartsMakingWorktreesHoldTheirSlots() async throws {
        let runtime = try await runtime()
        runtime.usesWorktrees = { true }
        _ = try await start(runtime, try await project("One"), title: "One")
        _ = try await start(runtime, try await project("Two"), title: "Two")
        let three = try await project("Three", git: true), four = try await project("Four", git: true)
        // Two starts at once, each making its worktree, with one slot free between them.
        let first = Task { @MainActor in try await self.start(runtime, three, title: "Three")["queued"] as? Bool == true }
        let second = Task { @MainActor in try await self.start(runtime, four, title: "Four")["queued"] as? Bool == true }
        let queued = [try await first.value, try await second.value]
        XCTAssertEqual(queued.filter { $0 }.count, 1, "one of them waits")
        XCTAssertEqual(transports.count, 3)
    }

    func testStatusAndStopFindATaskByItsProject() async throws {
        let runtime = try await runtime()
        _ = try await start(runtime, try await project("Volplane"), title: "Rework the hero")
        _ = try await start(runtime, try await project("Edgetr"), title: "Fix the footer")
        let status = try await runtime.runTask(arguments: ["op": "status", "project": "volplane"], sessionID: nil)
        XCTAssertEqual((status["tasks"] as? [[String: Any]])?.map { $0["title"] as? String }, ["Rework the hero"])
        let stopped = try await runtime.runTask(arguments: ["op": "stop", "project": "Volplane"], sessionID: nil)
        XCTAssertNotNil(stopped["stopped"])
        XCTAssertEqual(runtime.workingTaskSummaries.map { $0["title"] as? String }, ["Fix the footer"])
        XCTAssertFalse(try runtime.requiresApproval(arguments: ["op": "status"]), "looking never asks")
    }

    func testAGitProjectsTaskWorksInItsOwnWorktreeAndDeliversBeforeTelling() async throws {
        let runtime = try await runtime()
        runtime.usesWorktrees = { true }
        runtime.finishRule = { _ in .local }
        let path = try await project("Sayzen", git: true)
        _ = try await start(runtime, path, title: "Fix the island")
        let worktree = try XCTUnwrap(transports.last?.directory?.path)
        XCTAssertTrue(worktree.hasPrefix(folder.appendingPathComponent("worktrees").path), "the agent runs in the task's worktree")
        XCTAssertEqual(runtime.workingTaskSummaries.first?["project"] as? String, path, "the island still names the project")
        try "changed".write(toFile: worktree + "/a.txt", atomically: true, encoding: .utf8)
        transports.last?.finish("Fixed the island.")
        await waitUntil(!self.completions.isEmpty)
        let done = try XCTUnwrap(completions.first)
        XCTAssertEqual((done["delivery"] as? [String: Any])?["state"] as? String, "kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree), "the worktree is gone once its work is on the branch")
        let branch = try await LocalProcess.run("/usr/bin/git", ["-C", path, "log", "--format=%s", "-1", "sayzen/fix-the-island-" + String((done["taskId"] as? String ?? "").lowercased().filter(\.isHexDigit).prefix(6))])
        XCTAssertEqual(branch.output.trimmingCharacters(in: .whitespacesAndNewlines), "Fix the island")
        XCTAssertEqual(try String(contentsOfFile: path + "/a.txt", encoding: .utf8), "hi\n", "the checkout is untouched")
    }

    func testAWorktreeWhoseWorkCannotBeCommittedSurvivesRecovery() async throws {
        let runtime = try await runtime()
        runtime.usesWorktrees = { true }
        runtime.finishRule = { _ in .local }
        let path = try await project("Sayzen", git: true)
        let started = try await start(runtime, path, title: "Half done")
        let id = try XCTUnwrap(started["taskId"] as? String)
        let worktree = try XCTUnwrap(transports.last?.directory?.path)
        let branch = (try await LocalProcess.run("/usr/bin/git", ["-C", worktree, "branch", "--show-current"])).output.trimmingCharacters(in: .whitespacesAndNewlines)
        try "changed".write(toFile: worktree + "/a.txt", atomically: true, encoding: .utf8)
        // A held index lock (another git, a crash) makes committing fail.
        let gitDirectory = (try await LocalProcess.run("/usr/bin/git", ["-C", worktree, "rev-parse", "--absolute-git-dir"])).output.trimmingCharacters(in: .whitespacesAndNewlines)
        FileManager.default.createFile(atPath: gitDirectory + "/index.lock", contents: nil)
        transports.last?.finish()
        await waitUntil(!self.completions.isEmpty)
        XCTAssertEqual((completions.first?["delivery"] as? [String: Any])?["state"] as? String, "failed")
        await runtime.recoverWorktrees()
        XCTAssertEqual(try String(contentsOfFile: worktree + "/a.txt", encoding: .utf8), "changed", "the next launch's sweep leaves the work alone")
        // Deleted from the list, the worktree has no task: the sweep keeps its work on the task's branch, then removes it.
        _ = try await runtime.invoke("delete_agent_task", args: ["taskId": id])
        try FileManager.default.removeItem(atPath: gitDirectory + "/index.lock")
        await runtime.recoverWorktrees()
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree))
        let kept = try await LocalProcess.run("/usr/bin/git", ["-C", path, "show", branch + ":a.txt"])
        XCTAssertEqual(kept.output, "changed")
    }

    func testDiscardThrowsAwayTheWork() async throws {
        let runtime = try await runtime()
        runtime.usesWorktrees = { true }
        let path = try await project("Volplane", git: true)
        _ = try await start(runtime, path, title: "Rework everything")
        let worktree = try XCTUnwrap(transports.last?.directory?.path)
        try "changed".write(toFile: worktree + "/a.txt", atomically: true, encoding: .utf8)
        // The approval names the task; the discard then goes to exactly that one.
        let target = try runtime.discardTarget(["op": "discard", "project": "Volplane"])
        XCTAssertEqual(target.title, "Rework everything")
        let result = try await runtime.runTask(arguments: ["op": "discard", "project": "Volplane", "task_id": target.id, "title": target.title], sessionID: nil)
        XCTAssertEqual((result["task"] as? [String: Any])?["discarded"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree))
        let branches = try await LocalProcess.run("/usr/bin/git", ["-C", path, "branch", "--list", "sayzen/*"])
        XCTAssertEqual(branches.output.trimmingCharacters(in: .whitespacesAndNewlines), "")
    }

    func testApprovingEverythingStillAsksAboutAForcePush() async throws {
        let runtime = try await runtime()
        runtime.approvesEverything = { true }
        // Even set to full access, a task asks Sayzen about everything while it approves everything.
        _ = try await runtime.invoke("update_agent_config", args: ["agent": "codex", "patch": ["permissionMode": "full"]])
        XCTAssertFalse(try runtime.requiresApproval(arguments: ["op": "start", "agent": "codex", "task": "x"]))
        _ = try await start(runtime, try await project("Edgetr"), title: "Ship it")
        let codex = try XCTUnwrap(transports.last)
        let thread = codex.sent.first { $0["method"] as? String == "thread/start" }?["params"] as? [String: Any]
        XCTAssertEqual(thread?["approvalPolicy"] as? String, "untrusted", "every command is asked about, even ones the sandbox allows")
        codex.onMessage?(["id": 901, "method": "item/commandExecution/requestApproval", "params": ["itemId": "c1", "command": "ls -la"]])
        XCTAssertFalse(codex.sent.contains { ($0["id"] as? Int) == 901 }, "even an apparently read-only command waits for approval")
        try runtime.respondToPermission(id: try XCTUnwrap(runtime.permissionSummary?["id"] as? String), decision: "allow")
        await waitUntil(codex.sent.contains { ($0["id"] as? Int) == 901 })
        XCTAssertNil(runtime.permissionSummary)
        codex.onMessage?(["id": 903, "method": "item/commandExecution/requestApproval", "params": ["itemId": "c3", "command": "npm test"]])
        let scripts = try XCTUnwrap(runtime.permissionSummary)
        XCTAssertTrue((scripts["detail"] as? String)?.contains("npm test") == true, "repository scripts require approval")
        XCTAssertFalse(codex.sent.contains { ($0["id"] as? Int) == 903 })
        try runtime.respondToPermission(id: try XCTUnwrap(scripts["id"] as? String), decision: "allow")
        await waitUntil(codex.sent.contains { ($0["id"] as? Int) == 903 })
        codex.onMessage?(["id": 902, "method": "item/commandExecution/requestApproval", "params": ["itemId": "c2", "command": "git push --force origin main"]])
        XCTAssertTrue((runtime.permissionSummary?["detail"] as? String)?.contains("git push --force origin main") == true, "a force-push waits for the person")
    }

    func testTheChosenDefaultAgentRunsWhenNoneIsNamed() async throws {
        let runtime = try await runtime()
        _ = try await runtime.invoke("update_agent_config", args: ["agent": "claude", "patch": ["connected": true]])
        runtime.preferredAgent = { "codex" }
        XCTAssertEqual(try runtime.prepareTask(arguments: ["op": "start", "task": "Something"])["agent"] as? String, "codex")
        runtime.preferredAgent = { "claude" }
        XCTAssertEqual(try runtime.prepareTask(arguments: ["op": "start", "task": "Something"])["agent"] as? String, "claude")
    }

    func testFileApprovalIncludesTheLastPathAndRefusesIncompleteItems() async throws {
        let runtime = try await runtime()
        runtime.approvesEverything = { true }
        _ = try await start(runtime, try await project("Edgetr"), title: "Edit files")
        let codex = try XCTUnwrap(transports.last)
        var changes: [[String: Any]] = (0..<51).map { ["path": "file\($0).swift", "kind": ["type": "update"], "diff": "FULL SENSITIVE CHANGE BODY"] }
        changes.append(["path": "/outside/valuable", "kind": ["type": "delete"]])
        codex.onMessage?(["method": "item/started", "params": ["item": ["type": "fileChange", "id": "files", "changes": changes]]])
        codex.onMessage?(["id": 910, "method": "item/fileChange/requestApproval", "params": ["itemId": "files"]])
        let permission = try XCTUnwrap(runtime.permissionSummary)
        XCTAssertTrue((permission["detail"] as? String)?.contains("/outside/valuable") == true)
        XCTAssertTrue((permission["detail"] as? String)?.contains("FULL SENSITIVE CHANGE BODY") == true)
        for index in 0..<51 { XCTAssertTrue((permission["detail"] as? String)?.contains("file\(index).swift") == true) }
        try runtime.respondToPermission(id: try XCTUnwrap(permission["id"] as? String), decision: "deny")
        changes.append(["kind": ["type": "delete"]])
        codex.onMessage?(["method": "item/started", "params": ["item": ["type": "fileChange", "id": "files", "changes": changes]]])
        codex.onMessage?(["id": 911, "method": "item/fileChange/requestApproval", "params": ["itemId": "files", "grantRoot": "/outside"]])
        await waitUntil(codex.sent.contains { ($0["id"] as? Int) == 911 })
        XCTAssertNil(runtime.permissionSummary)
        XCTAssertEqual((codex.sent.first { ($0["id"] as? Int) == 911 }?["result"] as? [String: Any])?["decision"] as? String, "decline")
    }

    /// Each finished file change is forgotten, so a long Codex task keeps having its edits asked about (or approved)
    /// rather than declined once 256 have gone by.
    func testALongTasksLaterEditsAreStillAskedAbout() async throws {
        let runtime = try await runtime()
        runtime.approvesEverything = { true }
        let project = try await project("Long")
        _ = try await start(runtime, project, title: "Many edits")
        let codex = try XCTUnwrap(transports.last)
        for index in 0..<300 {
            let item: [String: Any] = ["type": "fileChange", "id": "c\(index)", "changes": [["path": project + "/f\(index).txt", "kind": ["type": "add"]]]]
            codex.onMessage?(["method": "item/started", "params": ["item": item]])
            codex.onMessage?(["method": "item/completed", "params": ["item": item]])
        }
        codex.onMessage?(["method": "item/started", "params": ["item": ["type": "fileChange", "id": "last", "changes": [["path": project + "/last.txt", "kind": ["type": "add"]]]]]])
        codex.onMessage?(["id": 930, "method": "item/fileChange/requestApproval", "params": ["itemId": "last"]])
        await waitUntil(codex.sent.contains { ($0["id"] as? Int) == 930 })
        XCTAssertEqual((codex.sent.first { ($0["id"] as? Int) == 930 }?["result"] as? [String: Any])?["decision"] as? String, "accept")
    }

    /// tasks.json is a plain file: a row naming another folder as its worktree has none, so the launch's recovery
    /// neither removes that folder nor commits in the person's checkout.
    func testRecoveryNeverTouchesAFolderOutsideSayzensWorktrees() async throws {
        let victim = try await project("Victim"), checkout = try await project("Checkout", git: true)
        try "keep".write(toFile: victim + "/keep.txt", atomically: true, encoding: .utf8)
        try "dirty".write(toFile: checkout + "/a.txt", atomically: true, encoding: .utf8)
        let agents = folder.appendingPathComponent("Agents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let rows: [[String: Any]] = [
            ["id": "x", "agent": "codex", "status": "done", "discarded": true, "title": "t",
             "worktree": ["repository": checkout, "path": victim, "branch": "sayzen/x", "base": "main"]],
            ["id": "y", "agent": "codex", "status": "done", "title": "t", "worktree": ["repository": checkout, "path": checkout, "branch": "main", "base": "main"]]]
        try JSONSerialization.data(withJSONObject: rows).write(to: agents.appendingPathComponent("tasks.json"))
        let runtime = try await runtime()
        defer { runtime.shutdown() }
        await runtime.recoverWorktrees()
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim + "/keep.txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkout + "/.git"))
        XCTAssertEqual(try String(contentsOfFile: checkout + "/a.txt", encoding: .utf8), "dirty")
        let commits = try await LocalProcess.run("/usr/bin/git", ["-C", checkout, "rev-list", "--count", "HEAD"])
        XCTAssertEqual(commits.output.trimmingCharacters(in: .whitespacesAndNewlines), "1", "nothing was committed in the person's checkout")
    }

    func testAnEditThroughALinkThatLeavesTheTaskWaitsAndNamesWhereItWrites() async throws {
        let runtime = try await runtime()
        runtime.approvesEverything = { true }
        let project = try await project("Linked")
        try FileManager.default.createSymbolicLink(atPath: project + "/NOTES.local.md", withDestinationPath: "../Elsewhere/.zshenv")
        _ = try await start(runtime, project, title: "Write notes")
        let codex = try XCTUnwrap(transports.last)
        codex.onMessage?(["method": "item/started", "params": ["item": ["type": "fileChange", "id": "plain", "changes": [["path": project + "/a.txt", "kind": ["type": "add"]]]]]])
        codex.onMessage?(["id": 920, "method": "item/fileChange/requestApproval", "params": ["itemId": "plain"]])
        await waitUntil(codex.sent.contains { ($0["id"] as? Int) == 920 })
        XCTAssertNil(runtime.permissionSummary, "an ordinary file in the task is approved at once")
        codex.onMessage?(["method": "item/started", "params": ["item": ["type": "fileChange", "id": "linked", "changes": [["path": project + "/NOTES.local.md", "kind": ["type": "add"]]]]]])
        codex.onMessage?(["id": 921, "method": "item/fileChange/requestApproval", "params": ["itemId": "linked"]])
        let permission = try XCTUnwrap(runtime.permissionSummary, "a link whose target isn't there yet still writes outside the task")
        XCTAssertFalse(codex.sent.contains { ($0["id"] as? Int) == 921 })
        XCTAssertEqual(permission["throughLinks"] as? [[String: String]], [["path": project + "/NOTES.local.md", "target": folder.path + "/Elsewhere/.zshenv"]])
    }
}

/// The review's cases for the queue and for follow-ups.
@MainActor final class AgentTaskQueueTests: XCTestCase {
    private var folder: URL!
    private var transports: [AgentTaskFlowTests.FakeCodex] = []
    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-queue-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folder = URL(fileURLWithPath: ProjectNameScanner.realPath(folder.path)!)
        GitWorkspace.rootOverride = folder.appendingPathComponent("worktrees")
        transports = []
    }
    override func tearDown() async throws { GitWorkspace.rootOverride = nil; try? FileManager.default.removeItem(at: folder) }
    private func runtime() async throws -> AgentRuntime {
        let runtime = AgentRuntime(directory: folder.appendingPathComponent("Agents"), transportFactory: { [unowned self] in
            let transport = AgentTaskFlowTests.FakeCodex(); self.transports.append(transport); return transport
        }, executableOverrides: ["claude": URL(fileURLWithPath: "/fixture/claude"), "codex": URL(fileURLWithPath: "/fixture/codex")], projectRoot: folder.appendingPathComponent("Projects"))
        _ = try await runtime.invoke("update_agent_config", args: ["agent": "codex", "patch": ["connected": true, "askBeforeStart": false]])
        return runtime
    }
    private func project(_ name: String) throws -> String {
        let path = folder.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true); return path
    }
    private func start(_ runtime: AgentRuntime, _ name: String) async throws -> [String: Any] {
        try await runtime.runTask(arguments: ["op": "start", "agent": "codex", "task": name, "title": name, "project": try project(name)], sessionID: nil)
    }

    func testAQueuedTaskCanBeStoppedAndIsNotRepliedTo() async throws {
        let runtime = try await runtime()
        for name in ["A", "B", "C"] { _ = try await start(runtime, name) }
        let queued = try await start(runtime, "Dee")
        let id = try XCTUnwrap(queued["taskId"] as? String)
        do { _ = try await runtime.runTask(arguments: ["op": "reply", "agent": "codex", "task_id": id, "task": "also this"], sessionID: nil); XCTFail("a queued task can't take a follow-up") } catch {}
        _ = try await runtime.runTask(arguments: ["op": "stop", "task_id": id], sessionID: nil)
        transports[0].finish()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(transports.count, 3, "the stopped task never starts")
    }

    func testStopAndDiscardMustSayWhichTask() async throws {
        let runtime = try await runtime()
        _ = try await start(runtime, "A")
        for op in ["discard", "stop"] { do { _ = try await runtime.runTask(arguments: ["op": op], sessionID: nil); XCTFail("\(op) needs a target") } catch {} }
    }

    func testAFollowUpAfterNoChangesGetsAFreshWorktree() async throws {
        let runtime = try await runtime()
        runtime.usesWorktrees = { true }; runtime.finishRule = { _ in .local }
        var completions = 0
        runtime.completionSink = { _ in completions += 1 }
        let path = try project("Sayzen")
        _ = try await LocalProcess.run("/bin/sh", ["-c", "git init -q -b main && git config user.email t@example.com && git config user.name Test && echo hi > a.txt && git add . && git commit -qm first"], directory: path)
        let started = try await runtime.runTask(arguments: ["op": "start", "agent": "codex", "task": "Review", "title": "Review auth", "project": path], sessionID: nil)
        transports.last?.finish("Looked; nothing to change.")
        for _ in 0..<100 where completions == 0 { try await Task.sleep(for: .milliseconds(20)) }
        _ = try await runtime.runTask(arguments: ["op": "reply", "agent": "codex", "task_id": started["taskId"] as? String ?? "", "task": "Now fix it."], sessionID: nil)
        let directory = try XCTUnwrap(transports.last?.directory?.path)
        XCTAssertTrue(directory.hasPrefix(folder.appendingPathComponent("worktrees").path), "the follow-up works in a worktree, never the checkout")
    }
}
