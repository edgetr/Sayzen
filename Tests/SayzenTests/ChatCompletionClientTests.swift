import Foundation
import XCTest
@testable import Sayzen

/// OpenAI and OpenRouter: request shape, streaming, the tool loop, reasoning replay and how failures surface.
final class ChatCompletionClientTests: XCTestCase {
    override func tearDown() {
        ChatMockURLProtocol.handler = nil; ChatMockURLProtocol.headers = ["Content-Type": "text/event-stream"]
        ChatMockURLProtocol.chunkSize = 0; ChatMockURLProtocol.finish = true
        super.tearDown()
    }

    func testOpenAIAsksForMediumReasoningAndDropsItForAModelThatRefusesIt() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        var efforts: [String?] = []
        ChatMockURLProtocol.handler = { request in
            let effort = try Self.body(request)["reasoning_effort"] as? String
            efforts.append(effort)
            return effort == nil ? (200, try Self.response(text: "Fine")) : (400, Data())
        }
        let client = ChatCompletionClient(provider: .openAI, session: session)
        let first = try await client.stream(apiKey: "fixture-key", model: "gpt-9-luna-refuses", system: "", prompt: "Hi") { _ in }
        XCTAssertEqual(first, "Fine"); XCTAssertEqual(efforts, ["medium", nil], "asked once with medium, then again without it")
        _ = try await client.stream(apiKey: "fixture-key", model: "gpt-9-luna-refuses", system: "", prompt: "Hi") { _ in }
        XCTAssertEqual(efforts.count, 3); XCTAssertEqual(efforts.last ?? "unset", nil, "the refusal is remembered")
        efforts = []
        ChatMockURLProtocol.handler = { request in efforts.append(try Self.body(request)["reasoning_effort"] as? String); return (200, try Self.response(text: "Ok")) }
        _ = try await ChatCompletionClient(provider: .openRouter, session: session).stream(apiKey: "fixture-key", model: "openai/gpt-6-luna", system: "", prompt: "Hi") { _ in }
        XCTAssertEqual(efforts, [nil], "OpenRouter is left to its own defaults")
    }

    /// A 400 for another reason (a conversation too long, a picture refused) must not cost the model its effort.
    func testARequestRefusedForAnotherReasonKeepsTheModelsEffort() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        var efforts: [String?] = [], broken = true
        ChatMockURLProtocol.handler = { request in
            efforts.append(try Self.body(request)["reasoning_effort"] as? String)
            return broken ? (400, Data()) : (200, try Self.response(text: "Fine"))
        }
        let client = ChatCompletionClient(provider: .openAI, session: session)
        do { _ = try await client.stream(apiKey: "fixture-key", model: "gpt-9-luna-too-long", system: "", prompt: "Hi") { _ in }; XCTFail("expected the 400") } catch {}
        XCTAssertEqual(efforts, ["medium", nil], "asked again once without it, and that failed too")
        broken = false; efforts = []
        _ = try await client.stream(apiKey: "fixture-key", model: "gpt-9-luna-too-long", system: "", prompt: "Hi") { _ in }
        XCTAssertEqual(efforts, ["medium"], "nothing was remembered against the model")
    }

    func testBothProvidersStreamFragmentedUnicodeUsingFixedHostAndBearerKey() async throws {
        for provider in [LLMProvider.openAI, .openRouter] {
            let session = mockSession(); defer { session.invalidateAndCancel() }
            ChatMockURLProtocol.chunkSize = 1; ChatMockURLProtocol.finish = false
            ChatMockURLProtocol.handler = { request in
                XCTAssertEqual(request.url?.absoluteString, Self.base(provider) + "/chat/completions")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-key")
                let body = try Self.body(request)
                if provider == .openAI { XCTAssertEqual(body["store"] as? Bool, false) }
                XCTAssertEqual((body["messages"] as? [[String: Any]])?.first?["content"] as? String, "System fixture")
                return (200, try Self.response(text: "Café ☕", duplicateFinish: provider == .openRouter))
            }
            let collector = ChatCollector()
            let output = try await ChatCompletionClient(provider: provider, session: session).stream(apiKey: "fixture-key", model: "manual/model", system: "System fixture", prompt: "Hello") { await collector.text($0) }
            let snapshot = await collector.snapshot(); XCTAssertEqual(snapshot.text, "Café ☕"); XCTAssertEqual(output, snapshot.text)
        }
    }

    func testBothProvidersConvertImageAndSchemasReplayToolsAndPreserveOpenRouterReasoning() async throws {
        for provider in [LLMProvider.openAI, .openRouter] {
            let session = mockSession(); defer { session.invalidateAndCancel() }
            var requests = 0
            ChatMockURLProtocol.chunkSize = 7
            ChatMockURLProtocol.handler = { request in
                requests += 1
                let body = try Self.body(request)
                XCTAssertEqual(((body["tools"] as? [[String: Any]])?.first?["function"] as? [String: Any])?["name"] as? String, "lookup")
                let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
                if requests == 1 {
                    let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
                    XCTAssertEqual((content[1]["image_url"] as? [String: String])?["url"], "data:image/png;base64,AQID")
                    return (200, try Self.toolRound())
                }
                let assistant = messages[2]
                XCTAssertEqual((assistant["tool_calls"] as? [[String: Any]])?.map { $0["id"] as? String }, ["call-0", "call-1"])
                if provider == .openRouter {
                    XCTAssertEqual((assistant["reasoning_details"] as? [[String: Any]])?.first?["signature"] as? String, "signature-fixture")
                } else { XCTAssertNil(assistant["reasoning_details"]) }
                XCTAssertEqual(messages[3...].map { $0["tool_call_id"] as? String }, ["call-0", "call-1"])
                return (200, try Self.response(text: "Done."))
            }
            let collector = ChatCollector()
            let answer = try await ChatCompletionClient(provider: provider, session: session).run(apiKey: "fixture-key", model: "manual/model", system: "System fixture",
                messages: [["role": "user", "content": [["type": "text", "text": "Check this image"], ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": "AQID"]]]]],
                tools: [Self.tool("lookup"), Self.tool("second")], onText: { await collector.text($0) }, onTool: { await collector.card($0) }, executeTool: { name, arguments in
                    await collector.executed(name)
                    if name == "lookup" { XCTAssertEqual(arguments["q"] as? String, "real"); return #"{"actual":1}"# }
                    return #"{"isError":true,"content":[{"type":"text","text":"Unavailable"}]}"#
                })
            XCTAssertEqual(answer, "Checking.\n\nDone.")
            let snapshot = await collector.snapshot()
            XCTAssertFalse(snapshot.text.contains("Hidden"), "private reasoning is never shown")
            XCTAssertEqual(snapshot.executed, ["lookup", "second"])
            XCTAssertEqual(snapshot.statuses, ["running", "completed", "running", "error"])
        }
    }

    func testCancellationAtTheRunningCardExecutesNothing() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        var requests = 0
        ChatMockURLProtocol.handler = { _ in requests += 1; return (200, try Self.toolRound()) }
        do {
            _ = try await ChatCompletionClient(provider: .openAI, session: session).run(apiKey: "fixture", model: "fixture", system: "", messages: [["role": "user", "content": "Check"]], tools: [Self.tool("lookup"), Self.tool("second")], onText: { _ in }, onTool: { card in
                if card["status"] as? String == "running" { withUnsafeCurrentTask { $0?.cancel() } }
            }, executeTool: { _, _ in XCTFail("Cancelled tool must not execute"); return "unexpected" })
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(requests, 1)
    }

    func testCancellationAfterAToolStopsTheNextToolAndProviderRound() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        var requests = 0
        ChatMockURLProtocol.handler = { _ in requests += 1; return (200, try Self.toolRound()) }
        let collector = ChatCollector()
        do {
            _ = try await ChatCompletionClient(provider: .openRouter, session: session).run(apiKey: "fixture", model: "fixture", system: "", messages: [["role": "user", "content": "Check"]], tools: [Self.tool("lookup"), Self.tool("second")], onText: { _ in }, onTool: { card in
                if card["status"] as? String == "completed" { withUnsafeCurrentTask { $0?.cancel() } }
            }, executeTool: { name, _ in await collector.executed(name); return "Actual result" })
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        let snapshot = await collector.snapshot(); XCTAssertEqual(snapshot.executed, ["lookup"]); XCTAssertEqual(requests, 1)
    }

    func testInterruptedTruncatedAndMidstreamErrorResponsesRejectPartialAnswer() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        let cases: [(Data, ChatCompletionError)] = [
            (try Self.events([Self.chunk(["content": "Partial"])]), .interruptedStream),
            (try Self.events([Self.chunk(["content": "Partial"], finish: "stop")]), .interruptedStream),
            (try Self.response(text: "Truncated", finish: "length"), .incompleteResponse),
            (try Self.events([Self.chunk(["content": "Partial"]), ["error": ["message": "private-fixture-body"]]], done: true), .streamError)
        ]
        for (data, expected) in cases {
            ChatMockURLProtocol.handler = { _ in (200, data) }
            do { _ = try await ChatCompletionClient(provider: .openRouter, session: session).stream(apiKey: "fixture", model: "fixture", system: "", prompt: "test", onText: { _ in }); XCTFail("Must fail") }
            catch { XCTAssertEqual(error as? ChatCompletionError, expected); XCTAssertFalse(error.localizedDescription.contains("private-fixture-body")) }
        }
    }

    func testMalformedOrOverBudgetToolRoundNeverExecutes() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        let badArguments = try Self.events([Self.chunk(["tool_calls": [["index": 0, "id": "bad", "type": "function", "function": ["name": "lookup", "arguments": "{broken"]]]], finish: "tool_calls")], done: true)
        let tooMany = try Self.events([Self.chunk(["tool_calls": (0..<13).map { ["index": $0, "id": "tool-\($0)", "function": ["name": "lookup", "arguments": "{}"]] }], finish: "tool_calls")], done: true)
        for data in [badArguments, tooMany] {
            ChatMockURLProtocol.handler = { _ in (200, data) }
            do {
                _ = try await ChatCompletionClient(provider: .openAI, session: session).run(apiKey: "fixture", model: "fixture", system: "", messages: [["role": "user", "content": "Check"]], tools: [Self.tool("lookup")], onText: { _ in }, onTool: { _ in XCTFail("Invalid round must not emit running card") }, executeTool: { _, _ in XCTFail("Invalid round must not execute"); return "unexpected" })
                XCTFail("Must reject")
            } catch { XCTAssertEqual(error as? ChatCompletionError, .invalidToolInput) }
        }
    }

    func testTheOpenRouterDirectoryIsFetchedWithoutAnyKey() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        ChatMockURLProtocol.headers = ["Content-Type": "application/json"]
        ChatMockURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/models")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return (200, Data(#"{"data":[{"id":"openrouter/free","name":"Free Models Router","pricing":{"prompt":"0","completion":"0"}},{"id":"vendor/model","name":"Vendor: Model"}]}"#.utf8))
        }
        let models = try await ChatCompletionClient(provider: .openRouter, session: session).openRouterPublicModels()
        XCTAssertEqual(models.map(\.isFree), [true, false])
    }

    func testFailuresNeverExposeTheBodyOrKeyAndBadKeysNeverReachTransport() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        ChatMockURLProtocol.handler = { _ in (401, Data("private-provider-body fixture-secret".utf8)) }
        do { _ = try await ChatCompletionClient(provider: .openAI, session: session).models(apiKey: "fixture-secret"); XCTFail("Expected rejection") }
        catch { XCTAssertEqual(error as? ChatCompletionError, .httpStatus(401)); XCTAssertFalse(error.localizedDescription.contains("fixture-secret")); XCTAssertFalse(error.localizedDescription.contains("private-provider-body")) }
        ChatMockURLProtocol.handler = { _ in XCTFail("Must not reach transport"); return (200, Data()) }
        for key in ["", "key\ninjected", "key\rinjected"] {
            do { _ = try await ChatCompletionClient(provider: .openAI, session: session).models(apiKey: key); XCTFail("Must reject") }
            catch { XCTAssertEqual(error as? ChatCompletionError, .missingAPIKey) }
        }
        let task = Task { withUnsafeCurrentTask { $0?.cancel() }; return try await ChatCompletionClient(provider: .openRouter, session: session).models(apiKey: "fixture") }
        do { _ = try await task.value; XCTFail("Must cancel") } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testStateBoundsAccumulatedTextAndRequiresTerminalReason() throws {
        var state = ChatCompletionStreamState()
        let fragment = String(repeating: "x", count: 600_000)
        _ = try state.consume(.init(name: "message", data: Self.json(Self.chunk(["content": fragment]))))
        XCTAssertThrowsError(try state.consume(.init(name: "message", data: Self.json(Self.chunk(["content": fragment]))))) { XCTAssertEqual($0 as? ChatCompletionError, .responseTooLarge) }
        var premature = ChatCompletionStreamState()
        XCTAssertThrowsError(try premature.consume(.init(name: "message", data: "[DONE]"))) { XCTAssertEqual($0 as? ChatCompletionError, .interruptedStream) }
    }

    func testOpenRouterReasoningFragmentsMergeByTypeWithOpaqueBlocksPreserved() throws {
        var state = ChatCompletionStreamState(preserveReasoning: true)
        let details: [[String: Any]] = [
            ["type": "reasoning.summary", "summary": "One ", "index": 0], ["type": "reasoning.summary", "summary": "summary", "index": 0],
            ["type": "reasoning.encrypted", "data": "opaque-one", "id": "blob-1", "index": 0], ["type": "reasoning.encrypted", "data": "opaque-two", "id": "blob-2", "index": 0],
            ["type": "reasoning.text", "text": "Thinking", "id": "text-1", "index": 0], ["type": "reasoning.text", "text": " more", "id": "text-1", "index": 0],
            ["type": "reasoning.text", "signature": "signed-fixture", "id": "text-1", "index": 0], ["type": "reasoning.text", "text": "Different block", "id": "text-2", "index": 0]
        ]
        for detail in details { _ = try state.consume(.init(name: "message", data: Self.json(Self.chunk(["reasoning_details": [detail]])))) }
        _ = try state.consume(.init(name: "message", data: Self.json(Self.chunk([:], finish: "stop"))))
        _ = try state.consume(.init(name: "message", data: "[DONE]"))
        let replay = try XCTUnwrap(try state.result().assistant["reasoning_details"] as? [[String: Any]])
        XCTAssertEqual(replay.count, 5)
        XCTAssertEqual(replay[0]["summary"] as? String, "One summary")
        XCTAssertEqual(replay[1]["data"] as? String, "opaque-one"); XCTAssertEqual(replay[2]["data"] as? String, "opaque-two")
        XCTAssertEqual(replay[3]["text"] as? String, "Thinking more"); XCTAssertEqual(replay[3]["signature"] as? String, "signed-fixture")
        XCTAssertTrue(state.text.isEmpty, "reasoning is never shown as answer text")
    }

    func testRedirectGuardRejectsCrossHostAndSameHostRedirects() async {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://api.openai.com/v1/models")!)
        let guardDelegate = ChatCompletionRedirectGuard()
        for url in ["https://evil.invalid/collect", "https://api.openai.com/another-path"] {
            let response = HTTPURLResponse(url: task.originalRequest!.url!, statusCode: 302, httpVersion: nil, headerFields: ["Location": url])!
            var followed = true
            guardDelegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: URL(string: url)!)) { followed = $0 != nil }
            XCTAssertFalse(followed)
        }
        task.cancel()
    }

    private func mockSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [ChatMockURLProtocol.self]
        return URLSession(configuration: configuration)
    }
    private static func base(_ provider: LLMProvider) -> String { provider == .openAI ? "https://api.openai.com/v1" : "https://openrouter.ai/api/v1" }
    private static func tool(_ name: String) -> [String: Any] { ["name": name, "description": "Fixture tool", "input_schema": ["type": "object", "properties": ["q": ["type": "string"]]]] }
    private static func chunk(_ delta: [String: Any], finish: String? = nil) -> [String: Any] { ["choices": [["index": 0, "delta": delta, "finish_reason": finish as Any? ?? NSNull()]]] }
    private static func response(text: String, finish: String = "stop", duplicateFinish: Bool = false) throws -> Data {
        var frames = [chunk(["role": "assistant", "content": ""]), chunk(["content": text]), chunk([:], finish: finish)]
        if duplicateFinish { frames.append(["choices": [["index": 0, "delta": ["content": "", "role": "assistant"], "finish_reason": finish]], "usage": ["total_tokens": 2]]) }
        return try events(frames, done: true)
    }
    private static func toolRound() throws -> Data {
        try events([
            chunk(["content": "Checking.", "reasoning_details": [["type": "reasoning.text", "text": "Hidden private thought", "index": 0]]]),
            chunk(["reasoning_details": [["type": "reasoning.text", "signature": "signature-fixture", "index": 0]], "tool_calls": [["index": 1, "id": "call-1", "type": "function", "function": ["name": "second", "arguments": "{}"]], ["index": 0, "id": "call-0", "type": "function", "function": ["name": "lookup", "arguments": "{\"q\":"]]]]),
            chunk(["tool_calls": [["index": 0, "function": ["arguments": "\"real\"}"]]]]),
            chunk([:], finish: "tool_calls")
        ], done: true)
    }
    private static func events(_ values: [[String: Any]], done: Bool = false) throws -> Data {
        var encoded = ": OPENROUTER PROCESSING\r\n\r\n"
        for value in values { encoded += "data: " + json(value) + "\r\n\r\n" }
        if done { encoded += "data: [DONE]\r\n\r\n" }
        return Data(encoded.utf8)
    }
    private static func json(_ value: Any) -> String { String(data: try! JSONSerialization.data(withJSONObject: value, options: .sortedKeys), encoding: .utf8)! }
    private static func body(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); guard count >= 0 else { throw URLError(.cannotDecodeRawData) }; if count == 0 { break }; data.append(contentsOf: buffer.prefix(count)) }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private actor ChatCollector {
    private var value = "", statuses: [String] = [], calls: [String] = []
    func text(_ text: String) { value += text }
    func card(_ card: [String: Any]) { statuses.append(card["status"] as? String ?? "") }
    func executed(_ name: String) { calls.append(name) }
    func snapshot() -> (text: String, statuses: [String], executed: [String]) { (value, statuses, calls) }
}
private final class ChatMockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    static var headers = ["Content-Type": "text/event-stream"]
    static var chunkSize = 0, finish = true
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.unsupportedURL) }
            let (status, data) = try handler(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: Self.headers)!, cacheStoragePolicy: .notAllowed)
            if Self.chunkSize > 0 { for start in stride(from: 0, to: data.count, by: Self.chunkSize) { client?.urlProtocol(self, didLoad: data.subdata(in: start..<min(start + Self.chunkSize, data.count))) } }
            else { client?.urlProtocol(self, didLoad: data) }
            if Self.finish { client?.urlProtocolDidFinishLoading(self) }
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
