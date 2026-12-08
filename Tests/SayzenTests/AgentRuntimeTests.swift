import Foundation
import XCTest
@testable import Sayzen

@MainActor
private final class FixtureAgentTransport: AgentCLITransport {
    var onMessage: (([String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onFailure: ((Error) -> Void)?
    var specifications: [AgentLaunchSpecification] = []
    var sent: [[String: Any]] = []
    var stopped = false, holdInitialize = false, holdTurn = false
    var holdClaudeInput = false
    var pendingInput: CheckedContinuation<Void, Error>?
    var heldTurnID: Int?
    var onSend: (([String: Any]) -> Void)?
    func start(_ specification: AgentLaunchSpecification) throws {
        specifications.append(specification)
        if specification.arguments == ["auth", "status", "--json"] { onMessage?(["loggedIn": true, "email": "fixture@example.invalid", "subscriptionType": "fixture"]) }
    }
    func send(_ message: [String: Any]) async throws {
        sent.append(message); onSend?(message)
        if holdClaudeInput, message["type"] as? String == "user" {
            try await withCheckedThrowingContinuation { pendingInput = $0 }
        }
        guard let id = message["id"] as? Int, let method = message["method"] as? String else { return }
        if method == "initialize", holdInitialize { return }
        if method == "turn/start", holdTurn { heldTurnID = id; return }
        let result: [String: Any]
        switch method {
        case "account/read": result = ["account": ["type": "chatgpt", "email": "fixture@example.invalid", "planType": "fixture"]]
        case "model/list": result = ["data": [["id": "fixture-codex", "model": "fixture-codex", "displayName": "Fixture", "supportedReasoningEfforts": [["reasoningEffort": "high"]]]]]
        case "thread/start", "thread/resume": result = ["thread": ["id": "fixture-thread"]]
        case "turn/start": result = ["turn": ["id": "fixture-turn"]]
        case "turn/steer": result = ["turnId": "fixture-turn"]
        default: result = [:]
        }
        onMessage?(["id": id, "result": result])
    }
    func stop() { stopped = true; pendingInput?.resume(throwing: CancellationError()); pendingInput = nil }
    func deliver(_ value: [String: Any]) { onMessage?(value) }
    func count(_ method: String) -> Int { sent.filter { $0["method"] as? String == method }.count }
}

/// Answers nothing by itself: the test decides what arrives.
@MainActor
private final class ScriptedChannelTransport: AgentCLITransport {
    var onMessage: (([String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onFailure: ((Error) -> Void)?
    var onSend: (([String: Any]) -> Void)?
    func start(_ specification: AgentLaunchSpecification) throws {}
    func send(_ message: [String: Any]) async throws { onSend?(message) }
    func stop() {}
    func deliver(_ value: [String: Any]) { onMessage?(value) }
}

@MainActor
final class AgentRuntimeTests: XCTestCase {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-agent-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    private func runtime(_ fixture: FixtureAgentTransport, directory: URL) -> AgentRuntime {
        AgentRuntime(directory: directory, transportFactory: { fixture }, executableOverrides: ["claude": URL(fileURLWithPath: "/fixture/claude"), "codex": URL(fileURLWithPath: "/fixture/codex")], projectRoot: directory.appendingPathComponent("Projects"))
    }
    private func configure(_ runtime: AgentRuntime, agent: String = "codex", patch: [String: Any] = [:]) async throws {
        var value: [String: Any] = ["connected": true]; value.merge(patch) { _, new in new }
        _ = try await runtime.invoke("update_agent_config", args: ["agent": agent, "patch": value])
    }
    private func rows(_ runtime: AgentRuntime, _ command: String = "get_agents") async throws -> [[String: Any]] {
        let value = try await runtime.invoke(command)
        return try XCTUnwrap(value as? [[String: Any]])
    }
    private func start(_ runtime: AgentRuntime, agent: String = "codex") async throws -> [String: Any] {
        try await runtime.runTask(arguments: ["op": "start", "agent": agent, "task": "Fixture"], sessionID: nil)
    }
    private func expect(_ code: String, _ work: () async throws -> Any) async {
        do { _ = try await work(); XCTFail("Expected \(code)") } catch { XCTAssertEqual((error as? AgentRuntimeError)?.code, code) }
    }

    // MARK: Settings and status

    func testDisconnectKeepsOtherSettingsAcrossRelaunchWithoutRunningAnyCLI() async throws {
        let folder = try temporary(), fixture = FixtureAgentTransport()
        let model = AgentRuntime(directory: folder, transportFactory: { fixture }, executableOverrides: [:])
        try await configure(model, patch: ["model": "fixture-model", "permission": "full"])
        _ = try await model.invoke("disconnect_agent", args: ["agent": "codex"])
        let restoredRows = try await rows(AgentRuntime(directory: folder, transportFactory: { FixtureAgentTransport() }, executableOverrides: [:]))
        let value = try XCTUnwrap(restoredRows[1]["config"] as? [String: Any])
        XCTAssertEqual(value["connected"] as? Bool, false); XCTAssertEqual(value["model"] as? String, "fixture-model")
        XCTAssertEqual(value["permission"] as? String, "full")
        XCTAssertTrue(fixture.specifications.isEmpty, "Snapshots must not invoke installed CLIs")
    }

    func testConnectChecksStatusWithoutTheAnthropicKey() async throws {
        let fixture = FixtureAgentTransport(), model = runtime(fixture, directory: try temporary())
        let connected = try await model.invoke("connect_agent", args: ["agent": "claude"]) as? [String: Any]
        XCTAssertEqual((connected?["config"] as? [String: Any])?["connected"] as? Bool, true)
        XCTAssertEqual(fixture.specifications.first?.arguments, ["auth", "status", "--json"])
        XCTAssertEqual(fixture.specifications.first?.removedEnvironmentKeys, ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"])
        model.shutdown()
    }

    func testInvalidStoreCannotBeSilentlyOverwritten() async throws {
        let folder = try temporary(), file = folder.appendingPathComponent("config.json")
        try Data("not JSON".utf8).write(to: file)
        let model = runtime(FixtureAgentTransport(), directory: folder)
        await expect("storage") { try await self.configure(model) }
        XCTAssertEqual(try String(contentsOf: file), "not JSON")
    }

    // MARK: Consent

    func testPreparedApprovalRejectsChangedFolderModelAndPermissionBeforeAnyLaunch() async throws {
        for patch: [String: Any] in [["model": "changed"], ["permission": "full"], ["defaultProject": "/tmp"]] {
            let fixture = FixtureAgentTransport(), model = runtime(fixture, directory: try temporary())
            try await configure(model)
            var args: [String: Any] = ["op": "start", "agent": "codex", "task": "Fixture task"]
            args["_prepared"] = try model.prepareTask(arguments: args)
            _ = try await model.invoke("update_agent_config", args: ["agent": "codex", "patch": patch])
            await expect("changed") { try await model.runTask(arguments: args, sessionID: nil) }
            XCTAssertTrue(fixture.specifications.isEmpty)
        }
    }

    /// A task's edits inside its folder can go ahead by themselves, so its folder can't hold the shell's startup files,
    /// login items, keys, or the agents' and Sayzen's own settings. Fixtures use the runtime's folder as the home folder.
    func testATaskCannotWorkInTheHomeFolderOrWhereStartupFilesAndSettingsLive() async throws {
        let home = try temporary(), model = runtime(FixtureAgentTransport(), directory: home)
        try await configure(model, agent: "claude")
        for sub in ["Library/LaunchAgents", "Library/Application Support/Sayzen/MCP", "Library/Mobile Documents/Notes", ".ssh", ".claude/hooks", ".config/git", "Code/app"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("Code/home"), withDestinationURL: home)
        let refused = ["", "..", "Code/home", "Library", "Library/Application Support", "Library/Application Support/Sayzen",
                       "Library/Application Support/Sayzen/MCP", "Library/LaunchAgents", ".ssh", ".claude", ".claude/hooks", ".config", ".config/git"]
        for path in refused {
            let folder = path.isEmpty ? home.path : home.appendingPathComponent(path).standardizedFileURL.path
            await expect("folder_refused") { try model.prepareTask(arguments: ["op": "start", "agent": "claude", "task": "x", "project": folder]) }
        }
        // A default project there is refused as well, and so is the folder picker's answer (the same check).
        _ = try await model.invoke("update_agent_config", args: ["agent": "claude", "patch": ["defaultProject": home.path]])
        await expect("folder_refused") { try model.prepareTask(arguments: ["op": "start", "agent": "claude", "task": "x"]) }
        // Ordinary projects, an iCloud Drive one among them, work as before.
        for path in ["Code/app", "Library/Mobile Documents/Notes"] {
            let folder = home.appendingPathComponent(path).path
            let preview = try model.prepareTask(arguments: ["op": "start", "agent": "claude", "task": "x", "project": folder])
            XCTAssertEqual(preview["folder"] as? String, URL(fileURLWithPath: folder).resolvingSymlinksInPath().path)
        }
    }

    func testPreviewCreatesNothingAndAMissingImageNeverLaunches() async throws {
        let folder = try temporary(), fixture = FixtureAgentTransport(), model = runtime(fixture, directory: folder)
        try await configure(model)
        let args: [String: Any] = ["op": "start", "agent": "codex", "task": "Describe this image", "attach_image": true]
        _ = try model.prepareTask(arguments: args)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Projects").path))
        XCTAssertTrue(try model.requiresApproval(arguments: args))
        XCTAssertFalse(try model.requiresApproval(arguments: ["op": "list"]))
        await expect("invalid_request") { try await model.runTask(arguments: args, sessionID: nil) }
        XCTAssertTrue(fixture.specifications.isEmpty)
        let tasks = try await rows(model, "get_agent_tasks")
        XCTAssertTrue(tasks.isEmpty)
    }

    func testConfigChangeDuringInitializeCancelsBeforeThreadOrInput() async throws {
        let fixture = FixtureAgentTransport(), model = runtime(fixture, directory: try temporary())
        fixture.holdInitialize = true; try await configure(model)
        let task = Task { try await start(model) }
        while fixture.sent.isEmpty { await Task.yield() }
        _ = try await model.invoke("update_agent_config", args: ["agent": "codex", "patch": ["permission": "full"]])
        fixture.deliver(["id": try XCTUnwrap(fixture.sent.first?["id"] as? Int), "result": [:]])
        await expect("changed") { try await task.value }
        XCTAssertEqual(fixture.count("thread/start") + fixture.count("turn/start"), 0)
        XCTAssertTrue(fixture.stopped)
    }

    func testStoppingAssistantDuringCodexStartupClosesTheUnreturnedHandoff() async throws {
        for stage in ["initialize", "turn/start"] {
            let fixture = FixtureAgentTransport(), model = runtime(fixture, directory: try temporary())
            defer { model.shutdown() }
            fixture.holdInitialize = stage == "initialize"
            fixture.holdTurn = stage == "turn/start"
            try await configure(model)
            let tasks = AssistantTasks()
            tasks.run = { _, _ in
                _ = try await self.start(model)
                return "Started"
            }
            let item = try tasks.submit(title: "Code", prompt: "Fix it")
            for _ in 0..<1_000 { if fixture.count(stage) > 0 { break }; await Task.yield() }
            XCTAssertEqual(fixture.count(stage), 1)
            XCTAssertNil(tasks.items[0].agentID, "The handoff has not returned")
            try tasks.stop(item.id)
            for _ in 0..<1_000 { if fixture.stopped { break }; await Task.yield() }
            XCTAssertTrue(fixture.stopped, "Cancellation must close the owned channel")
            let saved = try await rows(model, "get_agent_tasks")
            XCTAssertEqual(saved.first?["status"] as? String, "interrupted")
        }
    }

    func testStoppingAssistantDuringClaudeStreamStartClosesTheUnreturnedHandoff() async throws {
        let fixture = FixtureAgentTransport(), model = runtime(fixture, directory: try temporary())
        defer { model.shutdown() }
        try await configure(model, agent: "claude")
        let tasks = AssistantTasks()
        var sawInput = false
        fixture.onSend = { message in
            guard message["type"] as? String == "user" else { return }
            sawInput = true
            XCTAssertNil(tasks.items[0].agentID)
            try! tasks.stop(tasks.items[0].id)
        }
        tasks.run = { _, _ in
            _ = try await self.start(model, agent: "claude")
            return "Started"
        }
        _ = try tasks.submit(title: "Code", prompt: "Fix it")
        for _ in 0..<1_000 { if fixture.stopped { break }; await Task.yield() }
        XCTAssertTrue(sawInput)
        XCTAssertTrue(fixture.stopped)
        let saved = try await rows(model, "get_agent_tasks")
        XCTAssertEqual(saved.first?["status"] as? String, "interrupted")
    }

    func testStopDuringBlockedClaudeInputClosesStartupWithoutWaitingForTheWrite() async throws {
        let fixture = FixtureAgentTransport(), model = runtime(fixture, directory: try temporary())
        defer { model.shutdown() }
        fixture.holdClaudeInput = true
        try await configure(model, agent: "claude")
        let tasks = AssistantTasks()
        tasks.run = { _, _ in
            _ = try await self.start(model, agent: "claude")
            return "Started"
        }
        let item = try tasks.submit(title: "Code", prompt: "Fix it")
        for _ in 0..<1_000 { if fixture.pendingInput != nil { break }; await Task.yield() }
        XCTAssertNotNil(fixture.pendingInput)
        XCTAssertNil(tasks.items[0].agentID)
        try tasks.stop(item.id)
        for _ in 0..<1_000 { if fixture.stopped { break }; await Task.yield() }
        XCTAssertTrue(fixture.stopped, "Stop must close the channel even when its input write has not returned")
        let saved = try await rows(model, "get_agent_tasks")
        XCTAssertEqual(saved.first?["status"] as? String, "interrupted")
    }

    // MARK: Running tasks

    func testCodexHandshakePolicyContextCompletionAndLateEventFence() async throws {
        let fixture = FixtureAgentTransport(), model = runtime(fixture, directory: try temporary()), session = UUID()
        try await configure(model)
        var completions: [[String: Any]] = []; model.completionSink = { completions.append($0) }
        let result = try await model.runTask(arguments: ["op": "start", "agent": "codex", "task": "Fixture brief", "_userWords": "Keep my original names", "_selection": "selected fixture", "_pageURL": "https://example.invalid/fixture", "attach_image": true, "_image": ["mediaType": "image/png", "data": Data([1, 2, 3])]], sessionID: session)
        XCTAssertEqual(fixture.sent.compactMap { $0["method"] as? String }, ["initialize", "initialized", "thread/start", "turn/start"])
        let policy = try XCTUnwrap(fixture.sent.first { $0["method"] as? String == "thread/start" }?["params"] as? [String: Any])
        XCTAssertEqual(policy["sandbox"] as? String, "workspace-write"); XCTAssertEqual(policy["approvalPolicy"] as? String, "on-request")
        let input = try XCTUnwrap((fixture.sent.last?["params"] as? [String: Any])?["input"] as? [[String: Any]])
        for expected in ["selected fixture", "Keep my original names", "https://example.invalid/fixture"] { XCTAssertTrue((input[0]["text"] as? String ?? "").contains(expected), expected) }
        XCTAssertEqual(input[1]["url"] as? String, "data:image/png;base64,AQID")
        XCTAssertFalse(result.keys.contains { $0.hasPrefix("_") }, "Private approval identity must never reach the LLM")
        fixture.deliver(["method": "item/agentMessage/delta", "params": ["threadId": "unrelated", "delta": "wrong"]])
        fixture.deliver(["method": "item/agentMessage/delta", "params": ["threadId": "fixture-thread", "delta": "Fixture final"]])
        fixture.deliver(["method": "turn/completed", "params": ["threadId": "fixture-thread", "turn": ["id": "fixture-turn", "status": "completed"]]])
        fixture.deliver(["method": "turn/completed", "params": ["turn": ["status": "completed"]]])
        XCTAssertEqual(completions.count, 1, "a late event is fenced")
        XCTAssertEqual(completions.first?["answer"] as? String, "Fixture final")
        XCTAssertEqual(completions.first?["sessionId"] as? String, session.uuidString)
        XCTAssertTrue(fixture.stopped)
    }

    func testRunningReplyClosedAcknowledgementResumesAfterNormalCompletion() async throws {
        let fixture = FixtureAgentTransport(), resumed = FixtureAgentTransport(), directory = try temporary()
        var launches = 0
        let model = AgentRuntime(directory: directory, transportFactory: { defer { launches += 1 }; return launches == 0 ? fixture : resumed },
                                 executableOverrides: ["codex": URL(fileURLWithPath: "/fixture/codex")], projectRoot: directory.appendingPathComponent("Projects"))
        try await configure(model)
        let id = try await start(model)["taskId"] as? String
        var completions = 0; model.completionSink = { _ in completions += 1 }
        fixture.onSend = { if $0["method"] as? String == "turn/steer" { fixture.deliver(["method": "turn/completed", "params": ["turn": ["id": "fixture-turn", "status": "completed"]]]) } }
        let result = try await model.runTask(arguments: ["op": "reply", "task_id": id ?? "", "task": "Fixture follow-up"], sessionID: nil)
        XCTAssertEqual(result["taskId"] as? String, id)
        XCTAssertEqual(resumed.count("thread/resume"), 1); XCTAssertEqual(resumed.count("turn/start"), 1)
        XCTAssertEqual(completions, 1, "the old completion is kept while the closed acknowledgement falls back")
        model.shutdown()
    }

    func testClaudeArgumentsImageAndResultResumeTheSameTask() async throws {
        let fixture = FixtureAgentTransport(), folder = try temporary(), model = runtime(fixture, directory: folder)
        try await configure(model, agent: "claude", patch: ["permission": "full"])
        let first = try await model.runTask(arguments: ["op": "start", "agent": "claude", "task": "Fixture", "attach_image": true, "_image": ["mediaType": "image/jpeg", "data": Data([1])]], sessionID: nil)
        XCTAssertTrue(fixture.specifications[0].arguments.contains("--session-id")); XCTAssertTrue(fixture.specifications[0].arguments.contains("bypassPermissions"))
        let blocks = try XCTUnwrap((fixture.sent.last?["message"] as? [String: Any])?["content"] as? [[String: Any]])
        XCTAssertEqual((blocks[1]["source"] as? [String: Any])?["media_type"] as? String, "image/jpeg")
        fixture.deliver(["type": "result", "is_error": false, "result": "Fixture done"])
        let reply = try await model.runTask(arguments: ["op": "reply", "task_id": first["taskId"] ?? "", "task": "Fixture follow-up"], sessionID: nil)
        XCTAssertEqual(reply["taskId"] as? String, first["taskId"] as? String)
        XCTAssertTrue(fixture.specifications[1].arguments.contains("--resume"))
        model.shutdown()
        let tasks = try await rows(runtime(FixtureAgentTransport(), directory: folder), "get_agent_tasks")
        XCTAssertEqual(tasks.map { $0["status"] as? String }, ["interrupted"])
    }

    func testStopSendsInterruptBeforeCloseCompletesOnceAndOnlyAnEndedTaskCanBeDeleted() async throws {
        let fixture = FixtureAgentTransport(), directory = try temporary(), model = runtime(fixture, directory: directory); try await configure(model)
        let id = try await start(model)["taskId"] as? String ?? ""
        do { _ = try await model.invoke("delete_agent_task", args: ["taskId": id]); XCTFail("a running task is not deleted") } catch {}
        var completions = 0; model.completionSink = { _ in completions += 1 }
        fixture.onSend = { message in if message["method"] as? String == "turn/interrupt" {
            XCTAssertFalse(fixture.stopped)
            fixture.deliver(["method": "turn/completed", "params": ["turn": ["id": "fixture-turn", "status": "completed"]]])
        } }
        _ = try await model.invoke("stop_agent_task", args: ["taskId": id])
        XCTAssertTrue(fixture.stopped); XCTAssertEqual(completions, 1)
        let stopped = try await rows(model, "get_agent_tasks")
        XCTAssertEqual(stopped.first?["status"] as? String, "interrupted")
        _ = try await model.invoke("delete_agent_task", args: ["taskId": id])
        XCTAssertFalse(try String(contentsOf: directory.appendingPathComponent("tasks.json"), encoding: .utf8).contains(id), "the deletion is saved")
    }

    // MARK: Permissions asked at startup

    /// The CLI asks for approval while `turn/start` is still pending; the turn is answered once a decision is sent.
    private func askDuringStartup(_ fixture: FixtureAgentTransport) {
        fixture.holdTurn = true
        fixture.onSend = { message in
            if message["method"] as? String == "turn/start", let id = message["id"] as? Int {
                fixture.deliver(["id": id, "method": "item/commandExecution/requestApproval", "params": ["threadId": "fixture-thread", "command": "rm -rf build"]])
            } else if (message["result"] as? [String: Any])?["decision"] as? String == "decline", let id = fixture.heldTurnID {
                fixture.deliver(["id": id, "result": ["turn": ["id": "fixture-turn"]]])
            }
        }
    }

    func testStartupApprovalWaitsForThePersonInAnAskingModeAndIsDeclinedInFullAccess() async throws {
        let asking = FixtureAgentTransport(), model = runtime(asking, directory: try temporary())
        try await configure(model); askDuringStartup(asking)
        let start = Task { try await self.start(model) }
        while model.pendingPermissions.isEmpty { await Task.yield() }
        XCTAssertTrue((model.permissionSummary?["detail"] as? String)?.contains("rm -rf build") == true, "the island is told exactly what the agent wants")
        XCTAssertTrue((model.permissionSummary?["detail"] as? String)?.contains("fixture-thread") == true)
        XCTAssertFalse(asking.sent.contains { $0["result"] != nil }, "nothing is answered before the person decides")
        try model.respondToPermission(id: try XCTUnwrap(model.pendingPermissions.first?.id), decision: "deny")
        _ = try await start.value
        XCTAssertTrue(model.pendingPermissions.isEmpty)
        model.shutdown()

        let full = FixtureAgentTransport(), other = runtime(full, directory: try temporary())
        try await configure(other, patch: ["permissionMode": "full"]); askDuringStartup(full)
        _ = try await self.start(other)
        XCTAssertTrue(full.sent.contains { ($0["result"] as? [String: Any])?["decision"] as? String == "decline" })
        XCTAssertTrue(other.pendingPermissions.isEmpty, "a mode that never asks never queues a request")
        other.shutdown()
    }

    func testBulkApprovalNeverGrantsClaudeOrCodexCommandsOrPersistentPermissions() async throws {
        for agent in ["claude", "codex"] {
            let fixture = FixtureAgentTransport(), model = runtime(fixture, directory: try temporary())
            defer { model.shutdown() }
            model.approvesEverything = { true }
            try await configure(model, agent: agent)
            _ = try await start(model, agent: agent)
            for (index, command) in [#"tool=rm; "$tool" -rf /outside"#, "git -c alias.p=push p --force origin HEAD:main", "git status", "git push origin", "ls -la"].enumerated() {
                let requestID = "fixture-\(index)"
                if agent == "claude" {
                    fixture.deliver(["type": "control_request", "request_id": requestID, "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": command], "permission_suggestions": [["type": "addRules"]]]])
                } else {
                    fixture.deliver(["id": requestID, "method": "item/commandExecution/requestApproval", "params": ["command": command]])
                }
                let request = try XCTUnwrap(model.pendingPermissions.first)
                XCTAssertTrue(request.detail.contains(command.replacingOccurrences(of: "\"", with: "\\\"")) || request.detail.contains(command))
                XCTAssertFalse(request.allowsAlways)
                XCTAssertFalse(fixture.sent.contains { ($0["id"] as? String) == requestID || (($0["response"] as? [String: Any])?["request_id"] as? String) == requestID })
                try model.respondToPermission(id: request.id, decision: "always")
                for _ in 0..<100 { await Task.yield() }
                if agent == "claude" {
                    let response = try XCTUnwrap(fixture.sent.first { (($0["response"] as? [String: Any])?["request_id"] as? String) == requestID }?["response"] as? [String: Any])
                    let allowed = try XCTUnwrap(response["response"] as? [String: Any])
                    XCTAssertEqual(allowed["behavior"] as? String, "allow"); XCTAssertNil(allowed["updatedPermissions"])
                    XCTAssertEqual((allowed["updatedInput"] as? [String: Any])?["command"] as? String, command)
                } else {
                    XCTAssertEqual((fixture.sent.first { ($0["id"] as? String) == requestID }?["result"] as? [String: Any])?["decision"] as? String, "accept")
                }
            }
        }
    }

    // MARK: Protocol ownership

    func testServerRequestWithPendingClientIDDoesNotResolveThatClientRequest() async throws {
        let transport = ScriptedChannelTransport(), channel = AgentCLIChannel(transport: transport)
        defer { channel.close() }
        var serverRequests: [[String: Any]] = []
        channel.onMessage = { if $0["method"] != nil { serverRequests.append($0) } }
        transport.onSend = { message in
            guard let id = message["id"] as? Int, message["method"] as? String == "turn/start" else { return }
            // Request ID spaces are independent in this bidirectional protocol.
            transport.deliver(["id": id, "method": "item/commandExecution/requestApproval", "params": ["threadId": "owned-thread"]])
            transport.deliver(["id": id, "result": ["turn": ["id": "owned-turn"]]])
        }
        let result = try await channel.request("turn/start", timeout: .seconds(1))
        XCTAssertEqual((result["turn"] as? [String: Any])?["id"] as? String, "owned-turn")
        XCTAssertEqual(serverRequests.map { $0["method"] as? String }, ["item/commandExecution/requestApproval"])
    }

    func testOldControlResponseCannotBeSentToReplacementTaskGeneration() async throws {
        for agent in ["claude", "codex"] {
            let folder = try temporary(), old = FixtureAgentTransport(), replacement = FixtureAgentTransport()
            var transports = [old, replacement]
            let runtime = AgentRuntime(directory: folder, transportFactory: { transports.removeFirst() },
                executableOverrides: [agent: URL(fileURLWithPath: "/owned-fixture/\(agent)")], projectRoot: folder.appendingPathComponent("Projects"))
            defer { runtime.shutdown() }
            try await configure(runtime, agent: agent)
            let handoff = try await start(runtime, agent: agent)
            let id = try XCTUnwrap(handoff["taskId"] as? String)
            if agent == "claude" {
                old.deliver(["type": "control_request", "request_id": "old-generation-request", "request": ["subtype": "can_use_tool"]])
                old.deliver(["type": "result", "is_error": false, "result": "First generation complete"])
            } else {
                old.deliver(["id": 901, "method": "item/commandExecution/requestApproval", "params": ["threadId": "fixture-thread"]])
                old.deliver(["method": "turn/completed", "params": ["threadId": "fixture-thread", "turn": ["id": "fixture-turn", "status": "completed"]]])
            }
            _ = try await runtime.runTask(arguments: ["op": "reply", "task_id": id, "task": "Second owned generation"], sessionID: nil)
            for _ in 0..<20 { await Task.yield() }
            let retargeted = replacement.sent.filter { $0["type"] as? String == "control_response" || ($0["id"] as? Int == 901 && $0["result"] != nil) }
            XCTAssertTrue(retargeted.isEmpty, "A queued \(agent) response reached the replacement generation: \(retargeted)")
        }
    }
}

/// A repository's own Claude settings (hooks, allow rules) apply to a task only where Claude Code itself was trusted.
final class ClaudeTrustTests: XCTestCase {
    private func home(_ projects: [String: Any]?) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-claude-trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        if let projects { try JSONSerialization.data(withJSONObject: ["projects": projects]).write(to: url.appendingPathComponent(".claude.json")) }
        return url
    }

    func testOnlyAFolderClaudeCodeTrustedLoadsItsOwnSettings() throws {
        let home = try home(["/Users/fixture/Code/trusted": ["hasTrustDialogAccepted": true], "/Users/fixture/Code/seen": ["hasTrustDialogAccepted": false]])
        XCTAssertEqual(ClaudeTrust.settingSources(project: "/Users/fixture/Code/trusted", home: home, environment: [:]), ClaudeTrust.all)
        XCTAssertEqual(ClaudeTrust.settingSources(project: "/Users/fixture/Code/trusted/app", home: home, environment: [:]), ClaudeTrust.all, "trust is inherited from a folder above")
        XCTAssertEqual(ClaudeTrust.settingSources(project: "/Users/fixture/Code/seen", home: home, environment: [:]), ClaudeTrust.personOnly)
        XCTAssertEqual(ClaudeTrust.settingSources(project: "/Users/fixture/Code/cloned", home: home, environment: [:]), ClaudeTrust.personOnly)
        XCTAssertEqual(ClaudeTrust.settingSources(project: "/Users/fixture/Code/trusted-not", home: home, environment: [:]), ClaudeTrust.personOnly, "a sibling with a longer name isn't inside")
    }

    func testNoRecordMeansThePersonsSettingsOnlyAndTheConfigFolderIsFollowed() throws {
        let empty = try home(nil)
        XCTAssertEqual(ClaudeTrust.settingSources(project: "/Users/fixture/Code/trusted", home: empty, environment: [:]), ClaudeTrust.personOnly)
        let other = try home(["/Users/fixture/Code/trusted": ["hasTrustDialogAccepted": true]])
        XCTAssertEqual(ClaudeTrust.settingSources(project: "/Users/fixture/Code/trusted", home: empty, environment: ["CLAUDE_CONFIG_DIR": other.path]), ClaudeTrust.all)
        try Data("not json".utf8).write(to: empty.appendingPathComponent(".claude.json"))
        XCTAssertEqual(ClaudeTrust.settingSources(project: "/Users/fixture/Code/trusted", home: empty, environment: [:]), ClaudeTrust.personOnly)
    }
}

extension AgentRuntimeTests {
    /// Every Claude task, started or resumed, says which settings it may load.
    func testAClaudeTaskLoadsOnlyThePersonsSettingsInAnUntrustedRepository() async throws {
        let directory = try temporary(), fixture = FixtureAgentTransport(), model = runtime(fixture, directory: directory)
        try await configure(model, agent: "claude")
        _ = try await start(model, agent: "claude")
        let launch = try XCTUnwrap(fixture.specifications.first { $0.arguments.contains("-p") })
        let index = try XCTUnwrap(launch.arguments.firstIndex(of: "--setting-sources"))
        XCTAssertEqual(launch.arguments[index + 1], ClaudeTrust.personOnly)
    }
}
