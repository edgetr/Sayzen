import Foundation
import XCTest
@testable import Sayzen

/// Settings › Connections › How tools run: "Run tools without asking", the web search options and the per-answer search limit, and
/// the documentation search that reads the site itself. Inert handlers and fake readers only: no network.
@MainActor final class ToolSettingsTests: XCTestCase {
    private var directories: [URL] = []
    override func tearDown() async throws {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories.removeAll()
    }
    private func runtime() -> (MCPRuntime, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-tool-settings-\(UUID())", isDirectory: true)
        directories.append(directory)
        return (MCPRuntime(directory: directory, approvalTimeout: 0.3), directory)
    }
    private func register(_ runtime: MCPRuntime, server: String = "fixture", name: String = "inert", approval: String = "ask") {
        runtime.registerBuiltin(server: server, name: name, title: "Inert", description: "No effects", inputSchema: ["type": "object", "properties": [:]], defaultApproval: approval) { _ in "ran" }
    }
    private func assertTimesOut(_ runtime: MCPRuntime, _ name: String, _ message: String) async {
        do { _ = try await runtime.callTool(name: name, arguments: [:]); XCTFail(message) }
        catch let error as MCPRuntimeError { guard case .timeout = error else { return XCTFail("\(error)") } }
        catch { XCTFail("\(error)") }
    }

    func testAskFirstToolsRunWithoutAskingOnlyWhenAllowedAndAgentTasksStillAsk() async throws {
        let (runtime, _) = runtime(); defer { runtime.shutdown() }
        register(runtime)
        runtime.registerBuiltin(server: "fixture", name: "agent", title: "Agent", description: "Hands off", inputSchema: ["type": "object", "properties": [:]], defaultApproval: "auto",
                                approvalContext: { _ in MCPBuiltinApprovalContext(agentPreview: ["agent": "claude"]) }) { _ in "sent" }
        var asked = 0
        runtime.eventSink = { event, _ in if event == "command-tool-approval-requested" { asked += 1 } }
        // Off: the tool waits for an answer, which never comes here.
        await assertTimesOut(runtime, "mcp__fixture__inert", "Ask first must wait for an answer")
        XCTAssertEqual(asked, 1)
        _ = try await runtime.invoke("update_mcp_tool_settings", args: ["allowAllTools": true])
        let result = try await runtime.callTool(name: "mcp__fixture__inert", arguments: [:])
        XCTAssertEqual(result, "ran")
        XCTAssertEqual(asked, 1, "nothing is asked once tools run without asking")
        await assertTimesOut(runtime, "mcp__fixture__agent", "A task for an agent must wait for the person")
        XCTAssertEqual(asked, 2)
        // Never still refuses.
        _ = try await runtime.invoke("update_mcp_tool_approval_policy", args: ["serverId": "fixture", "toolName": "inert", "policy": "deny"])
        do { _ = try await runtime.callTool(name: "mcp__fixture__inert", arguments: [:]); XCTFail("Never must refuse") }
        catch let error as MCPRuntimeError { guard case .denied = error else { return XCTFail("\(error)") } }
    }

    func testSettingsPersistReloadAndRejectUnknownValues() async throws {
        let (first, directory) = runtime()
        _ = try await first.invoke("update_mcp_tool_settings", args: ["allowAllTools": true, "options": ["search_pages": 5, "page_characters": 20_000, "searches_per_answer": 2]])
        first.shutdown()
        let reloaded = MCPRuntime(directory: directory); defer { reloaded.shutdown() }
        XCTAssertTrue(reloaded.allowAllTools)
        XCTAssertEqual(reloaded.toolOptions, MCPToolOptions(raw: ["search_pages": 5, "page_characters": 20_000, "searches_per_answer": 2]))
        for bad: [String: Any] in [["options": ["search_pages": 9]], ["options": ["anything": 1]], ["allowAllTools": "yes"]] {
            do { _ = try await reloaded.invoke("update_mcp_tool_settings", args: bad); XCTFail("\(bad) must be refused") } catch {}
        }
        XCTAssertEqual(reloaded.toolOptions.searchPages, 5, "a refused change leaves every option as it was")
        XCTAssertEqual(MCPToolOptions(raw: ["search_pages": 50, "page_characters": 1]), MCPToolOptions(), "a hand-edited value outside the choices falls back")
    }

    func testWebSearchesPerAnswerAreLimitedAndReadTheChosenPages() async throws {
        let (runtime, _) = runtime(); defer { runtime.shutdown() }
        register(runtime, server: "web", name: "web_search", approval: "auto")
        register(runtime, server: "web", name: "deep_research", approval: "auto")
        _ = try await runtime.invoke("update_mcp_tool_settings", args: ["options": ["searches_per_answer": 2]])
        let answer = UUID()
        _ = try await runtime.callTool(name: "mcp__web__web_search", arguments: [:], operationID: answer)
        _ = try await runtime.callTool(name: "mcp__web__deep_research", arguments: [:], operationID: answer)
        do { _ = try await runtime.callTool(name: "mcp__web__web_search", arguments: [:], operationID: answer); XCTFail("The third search must be refused") }
        catch let error as MCPRuntimeError { guard case .searchLimit(2) = error else { return XCTFail("\(error)") } }
        let next = try await runtime.callTool(name: "mcp__web__web_search", arguments: [:], operationID: UUID())
        XCTAssertEqual(next, "ran", "the next answer starts again")

        let html = #"<a class="result__a" href="https://one.example.com/">One</a><a class="result__snippet">first</a><a class="result__a" href="https://two.example.com/">Two</a><a class="result__snippet">second</a>"#
        let result = try await BuiltinTools.search("query", readPages: true, pages: 1, characters: 5) { url in url.host == "html.duckduckgo.com" ? html : "<p>abcdefghij</p>" }
        let rows = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])?["results"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["text"] as? String }, ["abcde", nil], "only the chosen number of pages, at the chosen length")
    }

    // MARK: Documentation

    nonisolated private static let sitemap = """
    <urlset>
      <url><loc>https://sayzen-app.vercel.app</loc></url>
      <url><loc>https://sayzen-app.vercel.app/download</loc></url>
      <url><loc>https://sayzen-app.vercel.app/docs</loc></url>
      <url><loc> https://sayzen-app.vercel.app/docs/getting-started </loc></url>
      <url><loc>https://sayzen-app.vercel.app/docs/personalization/dictionary</loc></url>
      <url><loc>https://elsewhere.example.com/docs/evil</loc></url>
      <url><loc>http://sayzen-app.vercel.app/docs/plain</loc></url>
      <url><loc>https://sayzen-app.vercel.app/docs/getting-started</loc></url>
    </urlset>
    """

    func testDocsSearchReadsOnlyTheSitesOwnPagesAndRanksByTheQuestion() async throws {
        XCTAssertEqual(DocsSearch.pages(sitemap: Self.sitemap).map(\.path), ["/docs", "/docs/getting-started", "/docs/personalization/dictionary"])
        let pages: [String: String] = [
            "/docs": "<title>Docs</title><nav>Dictionary dictation</nav><main>Overview of everything.</main>",
            "/docs/getting-started": "<title>Getting started</title><nav>Dictionary</nav><main>Hold fn to dictate. Whisper transcribes speech on your Mac.</main>",
            "/docs/personalization/dictionary": "<title>Dictionary</title><main>Teach Sayzen the words you use.</main>",
        ]
        let result = try await BuiltinTools.searchDocs("How does Sayzen transcription of speech work?") { url in
            if url.path == "/sitemap.xml" { return Self.sitemap }
            guard let page = pages[url.path] else { throw URLError(.fileDoesNotExist) }
            return page
        }
        let rows = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])?["results"] as? [[String: Any]])
        XCTAssertEqual(rows.first?["url"] as? String, "https://sayzen-app.vercel.app/docs/getting-started")
        XCTAssertEqual(rows.first?["text"] as? String, "Hold fn to dictate. Whisper transcribes speech on your Mac.", "only the page's own content, without the navigation")
        let survived = try await BuiltinTools.searchDocs("dictionary") { url in
            if url.path == "/sitemap.xml" { return Self.sitemap }
            if url.path == "/docs/personalization/dictionary" { return "<title>Dictionary</title><main>Words.</main>" }
            throw URLError(.timedOut)
        }
        let kept = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(survived.utf8)) as? [String: Any])?["results"] as? [[String: Any]])
        XCTAssertEqual(kept.map { $0["title"] as? String }, ["Dictionary"], "a page that fails leaves the others")
    }

    /// A conversation about Sayzen asks several questions: the site is read for the first, not for each.
    func testDocsPagesAreKeptAFewMinutesAndReadAgainAfterThat() async throws {
        final class Reads: @unchecked Sendable {
            private let lock = NSLock(); private var urls: [String] = []
            func add(_ url: URL) { lock.lock(); urls.append(url.path); lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return urls.count }
        }
        let reads = Reads(), cache = DocsSearch.Cache(), start = Date(timeIntervalSince1970: 1_800_000_000)
        let pages: [String: String] = [
            "/docs": "<title>Docs</title><main>Overview of everything.</main>",
            "/docs/getting-started": "<title>Getting started</title><main>Hold fn to dictate. Whisper transcribes speech on your Mac.</main>",
            "/docs/personalization/dictionary": "<title>Dictionary</title><main>Teach Sayzen the words you use.</main>",
        ]
        let reader: @Sendable (URL) async throws -> String = { url in
            reads.add(url)
            if url.path == "/sitemap.xml" { return Self.sitemap }
            guard let page = pages[url.path] else { throw URLError(.fileDoesNotExist) }
            return page
        }
        let uncached = try await BuiltinTools.searchDocs("transcription of speech", reader: reader)
        XCTAssertEqual(reads.count, 4, "the sitemap and three pages")
        let first = try await BuiltinTools.searchDocs("transcription of speech", cache: cache, now: start, reader: reader)
        XCTAssertEqual(first, uncached, "the same answer with or without the cache")
        XCTAssertEqual(reads.count, 8)
        let again = try await BuiltinTools.searchDocs("transcription of speech", cache: cache, now: start.addingTimeInterval(120), reader: reader)
        XCTAssertEqual(again, first)
        let other = try await BuiltinTools.searchDocs("dictionary words", cache: cache, now: start.addingTimeInterval(290), reader: reader)
        XCTAssertEqual(reads.count, 8, "two more questions within five minutes read nothing")
        let top = try XCTUnwrap(((try JSONSerialization.jsonObject(with: Data(other.utf8)) as? [String: Any])?["results"] as? [[String: Any]])?.first)
        XCTAssertEqual(top["title"] as? String, "Dictionary", "each question is ranked afresh")
        _ = try await BuiltinTools.searchDocs("dictionary", cache: cache, now: start.addingTimeInterval(301), reader: reader)
        XCTAssertEqual(reads.count, 12, "after five minutes the site is read again")
        _ = try await BuiltinTools.searchDocs("dictionary", site: URL(string: "https://other.example.com")!, cache: cache, now: start.addingTimeInterval(302)) { url in
            reads.add(url); return url.path == "/sitemap.xml" ? "<urlset><url><loc>https://other.example.com/docs</loc></url></urlset>" : "<title>Other</title><main>Other docs.</main>"
        }
        XCTAssertEqual(reads.count, 14, "another site's pages are its own")

        // A read with a page missing is answered from what came, and not kept: the next question tries again.
        let partial = DocsSearch.Cache()
        let flaky: @Sendable (URL) async throws -> String = { url in
            reads.add(url)
            if url.path == "/sitemap.xml" { return Self.sitemap }
            if url.path == "/docs/getting-started" { throw URLError(.timedOut) }
            return pages[url.path] ?? ""
        }
        _ = try await BuiltinTools.searchDocs("dictionary", cache: partial, now: start, reader: flaky)
        XCTAssertTrue(partial.isEmpty)
        _ = try await BuiltinTools.searchDocs("dictionary", cache: partial, now: start.addingTimeInterval(1), reader: flaky)
        XCTAssertEqual(reads.count, 22)
    }
}

/// Esc closes an answer the island shows even while Sayzen's own window is in front.
final class IslandEscapeTests: XCTestCase {
    @MainActor func testEscapeClosesAnswersAndErrorsOnly() {
        XCTAssertTrue(WebCoordinator.islandTakesEscape(mode: .assistant, phase: .answer))
        XCTAssertTrue(WebCoordinator.islandTakesEscape(mode: .assistant, phase: .error))
        XCTAssertFalse(WebCoordinator.islandTakesEscape(mode: .assistant, phase: .idle))
        XCTAssertFalse(WebCoordinator.islandTakesEscape(mode: .dictation, phase: .answer))
    }
}
