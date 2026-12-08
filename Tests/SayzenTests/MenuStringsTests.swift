import XCTest
@testable import Sayzen

/// The native menus read their words from i18n/en/menu.json.
final class MenuStringsTests: XCTestCase {
    func testAMissingKeyFallsBackToTheKeyAndTheLanguageIsEnglish() {
        XCTAssertEqual(MenuStrings(language: "en")["no.such.key"], "no.such.key")
        XCTAssertEqual(MenuStrings.language(setting: "tr"), "en")
        XCTAssertEqual(MenuStrings.language(setting: nil), "en")
    }

    func testTheMenuFileHasWords() throws {
        func keys(_ language: String) throws -> Set<String> {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("i18n/\(language)/menu.json")
            func flatten(_ value: Any, _ prefix: String) -> [String] {
                guard let object = value as? [String: Any] else { return [prefix] }
                return object.flatMap { flatten($0.value, prefix.isEmpty ? $0.key : prefix + "." + $0.key) }
            }
            return Set(flatten(try JSONSerialization.jsonObject(with: Data(contentsOf: url)), ""))
        }
        XCTAssertFalse(try keys("en").isEmpty)
    }

    /// The file is walked here the way every lookup used to walk it: each key must still give the same words.
    func testEveryKeyOfTheFileGivesItsWords() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("i18n/en/menu.json")
        let table = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        func walked(_ key: String) -> String {
            var node: Any? = table
            for part in key.split(separator: ".") { node = (node as? [String: Any])?[String(part)] }
            return node as? String ?? key
        }
        func keys(_ value: Any, _ prefix: String) -> [String] {
            guard let object = value as? [String: Any] else { return [prefix] }
            return [prefix] + object.flatMap { keys($0.value, prefix.isEmpty ? $0.key : prefix + "." + $0.key) }
        }
        let words = MenuStrings(language: "en")
        let all = keys(table, "")
        XCTAssertGreaterThan(all.count, 10)
        // Leaves, the groups above them (which are no words, so give the key back), and keys written oddly.
        let odd = all.map({ "." + $0 }) + all.map({ $0.replacingOccurrences(of: ".", with: "..") }) + ["", ".", "assistant_tasks", "assistant_tasks.choose.more"]
        for key in all + odd {
            XCTAssertEqual(words[key], walked(key), key)
        }
        XCTAssertEqual(words["quiet_run.timeout", values: ["agent": "Codex"]], walked("quiet_run.timeout").replacingOccurrences(of: "{agent}", with: "Codex"))
        XCTAssertTrue(words["quiet_run.timeout", values: ["agent": "Codex"]].contains("Codex"))
    }

    /// `MenuStrings(language:)` is made at every use; the file behind it is read once.
    func testTheFileIsReadOnceHoweverOftenItIsAsked() {
        _ = MenuStrings(language: "en")["assistant_tasks.choose"]
        let before = MenuStrings.fileReads
        for _ in 0..<200 { XCTAssertNotEqual(MenuStrings(language: "en")["assistant_tasks.choose"], "assistant_tasks.choose") }
        XCTAssertEqual(MenuStrings.fileReads, before, "200 more lookups read nothing from disk")
        // A language with no file stays the keys themselves.
        XCTAssertEqual(MenuStrings(language: "zz")["assistant_tasks.choose"], "assistant_tasks.choose")
    }
}
