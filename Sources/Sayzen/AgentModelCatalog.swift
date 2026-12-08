import Foundation

/// The built-in fallback list and the provider's per-model capabilities are
/// separate inputs. A selected model must not inherit another model's efforts.
struct AgentModelCatalog: Sendable {
    struct Model: Sendable, Equatable {
        let value: String
        let label: String
        let reasoningLevels: [String]
        var object: [String: String] { ["value": value, "label": label] }
    }

    struct Selection {
        let models: [Model]
        let reasoningLevels: [String]
        let model: String?
        let reasoning: String?
        var object: [String: Any] {
            ["models": models.map(\.object), "reasoningLevels": reasoningLevels,
             "model": model as Any? ?? NSNull(), "reasoning": reasoning as Any? ?? NSNull()]
        }
    }

    let agent: String
    let models: [Model]

    init(agent: String, models: [Model]? = nil) {
        self.agent = agent
        self.models = models ?? (agent == "claude" ? Self.claudeModels : [])
    }

    static func codex(result: [String: Any]) -> Self {
        let models = (result["data"] as? [Any] ?? []).compactMap { value -> Model? in
            guard let row = value as? [String: Any],
                  let model = row["model"] as? String ?? row["id"] as? String, !model.isEmpty else { return nil }
            let levels = (row["supportedReasoningEfforts"] as? [Any] ?? []).compactMap {
                ($0 as? [String: Any])?["reasoningEffort"] as? String
            }
            return Model(value: model, label: row["displayName"] as? String ?? model, reasoningLevels: levels)
        }
        return Self(agent: "codex", models: models)
    }

    var defaultReasoningLevels: [String] {
        // T3 Code chooses the model and its reasoning for each thread itself.
        agent == "claude" ? ["low", "medium", "high", "xhigh", "max"] : agent == "codex" ? ["minimal", "low", "medium", "high", "xhigh"] : []
    }

    func resolve(configuredModel: String?, configuredReasoning: String?, taskModel: String? = nil, taskReasoning: String? = nil) -> Selection {
        let configuredModel = normalizedConfiguredModel(configuredModel)
        let effectiveModel = taskModel ?? configuredModel
        var choices = models
        // The run options keep both the configured and the task's own model even
        // when a later provider catalog no longer lists them.
        for value in [configuredModel, taskModel].compactMap({ $0 }) where !choices.contains(where: { Self.byteEqual($0.value, value) }) {
            choices.append(Model(value: value, label: AgentModelLabel.display(value, agent: agent), reasoningLevels: []))
        }
        let levels = reasoningLevels(model: effectiveModel)
        return Selection(models: choices, reasoningLevels: levels, model: effectiveModel,
                         reasoning: canonical(taskReasoning ?? configuredReasoning, in: levels))
    }

    private func reasoningLevels(model: String?) -> [String] {
        var seen = Set<Data>(), levels: [String] = []
        for item in models where model.map({ Self.byteEqual(item.value, $0) }) ?? true {
            for level in item.reasoningLevels where seen.insert(Data(level.utf8)).inserted { levels.append(level) }
        }
        return levels.isEmpty ? defaultReasoningLevels : levels
    }

    private func canonical(_ value: String?, in levels: [String]) -> String? {
        guard let value = Self.nonempty(value) else { return nil }
        let folded = Self.asciiLowercase(value)
        return levels.first { Self.asciiLowercase($0) == folded }
    }

    func normalizedConfiguredModel(_ value: String?) -> String? {
        guard let value = Self.nonempty(value) else { return nil }
        if agent == "claude", let index = ["opus", "sonnet", "haiku", "fable"].firstIndex(where: { Self.asciiLowercase($0) == Self.asciiLowercase(value) }) {
            return Self.claudeModels[index].value
        }
        return value
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = trim(value)
        return trimmed.isEmpty ? nil : trimmed
    }
    /// Trims Unicode White_Space only: U+200B and U+FEFF are not white space and stay.
    static func trim(_ value: String) -> String {
        let scalars = value.unicodeScalars
        var start = scalars.startIndex, end = scalars.endIndex
        while start != end && isWhitespace(scalars[start].value) { start = scalars.index(after: start) }
        while start != end {
            let previous = scalars.index(before: end)
            guard isWhitespace(scalars[previous].value) else { break }
            end = previous
        }
        return String(scalars[start..<end])
    }
    private static func isWhitespace(_ value: UInt32) -> Bool {
        switch value {
        case 0x9...0xd, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000: return true
        default: return false
        }
    }
    private static func asciiLowercase(_ value: String) -> [UInt8] {
        value.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }
    }
    private static func byteEqual(_ left: String, _ right: String) -> Bool { left.utf8.elementsEqual(right.utf8) }
    private static let claudeModels = ["opus", "sonnet", "haiku", "fable"].map {
        Model(value: "claude-\($0)-\($0 == "fable" ? "5-1" : "5-5")",
              label: "Claude \($0.capitalized) \($0 == "fable" ? "5.1" : "5.5")", reasoningLevels: [])
    }
}
