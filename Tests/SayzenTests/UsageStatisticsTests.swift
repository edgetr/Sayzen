import Foundation
import XCTest
@testable import Sayzen

/// Home's speed, time saved and streak.
final class UsageStatisticsTests: XCTestCase {
    private func dictation(_ text: String, raw: String? = nil, seconds: Double) -> HistoryEntry {
        var entry = HistoryEntry(mode: .dictation, text: text, answer: "", duration: seconds)
        entry.rawText = raw
        return entry
    }
    private func words(_ count: Int) -> String { Array(repeating: "word", count: count).joined(separator: " ") }

    func testSpeedIsSpokenWordsPerMinuteAndTimeSavedIsTypingAtFortyMinusSpeaking() {
        // 150 words in one minute, then 60 in thirty seconds: 210 words in 1.5 minutes.
        XCTAssertEqual(UsageStatistics(history: [dictation(words(150), seconds: 60), dictation(words(60), seconds: 30)]).wordsPerMinute, 140, accuracy: 0.001)
        // The words as spoken count for the speed, the words written for the time saved.
        let cleaned = UsageStatistics(history: [dictation(words(90), raw: words(100), seconds: 40)])
        XCTAssertEqual(cleaned.wordsPerMinute, 150, accuracy: 0.001)
        XCTAssertEqual(cleaned.writtenWords, 90)
        // 400 words take 10 minutes to type at 40 wpm; they took 3 minutes to say. A slow dictation saves nothing, never less.
        XCTAssertEqual(UsageStatistics(history: [dictation(words(400), seconds: 180)]).timeSavedSeconds, 420, accuracy: 0.001)
        XCTAssertEqual(UsageStatistics(history: [dictation(words(5), seconds: 60)]).timeSavedSeconds, 0)
    }

    func testCommandsTypedEntriesFailuresAndEntriesWithoutADurationDoNotCount() {
        var command = HistoryEntry(mode: .assistant, text: words(50), answer: "Answer", duration: 10)
        command.sessionID = UUID()
        let typed = HistoryEntry(mode: .assistant, text: words(80), answer: "Answer", duration: 0)
        var failed = dictation(words(20), seconds: 12); failed.error = "Whisper could not transcribe the recording."
        let stats = UsageStatistics(history: [command, typed, dictation(words(300), seconds: 0), failed, dictation("", seconds: 3),
                                              dictation(words(120), seconds: 60), dictation(words(10), seconds: .nan)])
        XCTAssertEqual(stats.dictations, 1)
        XCTAssertEqual(stats.wordsPerMinute, 120, accuracy: 0.001)
        XCTAssertEqual(stats.timeSavedSeconds, 120, accuracy: 0.001)
    }

    func testStreakCountsDaysInARowEndingTodayOrYesterday() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Istanbul"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: 24, hour: 10)))
        func entry(daysAgo: Int) -> HistoryEntry {
            var item = dictation("hello", seconds: 1); item.date = calendar.date(byAdding: .day, value: -daysAgo, to: now)!; return item
        }
        XCTAssertEqual(UsageStatistics.currentStreak([entry(daysAgo: 0), entry(daysAgo: 1), entry(daysAgo: 2), entry(daysAgo: 4)], now: now, calendar: calendar), 3)
        XCTAssertEqual(UsageStatistics.currentStreak([entry(daysAgo: 1), entry(daysAgo: 2)], now: now, calendar: calendar), 2, "nothing yet today keeps yesterday's streak")
        XCTAssertEqual(UsageStatistics.currentStreak([entry(daysAgo: 2)], now: now, calendar: calendar), 0)
    }

    @MainActor func testAnalyticsReportTheseFigures() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-usage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        defer { model.shutdown() }
        let backend = AppBackend(model: model)
        model.history = [dictation(words(400), seconds: 180), HistoryEntry(mode: .assistant, text: words(100), answer: "Answer", duration: 0)]
        let value = try await backend.invoke("get_analytics", [:])
        let productivity = try XCTUnwrap((value as? [String: Any])?["productivity"] as? [String: Any])
        XCTAssertEqual(productivity["words_per_minute"] as? Double ?? 0, 400.0 / 3, accuracy: 0.001)
        XCTAssertEqual(productivity["time_saved_ms"] as? Int, 420_000)
    }
}
