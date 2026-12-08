import Foundation
import XCTest
@testable import Sayzen

final class ApprovalSecurityTests: XCTestCase {
    private let commands = [
            #"tool=rm; "$tool" -rf /outside"#,
            #"tool=git; "$tool" push --force origin HEAD:main"#,
            "git -c alias.p=push p --force origin HEAD:main",
            "git -c core.pager='sh /tmp/script' log",
            "python3 -c 'import shutil; shutil.rmtree(\"/outside\")'",
            "sh /tmp/script", "npm test", "./rm -rf build", "/tmp/git status",
            "printf -v PATH /tmp; rm -rf build", "git push *", "git reset --hard --recurse-submodules",
            #"$(printf '\162\155') -rf /outside"#,
            "find . -exec python3 /tmp/script {} +",
            "do shell script (\"r\" & \"m -rf /outside\")",
            "git status", "git push origin", "git push origin HEAD", "ls -la", "rm -rf build",
        ]

    func testClaudeApprovalRetainsEveryArgumentAndPermissionSuggestion() throws {
        for tool in ["mcp__mail__send", "Write", "Edit", "WebFetch", "Bash"] {
            let input = ["body": String(repeating: "x", count: 2_000), "to": "recipient@example.invalid", "file_path": "/tmp/file", "command": "echo safe"]
            let message: [String: Any] = ["type": "control_request", "request_id": "r", "request": ["subtype": "can_use_tool", "tool_name": tool,
                "input": input, "permission_suggestions": [["rule": "future requests"]]]]
            let request = try XCTUnwrap(AgentPermissionRequest.claude(message, task: "t", owner: UUID()))
            XCTAssertTrue(request.detail.contains(input["body"]!), tool)
            XCTAssertTrue(request.detail.contains(input["to"]!), tool)
            XCTAssertTrue(request.detail.contains("future requests"), tool)
            let response = (request.response("allow")["response"] as? [String: Any])?["response"] as? [String: Any]
            XCTAssertEqual(response?["updatedInput"] as? [String: String], input)
        }
    }

    func testCodexApprovalRetainsLongCommandAndEveryFile() throws {
        let command = "echo " + String(repeating: "x", count: 65_000) + "; git push --force origin main"
        let request = try XCTUnwrap(AgentPermissionRequest.codex(["id": 1, "method": "item/commandExecution/requestApproval", "params": ["command": command]], task: "t", owner: UUID(), fileChanges: [:]))
        XCTAssertTrue(request.detail.contains("git push --force origin main"))
        let paths = (0..<51).map { "/w/task/file\($0)" } + ["/outside/valuable"]
        let changes: [[String: Any]] = paths.map { ["path": $0, "kind": ["type": "update"], "diff": "FULL CHANGE BODY"] }
        let files = try XCTUnwrap(AgentPermissionRequest.codex(["id": 2, "method": "item/fileChange/requestApproval", "params": ["itemId": "files"]], task: "t", owner: UUID(), fileChanges: ["files": paths], changeDetails: ["files": changes]))
        for path in paths { XCTAssertTrue(files.detail.contains(path)) }
        XCTAssertTrue(files.detail.contains("FULL CHANGE BODY"))
        XCTAssertNil(AgentPermissionRequest.codex(["id": 2, "method": "item/fileChange/requestApproval", "params": ["itemId": "files"]], task: "t", owner: UUID(), fileChanges: ["files": paths]), "Missing bodies must not produce an approval")
        let argv = try XCTUnwrap(AgentPermissionRequest.codex(["id": 3, "method": "execCommandApproval", "params": ["command": ["echo", "one two", "'three'"]]], task: "t", owner: UUID(), fileChanges: [:]))
        XCTAssertTrue(argv.detail.contains("\"one two\""), "argv boundaries are disclosed as JSON")
        XCTAssertNil(RiskyCommand.reason(argv.full), "quoted arguments remain a literal echo")
    }

    @MainActor func testHandoffShowsAllCapturedUserWords() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        defer { model.shutdown() }
        model.transcript = String(repeating: "words ", count: 1_000) + "last words"
        let context = try model.agentTaskApprovalContext(arguments: [:], preview: ["brief": "Task"], requiresApproval: true) { _, _ in [:] }
        XCTAssertEqual(context.agentPreview?["userWords"] as? String, model.transcript)
    }

    @MainActor func testCapturedContextIsCompleteFrozenAndRemovable() {
        let selected = String(repeating: "x", count: 31_990) + "secret tail"
        let attachment = AgentTaskAttachment(nil, userWords: "original words", selection: selected, pageURL: "https://example.invalid/private/path?token=fixture")
        let preview = attachment.preview(adding: ["brief": "Task", "_ticket": "native"])
        let input = attachment.applying(to: ["_selection": "injected"])
        XCTAssertEqual(preview["selection"] as? String, input["_selection"] as? String)
        XCTAssertEqual(preview["pageURL"] as? String, input["_pageURL"] as? String)
        XCTAssertEqual(preview["userWords"] as? String, input["_userWords"] as? String)
        XCTAssertNil(preview["_ticket"])
        let other = AgentTaskAttachment(nil, selection: "another request")
        for field in ["selection", "pageURL", "userWords"] { attachment.remove(field) }
        let removed = attachment.applying(to: [:])
        XCTAssertNil(removed["_selection"]); XCTAssertNil(removed["_pageURL"]); XCTAssertNil(removed["_userWords"])
        XCTAssertEqual(other.applying(to: [:])["_selection"] as? String, "another request")
    }

    @MainActor func testIndirectCommandsAndScriptsCannotSkipMCPApproval() async throws {
        for bulk in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let runtime = MCPRuntime(directory: directory, approvalTimeout: 1)
            defer { runtime.shutdown() }
            var ran = 0, asked = 0
            runtime.approvesEverything = { !bulk }
            if bulk { _ = try await runtime.invoke("update_mcp_tool_settings", args: ["allowAllTools": true]) }
            for name in ["run_command", "run_script"] {
                runtime.registerBuiltin(server: "system", name: name, title: name, description: "Inert", inputSchema: ["type": "object"]) { _ in ran += 1; return "ran" }
            }
            runtime.eventSink = { event, payload in
                guard event == "command-tool-approval-requested", let id = payload["requestId"] as? String else { return }
                asked += 1
                XCTAssertEqual(payload["allowsAlwaysAllow"] as? Bool, false)
                Task { @MainActor in
                    do { _ = try await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": id, "decision": "always_allow"]); XCTFail("A program cannot receive a persistent grant") } catch {}
                    _ = try? await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": id, "decision": "deny"])
                }
            }
            let requests = commands.map { ("run_command", ["command": $0]) } + [("run_script", ["script": "do shell script (\"r\" & \"m /outside\")"])]
            for (name, arguments) in requests {
                do { _ = try await runtime.callTool(name: "mcp__system__" + name, arguments: arguments); XCTFail("Must ask") }
                catch MCPRuntimeError.denied { }
            }
            XCTAssertEqual(asked, requests.count); XCTAssertEqual(ran, 0)
            runtime.eventSink = { event, payload in
                guard event == "command-tool-approval-requested", let id = payload["requestId"] as? String else { return }
                asked += 1
                Task { @MainActor in _ = try? await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": id, "decision": "allow_once"]) }
            }
            let result = try await runtime.callTool(name: "mcp__system__run_command", arguments: ["command": "ls -la"])
            XCTAssertEqual(result, "ran")
            XCTAssertEqual(ran, 1); XCTAssertEqual(asked, requests.count + 1, "Legitimate commands execute after explicit approval")
        }
    }
}
