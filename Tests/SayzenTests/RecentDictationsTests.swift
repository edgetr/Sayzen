import Foundation
import XCTest
@testable import Sayzen

/// The menu bar's Recent Dictations and its words.
final class RecentDictationsTests: XCTestCase {
    func testTheNewestDictationsThatTypedSomethingAreListedByTheirFirstLine() {
        func entry(_ text: String, _ mode: VoiceMode = .dictation, minutesAgo: Double, error: String? = nil) -> HistoryEntry {
            var value = HistoryEntry(mode: mode, text: text, answer: "", duration: 1)
            value.date = Date(timeIntervalSinceNow: -minutesAgo * 60); value.error = error
            return value
        }
        let history = [entry("Older one", minutesAgo: 30), entry("What time is it?", .assistant, minutesAgo: 1), entry("   ", minutesAgo: 2),
                       entry("Failed", minutesAgo: 3, error: "No speech"), entry("Newest\nsecond line", minutesAgo: 4)]
            + (5..<12).map { entry("Filler \($0)", minutesAgo: Double(10 + $0)) }
        let items = RecentDictations.items(history)
        XCTAssertEqual(items.count, RecentDictations.count)
        XCTAssertEqual(items.first?.title, "Newest")
        XCTAssertEqual(items.first?.text, "Newest\nsecond line", "the whole dictation is what gets copied")
        XCTAssertFalse(items.contains { ["What time is it?", "Failed", ""].contains($0.title) })
        XCTAssertFalse(items.contains { $0.title == "Older one" }, "only the newest five")
    }

    func testALongFirstLineIsCutAtAWord() {
        let title = RecentDictations.title("Could we move the design review to Thursday at three, and ask Selin to join us too?")
        XCTAssertTrue(title.hasSuffix("…"))
        XCTAssertLessThanOrEqual(title.count, RecentDictations.titleLength + 1)
        XCTAssertFalse(title.dropLast().hasSuffix(" "))
        XCTAssertEqual(RecentDictations.title("  two   spaces  "), "two spaces")
    }

    func testTheTrayItemsHaveWords() {
        let words = MenuStrings(language: "en")
        for key in ["tray.dictate", "tray.dictate_stop", "tray.recent", "tray.recent_none", "tray.history"] { XCTAssertNotEqual(words[key], key, key) }
    }
}

/// A saved Command session says whether it is still working, so History can offer Stop.
@MainActor final class HistoryRunningTests: XCTestCase {
    func testAFinishedSessionIsNotRunningAndStoppingItDoesNothing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-history-running-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        let backend = AppBackend(model: model, migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent.sqlite")))
        var entry = HistoryEntry(mode: .assistant, text: "What time is it in Tokyo?", answer: "It's 05:12.", duration: 1)
        let session = UUID(); entry.sessionID = session
        model.history = [entry]
        let value = try await backend.invoke("get_session_detail", ["sessionId": session.uuidString])
        let detail = try XCTUnwrap((value as? [String: Any])?["session"] as? [String: Any])
        XCTAssertEqual(detail["running"] as? Bool, false)
        XCTAssertFalse(model.isRunningCommand(sessionID: session.uuidString))
        let stopped = try await backend.invoke("stop_command_run", ["sessionId": session.uuidString])
        XCTAssertEqual(stopped as? Bool, false, "nothing was running")
    }
}

/// A pulse or schedule announcement isn't read aloud into a meeting being recorded.
final class DeferredSpeechTests: XCTestCase {
    func testAnAnnouncementWaitsWhileAMeetingRecords() {
        XCTAssertTrue(WebCoordinator.maySpeakDeferred(busy: false, capturing: false, conversation: false, meetingRecording: false))
        XCTAssertFalse(WebCoordinator.maySpeakDeferred(busy: false, capturing: false, conversation: false, meetingRecording: true))
        XCTAssertFalse(WebCoordinator.maySpeakDeferred(busy: true, capturing: false, conversation: false, meetingRecording: false))
        XCTAssertFalse(WebCoordinator.maySpeakDeferred(busy: false, capturing: false, conversation: true, meetingRecording: false))
    }
}
