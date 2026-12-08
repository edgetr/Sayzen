import Foundation

/// The optional context marker is independent of whether this turn used tools.
/// The context retains two recent assistant envelopes and the latest marked
/// assistant, while preserving every ordinary question and answer.
struct CommandConversationTurn: Equatable, Sendable {
    var question: String
    var answer: String
    var toolContext = CommandToolContext()
    var contextPresent = false
}

/// Ordinary retained command turns, kept as full role and content strings. The
/// separate budget for raw tool results is not a four-turn text limit.
enum CommandConversationContext {
    static func request(_ text: String, selectedText: String) -> String {
        selectedText.isEmpty ? text : "Selected text (context):\n<selection>\n\(selectedText.prefix(32_000))\n</selection>\n\nRequest: \(text)"
    }
    static func messages(priorTurns: [CommandConversationTurn], currentContent: [[String: Any]]) -> [[String: Any]] {
        var messages: [[String: Any]] = []
        let threshold = max(0, priorTurns.count - 2)
        let marked = priorTurns.lastIndex(where: \.contextPresent)
        for (index, turn) in priorTurns.enumerated() {
            messages.append(["role": "user", "content": turn.question])
            if index >= threshold || index == marked { messages.append(contentsOf: turn.toolContext.messages) }
            if !turn.answer.unicodeScalars.allSatisfy({ $0.properties.isWhitespace }) {
                messages.append(["role": "assistant", "content": turn.answer])
            }
        }
        messages.append(["role": "user", "content": currentContent])
        return messages
    }

    static func appending(_ turn: CommandConversationTurn, to previous: [CommandConversationTurn]) -> [CommandConversationTurn] {
        // Pruning looks at the markers as they were before this turn's is set.
        let previousMarked = previous.lastIndex(where: \.contextPresent)
        var turns = previous + [turn]
        let threshold = max(0, turns.count - 2)
        for index in 0..<threshold where index != previousMarked {
            turns[index].toolContext = CommandToolContext()
        }
        return turns
    }

    static func compatibilityPrompt(priorTurns: [CommandConversationTurn], current: String) -> String {
        compatibilityPrompt(prior: priorTurns.map { ($0.question, $0.answer) }, current: current)
    }

    static func messages(prior: [(question: String, answer: String)], currentContent: [[String: Any]]) -> [[String: Any]] {
        var messages: [[String: Any]] = []
        for turn in prior {
            messages.append(["role": "user", "content": turn.question])
            if !turn.answer.unicodeScalars.allSatisfy({ $0.properties.isWhitespace }) {
                messages.append(["role": "assistant", "content": turn.answer])
            }
        }
        messages.append(["role": "user", "content": currentContent])
        return messages
    }

    /// Older injected timing fixtures accept a single string rather than a
    /// provider message array. Retain every turn in that compatibility seam too.
    static func compatibilityPrompt(prior: [(question: String, answer: String)], current: String) -> String {
        let earlier = prior.map { "User: \($0.question)\nAssistant: \($0.answer)" }.joined(separator: "\n\n")
        return earlier.isEmpty ? current : "Earlier conversation:\n\(earlier)\n\nCurrent request:\n\(current)"
    }
}
