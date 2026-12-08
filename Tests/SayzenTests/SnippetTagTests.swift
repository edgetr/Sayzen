import Foundation
import XCTest
@testable import Sayzen

/// Snippets saved by Sayzen 1.0.0 to 2.1.2 carry their tags as {gl.…}; they load as the {sz.…} tags they meant.
final class SnippetTagTests: XCTestCase {
    func testOlderSnippetTagsAreReadOnceAndExpand() {
        let content = "{gl.clipboard} at {gl.datetime} ({gl.timezone}) {gl.unknown}"
        let current = TextRules.currentSnippetTags(content)
        XCTAssertEqual(current, "{sz.clipboard} at {sz.datetime} ({sz.timezone}) {gl.unknown}")
        XCTAssertEqual(TextRules.currentSnippetTags(current), current)
        let expanded = TextRules.DynamicContext(clipboard: "Copied", timezone: TimeZone(secondsFromGMT: 3 * 3600)!).expand(current)
        XCTAssertTrue(expanded.hasPrefix("Copied at "))
        XCTAssertTrue(expanded.contains("(+03:00)"))
    }

    @MainActor func testSavedSnippetsLoadWithCurrentTags() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-snippet-tags-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID().uuidString
        let state: [String: Any] = ["schemaVersion": 2, "snippets": [["id": id, "trigger": "sign off", "content": "Sent {gl.datetime}"]]]
        try JSONSerialization.data(withJSONObject: state).write(to: directory.appendingPathComponent("frontend-state.json"))
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        _ = AppBackend(model: model, migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent.sqlite")))
        XCTAssertEqual(model.snippets.map(\.content), ["Sent {sz.datetime}"])
        XCTAssertEqual(model.snippets.first?.id.uuidString, id)
    }
}
