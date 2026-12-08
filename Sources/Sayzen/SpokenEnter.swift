import Foundation

/// Saying "enter" as the last word finishes a recording, as letting go of the key or pressing Enter would.
/// Only a whole final word counts: "entertainment" and "re-enter" never do.
enum SpokenEnter {
    /// The word itself: it counts wherever it ends the text.
    static let words: Set<String> = ["enter"]
    /// Ways Whisper writes the word that are also words of their own: "inter" (to bury), "in there". Ending a
    /// sentence like "Put it in there." they are what was meant, so
    /// they count only as a sentence of their own, after a full stop or alone, and finish a recording only once the
    /// speaker has stopped and a second pass agrees (`SpokenEnterDetector`). The final transcript loses one only when
    /// it did finish the recording.
    static let lookalikes: [[String]] = [["inter"], ["in", "there"]]
    private static let closing: Set<Character> = [".", ",", "!", "?", ";", ":", "…", "\"", "'", "”", "’", "»", ")", "]", "}", "-", "–", "—"]
    private static let opening: Set<Character> = ["\"", "'", "“", "‘", "«", "(", "[", "{"]
    private static let terminal: Set<Character> = [".", "!", "?", "…"]
    private static let separators: Set<Character> = [",", ";", ":", "-", "–", "—"]

    /// How the text ends in the word, if it does.
    enum Ending: Equatable {
        /// The word itself, or a spelling that means nothing else.
        case word
        /// A lookalike standing as a sentence of its own.
        case lookalike
    }

    /// Whether the text ends in a spoken "enter", ignoring case, trailing punctuation and whitespace.
    static func endsWithEnter(_ text: String, lookalikes: Bool = true) -> Bool { ending(text, lookalikes: lookalikes) != nil }

    /// How the text ends in a spoken "enter", if it does.
    static func ending(_ text: String, lookalikes: Bool = true) -> Ending? { split(text, lookalikes: lookalikes, alone: true)?.ending }

    /// The text without a final spoken "enter". The sentence keeps the mark that followed the word,
    /// so "Send it, enter." becomes "Send it.". Text without one comes back unchanged; only one is removed.
    /// Lookalikes are removed only when asked: when one finished the recording, wherever the final transcript put it.
    static func stripping(_ text: String, lookalikes: Bool = false) -> String {
        guard let (kept, mark, _) = split(text, lookalikes: lookalikes, alone: false) else { return text }
        var result = kept
        while let last = result.last, last.isWhitespace || separators.contains(last) { result.removeLast() }
        guard !result.isEmpty else { return "" }
        if let last = result.last, !terminal.contains(last) { result += mark }
        return String(result)
    }

    /// The text before the word, the sentence mark that followed it, and which kind of ending it was.
    private static func split(_ text: String, lookalikes: Bool, alone: Bool) -> (Substring, String, ending: Ending)? {
        var end = text.endIndex
        while end > text.startIndex {
            let previous = text.index(before: end)
            guard text[previous].isWhitespace || closing.contains(text[previous]) else { break }
            end = previous
        }
        let mark = String(text[end...].filter { terminal.contains($0) })
        // The last word, then the one before it for a two-word lookalike.
        var finalWords: [(start: String.Index, word: String)] = []
        var cursor = end
        for _ in 0..<2 {
            var start = cursor
            while start > text.startIndex, text[text.index(before: start)].isLetter { start = text.index(before: start) }
            guard start < cursor else { break }
            finalWords.insert((start, text[start..<cursor].lowercased()), at: 0)
            cursor = start
            guard cursor > text.startIndex, text[text.index(before: cursor)] == " " else { break }
            cursor = text.index(before: cursor)
        }
        guard let last = finalWords.last else { return nil }
        if words.contains(last.word), let start = wordStart(text, last.start) {
            return (text[..<start], mark, .word)
        }
        guard lookalikes else { return nil }
        for phrase in Self.lookalikes where phrase.count <= finalWords.count && finalWords.suffix(phrase.count).map(\.word) == phrase {
            let first = finalWords[finalWords.count - phrase.count].start
            guard let start = wordStart(text, first), !alone || standsAlone(text, before: start) else { continue }
            return (text[..<start], mark, .lookalike)
        }
        return nil
    }

    /// Where the word begins, with an opening quote or bracket before it; nil when it is glued to something else,
    /// like "re-enter" or "4enter".
    private static func wordStart(_ text: String, _ index: String.Index) -> String.Index? {
        var start = index
        if start > text.startIndex, opening.contains(text[text.index(before: start)]) { start = text.index(before: start) }
        if start > text.startIndex, !text[text.index(before: start)].isWhitespace { return nil }
        return start
    }

    /// Whether only the start of the text or a sentence's end comes before `index`.
    private static func standsAlone(_ text: String, before index: String.Index) -> Bool {
        guard let before = text[..<index].last(where: { !$0.isWhitespace && !opening.contains($0) }) else { return true }
        return terminal.contains(before)
    }
}

/// Decides, from the live preview while recording, when a spoken "enter" should finish it. It fires at most
/// once per recording, and only after the speaker stops: either the audio since is quiet, or a second
/// preview still ends in the word. A preview that heard "press enter" while "to continue" was still being
/// said does not cut the sentence short. A lookalike ("In there.") needs both.
struct SpokenEnterDetector {
    private(set) var fired = false
    /// Whether it fired on a lookalike, so the final transcript loses that too.
    private(set) var firedOnLookalike = false
    private var previousEnded = false

    mutating func receive(_ transcript: String, speakerPaused: Bool) -> Bool {
        guard !fired else { return false }
        let ending = SpokenEnter.ending(transcript)
        defer { previousEnded = ending != nil }
        switch ending {
        case .word? where speakerPaused || previousEnded: break
        case .lookalike? where speakerPaused && previousEnded: firedOnLookalike = true
        default: return false
        }
        fired = true
        return true
    }
}

/// Notices the moment a speaker stops: there was speech in the audio, and its latest moments are quiet. Each pause
/// is reported once, as it begins, with where the speech before it ended; speaking again re-arms it. A final "enter"
/// is then checked at once on the last couple of seconds alone, instead of waiting for the next full preview pass.
struct SpeechPause {
    static let quietLevel: Float = 0.02
    /// How long the audio must stay quiet to count as a pause.
    static let quietSeconds = 0.25
    /// How much audio before the pause the quick check hears: enough for "…and enter".
    static let checkSeconds = 2.5
    private var inPause = false

    mutating func began(_ audio: RecentAudio) -> Double? {
        let quietCount = Int(Self.quietSeconds * 16_000)
        guard audio.samples.count > quietCount else { return nil }
        guard audio.samples.suffix(quietCount).allSatisfy({ abs($0) <= Self.quietLevel }) else { inPause = false; return nil }
        guard !inPause, let last = audio.samples.dropLast(quietCount).lastIndex(where: { abs($0) > Self.quietLevel }) else { return nil }
        inPause = true
        return audio.start + Double(last + 1) / 16_000
    }
}
