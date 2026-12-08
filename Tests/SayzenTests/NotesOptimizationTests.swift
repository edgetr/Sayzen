import CryptoKit
import Foundation
import XCTest
@testable import Sayzen

@MainActor final class NotesOptimizationTests: XCTestCase {
    private func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
    // The pre-optimization search, deliberately independent of the store's caches.
    private func legacySearch(_ notes: [Note], _ query: String, limit: Int) -> [(Note, String)] {
        let words = fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        let notes = notes.sorted { $0.updatedAt > $1.updatedAt }
        guard !words.isEmpty else { return notes.prefix(limit).map { ($0, $0.preview) } }
        var titled: [(Note, String)] = [], bodied: [(Note, String)] = []
        for note in notes {
            let spoken = note.meeting.map { "\n" + MeetingNoteAccess.searchableText($0) } ?? ""
            let title = fold(note.title), body = fold(note.body + spoken)
            guard words.allSatisfy({ title.contains($0) || body.contains($0) }) else { continue }
            let plain = Note.plainText(note.body + spoken, limit: 4_000)
            var snippet = String(plain.prefix(200))
            if let word = words.first(where: { body.contains($0) }), let range = fold(plain).range(of: word) {
                let offset = fold(plain).distance(from: fold(plain).startIndex, to: range.lowerBound)
                let start = max(0, offset - 80)
                snippet = (start > 0 ? "…" : "") + String(plain.dropFirst(start).prefix(200)) + (start + 200 < plain.count ? "…" : "")
            }
            if words.allSatisfy(title.contains) { titled.append((note, snippet)) } else { bodied.append((note, snippet)) }
        }
        return Array((titled + bodied).prefix(limit))
    }

    func testSearchAndListsMatchLegacyAcrossCorpusAndMutations() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.sealed"), key = SymmetricKey(size: .bits256)
        var corpus = NotesPerformanceTests.corpus()
        corpus[51].body = "中文 한글 Русский 👩🏽‍💻 mixed common words"
        corpus[51].extra["future"] = .object(["nested": .array([.null, .number(3.5), .string("escaped\n\"/é")])])
        corpus[50].body = "École CAFÉ ＰＬＡＮ Straße İstanbul résumé\n" + String(repeating: "long words ", count: 1000) + " tailneedle"
        try AES.GCM.seal(JSONEncoder().encode(NotesPerformanceTests.LegacyContents(notes: corpus)), using: key,
                         authenticating: Data("sayzen-notes-v1".utf8)).combined!.write(to: file)
        let store = NotesStore(file: file) { _ in key }
        func compare() throws {
            for query in ["", "common", "cafe PLAN", "résumé", "ＥＣＯＬＥ", "transcriptonlyneedle", "tailneedle", "absentxyz", "notes common", "Straße", "中文", "한글", "Русский"] {
                let expected = legacySearch(try store.all(), query, limit: 20)
                let actual = try store.search(query)
                XCTAssertEqual(actual.map(\.note), expected.map { $0.0 }, query)
                XCTAssertEqual(actual.map(\.snippet), expected.map { $0.1 }, query)
            }
            let expected = try store.all().sorted { $0.updatedAt > $1.updatedAt }.map(NotesStore.listItem)
            XCTAssertTrue(NSArray(array: try store.list()).isEqual(to: expected))
        }
        try compare()
        _ = try store.update(id: "note-50", title: "Changed café", body: "new common words")
        try store.recordChat(id: "note-50", turn: .init(said: "said", reply: "reply", at: 1))
        try compare()
        try store.delete(id: "note-10")
        _ = try store.create(title: "École", body: "tailneedle", kind: nil, source: "person")
        try compare()
    }

    func testCachedWritesRemainLegacyReadableAndFailuresAreSynchronous() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.sealed"), key = SymmetricKey(size: .bits256)
        var unavailable = false
        let store = NotesStore(file: file) { _ in unavailable ? nil : key }
        func compare() throws {
            let data = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: file)), using: key, authenticating: Data("sayzen-notes-v1".utf8))
            let decoded = try JSONDecoder().decode(NotesPerformanceTests.LegacyContents.self, from: data)
            XCTAssertEqual(decoded.version, 1)
            XCTAssertEqual(decoded.notes, try store.all())
            // Single-note JSON uses the same default options as the legacy array encoding.
            let legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(NotesPerformanceTests.LegacyContents(notes: store.all()))) as! NSDictionary
            XCTAssertTrue(legacy.isEqual(to: try JSONSerialization.jsonObject(with: data) as! [AnyHashable: Any]))
        }
        let a = try store.create(title: "A", body: "before", kind: nil, source: "person")
        _ = try store.createMeeting(title: "Meeting", body: "summary", meeting: .object(["unknown": .array([.null, .string("escaped\n\"/é"), .bool(true)])]))
        try compare()
        _ = try store.sayzenEdit(id: a.id, body: "after")
        try store.recordChat(id: a.id, turn: .init(said: "said", reply: "reply", at: 2))
        try compare()
        let before = try Data(contentsOf: file)
        unavailable = true
        XCTAssertThrowsError(try store.update(id: a.id, title: nil, body: "refused"))
        XCTAssertEqual(try store.note(a.id).body, "after")
        XCTAssertEqual(try Data(contentsOf: file), before)
        unavailable = false
        // Force an atomic-write failure without relying on permissions (tests may run as an administrator).
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.update(id: a.id, title: nil, body: "disk refused"))
        XCTAssertEqual(try store.note(a.id).body, "after")
        try FileManager.default.removeItem(at: file)
        _ = try store.undo(id: a.id)
        try compare()
        try store.delete(id: a.id)
        try compare()
    }

    func testReadEventsReuseAgentFlagsButExplicitStatusRefreshesThem() {
        var cache: [[String: Any]]?
        var probes = 0
        func installed(_ id: String) -> Bool { probes += 1; return id == "codex" }
        let initial = NotesAccessAgentSnapshot.payload(cached: &cache, refresh: false, installed: installed)
        for _ in 0..<30 {
            let event = NotesAccessAgentSnapshot.payload(cached: &cache, refresh: false, installed: installed)
            XCTAssertTrue(NSArray(array: event).isEqual(to: initial))
        }
        XCTAssertEqual(probes, 2)
        _ = NotesAccessAgentSnapshot.payload(cached: &cache, refresh: true, installed: installed)
        XCTAssertEqual(probes, 4)
    }

    func testFullChatRepliesKeepOnlyVisibleRetainedTurns() {
        let turns = (0..<60).map { NoteChatTurn(said: "said", reply: "notice", at: Int64($0)) }
        let replies = Dictionary(uniqueKeysWithValues: (0..<100).map { (Int64($0), "full \($0)") })
        let kept = WebCoordinator.retainedNoteChatReplies(replies, turns: turns)
        XCTAssertEqual(kept.count, 40)
        XCTAssertEqual(kept[20], "full 20")
        XCTAssertNil(kept[19]); XCTAssertNil(kept[60])
        XCTAssertTrue(WebCoordinator.retainedNoteChatReplies(replies, turns: []).isEmpty)
        var notes = Dictionary(uniqueKeysWithValues: (0..<20).map { ("note-\($0)", [Int64($0): "reply"]) })
        WebCoordinator.trimNoteChatReplyNotes(&notes)
        XCTAssertEqual(notes.count, 6)
        XCTAssertEqual(Set(notes.keys), Set((14..<20).map { "note-\($0)" }))
    }
}
