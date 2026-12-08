import Foundation
import XCTest
@testable import Sayzen

final class AsyncHotPathTests: XCTestCase {
    @MainActor func testMissingConnectorsAreDiscoveredInParallelWithAFourServerLimit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-discovery-\(UUID())")
        let configuration = directory.appendingPathComponent("MCP")
        try FileManager.default.createDirectory(at: configuration, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("fixture.py")
        try """
        import json, pathlib, sys, time
        folder, name = pathlib.Path(sys.argv[1]), sys.argv[2]
        for line in sys.stdin:
            m = json.loads(line)
            if 'id' not in m: continue
            if m['method'] == 'initialize':
                result = {'protocolVersion': '2025-11-25', 'capabilities': {}}
            else:
                (folder / name).touch()
                while not (folder / 'release').exists(): time.sleep(0.005)
                result = {'tools': [{'name': 'read', 'inputSchema': {'type': 'object'}}]}
            print(json.dumps({'jsonrpc': '2.0', 'id': m['id'], 'result': result}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let servers = Dictionary(uniqueKeysWithValues: (0..<5).map { index in
            ("s\(index)", ["command": "/usr/bin/python3", "args": ["-u", script.path, directory.path, "started\(index)"]] as [String: Any])
        })
        try JSONSerialization.data(withJSONObject: ["mcpServers": servers]).write(to: configuration.appendingPathComponent("mcp.json"))
        let runtime = MCPRuntime(directory: directory, requestTimeout: 3)
        defer { runtime.shutdown() }
        let work = Task { try await runtime.toolDefinitions() }
        func count() -> Int { (0..<5).filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent("started\($0)").path) }.count }
        for _ in 0..<500 {
            if count() >= 4 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let started = count()
        try Data().write(to: directory.appendingPathComponent("release"))
        let definitions = try await work.value
        XCTAssertEqual(started, 4)
        XCTAssertEqual(definitions.compactMap { $0["name"] as? String }, (0..<5).map { "mcp__s\($0)__read" })
    }

    func testGoogleReadsOverlapWithAFourRequestLimitAndStableOrder() async throws {
        for service in [GoogleService.gmail, .calendar] {
            let fixture = HeldGoogleReads()
            HeldGoogleProtocol.fixture = fixture
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [HeldGoogleProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel(); HeldGoogleProtocol.fixture = nil }
            let api = GoogleAPI(service: service, session: session, token: { _ in "fixture" })
            let work = Task { try await api.call(service == .gmail ? "search_mail" : "list_events", arguments: [:]) }
            for _ in 0..<500 {
                if fixture.count >= 4 { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            let count = fixture.count
            fixture.release()
            let envelope = try await work.value
            XCTAssertEqual(count, 4, "four independent reads must start before any finishes")
            let text = try XCTUnwrap((envelope["content"] as? [[String: Any]])?.first?["text"] as? String)
            let lines = text.split(separator: "\n").filter { $0.hasPrefix("- ") }.map(String.init)
            if service == .gmail {
                XCTAssertEqual(lines.map { $0.components(separatedBy: ";")[0] }, (0..<6).map { "- id: m\($0)" })
            } else {
                // Every calendar has two dependent pages; equal timestamps retain calendar and page order.
                XCTAssertEqual(lines.map { $0.components(separatedBy: ";")[0] }, (0..<6).flatMap { ["- E\($0)", "- E\($0)b"] })
            }
        }
    }

    func testMeetingPiecesOverlapAndFinalSummaryWaitsForOrderedNotes() async throws {
        let reads = HeldReads()
        var summarizer = MeetingSummarizer()
        summarizer.providerPiece = 300
        let turns = (0..<8).map { MeetingTurn(speaker: "you", start: Double($0 * 10), end: Double($0 * 10 + 8), text: String(repeating: "meeting detail ", count: 12)) }
        let pieces = MeetingTranscript.pieces(turns, limit: summarizer.providerPiece)
        XCTAssertGreaterThan(pieces.count, 3)
        let context = MeetingContext(serviceName: "Fixture", started: .distantPast, ended: .distantPast, eventTitle: nil)
        let work = Task {
            try await summarizer.provider(turns, context: context) { system, prompt in
                if system == MeetingSummarizer.pieceInstructions {
                    let part = prompt.components(separatedBy: "Part ")[1].components(separatedBy: " of ")[0]
                    await reads.hold(part)
                    return "note \(part)"
                }
                for index in 1...pieces.count { XCTAssertTrue(prompt.contains("Part \(index):\nnote \(index)")) }
                return "Final"
            }
        }
        for _ in 0..<200 {
            if await reads.count >= 3 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let count = await reads.count
        await reads.release()
        let result = try await work.value
        XCTAssertEqual(count, 3)
        XCTAssertEqual(result, "Final")
    }

    func testIndependentWorkIsBoundedAndResultsKeepInputOrder() async throws {
        let reads = HeldReads()
        let work = Task {
            try await AsyncWork.map(Array(0..<8), limit: 2) { index in
                await reads.hold(String(index))
                return index
            }
        }
        for _ in 0..<200 {
            if await reads.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let count = await reads.count
        await reads.release("1")
        for _ in 0..<200 {
            if await reads.count >= 3 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let replenished = await reads.count
        await reads.release()
        let result = try await work.value
        XCTAssertEqual(count, 2, "only the first two jobs may start while they are held")
        XCTAssertEqual(replenished, 3, "a later completion frees a slot even while the first input waits")
        XCTAssertEqual(result, Array(0..<8))
    }

    func testFailureCancelsRunningSiblingAndDoesNotStartQueuedWork() async throws {
        struct Refused: Error {}
        let failure = HeldReads(), started = HeldReads(), cancelled = HeldReads()
        let work = Task {
            try await AsyncWork.map(Array(0..<8), limit: 2) { index -> Int in
                await started.record()
                if index == 0 { await failure.hold("failure"); throw Refused() }
                do { try await Task.sleep(for: .seconds(60)) }
                catch { await cancelled.record(); throw error }
                return index
            }
        }
        for _ in 0..<200 {
            if await started.count == 2 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        await failure.release()
        do { _ = try await work.value; XCTFail("failure must propagate") } catch is Refused { }
        let startCount = await started.count, cancelCount = await cancelled.count
        XCTAssertEqual(startCount, 2)
        XCTAssertEqual(cancelCount, 1, "the sibling has cleaned up before map returns")
    }

    func testParentCancellationCancelsAllActiveChildren() async throws {
        let started = HeldReads(), cancelled = HeldReads()
        let work = Task {
            try await AsyncWork.map(Array(0..<8), limit: 2) { _ in
                await started.record()
                do { try await Task.sleep(for: .seconds(60)) }
                catch { await cancelled.record(); throw error }
            }
        }
        for _ in 0..<200 {
            if await started.count == 2 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        work.cancel()
        do { _ = try await work.value; XCTFail("cancellation must propagate") } catch is CancellationError { }
        let startCount = await started.count, cancelCount = await cancelled.count
        XCTAssertEqual(startCount, 2)
        XCTAssertEqual(cancelCount, 2)
    }

    @MainActor func testSearchReadsOverlapAndKeepSearchOrderAndPageLimit() async throws {
        let reads = HeldReads()
        let work = Task {
            try await BuiltinTools.search("fixture", readPages: true, pages: 2) { url in
                if url.host == "html.duckduckgo.com" {
                    return (0..<3).map { "<a class=\"result__a\" href=\"https://example.com/\($0)\">Result \($0)</a>" }.joined()
                }
                await reads.hold(url.path)
                return "<p>\(url.path)</p>"
            }
        }
        for _ in 0..<200 {
            if await reads.count == 2 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let count = await reads.count
        await reads.release()
        let text = try await work.value
        XCTAssertEqual(count, 2, "both independent pages start before either is released")
        let data = try XCTUnwrap(text.data(using: .utf8))
        let result = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(result["results"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["url"] as? String }, (0..<3).map { "https://example.com/\($0)" })
        XCTAssertEqual(rows.prefix(2).compactMap { $0["text"] as? String }, ["/0", "/1"])
        XCTAssertNil(rows[2]["text"], "the unread result remains metadata only")
    }
}

private final class HeldGoogleReads: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [() -> Void] = []
    private var open = false
    private var started = 0
    var count: Int { lock.withLock { started } }

    func start(_ request: URLRequest, finish: @escaping ([String: Any]) -> Void) {
        let url = request.url!, path = request.url!.path
        if path.hasSuffix("/messages") {
            finish(["messages": (0..<6).map { ["id": "m\($0)"] }]); return
        }
        if path.hasSuffix("/calendarList") {
            finish(["items": (0..<6).map { ["id": "c\($0)", "summary": "C\($0)", "selected": true] as [String: Any] }]); return
        }
        let reply: [String: Any]
        if path.contains("/messages/") { reply = ["threadId": url.lastPathComponent] }
        else {
            let calendar = url.deletingLastPathComponent().lastPathComponent.dropFirst()
            let next = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "pageToken" } == true
            let title = "E\(calendar)\(next ? "b" : "")"
            var value: [String: Any] = ["items": [["id": title, "summary": title, "start": ["dateTime": "2026-11-02T10:00:00Z"], "end": ["dateTime": "2026-11-02T11:00:00Z"]]]]
            if !next { value["nextPageToken"] = "next" }
            reply = value
        }
        let held = lock.withLock {
            started += 1
            if open { return false }
            waiting.append { finish(reply) }
            return true
        }
        if !held { finish(reply) }
    }
    func release() {
        let pending = lock.withLock { open = true; let pending = waiting; waiting = []; return pending }
        pending.reversed().forEach { $0() }
    }
}

private final class HeldGoogleProtocol: URLProtocol {
    static var fixture: HeldGoogleReads?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.fixture!.start(request) { value in
            self.client?.urlProtocol(self, didReceive: HTTPURLResponse(url: self.request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: value))
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

private actor HeldReads {
    var count = 0
    private var open = false
    private var waiting: [String: CheckedContinuation<Void, Never>] = [:]
    func record() { count += 1 }
    func hold(_ path: String) async {
        count += 1
        if !open { await withCheckedContinuation { waiting[path] = $0 } }
    }
    func release(_ path: String) { waiting.removeValue(forKey: path)?.resume() }
    func release() {
        open = true
        waiting.values.forEach { $0.resume() }
        waiting.removeAll()
    }
}
