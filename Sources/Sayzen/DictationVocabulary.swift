import Foundation

/// How the Dictionary and Snippets shape a dictation, before and after the AI cleanup.
///
/// Snippets expand wherever their phrase is said: missing an expansion the speaker meant is worse than one too many.
/// Without an AI cleanup that is the result. With one, the cleanup reads the transcript with each phrase marked
/// (`⟦1:my email⟧`) and writes the marker back (`⟦1⟧`) where the saved text goes. Only where the sentence leaves no
/// doubt that the speaker means the thing itself ("check my email", "my email app") does it keep the words, and it
/// must say so (`⟦1 keep: my email⟧`): a marker the reply lost still expands, so a careless reply can't drop one.
/// Sayzen then puts the saved text in place of each marker, character for character; the model never writes it.
/// Dictionary words are put right locally where it is safe without a model (exact spellings and capitals, a word
/// Whisper split or joined differently, a close sound-alike of a distinctive word) and spelled-out letters become
/// capitals, before and after the cleanup, never inside snippet text. There is still one AI call.
enum DictationVocabulary {
    /// A snippet said in this dictation.
    struct Inserted: Equatable, Sendable {
        var trigger: String
        /// The saved text with its {sz.…} tags filled in: what is written.
        var content: String
        /// The saved text as written in Snippets, tags unfilled: what the cleanup is shown, so the clipboard a tag
        /// would bring in is not sent only to judge the sentence.
        var template: String? = nil
    }

    struct Prepared: Equatable, Sendable {
        /// Every phrase expanded: the result when no AI cleanup runs.
        var text: String
        var inserted: [Inserted] = []
        /// The whole dictation was one snippet's phrase: the text is the snippet, and needs no cleanup.
        var isWholeSnippet = false
        /// What the AI cleanup reads: the transcript with each snippet phrase marked, numbered as in `offered`.
        var cleanupInput = ""
        /// The snippets marked in `cleanupInput`; `⟦1⟧` is the first.
        var offered: [Inserted] = []
    }

    // MARK: Snippets

    /// Expands every snippet whose phrase is said, alone or inside a sentence, ignoring capitals, punctuation,
    /// a hyphen ("e-mail") and dotted and dotless i. Longer phrases win over shorter ones they contain.
    /// Also marks each phrase for the cleanup, which decides where the speaker meant the thing itself.
    static func expandSnippets(_ text: String, snippets: [SnippetEntry], context: TextRules.DynamicContext) -> Prepared {
        let usable = snippets.filter { !words($0.trigger).isEmpty }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let whole = usable.first(where: { words($0.trigger) == words(trimmed) && !words(trimmed).isEmpty }) {
            let content = context.expand(whole.content)
            return Prepared(text: content, inserted: [Inserted(trigger: whole.trigger, content: content, template: whole.content)],
                            isWholeSnippet: true, cleanupInput: content)
        }
        var found: [(range: NSRange, snippet: SnippetEntry)] = []
        let source = trimmed as NSString
        for snippet in usable.sorted(by: { words($0.trigger).joined().count > words($1.trigger).joined().count }) {
            guard let regex = triggerExpression(snippet.trigger) else { continue }
            for match in regex.matches(in: trimmed, range: NSRange(location: 0, length: source.length))
            where !found.contains(where: { NSIntersectionRange($0.range, match.range).length > 0 }) {
                found.append((match.range, snippet))
            }
        }
        guard !found.isEmpty else { return Prepared(text: trimmed, cleanupInput: trimmed) }
        // Numbered in reading order, one number per snippet however often it is said.
        var offered: [Inserted] = [], numbers: [UUID: Int] = [:]
        for item in found.sorted(by: { $0.range.location < $1.range.location }) where numbers[item.snippet.id] == nil {
            offered.append(Inserted(trigger: item.snippet.trigger, content: context.expand(item.snippet.content), template: item.snippet.content))
            numbers[item.snippet.id] = offered.count
        }
        // Replaced from the end, so the earlier ranges still hold in both texts.
        var result = trimmed, marked = trimmed, inserted: [Inserted] = []
        for item in found.sorted(by: { $0.range.location > $1.range.location }) {
            guard let range = Range(item.range, in: result), let markedRange = Range(item.range, in: marked),
                  let number = numbers[item.snippet.id] else { continue }
            let snippet = offered[number - 1]
            result.replaceSubrange(range, with: snippet.content)
            marked.replaceSubrange(markedRange, with: marker(number, spoken: source.substring(with: item.range)))
            if !inserted.contains(where: { $0.content == snippet.content }) { inserted.insert(snippet, at: 0) }
        }
        return Prepared(text: result, inserted: inserted, cleanupInput: marked, offered: offered)
    }

    /// The phrase as a pattern: its words in order, with spaces or dashes (or nothing) between them, and an optional
    /// dash inside a word.
    static func triggerExpression(_ trigger: String) -> NSRegularExpression? {
        let parts = words(trigger)
        guard !parts.isEmpty else { return nil }
        let body = parts.map { word in
            word.map { character -> String in
                "iıİI".contains(character) ? "[iıİI]" : NSRegularExpression.escapedPattern(for: String(character))
            }.joined(separator: "\\p{Pd}?")
        }.joined(separator: "[\\s\\p{Pd}]*")
        return try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{M}\\p{N}])" + body + "(?![\\p{L}\\p{M}\\p{N}])", options: [.caseInsensitive])
    }

    /// The letters-and-digits words of a phrase, lowercased: what two spellings of the same phrase share.
    static func words(_ text: String) -> [String] {
        text.precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "ı", with: "i").replacingOccurrences(of: "i̇", with: "i")
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
    }

    // MARK: Snippet markers

    /// How a snippet phrase is marked for the cleanup: its number and the words as heard.
    static func marker(_ number: Int, spoken: String) -> String {
        "⟦\(number):" + spoken.replacingOccurrences(of: "⟦", with: "").replacingOccurrences(of: "⟧", with: "") + "⟧"
    }

    /// A marker as the cleanup writes it back: `⟦1⟧`, the marked form `⟦1:my email⟧` left as it was, or
    /// `⟦1 keep: my email⟧` where the words stay.
    nonisolated(unsafe) private static let markerExpression = try! NSRegularExpression(pattern: "⟦\\s*(\\d{1,3})\\s*(keep)?\\s*(?::([^⟧]*))?⟧", options: [.caseInsensitive])

    /// Rebuilds `text` marker by marker: `words` maps the text between markers, `marker` maps each marker (its number,
    /// the phrase it carried, if any, and whether the cleanup asked to keep the words).
    static func mapMarkers(_ text: String, words transformWords: (String) -> String, marker transformMarker: (Int, String?, Bool) -> String) -> String {
        let source = text as NSString
        var result = "", last = 0
        for match in markerExpression.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += transformWords(source.substring(with: NSRange(location: last, length: match.range.location - last)))
            let phrase = match.range(at: 3).location == NSNotFound ? nil : source.substring(with: match.range(at: 3))
            result += transformMarker(Int(source.substring(with: match.range(at: 1))) ?? 0, phrase?.trimmingCharacters(in: .whitespaces),
                                      match.range(at: 2).location != NSNotFound)
            last = match.range.location + match.range.length
        }
        return result + transformWords(source.substring(from: last))
    }

    /// The cleaned text with each marker replaced by its snippet's saved text, exactly. `transform` (the local
    /// Dictionary pass) runs only on the words around them, never on saved text the model wrote out itself.
    /// A marker with an unknown number, or one the cleanup asked to keep, keeps the words it carried. A snippet whose
    /// marker the reply lost altogether expands wherever its phrase still stands, as it would without a cleanup.
    static func fillMarkers(_ text: String, offered: [Inserted], _ transform: (String) -> String) -> String {
        let contents = offered.map(\.content)
        var seen = Set<Int>()
        var result = mapMarkers(text, words: { outside(contents, in: $0, transform) }, marker: { number, phrase, keep in
            seen.insert(number)
            guard offered.indices.contains(number - 1), !keep else { return phrase.map(transform) ?? "" }
            return offered[number - 1].content
        })
        for (index, snippet) in offered.enumerated() where !seen.contains(index + 1) {
            guard let regex = triggerExpression(snippet.trigger) else { continue }
            result = outside(contents, in: result) { part in
                regex.stringByReplacingMatches(in: part, range: NSRange(part.startIndex..., in: part), withTemplate: NSRegularExpression.escapedTemplate(for: snippet.content))
            }
        }
        return result
    }

    /// Applies `transform` to the text around the snippet text, which stays exactly as inserted.
    static func outside(_ protected: [String], in text: String, _ transform: (String) -> String) -> String {
        let keep = protected.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        guard let first = keep.compactMap({ content in text.range(of: content).map { (content, $0) } }).min(by: { $0.1.lowerBound < $1.1.lowerBound }) else {
            return transform(text)
        }
        let before = String(text[..<first.1.lowerBound]), after = String(text[first.1.upperBound...])
        return transform(before) + first.0 + outside(keep, in: after, transform)
    }

    // MARK: Dictionary words, locally

    /// The words the local pass may write: the Dictionary's own words, and project names whose spelling no ordinary
    /// word has (AppBackend.vocabulary gives the others no spoken form, so "Glide" never rewrites "glide").
    static func localTerms(_ vocabulary: [VocabularyEntry]) -> [String] {
        var seen = Set<String>(), terms: [String] = []
        for entry in vocabulary where !entry.spoken.isEmpty && !entry.written.isEmpty {
            let written = cleaned(entry.written)
            if !written.isEmpty, seen.insert(written.lowercased()).inserted { terms.append(written) }
        }
        return terms
    }

    /// Writes Dictionary words exactly as they are spelled: the stated spellings ("selin idin" is "Selin Aydın"), any
    /// capitals ("volplane"), a word split or joined differently ("vol plane", "Vol-plane", "say zen"), and, for a long
    /// enough single word, a close sound-alike ("wall plane", "Wallplane" for "Volplane").
    static func applyDictionary(_ text: String, vocabulary: [VocabularyEntry]) -> String {
        var result = text
        for entry in vocabulary where !entry.spoken.isEmpty {
            let pattern = "(?<![\\p{L}\\p{N}_])" + NSRegularExpression.escapedPattern(for: entry.spoken) + "(?![\\p{L}\\p{N}_])"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: NSRegularExpression.escapedTemplate(for: entry.written))
        }
        return SoundAlike.correct(result, terms: localTerms(vocabulary))
    }

    /// Collapsed whitespace, composed characters (as AppBackend stores Dictionary words).
    private static func cleaned(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping
    }

    // MARK: The cleanup's instructions

    /// The most Dictionary words the cleanup is told; hand-written words come first, then project names.
    static let promptTermLimit = 150

    /// What the cleanup is told about snippet markers. Expanding is the default; the words stay only where the sentence
    /// is unmistakably about the thing itself. The examples are the fixed set the tests and the live check use.
    static func snippetInstructions(_ offered: [Inserted]) -> String {
        let list = offered.enumerated().map { index, snippet in
            let saved = (snippet.template ?? snippet.content).replacingOccurrences(of: "\n", with: " ")
            return "⟦\(index + 1)⟧ phrase \"\(snippet.trigger)\", saved text: \(saved.count > 160 ? String(saved.prefix(160)) + "…" : saved)"
        }
        return """
        Snippets. The speaker saved some phrases as shortcuts for longer text. In the transcript each one is marked with a number and the words as heard, like ⟦1:my email⟧:
        \(list.joined(separator: "\n"))
        For each marked phrase, write only its marker, ⟦1⟧, in its place; Sayzen puts the saved text there. This is the default. Write the marker whenever the speaker could want the saved text there, including when the phrase is said on its own, given, sent to, used, or named as a contact: "use my email", "send it to my email", "it's my email", "you can reach me at my email", "my email is below".
        Only when the sentence leaves no doubt that the speaker means the thing itself, not its saved text, keep the words, and say so by writing the marker with the word keep and the words, cleaned up: ⟦1 keep: my email⟧. For example "check my email", "my email app is slow", "it's somewhere in my email inbox". If you are unsure, write ⟦1⟧.
        Every marker in the transcript must appear in your reply, as ⟦1⟧ or with keep; a marker left out is filled with the saved text. Never write a snippet's saved text yourself, never change a marker's number, and never add a marker where the transcript has none.
        """
    }

    /// What the cleanup is told about the Dictionary, spelled letters and the snippets said.
    static func cleanupInstructions(vocabulary: [VocabularyEntry], snippets offered: [Inserted] = []) -> String {
        stableInstructions(vocabulary: vocabulary) + snippetContext(offered)
    }

    /// The snippets said, which change with every dictation; empty when none was said.
    static func snippetContext(_ offered: [Inserted]) -> String {
        offered.isEmpty ? "" : "\n\n" + snippetInstructions(offered)
    }

    /// The Dictionary and spelled letters: the same from one dictation to the next.
    private static func stableInstructions(vocabulary: [VocabularyEntry]) -> String {
        var order: [String] = [], heard: [String: [String]] = [:]
        for entry in vocabulary {
            let written = cleaned(entry.written)
            guard !written.isEmpty else { continue }
            if heard[written] == nil { heard[written] = []; order.append(written) }
            let spoken = cleaned(entry.spoken)
            if !spoken.isEmpty, spoken.lowercased() != written.lowercased(), !heard[written]!.contains(spoken) { heard[written]!.append(spoken) }
        }
        var sections: [String] = []
        if !order.isEmpty {
            var lines: [String] = [], length = 0
            for word in order.prefix(promptTermLimit) {
                let line = "- " + word + (heard[word]!.isEmpty ? "" : " (heard as: " + heard[word]!.joined(separator: ", ") + ")")
                guard length + line.count <= 6_000 else { break }
                lines.append(line); length += line.count
            }
            sections.append("""
            The speaker's dictionary. Write these words exactly as listed, with the same capitals, accents and spacing, every time they occur. Speech recognition often mishears them as ordinary words or splits them into several ("wall plane" for "Volplane"). Where a word or phrase in the transcript sounds like one of them and fits the sentence, replace it with the dictionary word.
            \(lines.joined(separator: "\n"))
            """)
        }
        sections.append("When the speaker names a letter or spells something out letter by letter, write the letters as capitals (\"the letter V\", not \"the letter we\").")
        return sections.joined(separator: "\n\n")
    }

    /// The cleanup's system prompt: the formatting instructions, then the Dictionary and the snippets said.
    static func cleanupSystem(_ base: String, vocabulary: [VocabularyEntry], snippets offered: [Inserted] = []) -> String {
        let parts = cleanupSystemParts(base, vocabulary: vocabulary, snippets: offered)
        return parts.stable + parts.context
    }

    /// The same prompt in two parts: what stays the same across dictations (cached), then the snippets said.
    static func cleanupSystemParts(_ base: String, vocabulary: [VocabularyEntry], snippets offered: [Inserted] = []) -> (stable: String, context: String) {
        (base + "\n\n" + stableInstructions(vocabulary: vocabulary), snippetContext(offered))
    }
}

// MARK: Sound-alikes

/// Matches a Dictionary word against what Whisper wrote for it. Exact matches ignore capitals, accents, spaces and
/// hyphens. A sound-alike must have the same consonant skeleton (v, w and f alike, b and p, d and t, …), be close in
/// spelling, and be one or two words for a single long word: "wall plane" and "Wallplane" become "Volplane", while
/// "roleplaying" or "the planes" stay as they are.
enum SoundAlike {
    private struct Term {
        let written: String
        let letters: String
        let key: String
        let singleWord: Bool
    }
    private struct Word {
        let range: Range<String.Index>
        let stem: Range<String.Index>
    }

    static func correct(_ text: String, terms rawTerms: [String]) -> String {
        let terms = rawTerms.compactMap { written -> Term? in
            let letters = fold(written)
            guard letters.count >= 3 else { return nil }
            return Term(written: written, letters: letters, key: key(letters), singleWord: !written.contains(where: \.isWhitespace))
        }
        guard !terms.isEmpty else { return text }
        let words = tokens(text)
        guard !words.isEmpty else { return text }
        var output = "", cursor = text.startIndex, index = 0
        while index < words.count {
            var replaced = false
            search: for pass in 0..<2 {
                for length in stride(from: min(3, words.count - index), through: 1, by: -1) {
                    let window = Array(words[index..<(index + length)])
                    guard joinable(window, in: text) else { continue }
                    let candidate = text[window.first!.range.lowerBound..<window.last!.stem.upperBound]
                    let letters = fold(String(candidate)), sound = pass == 1 && length <= 2 ? key(letters) : ""
                    for term in terms where matches(term, letters: letters, sound: sound, words: length, pass: pass) {
                        guard String(candidate) != term.written else { break search }
                        output += text[cursor..<window.first!.range.lowerBound] + term.written
                        cursor = window.last!.stem.upperBound
                        index += length; replaced = true
                        break search
                    }
                }
            }
            if !replaced { index += 1 }
        }
        return output + text[cursor...]
    }

    /// Pass 0 is an exact match of the letters; pass 1 a sound-alike.
    private static func matches(_ term: Term, letters: String, sound: String, words: Int, pass: Int) -> Bool {
        if pass == 0 {
            guard letters == term.letters else { return false }
            // Joining words is only safe for a word long enough not to arise by chance ("a pp" is not "App").
            return words == 1 || term.letters.count >= 5
        }
        guard term.singleWord, words <= 2, term.letters.count >= 5, term.key.count >= 4, letters != term.letters,
              abs(letters.count - term.letters.count) <= 3, sound == term.key else { return false }
        return distance(letters, term.letters) <= max(2, term.letters.count * 2 / 5)
    }

    /// Words with only spaces or a single hyphen between them can be one word said apart.
    private static func joinable(_ window: [Word], in text: String) -> Bool {
        for (left, right) in zip(window, window.dropFirst()) {
            guard left.stem == left.range else { return false } // "Sayzen'in plane": a suffix ends the name
            let gap = text[left.range.upperBound..<right.range.lowerBound]
            guard gap.count <= 3, gap.allSatisfy({ $0 == " " || $0 == "-" }), gap.filter({ $0 == "-" }).count <= 1 else { return false }
        }
        return true
    }

    /// The words of `text`. A suffix after an apostrophe ("Volplane's") is not part of the name.
    private static func tokens(_ text: String) -> [Word] {
        guard let regex = try? NSRegularExpression(pattern: "[\\p{L}\\p{M}\\p{N}]+(?:['’][\\p{L}\\p{M}\\p{N}]+)*") else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let stemEnd = text[range].firstIndex(where: { $0 == "'" || $0 == "’" }) ?? range.upperBound
            return Word(range: range, stem: range.lowerBound..<stemEnd)
        }
    }

    /// Lowercase letters and digits only, accents and dotless i folded to their plain Latin form.
    static func fold(_ text: String) -> String {
        let lowered = text.replacingOccurrences(of: "ı", with: "i").replacingOccurrences(of: "İ", with: "i")
        let folded = lowered.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return String(folded.filter { $0.isLetter || $0.isNumber })
    }

    /// The consonant skeleton: sounds Whisper confuses share a letter, vowels count only at the start, and repeats
    /// collapse. "volplane" and "wallplane" are both FLPLN.
    static func key(_ letters: String) -> String {
        let characters = Array(letters)
        var key: [Character] = []
        for (index, character) in characters.enumerated() {
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            let sound: Character?
            switch character {
            case "a", "e", "i", "o", "u", "y": sound = index == 0 ? "A" : nil
            case "p": sound = next == "h" ? "F" : "P"
            case "b": sound = "P"
            case "f", "v", "w": sound = "F"
            case "c", "k", "q", "g": sound = "K"
            case "s", "z", "x", "j": sound = "S"
            case "d", "t": sound = "T"
            case "m", "n": sound = "N"
            case "h": sound = nil
            default: sound = character.isLetter || character.isNumber ? Character(character.uppercased()) : nil
            }
            if let sound, sound != key.last { key.append(sound) }
        }
        return String(key)
    }

    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return previous[b.count]
    }
}

// MARK: Spelled letters

/// Letters said on their own are written as capitals: "plan b" is "plan B", "v o l" is "V O L", and a letter named
/// after "the letter" is the capital even when Whisper heard a word: "the letter we" is "the letter V".
enum SpelledLetters {
    /// Words Whisper writes for a letter's name.
    static let names: [String: String] = {
        var names: [String: String] = [:]
        let table: [(String, [String])] = [
            ("A", ["a", "ay"]), ("B", ["b", "bee", "be"]), ("C", ["c", "see", "sea", "cee"]), ("D", ["d", "dee"]), ("E", ["e"]),
            ("F", ["f", "ef", "eff"]), ("G", ["g", "gee"]), ("H", ["h", "aitch"]), ("I", ["i", "eye"]), ("J", ["j", "jay"]),
            ("K", ["k", "kay"]), ("L", ["l", "el", "ell"]), ("M", ["m", "em"]), ("N", ["n", "en"]), ("O", ["o", "oh"]),
            ("P", ["p", "pee", "pea"]), ("Q", ["q", "cue", "queue"]), ("R", ["r", "are", "ar"]), ("S", ["s", "ess", "es"]),
            ("T", ["t", "tee", "tea"]), ("U", ["u", "you"]), ("V", ["v", "vee", "we", "wee"]),
            ("W", ["w", "double you", "double u"]), ("X", ["x", "ex"]), ("Y", ["y", "why", "wye"]), ("Z", ["z", "zee", "zed"]),
        ]
        for (letter, spoken) in table { for word in spoken { names[word] = letter } }
        return names
    }()

    static func apply(_ text: String) -> String {
        var result = named(text)
        result = sequences(result)
        result = single(result)
        return result
    }

    private static var alternatives: String {
        names.keys.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
    }

    /// "the letter v" → "the letter V"; "the letter we." → "the letter V.". A word that sounds like a letter counts
    /// only where it can't be a word: after "the letter" at the end of a phrase ("the letter we sent" is left alone).
    private static func named(_ text: String) -> String {
        var result = text
        let rules: [(pattern: String, group: Int)] = [
            ("(?<![\\p{L}])(?:the|capital)\\s+letter\\s+(\\p{L})(?![\\p{L}\\p{N}'’])", 1),
            ("(?<![\\p{L}])(?:the|capital)\\s+letter\\s+(" + alternatives + ")(?=\\s*(?:[.,;:!?)\"”]|$))", 1),
        ]
        for rule in rules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: .caseInsensitive) else { continue }
            for match in regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
                guard let range = Range(match.range(at: rule.group), in: result) else { continue }
                let spoken = String(result[range])
                guard let letter = names[spoken.lowercased()]
                        ?? (spoken.count == 1 ? spoken.uppercased() : nil) else { continue }
                result.replaceSubrange(range, with: letter)
            }
        }
        return result
    }

    /// Three or more single letters in a row ("v o l", "v-o-l-p"), or two joined by a hyphen ("v-o"), are spelling.
    private static func sequences(_ text: String) -> String {
        let letter = "[a-z]"
        let pattern = "(?<![\\p{L}\\p{N}'’])" + letter + "(?:(?:[ .]+|\\s*-\\s*)" + letter + "){2,}(?![\\p{L}\\p{N}'’])|(?<![\\p{L}\\p{N}'’])" + letter + "-" + letter + "(?![\\p{L}\\p{N}'’-])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return text }
        var result = text
        for match in regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: result[range].uppercased())
        }
        return result
    }

    /// A lone consonant letter ("plan b", "vitamin d") is a capital. Vowels are left alone: "a", "o" and "e" are
    /// words in English, and so is a unit after a number ("200 g").
    private static func single(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}'’.@/\\\\_-])([bcdfghjklmnpqrstvwxyz])(?![\\p{L}\\p{N}'’@/\\\\_-]|\\.[\\p{L}\\p{N}])") else { return text }
        var result = text
        for match in regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
            guard let range = Range(match.range(at: 1), in: result) else { continue }
            let before = result[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            if let last = before.last, last.isNumber { continue }
            result.replaceSubrange(range, with: result[range].uppercased())
        }
        return result
    }
}
