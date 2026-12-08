import Foundation
import XCTest
@testable import Sayzen

/// Handing a task to an agent: what the island's approval allows, and nothing a provider or a late turn can add.
@MainActor final class AgentTaskApprovalTests: XCTestCase {
    private func directory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testAgentApprovalIsRequestScopedWithNoAlwaysAllowAndThePictureCanBeRemoved() async throws {
        let runtime = MCPRuntime(directory: directory(), approvalTimeout: 1)
        defer { runtime.shutdown() }
        var attached = true, ran = false, requestID = ""
        runtime.registerBuiltin(server: "sayzen", name: "agent_task", title: "Agent task", description: "Fixture", inputSchema: ["type": "object"], listedInSettings: false,
            approvalContext: { _ in MCPBuiltinApprovalContext(preview: ["thumbnailDataUri": "data:image/png;base64,fixture"],
                agentPreview: ["op": "start", "agent": "codex", "brief": "Owned fixture"], removePicture: { attached = false }) },
            handler: { _ in ran = true; return attached ? "picture" : "no picture" })
        runtime.eventSink = { event, value in
            guard event == "command-tool-approval-requested", let id = value["requestId"] as? String else { return }
            requestID = id
            XCTAssertFalse(ran, "nothing runs before the person answers")
            Task { @MainActor in
                do { _ = try await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": id, "decision": "always_allow"]); XCTFail("Agent Send has no persistent Always allow action") } catch {}
                do {
                    _ = try await runtime.invoke("remove_agent_task_picture", args: ["requestId": id])
                    _ = try await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": id, "decision": "allow_once"])
                } catch { XCTFail("\(error)") }
            }
        }
        let result = try await runtime.callTool(name: "mcp__sayzen__agent_task", arguments: ["op": "start"])
        XCTAssertEqual(result, "no picture"); XCTAssertTrue(ran)
        do { _ = try await runtime.invoke("remove_agent_task_picture", args: ["requestId": requestID]); XCTFail("A consumed approval cannot change later task attachments") } catch {}
    }

    func testCancelledTurnCannotLaunchAnApprovedHandoff() async throws {
        let model = AppModel(storageDirectory: directory(), enableSystemIntegration: false)
        defer { model.shutdown() }
        let context = try model.agentTaskApprovalContext(arguments: ["op": "start", "agent": "claude"],
            preview: ["op": "start", "agent": "claude", "brief": "Fixture"], requiresApproval: true) { _, _ in
                XCTFail("A cancelled approval must not launch the CLI"); return [:]
            }
        try context.validate(); model.cancel()
        do { _ = try await context.authorizedHandler?([:]); XCTFail("Expected cancellation") } catch is CancellationError { }
    }

    func testRemovedContextAndPictureStayRemovedWhenApprovalIsReplayed() async throws {
        let runtime = MCPRuntime(directory: directory(), approvalTimeout: 2)
        defer { runtime.shutdown() }
        let owner = UUID(), attachment = AgentTaskAttachment(nil, userWords: "words", selection: "selection", pageURL: "https://example.invalid/path?query=fixture")
        var requestID = "", replayed = false
        runtime.registerBuiltin(server: "sayzen", name: "agent_task", title: "Agent task", description: "Fixture", inputSchema: ["type": "object"],
            approvalContext: { _ in MCPBuiltinApprovalContext(preview: ["thumbnailDataUri": "fixture"], agentPreview: attachment.preview(adding: ["brief": "task"]),
                removePicture: {}, removeContext: { attachment.remove($0) }, authorizedHandler: { _ in
                    XCTAssertNil(attachment.applying(to: [:])["_selection"]); return "ran"
                }) }, handler: { _ in XCTFail(); return "" })
        runtime.eventSink = { event, payload in
            guard event == "command-tool-approval-requested", let id = payload["requestId"] as? String else { return }
            if !requestID.isEmpty {
                replayed = true
                XCTAssertNil(payload["preview"])
                XCTAssertNil((payload["agentPreview"] as? [String: Any])?["selection"])
                XCTAssertEqual((payload["agentPreview"] as? [String: Any])?["pageURL"] as? String, "https://example.invalid/path?query=fixture")
                return
            }
            requestID = id
            Task { @MainActor in
                do {
                    _ = try await runtime.invoke("remove_agent_task_context", args: ["requestId": id, "field": "selection"])
                    _ = try await runtime.invoke("remove_agent_task_picture", args: ["requestId": id])
                    runtime.replayPendingApprovals(operationIDs: [owner])
                    _ = try await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": id, "decision": "allow_once"])
                } catch { XCTFail("\(error)") }
            }
        }
        let result = try await runtime.callTool(name: "mcp__sayzen__agent_task", arguments: [:], operationID: owner)
        XCTAssertEqual(result, "ran"); XCTAssertTrue(replayed)
        do { _ = try await runtime.invoke("remove_agent_task_context", args: ["requestId": requestID, "field": "pageURL"]); XCTFail("Consumed request") } catch {}
    }

    func testProviderArgumentsCannotSupplyPrivatePreparedExecutionOrCapturedContext() async throws {
        let model = AppModel(storageDirectory: directory(), enableSystemIntegration: false)
        defer { model.shutdown() }
        let trusted: [String: Any] = ["op": "start", "agent": "claude", "brief": "Owned", "_configurationRevision": "native-ticket"]
        let context = try model.agentTaskApprovalContext(arguments: ["op": "start", "agent": "claude", "_prepared": ["op": "start", "agent": "codex"], "_selection": "Not captured", "_image": ["data": "Not a captured picture"]],
            preview: trusted, requiresApproval: false) { arguments, session in
                XCTAssertEqual((arguments["_prepared"] as? [String: Any])?["_configurationRevision"] as? String, "native-ticket")
                XCTAssertNil(arguments["_selection"]); XCTAssertNil(arguments["_image"])
                XCTAssertEqual(session.uuidString, model.currentConversationID)
                return ["agent": "claude", "taskId": "owned", "op": "start", "title": "Owned", "brief": "Owned"]
            }
        XCTAssertNil(context.agentPreview?["_configurationRevision"])
        _ = try await context.authorizedHandler?([:])
        XCTAssertEqual(model.agentHandoff?["taskId"] as? String, "owned")
    }

    func testResultUpdatesOnlyItsOriginalHandoffAndNeverResurrectsDeletedHistory() throws {
        let model = AppModel(storageDirectory: directory(), enableSystemIntegration: false)
        defer { model.shutdown() }
        var writes = 0; model.historyPersistenceWriter = { _ in writes += 1 }
        let original = UUID(), other = UUID()
        var old = HistoryEntry(mode: .assistant, text: "Task", answer: "Sent", duration: 0), latest = HistoryEntry(mode: .assistant, text: "Unrelated", answer: "Answer", duration: 0)
        old.sessionID = original; latest.sessionID = other
        old.answerRawContent = try AgentHistoryPayload.handoff(agent: "codex", taskID: "task-original", title: "Owned", brief: "Do it")
        model.history = [latest, old]
        let result: [String: Any] = ["sessionId": original.uuidString, "taskId": "task-original", "agent": "codex", "answer": "Finished", "outcome": "finished", "title": "Owned"]
        model.receiveAgentResult(result)
        XCTAssertNil(model.history[0].additionalAssistantEntries)
        XCTAssertEqual(model.history[1].additionalAssistantEntries?.first?.content, "Finished")
        XCTAssertEqual(writes, 1)
        model.history.removeLast(); model.receiveAgentResult(result)
        XCTAssertEqual(model.history.count, 1); XCTAssertEqual(writes, 1)
    }

    /// Settings › Agents › "Ask before starting", wired as WebCoordinator.installAgentTools wires it.
    func testAskBeforeStartingDecidesWhetherTheIslandAsks() async throws {
        let directory = directory()
        let fixtures = ["claude": URL(fileURLWithPath: "/fixture/claude"), "codex": URL(fileURLWithPath: "/fixture/codex")]
        let agents = AgentRuntime(directory: directory.appendingPathComponent("Agents"), executableOverrides: fixtures, projectRoot: directory.appendingPathComponent("Projects"))
        let model = AppModel(storageDirectory: directory.appendingPathComponent("App"), enableSystemIntegration: false)
        let mcp = MCPRuntime(directory: directory.appendingPathComponent("MCP"), approvalTimeout: 1)
        defer { mcp.shutdown(); model.shutdown() }
        var ran = 0, asked = 0
        mcp.registerBuiltin(server: "sayzen", name: "agent_task", title: "Agent task", description: "Fixture", inputSchema: ["type": "object"], listedInSettings: false,
            approvalContext: { arguments in
                let preview = try agents.prepareTask(arguments: arguments)
                return try model.agentTaskApprovalContext(arguments: arguments, preview: preview, requiresApproval: agents.requiresApproval(arguments: arguments)) { _, _ in
                    ran += 1; return ["agent": "claude", "taskId": "fixture-\(ran)", "op": "start", "title": "Fixture", "brief": "Fixture"]
                }
            }, handler: { _ in XCTFail("The approval context owns the run"); return "" })
        mcp.eventSink = { event, value in
            guard event == "command-tool-approval-requested", let id = value["requestId"] as? String else { return }
            asked += 1
            Task { @MainActor in _ = try? await mcp.invoke("respond_mcp_tool_approval", args: ["requestId": id, "decision": "allow_once"]) }
        }
        let start: [String: Any] = ["op": "start", "agent": "claude", "task": "Fix the failing test"]
        _ = try await agents.invoke("update_agent_config", args: ["agent": "claude", "patch": ["connected": true, "askBeforeStart": false]])
        XCTAssertFalse(try agents.requiresApproval(arguments: ["op": "start", "task": "Fix it"]), "the default agent follows the same setting")
        _ = try await mcp.callTool(name: "mcp__sayzen__agent_task", arguments: start)
        XCTAssertEqual(ran, 1); XCTAssertEqual(asked, 0, "Off means no confirmation card")
        _ = try await agents.invoke("update_agent_config", args: ["agent": "claude", "patch": ["askBeforeStart": true]])
        _ = try await mcp.callTool(name: "mcp__sayzen__agent_task", arguments: start)
        XCTAssertEqual(ran, 2); XCTAssertEqual(asked, 1)
    }
}
