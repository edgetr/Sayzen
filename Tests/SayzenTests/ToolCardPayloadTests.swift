import Foundation
import XCTest
@testable import Sayzen

/// Tool results become island cards only from what the tool really returned; nothing is invented.
final class ToolCardPayloadTests: XCTestCase {
    private func json(_ value: Any) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self) }

    func testAnMCPEnvelopePassesThroughWithItsMetadataAndFailure() throws {
        let original: [String: Any] = ["content": [["type": "text", "text": "Original text"]], "structuredContent": ["tasks": [["name": "Real task", "done": false]]],
                                       "_meta": ["com.sayzen/card": ["kind": "tasks", "shape": "list", "at": "/tasks"]], "isError": false]
        XCTAssertEqual(try json(ToolCardPayload.make(serverID: "custom", toolName: "list", result: try json(original))), try json(original))
        let failed = ToolCardPayload.make(serverID: "custom", toolName: "list", result: try json(original), isError: true)
        XCTAssertEqual(failed["isError"] as? Bool, true)
        XCTAssertEqual(try json(failed["_meta"]!), try json(original["_meta"]!))
    }

    func testKnownToolsGetCardsBuiltFromTheirOwnRecords() throws {
        let records: [[String: Any]] = [["date": "2026-10-21T10:00:00Z", "transcript": "What was requested?", "answer": "Actual saved answer"]]
        let history = ToolCardPayload.make(serverID: "sayzen", toolName: "search_history", result: try json(records))
        let item = try XCTUnwrap(((history["structuredContent"] as? [String: Any])?["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(item["body"] as? [String], ["Actual saved answer"])
        XCTAssertNil(item["url"])
        let video = ToolCardPayload.make(serverID: "web", toolName: "youtube_summary", result: try json(["url": "https://www.youtube.com/watch?v=real-video-id", "captions": "Captions"]))
        let videoItem = try XCTUnwrap((video["structuredContent"] as? [String: Any])?["items"] as? [String: Any])
        XCTAssertEqual(videoItem["id"] as? String, "real-video-id")
        for key in ["playing", "image", "duration", "progress"] { XCTAssertNil(videoItem[key], "no invented playback or thumbnail") }
        XCTAssertNil(ToolCardPayload.make(serverID: "web", toolName: "youtube_summary", result: try json(["url": "https://unrelated.invalid/watch?v=example"]))["_meta"])
    }

    func testErrorsEmptyListsAndUnsupportedToolsNeverGetInventedCards() throws {
        let results: [(String, String, Any)] = [("system", "utilities", ["expression": "1+1", "result": 2]), ("web", "web_search", ["results": [["title": "Real result", "url": "https://example.com"]]]), ("sayzen", "search_history", [[String: Any]]())]
        for (server, name, result) in results {
            let payload = ToolCardPayload.make(serverID: server, toolName: name, result: try json(result))
            XCTAssertNil(payload["_meta"])
            XCTAssertEqual(try json(payload["structuredContent"]!), try json(result))
        }
        let failed = ToolCardPayload.make(serverID: "sayzen", toolName: "search_history", result: try json([["transcript": "Error text"]]), isError: true)
        XCTAssertEqual(failed["isError"] as? Bool, true); XCTAssertNil(failed["_meta"])
    }
}
