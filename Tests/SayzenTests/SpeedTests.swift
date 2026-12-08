import CryptoKit
import Foundation
import XCTest
@testable import Sayzen

/// Timings of the work around a dictation that isn't the model: saving History, noting where it was dictated,
/// sealing a recording. Not part of the normal suite: `SAYZEN_SPEED=1 swift test --filter SpeedTests` prints them,
/// so a change to these paths can be compared before and after.
final class SpeedTests: XCTestCase {
    private func gate() throws { try XCTSkipUnless(ProcessInfo.processInfo.environment["SAYZEN_SPEED"] == "1", "set SAYZEN_SPEED=1 to time these") }

    private func milliseconds(_ runs: Int = 1, _ body: () throws -> Void) rethrows -> Double {
        let started = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<runs { try body() }
        return Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000 / Double(runs)
    }

    /// A long-time user's History: mostly dictations, some assistant turns that carry what their tools returned.
    static func history(dictations: Int = 4_000, assistant: Int = 150) -> [HistoryEntry] {
        let sentence = "Let's move the review to Thursday at three and tell Mert the build is ready for him to try. "
        var entries = (0..<dictations).map { index -> HistoryEntry in
            var entry = HistoryEntry(mode: .dictation, text: String(repeating: sentence, count: 1 + index % 4), answer: "", duration: 6)
            entry.rawText = entry.text.lowercased(); entry.sourceName = "Notes"; entry.sourceBundleID = "com.apple.Notes"
            return entry
        }
        entries += (0..<assistant).map { index -> HistoryEntry in
            var entry = HistoryEntry(mode: .assistant, text: "What changed in the billing project this week?", answer: String(repeating: sentence, count: 12), duration: 4)
            entry.toolEntries = (0..<3).map { tool in
                StoredToolEntry(id: "\(index)-\(tool)", name: "mcp__web__read", arguments: #"{"url":"https://example.com/page"}"#,
                                result: String(repeating: sentence, count: 220), status: "completed")
            }
            return entry
        }
        return entries
    }

    func testSavingHistoryAfterADictation() throws {
        try gate()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-speed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let history = Self.history(), key = SymmetricKey(size: .bits256)
        let sealed = try HistoryCipher.seal(history, key: key)
        print(String(format: "SPEED history: %d entries, %.1f MB sealed", history.count, Double(sealed.count) / 1_048_576))
        print(String(format: "SPEED history seal (encode + AES): %.1f ms", try milliseconds(5) { _ = try HistoryCipher.seal(history, key: key) }))
        print(String(format: "SPEED   of which encoding, in slices: %.1f ms; as one array: %.1f ms; AES alone: %.1f ms",
                     try milliseconds(5) { _ = try HistoryCipher.encoded(history) }, try milliseconds(5) { _ = try JSONEncoder().encode(history) },
                     try milliseconds(5) { _ = try AES.GCM.seal(sealed, using: key) }))
        print(String(format: "SPEED history write to disk: %.1f ms", try milliseconds(5) { try sealed.write(to: directory.appendingPathComponent("history.enc"), options: .atomic) }))
        print(String(format: "SPEED history open at launch: %.1f ms", try milliseconds(3) { _ = try HistoryCipher.open(sealed, key: key) }))
        XCTAssertEqual(try HistoryCipher.open(sealed, key: key).count, history.count)
    }

    @MainActor func testNotingWhereADictationWent() throws {
        try gate()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-speed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false))
        _ = backend.recordFormattingUse(appBundleID: "com.apple.Notes", appName: "Notes", websiteHost: nil)
        let each = milliseconds(50) { _ = backend.recordFormattingUse(appBundleID: "com.apple.Notes", appName: "Notes", websiteHost: "example.com") }
        print(String(format: "SPEED noting the app and site at a key press: %.2f ms", each))
    }

    func testSealingARecording() throws {
        try gate()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-speed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Three minutes of a tone that isn't silence, as a dictation near its usual upper length.
        let samples = (0..<(16_000 * 180)).map { Float(sin(Double($0) * 0.05)) * 0.3 }
        let url = directory.appendingPathComponent("recording.wav")
        try WAVFile.write(samples, to: url)
        var compressed: Data?
        let encode = milliseconds { compressed = RecordingAudio.compressed(url) }
        print(String(format: "SPEED recording of 3 min to AAC: %.0f ms (%.0f kB)", encode, Double(compressed?.count ?? 0) / 1024))
    }

    // MARK: Always run: the faster paths give the same result

    func testALongHistoryEncodedInSlicesIsTheSameHistory() throws {
        for count in [0, 1, 255, 256, 257, 1_000, 2_049] {
            let history = Array(Self.history(dictations: count, assistant: count / 40).shuffled().prefix(count))
            let whole = try JSONDecoder().decode([HistoryEntry].self, from: JSONEncoder().encode(history))
            let sliced = try JSONDecoder().decode([HistoryEntry].self, from: HistoryCipher.encoded(history))
            XCTAssertEqual(sliced.count, history.count, "\(count)")
            XCTAssertEqual(sliced.map(\.id), history.map(\.id), "in the same order")
            let canonical = JSONEncoder(); canonical.outputFormatting = [.sortedKeys]
            XCTAssertEqual(try canonical.encode(sliced), try canonical.encode(whole), "\(count)")
        }
        let key = SymmetricKey(size: .bits256), history = Self.history(dictations: 700, assistant: 10)
        XCTAssertEqual(try HistoryCipher.open(HistoryCipher.seal(history, key: key), key: key).map(\.id), history.map(\.id))
    }

    func testARecordingIsConvertedBesideTheTranscription() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-prepared-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("recording.wav")
        try WAVFile.write((0..<32_000).map { Float(sin(Double($0) * 0.05)) * 0.3 }, to: url)
        let prepared = PreparedRecording(url)
        let deadline = Date().addingTimeInterval(10)
        while prepared.ready() == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        let audio = try XCTUnwrap(prepared.ready())
        XCTAssertTrue(RecordingAudio.isMP4(audio))
        XCTAssertEqual(audio, RecordingAudio.compressed(url).map { _ in audio }, "the same conversion History did itself")
        // A recording that is gone (a cancelled dictation deletes its file) is simply never ready.
        let missing = PreparedRecording(directory.appendingPathComponent("gone.wav"))
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertNil(missing.ready())
    }
}
