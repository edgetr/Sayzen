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

    init(history: [HistoryEntry]) {
        for entry in history where Self.counts(entry) {
            let written = Self.words(entry.text)
            dictations += 1
            writtenWords += written
            spokenWords += entry.rawText.map(Self.words).flatMap { $0 > 0 ? $0 : nil } ?? written
            speakingSeconds += entry.duration
        }
    }

    static func counts(_ entry: HistoryEntry) -> Bool {
        entry.mode == .dictation && entry.error == nil && entry.duration.isFinite && entry.duration > 0 && words(entry.text) > 0
    }

    static func words(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

    /// Words spoken per minute of dictation; 0 before any dictation counts.
    var wordsPerMinute: Double { speakingSeconds > 0 ? Double(spokenWords) / (speakingSeconds / 60) : 0 }

    /// Typing the written words at `typingWPM`, minus the time spoken; never negative.
    var timeSavedSeconds: Double { max(0, Double(writtenWords) / Self.typingWPM * 60 - speakingSeconds) }

    /// Days in a row with something in History, ending today or, before anything is saved today, yesterday.
    static func currentStreak(_ history: [HistoryEntry], now: Date = Date(), calendar: Calendar = .current) -> Int {
        let days = Set(history.map { calendar.startOfDay(for: $0.date) })
        let today = calendar.startOfDay(for: now)
        guard var day = days.contains(today) ? today : calendar.date(byAdding: .day, value: -1, to: today) else { return 0 }
        var count = 0
        while days.contains(day), let previous = calendar.date(byAdding: .day, value: -1, to: day) { count += 1; day = previous }
        return count
    }
}
