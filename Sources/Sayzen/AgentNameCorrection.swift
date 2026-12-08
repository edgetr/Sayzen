import Foundation

/// Speech recognition sometimes writes the agents' names as other words: "Codex" as "codecs" or "code x", "Claude
/// Code" as "cloud code". Commands route a task by the name the person said, so these are corrected, but only where
/// an agent's name belongs: after "ask", "tell", "have" or "let", after "send it to", or as the first word followed
/// by a comma. Elsewhere "codecs" and
/// "cloud" stay as they are. A misheard Codex only ever becomes Codex and a misheard Claude only Claude, and the
/// real names are never touched, so one agent can't be turned into the other.
enum AgentNameCorrection {
    private struct Variant {
        let words: [String]
        let name: String
        /// Everyday words ("cloud", "codecs") also need what usually follows the name: "to", a comma or the end of
        /// the request.
        let strict: Bool
    }

    private static let variants: [Variant] = {
        let codex: [[String]] = [["codecs"], ["codec"], ["codex"], ["codexs"], ["jodex"], ["godex"], ["codecx"],
                                 ["code", "x"], ["code", "ex"], ["code-x"], ["code-ex"], ["co", "dex"], ["co-dex"]]
        let claudeCode: [[String]] = [["cloud", "code"], ["clod", "code"], ["claud", "code"], ["clawed", "code"], ["claude", "cod"],
                                      ["clode", "code"], ["cloth", "code"]]
        let claude: [[String]] = [["cloud"], ["clod"], ["claud"], ["clawed"], ["clode"]]
        // Longest first, so "cloud code" wins over "cloud".
        return claudeCode.map { Variant(words: $0, name: "Claude Code", strict: false) }
            + codex.map { Variant(words: $0, name: "Codex", strict: ["codec", "codecs"].contains($0.joined())) }
            + claude.map { Variant(words: $0, name: "Claude", strict: true) }
    }()

    /// Words after which an agent's name is expected ("ask Codex to…").
    private static let addressing: Set<String> = ["ask", "tell", "have", "let", "hey"]
    /// "to" introduces the name only after a handing-over verb ("send this to Codex").
    private static let handing: Set<String> = ["send", "sent", "hand", "handed", "give", "pass", "delegate", "forward", "assign", "over", "off"]

    private struct Word {
        let range: Range<String.Index>
        /// Lowercased, with any "'s" removed.
        let stem: String
        /// The "'s" as written, or empty.
        let ending: String
    }

    static func correct(_ text: String) -> String {
        let words = tokenize(text)
        guard !words.isEmpty else { return text }
        var replacements: [(Range<String.Index>, String)] = []
        var index = 0
        while index < words.count {
            guard let (variant, count) = match(at: index, in: words, text: text) else { index += 1; continue }
            let last = words[index + count - 1]
            if isAgentSlot(start: index, count: count, words: words, text: text, strict: variant.strict) {
                // "Ask codex's to fix it" is a mishearing; a possessive elsewhere stays.
                let possessive = !last.ending.isEmpty
                let followedByTo = index + count < words.count && words[index + count].stem == "to"
                let ending = possessive && followedByTo ? "" : normalizedEnding(last.ending)
                replacements.append((words[index].range.lowerBound..<last.range.upperBound, variant.name + ending))
            }
            index += count
        }
        var result = text
        for (range, replacement) in replacements.reversed() { result.replaceSubrange(range, with: replacement) }
        return result
    }

    private static func match(at index: Int, in words: [Word], text: String) -> (Variant, Int)? {
        for variant in variants where index + variant.words.count <= words.count {
            let candidate = words[index..<(index + variant.words.count)]
            guard zip(candidate, variant.words).allSatisfy({ $0.stem == $1 }) else { continue }
            // Only the last word may carry an ending, and the words must be separated by spaces alone.
            guard candidate.dropLast().allSatisfy({ $0.ending.isEmpty }) else { continue }
            let gapsAreSpaces = zip(candidate, candidate.dropFirst()).allSatisfy { left, right in
                text[left.range.upperBound..<right.range.lowerBound].allSatisfy { $0 == " " }
            }
            if gapsAreSpaces { return (variant, variant.words.count) }
        }
        return nil
    }

    private static func isAgentSlot(start: Int, count: Int, words: [Word], text: String, strict: Bool) -> Bool {
        let last = words[start + count - 1]
        let next = start + count < words.count ? words[start + count] : nil
        let previous = start > 0 ? words[start - 1].stem : nil
        let followedByComma = text[last.range.upperBound...].first == ","
        let followedByTo = next?.stem == "to" && next.map { text[last.range.upperBound..<$0.range.lowerBound].allSatisfy { $0 == " " } } == true
        let atEnd = next == nil
        if strict && !(followedByTo || followedByComma || atEnd) { return false }
        if let previous, addressing.contains(previous) { return true }
        if previous == "to" {
            let before = words[max(0, start - 5)..<max(0, start - 1)].map(\.stem)
            if before.contains(where: handing.contains) { return true }
        }
        // "Codecs, fix the tests": the name opening the request, said to the agent.
        return start == 0 && followedByComma
    }

    private static func tokenize(_ text: String) -> [Word] {
        var words: [Word] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index].isLetter || text[index].isNumber else { index = text.index(after: index); continue }
            var end = index
            while end < text.endIndex, text[end].isLetter || text[end].isNumber || "'’-".contains(text[end]) {
                end = text.index(after: end)
            }
            // A trailing apostrophe or hyphen is punctuation, not part of the word.
            while end > index, "'’-".contains(text[text.index(before: end)]) { end = text.index(before: end) }
            words.append(word(text, index..<end))
            index = end
        }
        return words
    }

    private static func word(_ text: String, _ range: Range<String.Index>) -> Word {
        let raw = String(text[range])
        let lower = raw.lowercased(with: Locale(identifier: "en_US_POSIX"))
        if let apostrophe = lower.firstIndex(where: { $0 == "'" || $0 == "’" }) {
            let stem = String(lower[..<apostrophe])
            let ending = String(raw[raw.index(raw.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: apostrophe))...])
            let suffix = String(lower[lower.index(after: apostrophe)...])
            if suffix == "s" { return Word(range: range, stem: stem, ending: ending) }
        }
        return Word(range: range, stem: lower, ending: "")
    }

    /// A curly apostrophe in the kept "'s" becomes a straight one.
    private static func normalizedEnding(_ ending: String) -> String {
        guard let first = ending.first else { return "" }
        return first == "’" ? "'" + ending.dropFirst() : ending
    }
}
