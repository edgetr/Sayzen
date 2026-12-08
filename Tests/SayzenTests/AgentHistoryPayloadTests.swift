import Foundation
import XCTest
@testable import Sayzen

/// The agent records kept in History: a handoff and its result, as typed JSON the History screen parses.
final class AgentHistoryPayloadTests: XCTestCase {
    private func object(_ raw: String, kind: String) throws -> [String: Any] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual(Set(root.keys), [kind])
        return try XCTUnwrap(root[kind] as? [String: Any])
    }

    func testHandoffsAndResultsCarryOnlyKnownFields() throws {
        let brief = "Read \"owned-fixture.txt\"\nÇağrı → done \\ no shell execution"
        let handoff = try object(AgentHistoryPayload.handoff(agent: "claude", taskID: "task-1", title: "Fixture title", brief: brief), kind: "agentHandoff")
        XCTAssertNil(handoff["refused"], "Even false would read back as a refusal")
        XCTAssertEqual(handoff["brief"] as? String, brief)
        let refused = try object(AgentHistoryPayload.handoff(agent: "codex", taskID: "thread:2", title: "", brief: "", op: "reply", refused: "openInApp"), kind: "agentHandoff")
        XCTAssertEqual(refused["refused"] as? String, "openInApp")
        let failed = try object(AgentHistoryPayload.result(agent: "claude", taskID: "task-1", title: "", outcome: "error", summary: false, errorKind: "rateLimited"), kind: "agentResult")
        XCTAssertEqual(failed["errorKind"] as? String, "rateLimited")
    }

    func testInvalidIdentifiersAndValuesAreRefused() throws {
        for agent in ["", "unknown", "claude "] { XCTAssertThrowsError(try AgentHistoryPayload.handoff(agent: agent, taskID: "task", title: "", brief: "")) }
        for taskID in ["", "has space", "line\nbreak", String(repeating: "x", count: 257)] { XCTAssertThrowsError(try AgentHistoryPayload.handoff(agent: "claude", taskID: taskID, title: "", brief: "")) }
        XCTAssertThrowsError(try AgentHistoryPayload.handoff(agent: "claude", taskID: "t", title: "", brief: "", op: "list"))
        XCTAssertThrowsError(try AgentHistoryPayload.handoff(agent: "claude", taskID: "t", title: "", brief: String(repeating: "x", count: 65_537)))
        XCTAssertThrowsError(try AgentHistoryPayload.result(agent: "claude", taskID: "t", title: "", outcome: "done", summary: true))
        XCTAssertThrowsError(try AgentHistoryPayload.result(agent: "claude", taskID: "t", title: "", outcome: "finished", summary: true, errorKind: "crashed"))
    }

    func testHistoryWithoutAgentFieldsStillDecodes() throws {
        let id = UUID()
        let old: [String: Any] = ["id": id.uuidString, "date": 0, "mode": "Command", "text": "Old request", "answer": "Old answer", "duration": 2]
        let entry = try JSONDecoder().decode(HistoryEntry.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(entry.id, id)
        XCTAssertNil(entry.answerRawContent)
        XCTAssertNil(try JSONDecoder().decode(HistoryEntry.self, from: JSONEncoder().encode(entry)).additionalAssistantEntries)
    }

    @MainActor func testABackgroundAgentFailureIsAnAgentResultNotATranscriptionFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-agent-error-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        defer { model.shutdown() }
        model.historyPersistenceWriter = { _ in }
        let session = UUID()
        var item = HistoryEntry(mode: .assistant, text: "Owned task", answer: "Sent", duration: 0)
        item.sessionID = session
        item.answerRawContent = try AgentHistoryPayload.handoff(agent: "codex", taskID: "failed-task", title: "Owned task", brief: "Fixture")
        model.history = [item]
        model.receiveAgentResult(["sessionId": session.uuidString, "taskId": "failed-task", "agent": "codex", "answer": "Usage limit", "outcome": "error", "errorKind": "rateLimited"])
        let stored = try XCTUnwrap(model.history.first?.additionalAssistantEntries?.first)
        XCTAssertFalse(stored.isError)
        let backend = AppBackend(model: model, migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent.sqlite")))
        let response = try await backend.invoke("get_session_detail", ["sessionId": session.uuidString])
        let rows = try XCTUnwrap((response as? [String: Any])?["entries"] as? [[String: Any]])
        let row = try XCTUnwrap(rows.first { $0["id"] as? String == stored.id.uuidString })
        XCTAssertEqual(row["is_error"] as? Bool, false)
        XCTAssertEqual(try object(try XCTUnwrap(row["raw_content"] as? String), kind: "agentResult")["errorKind"] as? String, "rateLimited")
    }

    @MainActor func testATaskStartedInAConversationBelongsToIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-agent-conversation-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        defer { model.shutdown() }
        model.historyPersistenceWriter = { _ in }
        let conversation = UUID()
        model.handsFreeConversation = conversation
        // A quick task can finish while the turn that started it is still answering: its result waits for the turn.
        model.receiveAgentResult(["sessionId": conversation.uuidString, "taskId": "t-conv", "agent": "codex", "answer": "Fixed the island."])
        let started = StoredToolEntry(id: "1", name: AgentToolDefinition.name, arguments: "{}", result: #"{"taskId":"t-conv","op":"start"}"#, status: "completed")
        model.appendConversationTurn(conversation: conversation, said: "Fix the island in Sayzen.", reply: "Started it.", audio: [], tools: [started])
        XCTAssertTrue(model.ownsAgentTaskHistory(sessionID: conversation, taskID: "t-conv"), "Reply in Tasks is allowed")
        XCTAssertFalse(model.ownsAgentTaskHistory(sessionID: conversation, taskID: "another"))
        XCTAssertEqual(model.history.first?.additionalAssistantEntries?.first?.content, "Fixed the island.", "the result joins the turn that started it")
        // History offers a reply to it: the tool call carries the handoff.
        model.history[0].toolEntries = [StoredToolEntry(id: "1", name: AgentToolDefinition.name, arguments: "{}",
            result: #"{"taskId":"t-conv","title":"Fix the island","brief":"Fix the island.","handoff":{"op":"start","agent":"codex","taskId":"t-conv"}}"#, status: "completed")]
        let backend = AppBackend(model: model, migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent.sqlite")))
        let detail = try await backend.invoke("get_session_detail", ["sessionId": conversation.uuidString])
        let tool = try XCTUnwrap(((detail as? [String: Any])?["entries"] as? [[String: Any]])?.first { $0["role"] as? String == "tool" })
        let raw = try XCTUnwrap((tool["raw_content"] as? String)?.data(using: .utf8))
        XCTAssertEqual(((try JSONSerialization.jsonObject(with: raw) as? [String: Any])?["agentHandoff"] as? [String: Any])?["taskId"] as? String, "t-conv")
    }
}
