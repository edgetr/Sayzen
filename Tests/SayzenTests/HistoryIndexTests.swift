import Foundation
import XCTest
@testable import Sayzen

/// The kept grouping of History (HistoryIndex) and the faster counting behind Insights answer what going through all
/// of History did.
@MainActor final class HistoryIndexTests: XCTestCase {
    private var directory: URL!
    private var model: AppModel!
    private var backend: AppBackend!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-history-index-\(UUID().uuidString)")
        model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        backend = AppBackend(model: model)
    }
    override func tearDown() async throws {
        model.shutdown()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Dictations, questions with follow-ups and conversations, newest first, some of them at the same moment.
    private func corpus(_ count: Int, using random: inout some RandomNumberGenerator) -> [HistoryEntry] {
        let texts = ["Project notes for Monday", "Résumés and the café bill", "a  b\r\nc", "", "Don’t — wait… 👩🏽‍💻 ok"]
        var ids: [UUID] = [], date = Date(timeIntervalSince1970: 1_790_000_000)
        return (0..<count).map { _ in
            date = date.addingTimeInterval(-Double([0, 40, 9_000, 100_000].randomElement(using: &random)!))
            let spoken = Int.random(in: 0..<3, using: &random) == 0
            var entry = HistoryEntry(date: date, mode: spoken ? .dictation : .assistant, text: texts.randomElement(using: &random)!,
                                     answer: spoken ? "" : texts.randomElement(using: &random)!, duration: Double.random(in: 0..<20, using: &random))
            if Bool.random(using: &random) || ids.isEmpty { ids.append(UUID()) }
            entry.sessionID = spoken ? nil : ids.suffix(3).randomElement(using: &random)
            entry.conversation = !spoken && Int.random(in: 0..<4, using: &random) == 0 ? true : nil
            entry.sourceName = ["Mail", "Notes", nil].randomElement(using: &random)!
            return entry
        }
    }
    /// What the commands did before the index: group everything, newest conversation first.
    private func grouped(_ history: [HistoryEntry]) -> [UUID: [HistoryEntry]] { Dictionary(grouping: history) { $0.sessionID ?? $0.id } }
    private func kind(_ turns: [HistoryEntry]) -> String {
        if turns.min(by: { $0.date < $1.date })!.mode == .dictation { return "dictation" }
        return turns.contains { $0.conversation == true } ? "assistant" : "command"
    }
    private func ids(_ value: Any?) throws -> [String] {
        let sessions = try XCTUnwrap(value as? [[String: Any]] ?? (value as? [String: Any])?["sessions"] as? [[String: Any]])
        return sessions.compactMap { ($0["session"] as? [String: Any])?["id"] as? String }
    }

    func testTheIndexGroupsLikeGoingThroughAllOfHistory() {
        var random = SystemRandomNumberGenerator()
        for count in [0, 1, 7, 120] {
            let history = corpus(count, using: &random), groups = grouped(history), index = HistoryIndex(history)
            XCTAssertEqual(index.sessions.count, groups.count)
            for session in index.sessions {
                let turns = groups[session.id]!
                XCTAssertEqual(session.entries.map { history[$0].id }, turns.map(\.id))
                XCTAssertEqual(session.latest, turns.map(\.date).max())
                XCTAssertEqual(history[session.first].id, turns.min { $0.date < $1.date }!.id)
                XCTAssertEqual(session.kind, kind(turns))
                XCTAssertEqual(index.session(session.id)?.entries, session.entries)
            }
            for (newer, older) in zip(index.sessions, index.sessions.dropFirst()) {
                XCTAssertTrue(newer.latest > older.latest || (newer.latest == older.latest && newer.entries[0] < older.entries[0]))
            }
            XCTAssertNil(index.session(UUID()))
        }
    }

    func testPagesFiltersAndSearchCoverEveryConversationOnce() async throws {
        var random = SystemRandomNumberGenerator()
        model.history = corpus(150, using: &random)
        let groups = grouped(model.history)
        for wanted in [nil, "dictation", "command", "assistant"] as [String?] {
            var paged: [String] = [], page = 1
            while true {
                let value = try await backend.invoke("get_history", ["page": page, "limit": 7, "kind": wanted as Any? ?? NSNull()])
                paged += try ids(value); page += 1
                guard ((value as? [String: Any])?["pagination"] as? [String: Any])?["has_more"] as? Bool == true else { break }
            }
            let expected = groups.filter { wanted == nil || kind($0.value) == wanted }.keys.map(\.uuidString)
            XCTAssertEqual(paged.count, expected.count); XCTAssertEqual(Set(paged), Set(expected))
            for query in ["PROJECT", "résumés", "nothing has this", ""] {
                let hits = expected.filter { id in query.isEmpty || groups[UUID(uuidString: id)!]!.contains { $0.text.localizedCaseInsensitiveContains(query) || $0.answer.localizedCaseInsensitiveContains(query) } }
                let all = try ids(try await backend.invoke("search_transcripts", ["query": query, "limit": 200, "kind": wanted as Any? ?? NSNull()]))
                XCTAssertEqual(all, paged.filter(hits.contains), query)
                let few = try ids(try await backend.invoke("search_transcripts", ["query": query, "limit": 3, "kind": wanted as Any? ?? NSNull()]))
                XCTAssertEqual(few, Array(all.prefix(3)), query)
            }
        }
    }

    func testEveryChangeToHistoryIsSeen() async throws {
        func listed() async throws -> [String] { try ids(try await backend.invoke("get_history", [:])) }
        let first = HistoryEntry(date: Date(timeIntervalSinceNow: -60), mode: .dictation, text: "first", answer: "", duration: 1)
        let second = HistoryEntry(mode: .assistant, text: "second", answer: "", duration: 1)
        model.history = [first]
        var value = try await listed(); XCTAssertEqual(value, [first.id.uuidString])
        model.history.insert(second, at: 0)
        value = try await listed(); XCTAssertEqual(value, [second.id, first.id].map(\.uuidString))
        model.history[1].date = Date(timeIntervalSinceNow: 60)
        value = try await listed(); XCTAssertEqual(value, [first.id, second.id].map(\.uuidString))
        model.history[0].conversation = true
        value = try ids(try await backend.invoke("get_history", ["kind": "assistant"])); XCTAssertEqual(value, [second.id.uuidString])
        model.history[1].text = "changed"
        value = try ids(try await backend.invoke("search_transcripts", ["query": "changed"])); XCTAssertEqual(value, [first.id.uuidString])
        try model.deleteSessionChecked(first.id)
        value = try await listed(); XCTAssertEqual(value, [second.id.uuidString])
        do { _ = try await backend.invoke("get_session_detail", ["sessionId": first.id.uuidString]); XCTFail("a deleted conversation is gone") } catch {}
        try model.clearHistoryChecked()
        value = try await listed(); XCTAssertEqual(value, [])
    }

    func testWordsAreCountedAsSplittingOnWhiteSpaceDoes() {
        let pieces = [" ", " ", "\t", "\n", "\r\n", "\u{A0}", "\u{3000}", "\u{2028}", "\u{85}", "a", "Word", "don’t", "é", "e\u{301}", "\u{301}", "\u{200D}", "\u{FE0F}",
                      "👩🏽‍💻", "🏽", "🇹🇷", "“", "—", "\u{600}", "\u{6DD}", "سلام", "\u{64E}", "नमस्ते", "\u{93F}", "\u{D4E}", "\u{110BD}", "\u{E33}", "\u{EB3}", "漢字", "한", "\u{1161}", "\u{1C}", "\u{0}", "\u{200B}", "\u{FEFF}"]
        var random = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            let text = (0..<Int.random(in: 0...9, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
            XCTAssertEqual(UsageStatistics.words(text), text.split(whereSeparator: \.isWhitespace).count, text.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " "))
        }
    }

    func testDaysAreTheCalendarsAcrossClockChanges() throws {
        for zone in ["Europe/Berlin", "America/Sao_Paulo", "Asia/Beirut", "UTC"] {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            var dayOf = UsageStatistics.DayFinder(calendar: calendar)
            // Every 50 minutes for some 400 days back, then a few out of order.
            let start = Date(timeIntervalSince1970: 1_540_000_000)
            for step in Array(0..<11_500) + [3, 9_000, 4, 11_000] {
                let date = start.addingTimeInterval(-Double(step) * 3_000)
                XCTAssertEqual(dayOf(date), calendar.startOfDay(for: date), zone)
            }
        }
    }
}
