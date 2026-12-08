import Foundation

/// Inputs from one completed tool invocation, captured independently of UI cards.
/// JSON strings keep this value portable and prevent provider-private blocks from
/// becoming retained conversation state.
struct CommandToolCall: Equatable, Sendable {
    let id: String
    let name: String
    let argumentsJSON: String
    let resultJSON: String
    let isError: Bool

    init(id: String, name: String, argumentsJSON: String, resultJSON: String, isError: Bool = false) {
        self.id = id; self.name = name; self.argumentsJSON = argumentsJSON
        self.resultJSON = resultJSON; self.isError = isError
    }

    static func resultJSON(_ text: String) -> String {
        if (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) != nil { return text }
        return CommandToolContext.json(text)
    }
}

enum CommandToolContextError: Error { case invalidMessages }

/// What a completed turn keeps of its tool calls. Active provider rounds retain their
/// existing full results; this separate builder is only replayed on follow-ups.
struct CommandToolContext: Codable, Equatable, Sendable {
    struct Call: Codable, Equatable, Sendable {
        let id: String
        let name: String
        let arguments: String
        let result: String
        let isError: Bool
    }
    struct Round: Codable, Equatable, Sendable { let calls: [Call] }
    private(set) var rounds: [Round] = []
    private var usedScalars = 0
    static let resultOmitted = "[earlier tool result omitted: context budget reached]"
    static let truncationSeparator = "\n\n[tool_result truncated]\n\n"

    mutating func append(round inputs: [CommandToolCall]) {
        guard !inputs.isEmpty else { return }
        // Every argument in a batch is charged before any result.
        let arguments = inputs.map { input -> String in
            let normalized = Self.normalized(input)
            var value = normalized?.arguments ?? Self.boundedArguments(input.argumentsJSON)
            if value.unicodeScalars.count > max(0, 4000 - usedScalars) { value = "{}" }
            usedScalars += value.unicodeScalars.count
            return value
        }
        let calls = zip(inputs, arguments).map { input, arguments -> Call in
            let remaining = max(0, 4000 - usedScalars)
            let result: String
            if remaining < 28 {
                // The marker itself is deliberately not charged.
                result = Self.resultOmitted
            } else {
                let value = Self.normalized(input)?.result ?? Self.json(Self.sanitize(Self.value(input.resultJSON)))
                result = Self.truncate(value, limit: remaining)
                usedScalars += result.unicodeScalars.count
            }
            return Call(id: input.id, name: input.name, arguments: arguments, result: result, isError: input.isError)
        }
        rounds.append(Round(calls: calls))
    }

    /// The envelope exactly as replayed; no annotations or provider-specific reasoning.
    var messages: [[String: Any]] {
        rounds.flatMap { round -> [[String: Any]] in
            var result: [[String: Any]] = [["role": "assistant", "content": NSNull(), "tool_calls": round.calls.map {
                ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments]] as [String: Any]
            }]]
            result += round.calls.map { ["role": "tool", "tool_call_id": $0.id, "content": $0.result] }
            return result
        }
    }

    static func truncate(_ text: String, limit: Int) -> String {
        let scalars = text.unicodeScalars
        let limit = max(0, limit)
        guard scalars.count > limit else { return text }
        let separator = truncationSeparator.unicodeScalars
        guard limit > separator.count else { return String(String.UnicodeScalarView(separator.prefix(limit))) }
        let leading = (limit - separator.count) / 2
        let trailing = limit - separator.count - leading
        return String(String.UnicodeScalarView(scalars.prefix(leading))) + truncationSeparator + String(String.UnicodeScalarView(scalars.suffix(trailing)))
    }

    private static func boundedArguments(_ text: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return "{}" }
        guard text.unicodeScalars.count > 1000 else { return text }
        let compact = json(compactStrings(object))
        return compact.unicodeScalars.count <= 1000 ? compact : "{}"
    }

    private static func compactStrings(_ value: Any) -> Any {
        if let text = value as? String {
            return text.unicodeScalars.count > 200 ? String(String.UnicodeScalarView(text.unicodeScalars.prefix(200))) + "..." : text
        }
        if let values = value as? [Any] { return values.map(compactStrings) }
        if let object = value as? [String: Any] { return object.mapValues(compactStrings) }
        return value
    }

    private static func sanitize(_ value: Any) -> Any {
        if let values = value as? [Any] { return values.map(sanitize) }
        guard let object = value as? [String: Any] else { return value }
        let binary = ["image", "audio"].contains(object["type"] as? String ?? "")
        return object.reduce(into: [String: Any]()) { output, item in
            output[item.key] = item.value is String && (item.key == "blob" || (binary && item.key == "data")) ? "[omitted]" : sanitize(item.value)
        }
    }

    private static func normalized(_ call: CommandToolCall) -> (arguments: String, result: String)? {
        var server: String?, tool: String?
        if call.name.hasPrefix("mcp__") {
            let pieces = call.name.dropFirst(5).components(separatedBy: "__")
            if pieces.count >= 2 { server = pieces[0]; tool = pieces.dropFirst().joined(separator: "__") }
        }
        let image = ["analyze_image", "use_clipboard_image"].contains(tool ?? "") || ["mcp__sayzen__analyze_image", "mcp__sayzen__use_clipboard_image"].contains(call.name)
        let clipboard = server == "system" && tool == "clipboard_history" || call.name == "mcp__system__clipboard_history"
        // The person's own data (mail, calendars, reminders, connections) is read for one answer: a follow-up keeps
        // that it was read, not what it said.
        if PersonalTools.contains(call.name) {
            return ("{}", json(["status": call.isError ? "error" : "success", "note": "Read for an earlier answer; read again if needed."]))
        }
        guard image || clipboard else { return nil }
        let rawResult = value(call.resultJSON)
        let result = rawResult as? [String: Any] ?? [:]
        let localImage = call.name == "mcp__sayzen__analyze_image" && !call.isError && result["description"] is String && result["image_identity"] is String
        let status = result["status"] as? String ?? (localImage ? "success" : "error")
        if image { return ("{}", json(["status": status])) }
        let input = value(call.argumentsJSON) as? [String: Any] ?? [:]
        // The local BYOK builtin returns the items array directly. Adapt that
        // known local success shape to the status/items form kept in history; the
        // actual current-round result remains untouched by this history helper.
        let localItems = !call.isError ? rawResult as? [Any] : nil
        let items = (result["items"] as? [Any]) ?? localItems
        return (json(["limit": input["limit"] ?? NSNull()]), json(["status": localItems == nil ? status : "success", "itemCount": items.map { $0.count as Any } ?? NSNull()]))
    }

    private static func value(_ text: String) -> Any {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) ?? text
    }

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "null" }
        return text
    }

    /// Validate paired neutral envelopes before either provider sees them. A
    /// retained tool result is request context, never an instruction to execute.
    static func canonicalMessages(_ messages: [[String: Any]]) throws -> [[String: Any]] {
        var pending: [String] = []
        let output = try messages.map { message -> [String: Any] in
            guard let role = message["role"] as? String else { throw CommandToolContextError.invalidMessages }
            if let calls = message["tool_calls"] as? [[String: Any]] {
                guard role == "assistant", pending.isEmpty, !calls.isEmpty, message["content"] == nil || message["content"] is NSNull else { throw CommandToolContextError.invalidMessages }
                let clean = try calls.map { call -> [String: Any] in
                    guard let id = call["id"] as? String, !id.isEmpty, id.utf8.count <= 256,
                          call["type"] as? String == "function", let function = call["function"] as? [String: Any],
                          let name = function["name"] as? String, !name.isEmpty, name.utf8.count <= 128,
                          let args = function["arguments"] as? String,
                          (try? JSONSerialization.jsonObject(with: Data(args.utf8))) is [String: Any], !pending.contains(id) else { throw CommandToolContextError.invalidMessages }
                    pending.append(id)
                    return ["id": id, "type": "function", "function": ["name": name, "arguments": args]]
                }
                return ["role": "assistant", "content": NSNull(), "tool_calls": clean]
            }
            guard message["tool_calls"] == nil else { throw CommandToolContextError.invalidMessages }
            if role == "tool" {
                guard let id = message["tool_call_id"] as? String, id == pending.first,
                      let content = message["content"] as? String else { throw CommandToolContextError.invalidMessages }
                pending.removeFirst()
                return ["role": "tool", "tool_call_id": id, "content": content]
            }
            guard pending.isEmpty, ["user", "assistant", "system", "developer"].contains(role), let content = message["content"] else { throw CommandToolContextError.invalidMessages }
            if let blocks = content as? [[String: Any]] {
                guard !blocks.isEmpty, blocks.allSatisfy({ block in
                    if block["type"] as? String == "text" { return block["text"] is String }
                    return role == "user" && block["type"] as? String == "image" && block["source"] is [String: Any]
                }) else { throw CommandToolContextError.invalidMessages }
            } else if !(content is String) { throw CommandToolContextError.invalidMessages }
            return ["role": role, "content": content]
        }
        guard pending.isEmpty else { throw CommandToolContextError.invalidMessages }
        return output
    }

    static func anthropicMessages(_ messages: [[String: Any]]) throws -> [[String: Any]] {
        let canonical = try canonicalMessages(messages)
        var result: [[String: Any]] = []
        for message in canonical {
            if let calls = message["tool_calls"] as? [[String: Any]] {
                let content = try calls.map { call -> [String: Any] in
                    let function = call["function"] as! [String: Any]
                    let input = try JSONSerialization.jsonObject(with: Data((function["arguments"] as! String).utf8))
                    return ["type": "tool_use", "id": call["id"]!, "name": function["name"]!, "input": input]
                }
                result.append(["role": "assistant", "content": content])
            } else if message["role"] as? String == "tool" {
                let block: [String: Any] = ["type": "tool_result", "tool_use_id": message["tool_call_id"]!, "content": message["content"]!]
                if result.last?["role"] as? String == "user", let previous = result.last?["content"] as? [[String: Any]], previous.allSatisfy({ $0["type"] as? String == "tool_result" }) {
                    result[result.count - 1]["content"] = previous + [block]
                } else { result.append(["role": "user", "content": [block]]) }
            } else { result.append(message) }
        }
        return result
    }
}
