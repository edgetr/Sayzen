import Foundation
import XCTest
@testable import Sayzen

@MainActor final class CommandWebContextTests: XCTestCase {
    private let selected = URL(string: "https://selected.example/article?private=query#section")!
    private let browser = URL(string: "https://browser.example/page?private=tab")!
    func testExplicitSelectedAndBrowserURLPrecedenceAndInvalidExplicitURLDoesNotRetarget() throws {
        let context = CommandWebContext(selectedText: selected.absoluteString, browserURL: browser)
        XCTAssertEqual(try context.resolve(explicit: nil), selected)
        XCTAssertEqual(try context.resolve(explicit: "https://explicit.example/"), URL(string: "https://explicit.example/")!)
        for value in ["file:///tmp/private.txt", "javascript:alert(1)", "https://user:secret@example.com/path", "not a URL"] {
            XCTAssertThrowsError(try context.resolve(explicit: value), "Invalid explicit URL must not silently read a different page")
        }
        XCTAssertEqual(try CommandWebContext(browserURL: browser).resolve(explicit: nil), browser)
        XCTAssertThrowsError(try CommandWebContext().resolve(explicit: nil))
        // A link inside selected text counts; a mail link, two links or a file page do not.
        XCTAssertEqual(try CommandWebContext(selectedText: "Please read <\(selected.absoluteString)>", browserURL: browser).resolve(explicit: nil), selected)
        XCTAssertEqual(try CommandWebContext(selectedText: "mailto:someone@example.com", browserURL: browser).resolve(explicit: nil), browser)
        XCTAssertNil(CommandWebContext(selectedText: "https://one.example https://two.example").selectedURL)
        XCTAssertNil(CommandWebContext(browserURL: URL(string: "file:///tmp/private.txt")).browserURL)
    }
    func testMalformedProvidedURLCannotBecomeOmittedURLAndReadAnotherPage() throws {
        let context = CommandWebContext(browserURL: browser), turn = UUID()
        for provided in [123, ["https://other.example/"], ["url": "https://other.example/"], NSNull(), "file:///tmp/file.txt"] as [Any] {
            XCTAssertThrowsError(try context.approvalContext(arguments: ["url": provided], turnID: turn, isCurrent: { _ in true }, execute: { _ in XCTFail("Malformed URL read fallback page"); return "unreachable" }))
        }
    }
    func testInitialHintNeverCarriesTheURLAndNamesOnlyEnabledRelevantTools() {
        let context = CommandWebContext(browserURL: browser)
        let hint = context.initialText("Hello", tools: [["name": "mcp__web__fetch_url"]])
        XCTAssertTrue(hint.contains("mcp__web__fetch_url"))
        XCTAssertFalse(hint.contains(browser.absoluteString)); XCTAssertFalse(hint.contains("private=tab"))
        XCTAssertEqual(context.initialText("Hello", tools: [["name": "mcp__web__youtube_summary"]]), "Hello")
        XCTAssertEqual(CommandWebContext().initialText("Hello", tools: [["name": "mcp__web__fetch_url"]]), "Hello")
    }
    func testFollowUpRetainsPinnedPageOnlyUntilNewLinkOrBrowserPageIsCaptured() throws {
        let first = CommandWebContext(selectedText: selected.absoluteString, browserURL: browser)
        let retained = first.following(selectedText: "Some ordinary highlighted text", browserURL: nil)
        XCTAssertEqual(try retained.resolve(explicit: nil), selected)
        let next = retained.following(selectedText: "", browserURL: URL(string: "https://next.example/page")!)
        XCTAssertEqual(try next.resolve(explicit: nil).host, "next.example")
        XCTAssertNil(next.selectedURL)
    }
    func testNativeFallbackIsShownForApprovalAndUsesPinnedURLAfterAllow() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-web-context-\(UUID())")
        let runtime = MCPRuntime(directory: directory)
        defer { runtime.shutdown(); try? FileManager.default.removeItem(at: directory) }
        let turn = UUID()
        var activeTurn = turn, current = CommandWebContext(browserURL: browser), pending: [String: Any]?, read: [String] = []
        runtime.registerBuiltin(server: "web", name: "fetch_url", title: "Read a page", description: "Fixture", inputSchema: ["type": "object", "properties": ["url": ["type": "string"]]], approvalContext: { arguments in
            try current.approvalContext(arguments: arguments, turnID: activeTurn, isCurrent: { activeTurn == $0 }) { url in
                read.append(url); return "synthetic page"
            }
        }) { _ in XCTFail("Bound authorization handler must execute"); return "unreachable" }
        runtime.eventSink = { event, payload in if event == "command-tool-approval-requested" { pending = payload } }
        let task = Task { try await runtime.callTool(name: "mcp__web__fetch_url", arguments: [:]) }
        for _ in 0..<100 { if pending != nil { break }; try await Task.sleep(for: .milliseconds(5)) }
        let approval = try XCTUnwrap(pending)
        XCTAssertTrue(read.isEmpty)
        XCTAssertEqual((approval["arguments"] as? [String: String])?["url"], browser.absoluteString)
        current = CommandWebContext(browserURL: URL(string: "https://different.example/later-focus"))
        _ = try await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": try XCTUnwrap(approval["requestId"]), "decision": "allow_once"])
        let result = try await task.value
        XCTAssertEqual(result, "synthetic page")
        XCTAssertEqual(read, [browser.absoluteString])
        // A new turn cancels a retained authorized handler before it fetches.
        let old = try current.approvalContext(arguments: [:], turnID: turn, isCurrent: { activeTurn == $0 }) { _ in XCTFail("Old turn fetched"); return "late" }
        activeTurn = UUID()
        do { _ = try await XCTUnwrap(old.authorizedHandler)([:]); XCTFail("Old turn executed") } catch is CancellationError { }
    }
    func testCancellationOrTurnReplacementAfterFetchRejectsLateResult() async throws {
        let turn = UUID(), context = CommandWebContext(browserURL: browser)
        var activeTurn = turn
        let approved = try context.approvalContext(arguments: [:], turnID: turn, isCurrent: { activeTurn == $0 }) { _ in activeTurn = UUID(); return "late result" }
        do { _ = try await XCTUnwrap(approved.authorizedHandler)([:]); XCTFail("Late result escaped") } catch is CancellationError { }
        let cancelled = Task {
            let value = try context.approvalContext(arguments: [:], turnID: turn, isCurrent: { _ in true }) { _ in XCTFail("Cancelled handler fetched"); return "unreachable" }
            return try await XCTUnwrap(value.authorizedHandler)([:])
        }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancelled task fetched") } catch is CancellationError { }
    }
}
