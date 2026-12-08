import AppKit
import ApplicationServices
import Foundation

/// A word the person typed in place of what Sayzen wrote: `heardWord` as dictated, `correctWord` as they typed it.
struct CorrectionCandidate: Equatable {
    let id: String
    let heardWord: String
    let correctWord: String
    let createdAt: Date
}

/// A bounded comparison of the exact insertion span. Any edit outside the span ends it.
struct CorrectionObservation {
    /// How long the span must stand still before it is compared: long enough that a pause mid-word isn't taken
    /// for the finished correction.
    static let settle: TimeInterval = 2
    /// When the span goes away (the message was sent, the field cleared, focus moved), its last version counts if it
    /// stood still this long.
    static let briefSettle: TimeInterval = 0.6
    static let lifetime: TimeInterval = 40

    let insertedText: String
    let prefix: String
    let suffix: String
    let deadline: Date
    private var latest: String
    private var changedAt: Date
    private var compared = false
    private(set) var isActive = true

    init?(insertedText: String, fieldValue: String, insertedRange: NSRange, now: Date = Date()) {
        let value = fieldValue as NSString
        guard !insertedText.isEmpty, insertedText.utf16.count <= 16_000, value.length <= 128_000,
              insertedRange.location >= 0, insertedRange.length == insertedText.utf16.count,
              insertedRange.location <= value.length, insertedRange.length <= value.length - insertedRange.location,
              value.substring(with: insertedRange) == insertedText else { return nil }
        self.insertedText = insertedText
        prefix = value.substring(to: insertedRange.location)
        suffix = value.substring(from: insertedRange.location + insertedRange.length)
        latest = insertedText; changedAt = now; deadline = now.addingTimeInterval(Self.lifetime)
    }

    /// Whether the inserted text began a sentence, so its first capital says nothing about the word.
    var startsSentence: Bool {
        guard let last = prefix.last(where: { !$0.isWhitespace }) else { return true }
        return ".!?:\n".contains(last) || prefix.last?.isNewline == true
    }

    /// Feeds the field's current value (nil when it can no longer be read). Returns the span's edited text when it is
    /// ready to compare with what was inserted; the caller may keep feeding values while `isActive`.
    /// Where the pasted text sits in the field: just before the caret, as a paste leaves it; otherwise its last
    /// occurrence (some apps report the caret late or not at all). Text the app trimmed is found too.
    static func locate(_ inserted: String, in value: String, caret: CFRange?, now: Date = Date()) -> CorrectionObservation? {
        let field = value as NSString
        for text in [inserted, inserted.trimmingCharacters(in: .whitespacesAndNewlines)] where !text.isEmpty {
            let length = (text as NSString).length
            if let caret, caret.length == 0, caret.location >= length, caret.location <= field.length,
               let observation = CorrectionObservation(insertedText: text, fieldValue: value, insertedRange: NSRange(location: caret.location - length, length: length), now: now) {
                return observation
            }
            let range = field.range(of: text, options: .backwards)
            if range.location != NSNotFound, let observation = CorrectionObservation(insertedText: text, fieldValue: value, insertedRange: range, now: now) {
                return observation
            }
        }
        return nil
    }

    /// `typed`: the person pressed a key or clicked just before this value was read. `caret`: where the field's caret
    /// (or the end of its selection) is, when the app says. A change nobody made (a web page's script, a collaborator in
    /// a live document) ends the watch without learning: it would otherwise become a lasting Dictionary replacement
    /// applied to every later dictation. So does a change away from the caret, where a person's typing doesn't land
    /// (a script that waited for any key press to make its own edit).
    mutating func update(fieldValue: String?, ownerMatches: Bool, typed: Bool = true, caret: Int? = nil, now: Date = Date()) -> String? {
        guard isActive else { return nil }
        guard let fieldValue, ownerMatches, now <= deadline, fieldValue.utf16.count <= 128_000,
              fieldValue.hasPrefix(prefix), fieldValue.hasSuffix(suffix) else { return end(now) }
        let length = (fieldValue as NSString).length - prefix.utf16.count - suffix.utf16.count
        guard length >= 0 else { return end(now) }
        let segment = (fieldValue as NSString).substring(with: NSRange(location: prefix.utf16.count, length: length))
        if segment != latest {
            // Emptied (sent or cleared): the version before is the person's last word on it.
            if segment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return end(now) }
            guard typed, caret.map({ Self.touches(caret: $0 - prefix.utf16.count, from: latest, to: segment) }) ?? true else { isActive = false; return nil }
            latest = segment; changedAt = now; compared = false; return nil
        }
        guard !compared, segment != insertedText, now.timeIntervalSince(changedAt) >= Self.settle else { return nil }
        compared = true
        return segment
    }

    /// Whether `caret` (in UTF-16 units from the span's start) is at the part of `new` that differs from `old`, give or
    /// take one: typing leaves the caret just after what it changed, a deletion where the text went. In repeated text
    /// ("the the") the change could be at several places; any of them counts.
    static func touches(caret: Int, from old: String, to new: String) -> Bool {
        let a = Array(old.utf16), b = Array(new.utf16)
        var start = 0
        while start < a.count, start < b.count, a[start] == b[start] { start += 1 }
        var tail = 0
        while tail < a.count - start, tail < b.count - start, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        // The same change read from the end: as far left as the shared ending allows.
        var shared = 0
        while shared < a.count, shared < b.count, a[a.count - 1 - shared] == b[b.count - 1 - shared] { shared += 1 }
        return caret >= min(start, b.count - shared) - 1 && caret <= b.count - tail + 1
    }

    private mutating func end(_ now: Date) -> String? {
        isActive = false
        guard !compared, latest != insertedText, now.timeIntervalSince(changedAt) >= Self.briefSettle else { return nil }
        compared = true
        return latest
    }
}

/// Finds the vocabulary fixes in an edit of dictated text. Only small, near-inline replacements that look like a
/// name or term count; a rewrite, a deletion, an ordinary-word rephrase, a typo or an address teaches nothing.
@MainActor enum CorrectionDiff {
    struct Pair: Equatable { let heard: String; let corrected: String }

    /// Most words on either side of one replacement ("wall plane" → "Volplane" is 2 → 1).
    static let maxSideWords = 3
    /// More separate changes than this, or more than half the words changed (four in a short dictation), is a rewrite.
    static let maxChanges = 3

    /// Words that are never a vocabulary fix, even capitalised: articles, pronouns, conjunctions and the like.
    static let functionWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "if", "so", "of", "to", "in", "on", "at", "by", "for", "with", "from", "as",
        "is", "are", "was", "were", "be", "been", "am", "do", "does", "did", "have", "has", "had", "i", "you", "he", "she",
        "it", "we", "they", "me", "him", "her", "us", "them", "my", "your", "his", "its", "our", "their", "this", "that",
        "these", "those", "not", "no", "yes", "ok", "okay", "hi", "hey", "please", "thanks",
    ]

    private static let wordPattern = try! NSRegularExpression(pattern: "[\\p{L}\\p{N}]+(?:['’\\-][\\p{L}\\p{N}]+)*")
    private struct Token { let text: String; let range: Range<String.Index> }
    private static func tokens(_ text: String) -> [Token] {
        wordPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range, in: text).map { Token(text: String(text[$0]), range: $0) }
        }
    }

    /// `isOrdinary` says whether a lowercase word is an ordinary English word.
    static func corrections(from original: String, to edited: String, startsSentence: Bool = true,
                            isOrdinary: (String) -> Bool) -> [Pair] {
        let a = tokens(original), b = tokens(edited)
        guard !a.isEmpty, a.count <= 400, b.count <= 400 else { return [] }
        let hunks = changes(a.map(\.text), b.map(\.text))
        let changed = hunks.reduce(0) { $0 + max($1.0.count, $1.1.count) }
        guard !hunks.isEmpty, hunks.count <= maxChanges, changed <= max(maxSideWords + 1, a.count / 2) else { return [] }
        var found: [Pair] = []
        for (old, new) in hunks {
            // A deletion or an addition replaces nothing, so there is no misheard word in it.
            guard (1...maxSideWords).contains(old.count), (1...maxSideWords).contains(new.count) else { continue }
            let heardTokens = Array(a[old]), typedTokens = Array(b[new])
            guard !looksLikeAddress(original, heardTokens), !looksLikeAddress(edited, typedTokens) else { continue }
            let heard = heardTokens.map(\.text).joined(separator: " ")
            let corrected = written(edited, typedTokens)
            guard (2...64).contains(heard.count), (2...64).contains(corrected.count),
                  heard.contains(where: \.isLetter), typedTokens.allSatisfy({ $0.text.contains(where: \.isLetter) }) else { continue }
            let heardKey = folded(heard), typedKey = folded(corrected)
            let distance = editDistance(heardKey, typedKey)
            guard distance <= max(2, min(6, Int((Double(max(heardKey.count, typedKey.count)) * 0.45).rounded(.up)))) else { continue }

            let typedWords = typedTokens.map(\.text), heardWords = heardTokens.map(\.text)
            let lower = { (word: String) in word.lowercased() }
            guard !typedWords.allSatisfy({ functionWords.contains(lower($0)) }) else { continue }
            let typedOrdinary = typedWords.map { isOrdinary(lower($0)) }, heardOrdinary = heardWords.map { isOrdinary(lower($0)) }
            let distinctive = typedWords.contains(where: AppBackend.hasDistinctiveCapitals)
            let capitalised = typedTokens.indices.contains { index in
                guard typedTokens[index].text.first?.isUppercase == true else { return false }
                return index > 0 || !sentenceStart(edited, tokens: b, at: new.lowerBound, startsSentence: startsSentence)
            }
            let merged = typedWords.count < heardWords.count && corrected.first?.isUppercase == true
            let unusual = typedOrdinary.contains(false)
            guard distinctive || capitalised || merged || unusual else { continue }
            // "Sayzen" → "Say Zen": splitting an unusual word into ordinary ones is a rephrase.
            if typedWords.count > heardWords.count, !typedOrdinary.contains(false), heardOrdinary.contains(false) { continue }
            // "receive" → "recieve", "a lot" → "alot": a lowercase near-copy of ordinary words is a typo, not a term.
            if !corrected.contains(where: \.isUppercase), unusual, !heardOrdinary.contains(false), distance <= 2 { continue }
            let pair = Pair(heard: heard, corrected: corrected)
            if !found.contains(pair) { found.append(pair) }
        }
        return found
    }

    /// The replaced word ranges, in order, from a longest-common-subsequence alignment of the words.
    static func changes(_ a: [String], _ b: [String]) -> [(Range<Int>, Range<Int>)] {
        var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var result: [(Range<Int>, Range<Int>)] = []
        var i = 0, j = 0, startI = 0, startJ = 0
        func close() { if startI < i || startJ < j { result.append((startI..<i, startJ..<j)) } }
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i] == b[j] { close(); i += 1; j += 1; startI = i; startJ = j }
            else if j < b.count, i == a.count || table[i][j + 1] >= table[i + 1][j] { j += 1 }
            else { i += 1 }
        }
        close()
        return result
    }

    /// The typed words as written: "Node.js" and "Claude Code" keep their joins; anything else is joined by a space.
    private static func written(_ text: String, _ words: [Token]) -> String {
        guard let first = words.first, let last = words.last else { return "" }
        let gaps = zip(words, words.dropFirst()).map { text[$0.range.upperBound..<$1.range.lowerBound] }
        return gaps.allSatisfy({ $0 == " " || $0 == "." || $0 == "-" || $0 == "_" })
            ? String(text[first.range.lowerBound..<last.range.upperBound])
            : words.map(\.text).joined(separator: " ")
    }

    /// Emails, links, paths and domain names, judged on the space-separated chunk around the words.
    private static func looksLikeAddress(_ text: String, _ words: [Token]) -> Bool {
        guard let first = words.first, let last = words.last else { return false }
        var start = first.range.lowerBound, end = last.range.upperBound
        while start > text.startIndex, !text[text.index(before: start)].isWhitespace { start = text.index(before: start) }
        while end < text.endIndex, !text[end].isWhitespace { end = text.index(after: end) }
        let chunk = text[start..<end].lowercased()
        if chunk.contains("@") || chunk.contains("://") || chunk.contains("www.") || chunk.contains("/") || chunk.contains("\\") { return true }
        let trimmed = chunk.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)\"'’”"))
        return [".com", ".net", ".org", ".io", ".dev", ".app", ".co", ".ai", ".tr", ".edu", ".gov"].contains { trimmed.hasSuffix($0) }
    }

    private static func sentenceStart(_ text: String, tokens: [Token], at index: Int, startsSentence: Bool) -> Bool {
        guard index > 0 else { return startsSentence }
        let gap = text[tokens[index - 1].range.upperBound..<tokens[index].range.lowerBound]
        return gap.contains { ".!?:\n".contains($0) || $0.isNewline }
    }

    /// Lowercase letters and digits without accents, so the comparison sees sounds rather than spelling marks.
    static func folded(_ text: String) -> [Character] {
        Array(text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber })
    }

    static func editDistance(_ left: [Character], _ right: [Character]) -> Int {
        var previous = Array(0...right.count)
        for (i, character) in left.enumerated() {
            var next = [i + 1]
            for (j, other) in right.enumerated() { next.append(min(next[j] + 1, previous[j + 1] + 1, previous[j] + (character == other ? 0 : 1))) }
            previous = next
        }
        return previous[right.count]
    }
}

/// Watches only our most recent, confirmed paste while its original AX element keeps focus in the frontmost app, and
/// reports the words the person corrected inside it. It reads nothing else, keeps no field text, and never reads a
/// secure field.
@MainActor final class CorrectionLearning {
    /// Each correction found. The backend adds it to the Dictionary, or keeps it as a suggestion when it can't.
    var onCorrection: ((CorrectionCandidate) -> Void)?
    /// Whether a lowercase word is an ordinary English word. Tests replace it.
    var isOrdinaryWord: (String) -> Bool = CorrectionLearning.spellingDictionaryKnows
    private var watch: Task<Void, Never>?
    private var generation = UUID()
    private var pending: [String: CorrectionCandidate] = [:]

    func cancelObservation() { generation = UUID(); watch?.cancel(); watch = nil }
    /// Whether a key went down or a mouse button was pressed in the last second, anywhere (no permission needed). A
    /// field's value is read every 200 ms, and some apps report an edit a little after the key.
    nonisolated static func personActedRecently(within seconds: CFTimeInterval = 1) -> Bool {
        [CGEventType.keyDown, .leftMouseDown, .rightMouseDown].contains { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < seconds }
    }
    func shutdown() { cancelObservation(); pending.removeAll() }

    /// Watches the text just pasted for the person's corrections. The paste lands a moment after ⌘V is sent, and an
    /// Electron or web app may only describe its text box once it has it, so this first waits (up to 2.5 s) for the
    /// focused field to hold the inserted text, then follows that field.
    func observeInsertion(_ insertedText: String, target: DesktopInsertion.Target) {
        cancelObservation()
        guard AXIsProcessTrusted(), !insertedText.isEmpty else { return }
        let current = generation
        watch = Task { [weak self] in
            var found: (element: AXUIElement, observation: CorrectionObservation)?
            for _ in 0..<25 {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, self.generation == current else { return }
                guard let element = Self.focusedElement(target) ?? target.focusedElement,
                      let value = Self.fieldValue(target: target, element: element),
                      let observation = CorrectionObservation.locate(insertedText, in: value, caret: Self.selectedRange(element)) else { continue }
                found = (element, observation); break
            }
            guard var observation = found?.observation, let element = found?.element else { return }
            var previous: String?
            while !Task.isCancelled, observation.isActive {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, self.generation == current else { return }
                let value = Self.fieldValue(target: target, element: element)
                // The caret matters only when the text changed: asked then, not on every look.
                let caret = value != nil && value != previous ? Self.selectedRange(element).map { Int($0.location + $0.length) } : nil
                previous = value
                guard let edited = observation.update(fieldValue: value, ownerMatches: true, typed: Self.personActedRecently(), caret: caret) else { continue }
                if self.learn(inserted: observation.insertedText, edited: edited, startsSentence: observation.startsSentence) { break }
            }
            if let self, self.generation == current { self.watch = nil }
        }
    }

    /// Proposes every correction in `edited`. Returns whether there was any.
    @discardableResult func learn(inserted: String, edited: String, startsSentence: Bool = true, now: Date = Date()) -> Bool {
        let pairs = CorrectionDiff.corrections(from: inserted, to: edited, startsSentence: startsSentence, isOrdinary: isOrdinaryWord)
        pairs.forEach { propose(heardWord: $0.heard, correctWord: $0.corrected, now: now) }
        return !pairs.isEmpty
    }

    @discardableResult func propose(heardWord: String, correctWord: String, now: Date = Date()) -> CorrectionCandidate? {
        prune(now: now)
        guard heardWord != correctWord, (1...64).contains(heardWord.count), (1...64).contains(correctWord.count),
              correctWord.contains(where: \.isLetter) else { return nil }
        if pending.values.contains(where: { $0.heardWord.caseInsensitiveCompare(heardWord) == .orderedSame && $0.correctWord.caseInsensitiveCompare(correctWord) == .orderedSame }) { return nil }
        let value = CorrectionCandidate(id: UUID().uuidString, heardWord: heardWord, correctWord: correctWord, createdAt: now)
        pending[value.id] = value
        if pending.count > 16, let oldest = pending.values.min(by: { $0.createdAt < $1.createdAt }) { pending.removeValue(forKey: oldest.id) }
        onCorrection?(value); return value
    }
    func candidate(id: String, now: Date = Date()) -> CorrectionCandidate? { prune(now: now); return pending[id] }
    /// The suggestions still waiting for an answer, newest first.
    func candidates(now: Date = Date()) -> [CorrectionCandidate] { prune(now: now); return pending.values.sorted { $0.createdAt > $1.createdAt } }
    func consume(id: String) { pending.removeValue(forKey: id) }
    private func prune(now: Date) { pending = pending.filter { now.timeIntervalSince($0.value.createdAt) <= 300 } }

    /// The system's English spelling dictionary, on this Mac.
    static func spellingDictionaryKnows(_ word: String) -> Bool {
        NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
    }

    /// These reads run on the main thread five times a second. An app that has stopped answering must not hold it
    /// (and with it the key tap) for the system's long default: a read that takes this long is skipped and asked
    /// again at the next look.
    private static let patience: Float = 0.25
    private static func application(_ target: DesktopInsertion.Target) -> AXUIElement {
        let application = AXUIElementCreateApplication(target.application.processIdentifier)
        AXUIElementSetMessagingTimeout(application, patience)
        return application
    }

    /// The target app's focused element now, while it is still the frontmost app.
    private static func focusedElement(_ target: DesktopInsertion.Target) -> AXUIElement? {
        guard !target.application.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier == target.application.processIdentifier else { return nil }
        var focus: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application(target), kAXFocusedUIElementAttribute as CFString, &focus) == .success,
              let focus, CFGetTypeID(focus) == AXUIElementGetTypeID() else { return nil }
        AXUIElementSetMessagingTimeout(focus as! AXUIElement, patience)
        return (focus as! AXUIElement)
    }
    private static func fieldValue(target: DesktopInsertion.Target, element: AXUIElement) -> String? {
        guard !target.application.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier == target.application.processIdentifier else { return nil }
        var focus: CFTypeRef?
        AXUIElementCopyAttributeValue(application(target), kAXFocusedUIElementAttribute as CFString, &focus)
        guard let focus, CFEqual(focus, element) else { return nil }
        AXUIElementSetMessagingTimeout(element, patience)
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        guard subrole as? String != kAXSecureTextFieldSubrole as String else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
              let text = value as? String, text.utf16.count <= 128_000 else { return nil }
        return text
    }
    private static func selectedRange(_ element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return range
    }
}
