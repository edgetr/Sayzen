import CryptoKit
import Foundation
import XCTest
@testable import Sayzen

final class PrivacyAndTextTests: XCTestCase {
    func testDictionaryUsesWholeUnicodeTermsAndLiteralReplacement() {
        let terms = [VocabularyEntry(spoken: "ege", written: "Ege $1"), VocabularyEntry(spoken: "çağrı", written: "Çağrı")]
        XCTAssertEqual(TextRules.apply("ege, EGE and çağrı; not egehan or çağrılar", vocabulary: terms, snippets: []), "Ege $1, Ege $1 and Çağrı; not egehan or çağrılar")
    }
    func testSnippetExpandsAloneOrInsideASentence() {
        let snippet = SnippetEntry(trigger: "my signature", content: "Best,\nEge")
        XCTAssertEqual(TextRules.apply("My signature.", vocabulary: [], snippets: [snippet]), "Best,\nEge")
        XCTAssertEqual(TextRules.apply("Add my signature later.", vocabulary: [], snippets: [snippet]), "Add Best,\nEge later.")
    }
    func testDynamicSnippetUsesCapturedContextAndLiteralClipboard() {
        let context = TextRules.DynamicContext(clipboard: "captured $1\\text", date: Date(timeIntervalSince1970: 0), timezone: TimeZone(identifier: "UTC")!)
        let snippet = SnippetEntry(trigger: "context", content: "{sz.clipboard}\n{sz.timezone}\n{sz.datetime}")
        let result = TextRules.apply("Context!", vocabulary: [], snippets: [snippet], context: context)
        XCTAssertTrue(result.hasPrefix("captured $1\\text\n+00:00\n"))
        XCTAssertFalse(result.contains("{sz."))
        XCTAssertTrue(result.contains("1970"))
        XCTAssertEqual(TextRules.apply("say context later", vocabulary: [], snippets: [snippet], context: context), "say \(result) later")
        XCTAssertEqual(TextRules.apply("say contextual later", vocabulary: [], snippets: [snippet], context: context), "say contextual later")
    }
    /// The offset is the captured date's own, daylight saving and half-hour zones included, and the preview shows the same.
    @MainActor func testTimezoneTagUsesTheSignedOffsetOfTheCapturedDate() throws {
        let dates = ISO8601DateFormatter()
        for (zone, date, expected) in [("America/Los_Angeles", "2026-01-15T12:00:00Z", "-08:00"), ("America/Los_Angeles", "2026-07-15T12:00:00Z", "-07:00"),
                                       ("Asia/Kathmandu", "2026-10-21T12:00:00Z", "+05:45"), ("UTC", "2026-10-21T12:00:00Z", "+00:00")] {
            let context = TextRules.DynamicContext(date: try XCTUnwrap(dates.date(from: date)), timezone: try XCTUnwrap(TimeZone(identifier: zone)))
            XCTAssertEqual(context.expand("{sz.timezone}"), expected, zone)
            XCTAssertEqual(AppBackend.dynamicTagPreviews(context: context)["{sz.timezone}"], expected)
        }
    }
    func testHistoryIsEncryptedAuthenticatedAndUsesFreshNonce() throws {
        let key = SymmetricKey(size: .bits256)
        let item = HistoryEntry(mode: .assistant, text: "Private test transcript", answer: "Private test answer", duration: 2)
        let first = try HistoryCipher.seal([item], key: key)
        let second = try HistoryCipher.seal([item], key: key)
        XCTAssertNotEqual(first, second)
        XCTAssertNil(first.range(of: Data(item.text.utf8)))
        let restored = try HistoryCipher.open(first, key: key)
        XCTAssertEqual(restored[0].id, item.id)
        XCTAssertEqual(restored[0].answer, item.answer)
        XCTAssertThrowsError(try HistoryCipher.open(first, key: SymmetricKey(size: .bits256)))
        var tampered = first; tampered[tampered.count / 2] ^= 1
        XCTAssertThrowsError(try HistoryCipher.open(tampered, key: key))
    }
    func testSettingsRoundTripWithoutCredentialsOrAudio() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LocalStore(directory: directory, credentials: .ephemeral())
        var saved = SavedState(); saved.preferences.language = "tr"
        saved.vocabulary = [.init(spoken: "fit link", written: "FitLink")]
        try store.saveState(saved)
        XCTAssertEqual(try store.loadState().preferences.language, "tr")
        XCTAssertEqual(try store.loadState().vocabulary[0].written, "FitLink")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("settings.json")))
        func hasPrivateFields(_ value: Any) -> Bool {
            if let dictionary = value as? [String: Any] {
                return dictionary.contains { key, child in
                    ["apikey", "api_key", "transcript", "history", "audiopath"].contains(key.lowercased()) || hasPrivateFields(child)
                }
            }
            if let array = value as? [Any] { return array.contains(where: hasPrivateFields) }
            return false
        }
        XCTAssertFalse(hasPrivateFields(json))
    }
}
