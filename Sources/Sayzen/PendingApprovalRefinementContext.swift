import Foundation

/// The exchange added to the conversation when a request is cancelled while it waits for a tool approval,
/// so the next question is answered on its own.
enum PendingApprovalRefinementContext {
    static let explanation = "You cancelled that before any tool ran. I'll only answer what you ask next."

    struct Decision: Equatable {
        let request: String
        let appendCancellationPair: Bool
        var clearPendingFields: Bool { appendCancellationPair }
    }

    static func decision(pendingRequest: String?, audioFallback: String, latestUserContent: String?) -> Decision {
        let pending = trim(pendingRequest ?? "")
        let request = pending.isEmpty ? trim(audioFallback) : pending
        // Compared as UTF-8 bytes, not as canonically equivalent Unicode strings
        // or against a separately trimmed previous conversation entry.
        let same = latestUserContent.map { $0.utf8.elementsEqual(request.utf8) } ?? false
        return .init(request: request, appendCancellationPair: !request.isEmpty && !same)
    }

    static func appendingCancellation(_ decision: Decision, to previous: [(question: String, answer: String)]) -> [(question: String, answer: String)] {
        guard decision.appendCancellationPair else { return previous }
        return previous + [(question: decision.request, answer: explanation)]
    }

    static func trim(_ text: String) -> String {
        let scalars = text.unicodeScalars
        var start = scalars.startIndex, end = scalars.endIndex
        while start != end && isNativeWhitespace(scalars[start].value) { start = scalars.index(after: start) }
        while start != end {
            let previous = scalars.index(before: end)
            guard isNativeWhitespace(scalars[previous].value) else { break }
            end = previous
        }
        return String(scalars[start..<end])
    }

    private static func isNativeWhitespace(_ value: UInt32) -> Bool {
        switch value {
        case 0x9...0xd, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000: return true
        default: return false
        }
    }
}
