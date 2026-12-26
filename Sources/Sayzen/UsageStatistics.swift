import Foundation

/// The figures Home and Insights show, worked out from History.
///
/// - What counts: spoken dictations that wrote text (mode dictation, no error, text not empty, a recorded duration
///   above zero). Commands are left out: their words are a question to the model, not text the person would have
///   typed. Typed commands and entries without a recorded duration are left out of both figures, so they can't
///   inflate the speed or the time saved.
/// - Speed: the words spoken (Whisper's text before the cleanup and snippets) per minute recorded for those dictations.
/// - Time saved: how long typing the written text would take at `typingWPM`, minus the time spent speaking it,
///   summed over all of them and never below zero.
/// - Streak: days in a row with something saved in History, counting today, or up to yesterday before anything is
///   saved today.
struct UsageStatistics: Equatable {
    /// The typing speed time saved is measured against: a common average for adults typing on a keyboard.
    static let typingWPM = 40.0

    /// Dictations that count.
    private(set) var dictations = 0
    /// Words as spoken, for the speed.
    private(set) var spokenWords = 0
    /// Words as written into the app, for the time saved.
    private(set) var writtenWords = 0
    /// Time recorded for those dictations.
    private(set) var speakingSeconds: Double = 0

    /// `written`: the words of each entry's text, when they are already counted.
    init(history: [HistoryEntry], written counted: [Int]? = nil) {
        for (index, entry) in history.enumerated() where Self.isSpokenDictation(entry) {
            let written = counted?[index] ?? Self.words(entry.text)
            guard written > 0 else { continue }
            dictations += 1
            writtenWords += written
            spokenWords += entry.rawText.map(Self.words).flatMap { $0 > 0 ? $0 : nil } ?? written
            speakingSeconds += entry.duration
        }
    }

    private static func isSpokenDictation(_ entry: HistoryEntry) -> Bool {
        entry.mode == .dictation && entry.error == nil && entry.duration.isFinite && entry.duration > 0
    }

    /// The words between white space: what splitting on `Character.isWhitespace` gives, without forming a Character
    /// for every letter, which took over a second for a few years of dictation.
    static func words(_ text: String) -> Int {
        var count = 0, inWord = false, previous: Unicode.Scalar = " "
        for scalar in text.unicodeScalars {
            let ascii = scalar.value < 0x80
            let space = ascii ? scalar.value == 0x20 || (0x09...0x0D).contains(scalar.value) : scalar.properties.isWhitespace
            // A mark that joins the space before it, or a sign (Arabic, Indic) that takes in the space after it, makes
            // one Character with that space. Text with those is counted by its Characters.
            if space, inWord, mayTakeInNext(previous) { return charactersWords(text) }
            if !ascii, !inWord, joinsPrevious(scalar) { return charactersWords(text) }
            if space { inWord = false } else if !inWord { inWord = true; count += 1 }
            previous = scalar
        }
        return count
    }
    private static func charactersWords(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }
    private static func joinsPrevious(_ scalar: Unicode.Scalar) -> Bool {
        // U+0E33 and U+0EB3: Thai and Lao vowels that join although they are letters.
        [0x200D, 0x0E33, 0x0EB3].contains(scalar.value) || scalar.properties.isGraphemeExtend || scalar.properties.generalCategory == .spacingMark || scalar.properties.isEmojiModifier
    }
    private static func mayTakeInNext(_ scalar: Unicode.Scalar) -> Bool {
        (0x0600..<0x1100).contains(scalar.value) || (0x11000..<0x12000).contains(scalar.value)
    }

    /// Words spoken per minute of dictation; 0 before any dictation counts.
    var wordsPerMinute: Double { speakingSeconds > 0 ? Double(spokenWords) / (speakingSeconds / 60) : 0 }

    /// Typing the written words at `typingWPM`, minus the time spoken; never negative.
    var timeSavedSeconds: Double { max(0, Double(writtenWords) / Self.typingWPM * 60 - speakingSeconds) }

    /// Days in a row with something in History, ending today or, before anything is saved today, yesterday.
    static func currentStreak(_ history: [HistoryEntry], now: Date = Date(), calendar: Calendar = .current) -> Int {
        currentStreak(activeDays(history, calendar: calendar), now: now, calendar: calendar)
    }
    static func currentStreak(_ days: Set<Date>, now: Date = Date(), calendar: Calendar = .current) -> Int {
        let today = calendar.startOfDay(for: now)
        guard var day = days.contains(today) ? today : calendar.date(byAdding: .day, value: -1, to: today) else { return 0 }
        var count = 0
        while days.contains(day), let previous = calendar.date(byAdding: .day, value: -1, to: day) { count += 1; day = previous }
        return count
    }

    /// The most days in a row with something in History.
    static func bestStreak(_ days: Set<Date>, calendar: Calendar = .current) -> Int {
        var best = 0, run = 0, previous: Date?
        for day in days.sorted() {
            run = previous.flatMap { calendar.dateComponents([.day], from: $0, to: day).day } == 1 ? run + 1 : 1
            best = max(best, run); previous = day
        }
        return best
    }

    /// The days (their first moments) with something in History.
    static func activeDays(_ history: [HistoryEntry], calendar: Calendar = .current) -> Set<Date> {
        var dayOf = DayFinder(calendar: calendar)
        return Set(history.map { dayOf($0.date) })
    }

    /// `startOfDay` for dates that mostly come in order: the calendar is asked once per day, not once per entry.
    struct DayFinder {
        let calendar: Calendar
        private var day: DateInterval?
        init(calendar: Calendar = .current) { self.calendar = calendar }
        mutating func callAsFunction(_ date: Date) -> Date {
            if let day, date >= day.start, date < day.end { return day.start }
            guard let found = calendar.dateInterval(of: .day, for: date) else { return calendar.startOfDay(for: date) }
            day = found
            return found.start
        }
    }
}
