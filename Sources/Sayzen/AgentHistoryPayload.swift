import Foundation

/// The assistant raw_content shapes saved in history for agent handoffs and results.
/// Bounds are local persistence guardrails, not limits of the agent CLIs.
enum AgentHistoryPayload {
    enum InvalidField: LocalizedError, Equatable {
        case value(String)
        var errorDescription: String? {
            switch self { case .value(let field): return "Invalid agent history \(field)." }
        }
    }

    static func handoff(agent: String, taskID: String, title: String, brief: String,
                        op: String = "start", refused: String? = nil) throws -> String {
        try validate(agent: agent, taskID: taskID, title: title)
        try bounded(brief, field: "brief", bytes: 65_536)
        guard ["start", "reply"].contains(op) else { throw InvalidField.value("operation") }
        guard refused == nil || refused == "openInApp" else { throw InvalidField.value("refusal") }
        var value: [String: Any] = ["agent": agent, "taskId": taskID, "title": title, "brief": brief, "op": op]
        // A history reader treats ANY non-null value, even false, as refused.
        if let refused { value["refused"] = refused }
        return try json(["agentHandoff": value])
    }

    static func result(agent: String, taskID: String, title: String, outcome: String,
                       summary: Bool, errorKind: String? = nil) throws -> String {
        try validate(agent: agent, taskID: taskID, title: title)
        guard ["finished", "error"].contains(outcome) else { throw InvalidField.value("outcome") }
        if let errorKind {
            guard ["signInNeeded", "rateLimited", "notFound", "crashed", "timedOut", "agent"].contains(errorKind),
                  outcome == "error" else { throw InvalidField.value("error kind") }
        }
        var value: [String: Any] = ["agent": agent, "taskId": taskID, "title": title, "outcome": outcome, "summary": summary]
        if let errorKind { value["errorKind"] = errorKind }
        return try json(["agentResult": value])
    }

    private static func validate(agent: String, taskID: String, title: String) throws {
        guard AgentKind.ids.contains(agent) else { throw InvalidField.value("agent") }
        guard !taskID.isEmpty, taskID.utf8.count <= 256,
              taskID.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              taskID.rangeOfCharacter(from: .controlCharacters) == nil else { throw InvalidField.value("task ID") }
        try bounded(title, field: "title", bytes: 1_024)
    }

    private static func bounded(_ value: String, field: String, bytes: Int) throws {
        guard value.utf8.count <= bytes, !value.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw InvalidField.value(field)
        }
    }

    private static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }
}
