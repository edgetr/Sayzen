import Foundation
import XCTest
@testable import Sayzen

/// Which approval Return and Esc answer (IslandConfirmation). Inert builtin handlers only: no process, provider or
/// network.
@MainActor final class IslandConfirmationTests: XCTestCase {
    /// Return and Esc answer only the held-key question's own approval, while its island is on screen. A task worker's,
    /// Home's or a note's chat's, a conversation's or an unowned approval is clicked, so a key typed into another app
    /// can't answer it.
    func testKeysAnswerOnlyTheHeldKeyQuestionsOwnApproval() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-island-keys-\(UUID())", isDirectory: true)
        let runtime = MCPRuntime(directory: directory, approvalTimeout: 2)
        defer { runtime.shutdown(); try? FileManager.default.removeItem(at: directory) }
        var executed: [String] = []
        runtime.registerBuiltin(server: "fixture", name: "inert", title: "Inert fixture", description: "No effects", inputSchema: ["type": "object", "properties": [:]]) { arguments in
            let value = arguments["value"] as? String ?? ""
            executed.append(value); return value
        }
        var pending: [String: String] = [:]
        runtime.eventSink = { event, payload in
            guard event == "command-tool-approval-requested", let id = payload["requestId"] as? String,
                  let value = (payload["arguments"] as? [String: Any])?["value"] as? String else { return }
            pending[value] = id
        }
        let question = UUID(), worker = UUID(), homeChat = UUID()
        let calls = [("question", question as UUID?), ("worker", worker), ("home", homeChat), ("unowned", nil)].map { value, owner in
            Task { try await runtime.callTool(name: "mcp__fixture__inert", arguments: ["value": value], operationID: owner) }
        }
        for _ in 0..<200 where pending.count < 4 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(pending.count, 4)
        func keys(_ value: String, onScreen: Bool = true, turn: UUID? = question) -> Bool {
            IslandConfirmation.answersByKey(owner: pending[value].flatMap { runtime.approvalOwner($0) }, commandTurn: turn, commandOnScreen: onScreen)
        }
        XCTAssertTrue(keys("question"), "the held-key question's own approval, on screen, takes Return and Esc")
        XCTAssertFalse(keys("worker"), "a task worker's approval is clicked")
        XCTAssertFalse(keys("home"), "Home's chat (or a note's) is clicked")
        XCTAssertFalse(keys("unowned"))
        XCTAssertFalse(keys("question", onScreen: false), "not once the question's island is gone or idle")
        XCTAssertFalse(keys("question", turn: UUID()), "not after a new question started")
        XCTAssertFalse(keys("question", turn: nil))

        // The island names a background approval: nothing is armed, so Return goes to the app in front.
        var confirmation = IslandConfirmation()
        confirmation.show(pending["worker"], answersByKey: keys("worker"), at: 10)
        XCTAssertFalse(confirmation.armed)
        XCTAssertNil(confirmation.confirms(at: 100))
        XCTAssertNil(confirmation.declines)

        for value in ["question", "worker", "home", "unowned"] {
            _ = try await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": try XCTUnwrap(pending[value]), "decision": "deny"])
        }
        for call in calls { _ = try? await call.value }
        XCTAssertEqual(executed, [], "nothing ran")
        XCTAssertFalse(keys("question"), "an answered approval takes no key")
    }

    /// Return answers only the card on screen, once it has been there long enough to read; a card that replaced it
    /// starts again. Esc declines the card on screen at once.
    func testReturnWaitsForTheCardOnScreenAndNamesIt() {
        var confirmation = IslandConfirmation()
        confirmation.show("r1", answersByKey: true, at: 100)
        XCTAssertTrue(confirmation.armed)
        XCTAssertNil(confirmation.confirms(at: 100.3), "a card that came up a moment ago isn't answered by Return")
        XCTAssertEqual(confirmation.declines, "r1", "Esc declines it at once")
        XCTAssertEqual(IslandConfirmation.readingTime, 0.6)
        XCTAssertEqual(confirmation.confirms(at: 100.65), "r1", "once it has been there for the reading time")
        confirmation.show("r1", answersByKey: true, at: 105)
        XCTAssertEqual(confirmation.confirms(at: 105.1), "r1", "the same card named again keeps its time")
        confirmation.show("r2", answersByKey: true, at: 106)
        XCTAssertNil(confirmation.confirms(at: 106.2), "a card that replaced it starts again")
        XCTAssertEqual(confirmation.confirms(at: 106.7), "r2", "and Return then names the new card")
        confirmation.show(nil, answersByKey: false, at: 107)
        XCTAssertFalse(confirmation.armed)
        confirmation.show("r2", answersByKey: true, at: 108)
        XCTAssertNil(confirmation.confirms(at: 108.5), "a card hidden and shown again is read again")
        confirmation.end()
        XCTAssertNil(confirmation.confirms(at: 200))
        XCTAssertNil(confirmation.declines)
    }
}
