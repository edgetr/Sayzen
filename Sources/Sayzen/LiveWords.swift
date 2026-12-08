import Foundation

/// The words shown while you speak. Each live pass hears the last seconds of the recording again and may revise
/// what it heard before, so a word is shown only once two passes in a row agree on it, and a shown word never
/// changes. The final transcription, after you stop, is a separate pass over the whole recording.
///
/// Passes are lined up by time, not by spelling: every word carries when it was said, so the words after the shown
/// ones are those said after the last shown word ended. A shown word heard differently later, a pause that leaves it
/// out of the window, or a pass that drops the start of its audio cannot lose the place. Lining passes up by their
/// last shown words instead froze the words for good once those words were heard differently or slid out of the
/// window, which happened within seconds on a long recording.
struct LiveWords {
    /// A word a pass heard, and when it was said: seconds since the recording began, or since the start of the
    /// pass's audio before `LivePreview.shifted(by:)`.
    struct Word: Equatable {
        var text: String
        var start: Double
        var end: Double
    }

    /// Each pass hears at least this many seconds of the latest audio,
    static let window: Double = 8
    /// and reaches back to just before the first word not shown yet, up to this many (the capture keeps 12).
    static let longestWindow: Double = 12
    /// A word still waiting this long after it began is shown as the latest pass heard it, while its audio is still
    /// in the window. The words may lag behind when passes keep disagreeing, but they never stop.
    static let patience: Double = 6

    private(set) var shown: [String] = []
    /// When the last shown word ended.
    private(set) var shownUntil: Double = 0
    /// What the last pass heard after the shown words, waiting for the next pass to agree.
    private var pending: [Word] = []

    var text: String { shown.joined(separator: " ") }

    /// How many seconds of the latest audio the next pass should hear, when `now` seconds have been recorded.
    func windowLength(now: Double) -> Double {
        min(Self.longestWindow, max(Self.window, now - shownUntil + 2))
    }

    /// Takes one pass's words, timed since the recording began, and the end of the audio it heard;
    /// returns true when more words are shown.
    mutating func receive(_ heard: [Word], until end: Double) -> Bool {
        // Whisper hears a window padded with silence, and can place a word it made up in the padding.
        let fresh = unshown(heard.filter { $0.start < end }.map { Word(text: $0.text, start: $0.start, end: min($0.end, end)) })
        var agreed = 0
        while agreed < fresh.count, agreed < pending.count, Self.same(fresh[agreed].text, pending[agreed].text) { agreed += 1 }
        while agreed < fresh.count, fresh[agreed].start < end - Self.patience { agreed += 1 }
        shown += fresh.prefix(agreed).map(\.text)
        if agreed > 0 { shownUntil = max(shownUntil, fresh[agreed - 1].end) }
        pending = Array(fresh.dropFirst(agreed))
        return agreed > 0
    }

    /// The words of a pass said after the shown ones. A word belongs to the side of `shownUntil` where most of it
    /// was said. Timings move by a fraction of a second from pass to pass, so at the boundary the spelling decides:
    /// a word placed just before it that the last pass heard just after it is kept, and words placed just after it
    /// that repeat the last shown ones are dropped.
    private func unshown(_ heard: [Word]) -> [Word] {
        func middle(_ word: Word) -> Double { (word.start + word.end) / 2 }
        let cut = heard.firstIndex { middle($0) > shownUntil } ?? heard.count
        var fresh = Array(heard[cut...])
        if cut > 0, let next = pending.first, let last = shown.last {
            let before = heard[cut - 1]
            if shownUntil - middle(before) < 0.5, Self.same(before.text, next.text), !Self.same(before.text, last) { fresh.insert(before, at: 0) }
        }
        guard let first = fresh.first, first.start < shownUntil + 1 else { return fresh }
        for length in stride(from: min(5, shown.count, fresh.count), through: 1, by: -1)
        where zip(shown.suffix(length), fresh.prefix(length)).allSatisfy({ Self.same($0, $1.text) }) {
            fresh.removeFirst(length)
            break
        }
        return fresh
    }

    /// Words match whatever their case and surrounding punctuation.
    static func same(_ a: String, _ b: String) -> Bool { fold(a) == fold(b) }
    private static func fold(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    /// Timings for words that came without their own: the span is shared out by the length of each word.
    static func estimate(_ text: String, from start: Double, to end: Double) -> [Word] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let letters = Double(words.reduce(0) { $0 + $1.count + 1 })
        guard letters > 0 else { return [] }
        let span = max(0, end - start)
        var cursor = start
        return words.map { word in
            let length = span * Double(word.count + 1) / letters
            defer { cursor += length }
            return Word(text: word, start: cursor, end: cursor + length)
        }
    }
}

/// What one live pass heard: its text, and its words with when each was said.
struct LivePreview: Equatable {
    var text: String
    var words: [LiveWords.Word]

    /// The same words timed from an earlier point: from the start of the recording rather than of the pass's audio.
    func shifted(by offset: Double) -> LivePreview {
        LivePreview(text: text, words: words.map { .init(text: $0.text, start: $0.start + offset, end: $0.end + offset) })
    }
}
