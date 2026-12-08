import CryptoKit
import Foundation
import XCTest
@testable import Sayzen

@MainActor final class NotesPerformanceTests: XCTestCase {
    struct LegacyContents: Codable { var version = 1; var notes: [Note] }

    static func corpus() -> [Note] {
        (0..<325).map { i in
            var note = Note(id: "note-\(i)", title: i % 7 == 0 ? "Café PLAN \(i)" : "Notes \(i)",
                            body: String(repeating: "Common café **planning** [link](https://example.test) words.\n", count: 20 + i % 60),
                            kind: i >= 300 ? "meeting" : "note", createdAt: Int64(i), updatedAt: Int64(i))
            if i >= 300 {
                let turns: [JSONValue] = (0..<720).map { turn in
                    let text = "Common discussion about the project and the next planning steps. Café résumé. " + (turn == 719 ? "transcriptonlyneedle" : "")
                    return .object(["speaker": .string(turn % 2 == 0 ? "you" : "them"), "start": .number(Double(turn * 5)),
                                    "end": .number(Double(turn * 5 + 4)), "text": .string(text)])
                }
                note.meeting = .object(["transcript": .array(turns)])
            }
            if i < 10 { note.versions = (0..<20).map { NoteVersion(beforeTitle: note.title, beforeBody: note.body, afterTitle: note.title, afterBody: note.body + " changed", at: Int64($0)) } }
            if i < 30 { note.chat = (0..<20).map { NoteChatTurn(said: "Discuss the plan", reply: "Consider the project steps.", at: Int64($0)) } }
            return note
        }
    }

    func testHeavyStoreBenchmark() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SAYZEN_NOTES_BENCHMARK"] == "1", "Set SAYZEN_NOTES_BENCHMARK=1 for the synthetic heavy-store benchmark.")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.sealed"), key = SymmetricKey(size: .bits256)
        let fixture = try JSONEncoder().encode(LegacyContents(notes: Self.corpus()))
        try AES.GCM.seal(fixture, using: key, authenticating: Data("sayzen-notes-v1".utf8)).combined!.write(to: file)
        func measure(_ label: String, _ action: () throws -> Void) rethrows {
            var samples: [Double] = []
            for _ in 0..<7 {
                let start = ContinuousClock.now
                try action()
                let duration = start.duration(to: .now).components
                samples.append(Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15)
            }
            print("NOTES_BENCH \(label): \(String(format: "%.3f", samples.sorted()[3])) ms (median of 7)")
        }
        let store = NotesStore(file: file) { _ in key }
        _ = try store.all()
        // Warm the same read paths on both implementations; launch is measured separately with fresh stores.
        _ = try store.search("common"); _ = try store.list()
        try measure("commit") { _ = try store.update(id: "note-100", title: nil, body: "Small edited common note") }
        try measure("recordChat") { try store.recordChat(id: "note-100", turn: NoteChatTurn(said: "Hello", reply: "Reply", at: 999)) }
        for query in ["common", "transcriptonlyneedle", "absentwordxyz"] { try measure("search \(query)") { _ = try store.search(query) } }
        try measure("notes_list") { _ = try store.list() }
        try measure("launch") { _ = try NotesStore(file: file) { _ in key }.all() }
        print("NOTES_BENCH plaintext bytes: \(fixture.count)")
    }
}
