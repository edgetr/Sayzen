import Foundation
import NaturalLanguage
import os
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Which model cleans up a dictation: Apple's on-device model (Apple Intelligence, free, no key) or the person's AI
/// provider. Saved as `cleanup_engine`; on-device is the default. Commands and the Assistant always use the provider.
enum CleanupEngine: String, CaseIterable, Sendable {
    case onDevice = "on_device", provider

    /// A saved value, or the default when nothing (or something unknown) is saved.
    init(saved: String?) { self = saved.flatMap(CleanupEngine.init(rawValue:)) ?? .onDevice }
}

/// Whether the on-device model can run here, and if not, why, in the words the interface translates.
struct OnDeviceAvailability: Equatable, Sendable {
    let available: Bool
    /// "unsupported_os" (before macOS 26), "device_not_eligible", "not_enabled" (Apple Intelligence is off),
    /// "not_ready" (its model is still downloading) or "unsupported_platform"; nil when available.
    let reason: String?

    static let ready = OnDeviceAvailability(available: true, reason: nil)
    static func unavailable(_ reason: String) -> OnDeviceAvailability { OnDeviceAvailability(available: false, reason: reason) }

    var payload: [String: Any] { ["available": available, "reason": reason as Any? ?? NSNull()] }
}

/// The look of the place the text goes to, as the on-device instructions need it (FormattingRules.Resolved).
struct CleanupLook: Equatable, Sendable {
    var style = "formal"
    var category: FormattingCategory? = nil
    var markdown = false
    var custom = ""
}

/// Apple's on-device model, behind a seam tests replace. Every request gets its own session, so nothing one
/// dictation said reaches the next.
struct OnDeviceModel: Sendable {
    var availability: @Sendable () -> OnDeviceAvailability
    /// The model's context window in tokens: instructions, the text and the reply together.
    var contextSize: @Sendable () -> Int = { 4096 }
    /// Tokens in instructions (`true`) or a prompt (`false`); nil where the system can't count them (before 26.4).
    var tokenCount: @Sendable (_ text: String, _ instructions: Bool) async -> Int? = { _, _ in nil }
    /// Loads the model and the instructions ahead of a request, at least a second before it.
    var prewarm: @Sendable (_ instructions: String) -> Void = { _ in }
    /// One request in a new session: the instructions, the prompt, and the most tokens the reply may have.
    var respond: @Sendable (_ instructions: String, _ prompt: String, _ maximumTokens: Int) async throws -> String

    static func unavailable(_ reason: String) -> OnDeviceModel {
        OnDeviceModel(availability: { .unavailable(reason) }, respond: { _, _, _ in throw CancellationError() })
    }

    /// The system's model, where this Mac has one.
    static var system: OnDeviceModel {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) { return SystemOnDeviceModel.service }
        #endif
        return .unavailable("unsupported_os")
    }
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
private enum SystemOnDeviceModel {
    /// Content transformation: permissive guardrails keep the model from refusing to write down what someone said.
    static func model() -> SystemLanguageModel { SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations) }

    static let service = OnDeviceModel(
        availability: {
            switch model().availability {
            case .available: return .ready
            case .unavailable(.deviceNotEligible): return .unavailable("device_not_eligible")
            case .unavailable(.appleIntelligenceNotEnabled): return .unavailable("not_enabled")
            case .unavailable(.modelNotReady): return .unavailable("not_ready")
            case .unavailable: return .unavailable("not_ready")
            }
        },
        contextSize: { model().contextSize },
        tokenCount: { text, instructions in
            guard #available(macOS 26.4, *) else { return nil }
            // A place's instructions are the same from one dictation to the next: counted once.
            if instructions, let known = counted.withLock({ $0[text] }) { return known }
            let model = model()
            let count = instructions ? try? await model.tokenCount(for: Instructions(text)) : try? await model.tokenCount(for: Prompt(text))
            if instructions, let count { counted.withLock { if $0.count >= 16 { $0.removeAll() }; $0[text] = count } }
            return count
        },
        prewarm: { instructions in
            let session = LanguageModelSession(model: model(), instructions: instructions)
            session.prewarm()
            prepared.withLock { $0 = Prepared(instructions: instructions, session: session) }
        },
        respond: { instructions, prompt, maximumTokens in
            // The session the key press prepared answers, once: measured on Apple's model, it replies about a fifth
            // sooner than a new session with the same instructions, with the same words (greedy sampling). Anything
            // else (a later piece of a long dictation, a meeting's notes) gets a session of its own, as before.
            let ready = prepared.withLock { held -> LanguageModelSession? in
                guard let match = held, match.instructions == instructions else { return nil }
                held = nil
                return match.session
            }
            let session = ready ?? LanguageModelSession(model: model(), instructions: instructions)
            let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maximumTokens)
            return try await session.respond(to: prompt, options: options).content
        }
    )

    private struct Prepared: @unchecked Sendable { let instructions: String; let session: LanguageModelSession }
    private static let prepared = OSAllocatedUnfairLock<Prepared?>(initialState: nil)
    private static let counted = OSAllocatedUnfairLock(initialState: [String: Int]())
}
#endif

/// Dictation cleanup with Apple's on-device model. It is small, so it gets short instructions (OnDeviceCleanupPrompt),
/// long dictations go in pieces that fit its context, and every reply is checked: one that lost or invented a snippet
/// marker, answered the speaker instead of writing them down, or left out what they said is replaced by the piece as
/// heard, which the local rules then finish. Nothing here fails a dictation: every error becomes that fallback.
enum OnDeviceCleanup {
    private static let log = Logger(subsystem: "com.sayzen.mac", category: "cleanup")

    /// Room kept free in the context for the prompt's wrapping and the reply's end.
    static let reserve = 96
    /// The most tokens of speech one request carries: longer pieces make the small model restructure and summarize.
    static let pieceLimit = 240

    struct Outcome: Equatable, Sendable {
        /// The cleaned text, with bare snippet markers (⟦1⟧), ready for TextRules.finish.
        var text: String
        /// How many pieces the text went in, and how many of them fell back to the words as heard.
        var pieces: Int
        var fallbacks: Int
        /// Why the fallbacks happened ("markers", "added", "shortened", "error:…"), for logs and the evaluation.
        var reasons: [String] = []
        /// What the model wrote for each piece, unwrapped and before the check: only for the evaluation.
        var replies: [String] = []
    }

    /// The speech wrapped as the instructions describe it.
    static func prompt(_ text: String) -> String { "<transcript>\n\(text)\n</transcript>" }

    static func clean(_ input: String, instructions: String, model: OnDeviceModel, dictionary: [String] = []) async throws -> Outcome {
        // Snippet markers go in bare, ⟦1⟧: the model only copies them, and each becomes its saved text wherever it was
        // said, as without a cleanup. Judging where the speaker meant the words themselves is beyond a small model.
        let text = bareMarkers(input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return Outcome(text: input, pieces: 0, fallbacks: 0) }
        let instructionTokens = await model.tokenCount(instructions, true) ?? estimate(instructions)
        // Characters per token for this text, measured once where the system can count, otherwise English's usual.
        let measured = await model.tokenCount(prompt(text), false)
        let perToken = measured.map { max(1.5, Double(text.count) / Double(max(1, $0))) } ?? 3.2
        let tokens = { (piece: String) in Int((Double(piece.count) / perToken).rounded(.up)) }
        // The reply is about as long as the speech; lists and punctuation add a little.
        let room = (model.contextSize() - instructionTokens - reserve) * 10 / 23
        let limit = max(48, min(pieceLimit, room))
        let pieces = split(text, maximumTokens: limit, tokens: tokens)
        var outcome = Outcome(text: "", pieces: pieces.count, fallbacks: 0)
        var written: [String] = []
        for piece in pieces {
            switch try await attempt(piece, instructions: instructions, model: model, dictionary: dictionary, tokens: tokens(piece), outcome: &outcome) {
            case .written(let result): written.append(result)
            case .failed(let reason):
                // A long piece the model mishandled gets one more try as two shorter ones; a half that fails again
                // stays as heard.
                let halves = tokens(piece) > 96 ? split(piece, maximumTokens: tokens(piece) / 2 + 1, tokens: tokens) : []
                guard halves.count == 2 else {
                    outcome.fallbacks += 1; outcome.reasons.append(reason); written.append(piece); continue
                }
                for half in halves {
                    switch try await attempt(half, instructions: instructions, model: model, dictionary: dictionary, tokens: tokens(half), outcome: &outcome) {
                    case .written(let result): written.append(result)
                    case .failed(let reason): outcome.fallbacks += 1; outcome.reasons.append(reason); written.append(half)
                    }
                }
            }
        }
        if outcome.fallbacks > 0 {
            log.notice("On-device cleanup kept \(outcome.fallbacks, privacy: .public) of \(outcome.pieces, privacy: .public) pieces as heard: \(outcome.reasons.joined(separator: ", "), privacy: .public)")
        }
        outcome.text = join(written)
        return outcome
    }

    private enum Attempt { case written(String), failed(String) }

    /// One request for one piece, and its reply checked. A reply that fails only for a block the model added at its end
    /// (the points again as a list or summary) loses that block.
    private static func attempt(_ piece: String, instructions: String, model: OnDeviceModel, dictionary: [String], tokens: Int,
                                outcome: inout Outcome) async throws -> Attempt {
        try Task.checkCancellation()
        do {
            let reply = try await withTimeout(seconds: 6 + Double(tokens) / 25) {
                try await model.respond(instructions, prompt(piece), tokens * 2 + 64)
            }
            var result = tidyLists(settleQuestionMarks(unwrap(reply), heard: piece))
            outcome.replies.append(result)
            var problem = check(input: piece, output: result, dictionary: dictionary)
            while problem == "added", let shorter = droppingLastBlock(result) {
                let next = check(input: piece, output: shorter, dictionary: dictionary)
                guard next == nil || next == "added" else { break }
                result = shorter; problem = next
            }
            return problem.map(Attempt.failed) ?? .written(result)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failed("error:" + describe(error))
        }
    }

    /// Lists as FormattingPrompt.listForm writes them, whatever the small model did: items it spaced out with blank lines
    /// are one list again, a list that mixes checkboxes and dashes is all checkboxes, and a "list" of one item that no
    /// "…:" introduces is a sentence.
    static func tidyLists(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        func listLine(_ index: Int) -> Bool { lines.indices.contains(index) && isListLine(lines[index]) }
        // Blank lines between two items go.
        var index = 0
        while index < lines.count {
            if lines[index].trimmingCharacters(in: .whitespaces).isEmpty,
               let before = lines[..<index].lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
               let after = lines[index...].firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
               listLine(before), listLine(after) {
                lines.remove(at: index)
            } else { index += 1 }
        }
        // Each run of items.
        index = 0
        while index < lines.count {
            guard listLine(index) else { index += 1; continue }
            var end = index
            while listLine(end + 1) { end += 1 }
            let checkbox = "- [ ] "
            if (index...end).contains(where: { lines[$0].hasPrefix(checkbox) }) {
                for item in index...end where lines[item].hasPrefix("- ") && !lines[item].hasPrefix(checkbox) {
                    lines[item] = checkbox + lines[item].dropFirst(2)
                }
            }
            let introduced = lines[..<index].last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?.hasSuffix(":") ?? false
            if end == index, !introduced {
                lines[index] = lines[index].replacingOccurrences(of: "^\\s*(?:- \\[ \\] |[-*•] |\\d{1,3}[.)] )", with: "", options: .regularExpression)
            }
            index = end + 1
        }
        return lines.joined(separator: "\n")
    }

    /// The text without its last paragraph or list (what follows the last blank line), or nil when it has only one.
    static func droppingLastBlock(_ text: String) -> String? {
        let lines = text.components(separatedBy: "\n")
        guard let blank = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        let rest = lines[..<blank].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? nil : rest
    }

    /// Snippet markers as their numbers alone: `⟦1:my email⟧` and `⟦1 keep: my email⟧` are `⟦1⟧`.
    static func bareMarkers(_ text: String) -> String {
        DictationVocabulary.mapMarkers(text, words: { $0 }, marker: { number, _, _ in "⟦\(number)⟧" })
    }

    // MARK: Pieces

    /// A rough token count where the system can't count: English runs near four characters a token.
    static func estimate(_ text: String) -> Int { text.count / 3 + 1 }

    /// The text in pieces of at most `maximumTokens`, cut between sentences; a sentence longer than that is cut between
    /// words. Snippet markers are never cut.
    static func split(_ text: String, maximumTokens: Int, tokens: (String) -> Int) -> [String] {
        guard tokens(text) > maximumTokens else { return [text] }
        var sentences: [String] = []
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty { sentences.append(sentence) }
            return true
        }
        // A sentence too long for one piece goes in runs of words; a marker's words stay together.
        var units: [String] = []
        for sentence in sentences {
            guard tokens(sentence) > maximumTokens else { units.append(sentence); continue }
            var run = ""
            for word in words(keepingMarkers: sentence) {
                let next = run.isEmpty ? word : run + " " + word
                if !run.isEmpty, tokens(next) > maximumTokens { units.append(run); run = word } else { run = next }
            }
            if !run.isEmpty { units.append(run) }
        }
        var pieces: [String] = [], current = ""
        for unit in units {
            let next = current.isEmpty ? unit : current + " " + unit
            if !current.isEmpty, tokens(next) > maximumTokens { pieces.append(current); current = unit } else { current = next }
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    /// Words split on spaces, except inside a snippet marker (`⟦1:my email⟧`).
    private static func words(keepingMarkers text: String) -> [String] {
        var result: [String] = [], current = "", inMarker = false
        for character in text {
            if character == "⟦" { inMarker = true } else if character == "⟧" { inMarker = false }
            if character.isWhitespace && !inMarker {
                if !current.isEmpty { result.append(current); current = "" }
            } else { current.append(character) }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// Pieces back together: a list or paragraph the model ended or began starts a new line, prose continues.
    static func join(_ pieces: [String]) -> String {
        var result = ""
        for piece in pieces.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !piece.isEmpty {
            guard !result.isEmpty else { result = piece; continue }
            let lastLine = result.components(separatedBy: "\n").last ?? ""
            let firstLine = piece.components(separatedBy: "\n").first ?? ""
            let structured = isListLine(lastLine) || isListLine(firstLine) || lastLine.hasSuffix(":")
            result += (structured ? "\n\n" : " ") + piece
        }
        return result
    }

    private static func isListLine(_ line: String) -> Bool {
        line.range(of: "^\\s*(?:[-*•]\\s|\\d{1,3}[.)]\\s)", options: .regularExpression) != nil
    }

    // MARK: The reply

    /// The reply without what the model sometimes puts around the text: the transcript tags, a lead-in line
    /// ("Here is the cleaned text:"), quotes around all of it, and spaces at line ends (Markdown line breaks).
    static func unwrap(_ reply: String) -> String {
        var text = reply.replacingOccurrences(of: "</?(?:transcript|text|written|said)>", with: "", options: [.regularExpression, .caseInsensitive])
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = text.components(separatedBy: "\n").first,
           first.range(of: "^(?:here(?:'s| is)|sure|certainly|cleaned|edited)\\b[^\\n]*:$", options: [.regularExpression, .caseInsensitive]) != nil {
            text = String(text.dropFirst(first.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for (open, close) in [("\"", "\""), ("“", "”")] where text.count > 2 && text.hasPrefix(open) && text.hasSuffix(close)
            && !text.dropFirst().dropLast().contains(open) {
            text = String(text.dropFirst().dropLast())
        }
        return text.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Why a reply can't stand for the speech, or nil when it can. It must keep exactly the snippet markers the speech
    /// had, and its words must be the speaker's, in their order: the two are lined up word by word, and the reply fails
    /// when a run of words appears that the speaker never said (an answer, a translation, a comment, a summary the model
    /// added) or a run of theirs is missing (a dropped sentence), or when too few words line up overall.
    static func check(input: String, output: String, dictionary: [String] = []) -> String? {
        guard !output.isEmpty else { return "empty" }
        // Every snippet marker, in order and as often as it was said, written bare: a swapped or repeated marker would
        // put the wrong saved text in, or the right one twice.
        guard markerSequence(input).numbers == markerSequence(output).numbers, !markerSequence(output).decorated else { return "markers" }
        // Amounts, dates and identifiers can't change, and a "not" can't go missing: either reverses what was meant.
        let said = numbers(in: input, written: false), wrote = numbers(in: output, written: true)
        // Every value written was said; a value said but not written can only be a counting word ("one … two …") that
        // became the list's numbering.
        var unwritten = said.values, numbering = wrote.numbering
        for value in wrote.values {
            guard let index = unwritten.firstIndex(of: value) else { return "numbers" }
            unwritten.remove(at: index)
        }
        for value in unwritten {
            guard let index = numbering.firstIndex(of: value) else { return "numbers" }
            numbering.remove(at: index)
        }
        guard negations(in: input) == negations(in: output) else { return "negation" }
        let heard = comparable(input, heard: true)
        let allowed = Set(dictionary.flatMap { comparable($0, heard: false) })
        // Dictionary words the model put right count as the speaker's.
        let written = comparable(output, heard: false).filter { !allowed.contains($0) || heard.contains($0) }
        guard !heard.isEmpty else { return written.count > 3 ? "added" : nil }
        guard !written.isEmpty else { return "shortened" }
        // Every name the speaker said stays: a greeting without the person's name is not what they said.
        let kept = Set(written)
        if names(in: input).contains(where: { name in !kept.contains(name) && !written.contains { similar($0, name) } }) { return "shortened" }
        let aligned = align(heard, written)
        let precision = Double(aligned.matched) / Double(written.count), recall = Double(aligned.matched) / Double(heard.count)
        // Short speech moves more with one word, so it gets a little more room.
        let slack = heard.count < 10 ? 0.15 : 0
        if aligned.longestAdded >= 3 || precision < 0.85 - slack { return "added" }
        if aligned.longestDropped >= 5 || recall < 0.85 - slack { return "shortened" }
        return nil
    }

    /// The words of `heard` and `written` lined up in order (longest common subsequence, with small spelling changes
    /// counting as the same word): how many line up, and the longest run of written words with nothing heard against
    /// them, and of heard words left out.
    static func align(_ heard: [String], _ written: [String]) -> (matched: Int, longestAdded: Int, longestDropped: Int) {
        let rows = heard.count, columns = written.count
        var table = Array(repeating: Array(repeating: 0, count: columns + 1), count: rows + 1)
        for i in stride(from: rows - 1, through: 0, by: -1) {
            for j in stride(from: columns - 1, through: 0, by: -1) {
                table[i][j] = similar(heard[i], written[j]) ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var i = 0, j = 0, added = 0, dropped = 0, longestAdded = 0, longestDropped = 0
        while i < rows || j < columns {
            if i < rows, j < columns, similar(heard[i], written[j]), table[i][j] == table[i + 1][j + 1] + 1 {
                i += 1; j += 1; added = 0; dropped = 0
            } else if j < columns, i == rows || table[i][j + 1] >= table[i + 1][j] {
                j += 1; added += 1; longestAdded = max(longestAdded, added)
            } else {
                i += 1; dropped += 1; longestDropped = max(longestDropped, dropped)
            }
        }
        return (table[0][0], longestAdded, longestDropped)
    }

    /// Two spellings of one word: a plural, a contraction's halves or a small misspelling fixed.
    private static func similar(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard a.count >= 4, b.count >= 4 else { return false }
        if a.hasPrefix(b) || b.hasPrefix(a) { return abs(a.count - b.count) <= 2 }
        return SoundAlike.distance(a, b) <= 1
    }

    /// The snippet markers a text carries, in order, and whether any is written with more than its number.
    static func markerSequence(_ text: String) -> (numbers: [Int], decorated: Bool) {
        var numbers: [Int] = [], decorated = false
        _ = DictationVocabulary.mapMarkers(text, words: { $0 }, marker: { number, phrase, keep in
            numbers.append(number); if phrase != nil || keep { decorated = true }; return ""
        })
        return (numbers, decorated)
    }

    /// The values of the numbers in a text, smallest first, whether written in digits ("1,234", "3.5", "3:30" is 3 and
    /// 30) or said in words ("twenty five", "one hundred and five"). A cleanup may write either, but never another
    /// value. In what was `written`, a list's own numbering ("1. ", "2) ") isn't a value, and the counting words that
    /// numbering replaced ("one … two …") leave what was heard to match.
    static func numbers(in text: String, written: Bool) -> (values: [Double], numbering: [Double]) {
        var bare = DictationVocabulary.mapMarkers(text, words: { $0 }, marker: { _, _, _ in " " }).lowercased()
        var numbering: [Double] = []
        if written {
            let lines = bare.components(separatedBy: "\n").map { line -> String in
                guard let range = line.range(of: "^\\s*\\d{1,3}[.)]\\s", options: .regularExpression) else { return line }
                numbering.append(Double(line[range].filter(\.isNumber)) ?? 0)
                return String(line[range.upperBound...])
            }
            bare = lines.joined(separator: "\n")
        }
        var values: [Double] = [], spoken: [String] = []
        func flush() {
            // Digits said one by one ("four oh one", "one two three four") are one number, as written: 401, 1234.
            let digits = spoken.compactMap { $0 == "oh" ? 0 : spokenNumbers[$0].flatMap { $0 < 10 ? Int($0) : nil } }
            if spoken.count >= 2, digits.count == spoken.count, let value = Double(digits.map(String.init).joined()) { values.append(value) }
            else { values += spokenValues(spoken) }
            spoken.removeAll()
        }
        let tokens = bare.replacingOccurrences(of: "(?<=\\d),(?=\\d{3}\\b)", with: "", options: .regularExpression)
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == ".") })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
        for token in tokens where !token.isEmpty {
            if spokenNumbers[token] != nil || ((token == "and" || token == "oh") && !spoken.isEmpty) { spoken.append(token); continue }
            flush()
            if token.first?.isNumber == true, let value = Double(token.prefix { $0.isNumber || $0 == "." }) { values.append(value) }
        }
        flush()
        return (values.sorted(), numbering)
    }

    /// The numbers that number words said in a row make. A word that can't continue the number before it starts the
    /// next one: "three thirty" is 3 and 30, as "3:30" is; "twenty five" is 25; "two hundred and five thousand" is 205,000.
    static func spokenValues(_ words: [String]) -> [Double] {
        var values: [Double] = [], total = 0.0, current = 0.0, started = false
        func close() { if started { values.append(total + current) }; total = 0; current = 0; started = false }
        for word in words where word != "and" {
            guard let value = spokenNumbers[word] else { continue }
            let small = current.truncatingRemainder(dividingBy: 100)
            switch value {
            case 100:
                if started && small == 0 && current > 0 { close() }
                current = (current - small) + max(small, 1) * 100
            case 1_000, 1_000_000:
                total += max(current, 1) * value; current = 0
            default:
                let fits = small == 0 || (value < 10 && small >= 20 && small.truncatingRemainder(dividingBy: 10) == 0)
                if started && !fits { close() }
                current += value
            }
            started = true
        }
        close()
        return values
    }

    private static let spokenNumbers: [String: Double] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90, "hundred": 100, "thousand": 1_000, "million": 1_000_000,
    ]

    /// How many times a text says no: "not", "never", "no", "nothing" and the like, and every "n't".
    static func negations(in text: String) -> Int {
        let lowered = text.lowercased().replacingOccurrences(of: "’", with: "'")
        let words = lowered.replacingOccurrences(of: "cannot", with: "can not")
            .split(whereSeparator: { !($0.isLetter || $0 == "'") }).map(String.init)
        return words.reduce(0) { count, word in
            count + (negationWords.contains(word) || word.hasSuffix("n't") ? 1 : 0)
        }
    }
    private static let negationWords: Set<String> = ["not", "no", "never", "nothing", "nobody", "none", "neither", "nor", "nowhere", "without"]

    /// Words the check compares, lowercased, without snippet markers or numbers, which a good cleanup writes in digits or
    /// words as it likes. What was heard also loses the filler and spoken punctuation a good cleanup removes; what was
    /// written keeps every word, so a short phrase the model added still shows.
    static func comparable(_ text: String, heard: Bool) -> [String] {
        let bare = DictationVocabulary.mapMarkers(text, words: { $0 }, marker: { _, _, _ in " " })
        // A "not" counts as a word whether it was said apart or written into a contraction: "do not" is "don't".
        var lowered = bare.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "cannot", with: "can not")
        for (contraction, words) in [("won't", "will not"), ("can't", "can not"), ("shan't", "shall not"), ("ain't", "is not")] {
            lowered = lowered.replacingOccurrences(of: "\\b\(contraction)\\b", with: words, options: .regularExpression)
        }
        lowered = lowered.replacingOccurrences(of: "\\b([a-z]+)n't\\b", with: "$1 not", options: .regularExpression)
        return lowered
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            // A contraction counts as its first word: "I'll" and "I will" agree on "i".
            .flatMap { $0.split(separator: "'").prefix(1).map(String.init) }
            .filter { !$0.isEmpty && !$0.allSatisfy(\.isNumber) && !numberWords.contains($0) && !(heard && filler.contains($0)) }
    }

    /// The capitalized words inside sentences of what was heard ("hi Sarah", "on Main Street"), lowercased as
    /// `comparable` writes them: names, which a cleanup never leaves out. A sentence's first word and "I" don't count.
    static func names(in text: String) -> Set<String> {
        var names = Set<String>(), sentenceStart = true
        for token in bareMarkers(text).split(whereSeparator: \.isWhitespace) {
            let word = token.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
            if !sentenceStart, let first = word.first, first.isUppercase, !word.hasPrefix("I'"), word != "I",
               let name = comparable(word, heard: true).first {
                names.insert(name)
            }
            sentenceStart = token.last.map { ".!?:".contains($0) } ?? false
        }
        return names
    }

    /// Filler, spoken punctuation, and the counting words a list leaves out.
    private static let filler: Set<String> = [
        "um", "uh", "uhm", "umm", "erm", "er", "ah", "hmm", "mm", "oh",
        "dot", "slash", "dash", "underscore", "comma", "period", "colon", "hyphen",
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth",
        "firstly", "secondly", "thirdly", "lastly", "finally", "next",
    ]
    private static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty",
        "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "percent",
    ]

    /// The small model likes to end a statement with a question mark when the speech had no punctuation at its end.
    /// Where the speech had no question mark at all, a sentence of the reply that ends in one but doesn't open like a
    /// question ("what", "can you", "is it", after a "so" or "hey") or end in a tag ("right?") ends in a period instead.
    static func settleQuestionMarks(_ reply: String, heard: String) -> String {
        guard !heard.contains("?"), reply.contains("?") else { return reply }
        var result = Array(reply), start = 0
        for index in result.indices {
            let character = result[index]
            if character == "?" {
                let sentence = String(result[start..<index])
                // The first word, past "so" or "first", and the first word after each comma ("Sarah, can you…").
                let openings = sentence.split(separator: ",").map { comparable(String($0), heard: false).drop { leadIns.contains($0) }.first ?? "" }
                let words = comparable(sentence, heard: false)
                if !openings.contains(where: questionOpenings.contains) && !tags.contains(words.last ?? "") { result[index] = "." }
            }
            if ".!?:\n".contains(character) { start = index + 1 }
        }
        return String(result)
    }

    private static let leadIns: Set<String> = [
        "so", "and", "but", "okay", "ok", "hey", "hi", "oh", "well", "also", "then", "now", "or", "anyway",
        "first", "second", "third", "next", "finally", "lastly", "plus",
    ]
    /// First words of a question; a contraction counts as its first part ("isn't" is "isn").
    private static let questionOpenings: Set<String> = [
        "what", "who", "whom", "whose", "when", "where", "why", "how", "which", "whether",
        "is", "are", "was", "were", "am", "do", "does", "did", "can", "could", "will", "would", "shall", "should",
        "may", "might", "must", "have", "has", "had", "isn", "aren", "wasn", "weren", "don", "doesn", "didn",
        "couldn", "won", "wouldn", "shouldn", "haven", "hasn", "anyone", "anybody", "anything", "want", "wanna",
    ]
    private static let tags: Set<String> = ["right", "okay", "ok", "yeah", "correct", "huh", "no", "yes", "eh", "too", "really"]

    // MARK: Errors and time

    /// What went wrong, in a word, for the log: never the text.
    static func describe(_ error: Error) -> String {
        if error is TimeoutError { return "timeout" }
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *), let error = error as? LanguageModelError {
            switch error {
            case .contextSizeExceeded: return "context"
            case .guardrailViolation: return "guardrail"
            case .refusal: return "refusal"
            case .unsupportedLanguageOrLocale: return "language"
            case .rateLimited: return "rate_limited"
            case .timeout: return "timeout"
            default: return "model"
            }
        }
        if #available(macOS 26.0, *), let error = error as? LanguageModelSession.GenerationError {
            switch error {
            case .exceededContextWindowSize: return "context"
            case .guardrailViolation: return "guardrail"
            case .refusal: return "refusal"
            case .unsupportedLanguageOrLocale: return "language"
            case .assetsUnavailable: return "assets"
            case .rateLimited: return "rate_limited"
            case .concurrentRequests: return "busy"
            case .decodingFailure: return "decoding"
            default: return "model"
            }
        }
        #endif
        return String(describing: type(of: error))
    }

    struct TimeoutError: Error {}

    /// The operation's result, or TimeoutError once `seconds` pass first.
    static func withTimeout<T: Sendable>(seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); throw TimeoutError() }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw TimeoutError() }
            return first
        }
    }
}
