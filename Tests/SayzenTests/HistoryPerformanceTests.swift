import CryptoKit
import Foundation
import XCTest
@testable import Sayzen

/// How long the commands behind History, search and Insights hold the main actor with a long synthetic History.
/// Skipped unless SAYZEN_HISTORY_BENCHMARK=1; prints every sample and a digest of each answer, and asserts no duration.
@MainActor final class HistoryPerformanceTests: XCTestCase {
    private static let words = ["meeting", "notes", "project", "tomorrow", "parser", "review", "ferry", "harbour", "design", "budget", "email", "window",
                                "ticket", "release", "coffee", "invoice", "schedule", "draft", "summary", "question", "garden", "train", "letter", "number"]

    /// Made-up History, newest first as the app keeps it: seven dictations in ten, the rest questions and
    /// conversations of one to four turns. The same `count` always gives the same entries.
    static func corpus(_ count: Int, now: Date = Date(timeIntervalSince1970: 1_798_200_000)) -> [HistoryEntry] {
        var seed: UInt64 = 42
        func random(_ upper: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(upper))
        }
        func uuid(_ value: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-4000-8000-%012X", value))! }
        func sentence(_ length: Int) -> String { (0..<length).map { _ in words[random(words.count)] }.joined(separator: " ") }
        let apps = [("Mail", "com.example.mail"), ("Editor", "com.example.editor"), ("Browser", "com.example.browser"), ("Chat", "com.example.chat")]
        var oldestFirst: [HistoryEntry] = []
        var number = 0, date = now.addingTimeInterval(-Double(count) * 1_800)
        while oldestFirst.count < count {
            number += 1
            let kind = random(10), turns = kind < 7 ? 1 : 1 + random(4), session = uuid(1_000_000 + number), app = apps[random(apps.count)]
            for _ in 0..<turns where oldestFirst.count < count {
                date = date.addingTimeInterval(Double(60 + random(3_400)))
                var entry = HistoryEntry(mode: kind < 7 ? .dictation : .assistant, text: sentence(12 + random(50)) + (random(10) == 0 ? " café résumé" : ""),
                                         answer: kind < 7 ? "" : sentence(60 + random(120)), duration: Double(3 + random(40)))
                entry.id = uuid(oldestFirst.count + 1); entry.date = date; entry.sessionID = session
                entry.sourceName = app.0; entry.sourceBundleID = app.1
                if kind < 7 { entry.rawText = entry.text }
                if kind == 9 { entry.conversation = true }
                oldestFirst.append(entry)
            }
        }
        // One word that only the oldest entry holds: a search for it reads everything.
        oldestFirst[0].text += " lighthousekeeper"
        return oldestFirst.reversed()
    }

    func testLongHistoryBenchmark() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["SAYZEN_HISTORY_BENCHMARK"] == "1", "set SAYZEN_HISTORY_BENCHMARK=1 to time a long synthetic History")
        let label = environment["SAYZEN_HISTORY_BENCHMARK_LABEL"] ?? "run"
        for count in [500, 5_000, 20_000] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-history-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
            let backend = AppBackend(model: model)
            model.history = Self.corpus(count)
            let oldest = try XCTUnwrap(model.history.last?.sessionID).uuidString
            func measure(_ name: String, changes: Bool = false, _ calls: [(String, [String: Any])]) async throws {
                var samples: [String] = [], digest = ""
                for sample in 0..<9 {
                    // As after a dictation: History changed since the last call.
                    if changes { model.history[0].text += "." }
                    let start = DispatchTime.now().uptimeNanoseconds
                    var answers: [Any] = []
                    for (command, args) in calls { answers.append(try await backend.invoke(command, args) ?? NSNull()) }
                    let spent = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                    // The same History gives the same answer in every build: compare the digests of two builds.
                    if sample == 0 {
                        let data = try JSONSerialization.data(withJSONObject: answers, options: [.sortedKeys, .fragmentsAllowed])
                        digest = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
                    }
                    if sample > 0 { samples.append(String(format: "%.3f", spent)) }
                }
                print("HISTORY_BENCH\t\(label)\t\(count)\t\(name)\t\(samples.joined(separator: ","))\t\(digest)")
            }
            let page: (Int) -> (String, [String: Any]) = { ("get_history", ["page": $0, "limit": 25]) }
            try await measure("open", [page(1)])
            try await measure("open-after-change", changes: true, [page(1)])
            try await measure("refresh-4-pages", changes: true, (1...4).map(page))
            try await measure("dictation-tab", [("get_history", ["page": 1, "limit": 25, "kind": "dictation"])])
            try await measure("session-detail-oldest", [("get_session_detail", ["sessionId": oldest])])
            try await measure("search-common", [("search_transcripts", ["query": "project", "limit": 50])])
            try await measure("search-palette-common", [("search_transcripts", ["query": "project", "limit": 5])])
            try await measure("search-rare", [("search_transcripts", ["query": "lighthousekeeper", "limit": 50])])
            try await measure("search-none", [("search_transcripts", ["query": "zeppelin", "limit": 50])])
            try await measure("search-accent", [("search_transcripts", ["query": "résumés", "limit": 50])])
            try await measure("insights", [("get_analytics", [:]), ("get_analytics_daily", [:])])
            try await measure("formatting-apps", [("get_formatting_apps", [:])])
        }
    }
}
