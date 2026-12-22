import Foundation
import XCTest
@testable import Sayzen

/// The Anthropic client: request shape, the streamed answer, the tool loop and how failures surface.
final class ProviderTests: XCTestCase {
    override func tearDown() {
        ProviderMockURLProtocol.handler = nil
        ProviderMockURLProtocol.responseHeaders = ["Content-Type": "text/event-stream"]
        ProviderMockURLProtocol.chunkSize = 0
        ProviderMockURLProtocol.finishAfterData = true
        super.tearDown()
    }

    /// Requests that carry a key or the person's data leave nothing on disk.
    func testProviderAndGoogleRequestsAreNeverCached() {
        let configuration = PrivateSession.shared.configuration
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertTrue(GoogleAPI(service: .gmail, token: { _ in "" }).session === PrivateSession.shared)
    }

    func testToolRunnerReplaysToolResultAndSignedThinkingThenStreamsFinalAnswer() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        ProviderMockURLProtocol.chunkSize = 5
        var requestCount = 0
        ProviderMockURLProtocol.handler = { request in
            requestCount += 1
            let payload = try Self.body(request)
            XCTAssertEqual((payload["tools"] as? [[String: Any]])?.first?["name"] as? String, "lookup_status")
            if requestCount == 1 { return (200, try Self.toolResponse(includeThinking: true)) }
            let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
            let content = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
            XCTAssertEqual(content[0]["signature"] as? String, "signed-thinking", "signed thinking is replayed with the tool round")
            XCTAssertEqual((content.first { $0["type"] as? String == "tool_use" }?["input"] as? [String: String])?["project"], "Sayzen")
            let results = try XCTUnwrap(messages[2]["content"] as? [[String: Any]])
            XCTAssertEqual(results[0]["tool_use_id"] as? String, "tool-1")
            XCTAssertEqual(results[0]["content"] as? String, #"{"state":"ready"}"#)
            XCTAssertEqual(results[0]["is_error"] as? Bool, false)
            return (200, try Self.textResponse("Ready."))
        }
        let collector = ProviderToolCollector()
        let text = try await AnthropicClient(session: session).run(
            apiKey: "test-key", model: "test-model", system: "Use tools when needed.",
            messages: [["role": "user", "content": "Check Sayzen."]], tools: [Self.statusTool],
            onText: { await collector.appendText($0) }, onTool: { await collector.appendCard($0) },
            executeTool: { name, arguments in
                XCTAssertEqual(arguments["project"] as? String, "Sayzen")
                await collector.executed(name)
                return #"{"state":"ready"}"#
            })
        let snapshot = await collector.snapshot()
        XCTAssertEqual(text, "Checking.\n\nReady.")
        XCTAssertFalse(snapshot.text.contains("Private reasoning"))
        XCTAssertEqual(snapshot.names, ["lookup_status"])
        XCTAssertEqual(snapshot.statuses, ["running", "completed"])
    }

    func testToolFailuresAreMarkedInTheCardAndTheToolResult() async throws {
        let cases: [(result: String, error: Bool)] = [
            (#"{"isError":true,"content":[{"type":"text","text":"Tool failed"}]}"#, true),
            ("  Tool reported an error:\nAccess unavailable", true),
            (#"{"is_error":true,"error":"User declined approval"}"#, true),
            (#"{"isError":false,"content":[{"type":"text","text":"Actual result"}]}"#, false)
        ]
        for item in cases {
            let session = mockSession(); defer { session.invalidateAndCancel() }
            var requestCount = 0
            ProviderMockURLProtocol.handler = { request in
                requestCount += 1
                if requestCount == 1 { return (200, try Self.toolResponse()) }
                let results = try XCTUnwrap((try Self.body(request)["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])
                XCTAssertEqual(results.first?["is_error"] as? Bool, item.error, item.result)
                return (200, try Self.textResponse("Done."))
            }
            let collector = ProviderToolCollector()
            _ = try await AnthropicClient(session: session).run(
                apiKey: "test-key", model: "test-model", system: "", messages: [["role": "user", "content": "Check."]], tools: [Self.statusTool],
                onText: { _ in }, onTool: { await collector.appendCard($0) }, executeTool: { _, _ in item.result })
            let snapshot = await collector.snapshot()
            XCTAssertEqual(snapshot.statuses, ["running", item.error ? "error" : "completed"], item.result)
        }
    }

    func testCancellationAfterTheRunningCardNeverExecutesATool() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        ProviderMockURLProtocol.handler = { _ in (200, try Self.toolResponse()) }
        do {
            _ = try await AnthropicClient(session: session).run(
                apiKey: "test-key", model: "test-model", system: "", messages: [["role": "user", "content": "Check."]], tools: [Self.statusTool],
                onText: { _ in }, onTool: { card in if card["status"] as? String == "running" { withUnsafeCurrentTask { $0?.cancel() } } },
                executeTool: { _, _ in XCTFail("Cancelled operation must never execute a tool"); return "unexpected" })
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testMalformedArgumentsAndOverBudgetRoundsNeverExecuteATool() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        var overBudget: [[String: Any]] = (0..<13).flatMap { index -> [[String: Any]] in
            [["type": "content_block_start", "index": index, "content_block": ["type": "tool_use", "id": "tool-\(index)", "name": "lookup_status", "input": [:]]],
             ["type": "content_block_stop", "index": index]]
        }
        overBudget += [["type": "message_delta", "delta": ["stop_reason": "tool_use"]], ["type": "message_stop"]]
        let rounds: [(Data, ProviderError)] = [(try Self.toolResponse(partialJSON: "{broken"), .invalidToolInput), (try Self.sse(overBudget), .toolLimitReached)]
        for (data, expected) in rounds {
            ProviderMockURLProtocol.handler = { _ in (200, data) }
            do {
                _ = try await AnthropicClient(session: session).run(
                    apiKey: "test-key", model: "test-model", system: "", messages: [["role": "user", "content": "Check."]], tools: [Self.statusTool],
                    onText: { _ in }, onTool: { _ in XCTFail("An invalid round must not begin") },
                    executeTool: { _, _ in XCTFail("An invalid round must not execute"); return "unexpected" })
                XCTFail("Expected \(expected)")
            } catch { XCTAssertEqual(error as? ProviderError, expected) }
        }
    }

    func testStreamingTransportSendsMessagesRequestAndEmitsTextDeltas() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        ProviderMockURLProtocol.chunkSize = 7
        // A final SSE event completes the answer even when the connection stays open.
        ProviderMockURLProtocol.finishAfterData = false
        ProviderMockURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
            XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
            let payload = try Self.body(request)
            XCTAssertEqual(payload["system"] as? [[String: AnyHashable]], [["type": "text", "text": "Answer briefly.", "cache_control": ["type": "ephemeral"]]])
            XCTAssertNil(payload["output_config"], "a model outside the current families gets no effort")
            XCTAssertEqual(payload["messages"] as? [[String: String]], [["role": "user", "content": "Say hello in Turkish."]])
            return (200, try Self.sse([["type": "message_start", "message": ["content": [Any]()]],
                                       ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "Merhaba "]], ["type": "ping"],
                                       ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "dünya 👋"]], ["type": "message_stop"]]))
        }
        let collector = ProviderFragmentCollector()
        let answer = try await AnthropicClient(session: session).stream(apiKey: "test-key", model: "test-model", system: "Answer briefly.", prompt: "Say hello in Turkish.") { await collector.append($0) }
        let fragments = await collector.fragments
        XCTAssertEqual(fragments, ["Merhaba ", "dünya 👋"])
        XCTAssertEqual(answer, "Merhaba dünya 👋")
    }

    func testAnAnswerWithoutMessageStopIsRejectedAndCancellingStopsTheWait() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        let partial = "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Partial answer\"}}\n\n"
        ProviderMockURLProtocol.handler = { _ in (200, Data(partial.utf8)) }
        do {
            _ = try await AnthropicClient(session: session).stream(apiKey: "test-key", model: "test-model", system: "", prompt: "Question") { _ in }
            XCTFail("A partial answer must not count as a completed response")
        } catch { XCTAssertEqual(error as? ProviderError, .interruptedStream) }
        ProviderMockURLProtocol.finishAfterData = false
        let received = expectation(description: "First streamed text")
        let task = Task { try await AnthropicClient(session: session).stream(apiKey: "test-key", model: "test-model", system: "", prompt: "Question") { _ in received.fulfill() } }
        await fulfillment(of: [received], timeout: 2)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled stream should fail") }
        catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
    }

    func testSSEDecoderHandlesSplitUnicodeFinalEventsMalformedBytesAndBounds() throws {
        var decoder = ServerSentEventDecoder()
        var result: [ServerSentEvent] = []
        for byte in Data(": keepalive\r\nevent: example\r\ndata: Türkçe 👋\r\ndata: second\r\n\r\n".utf8) { result += try decoder.feed(Data([byte])) }
        XCTAssertEqual(result, [event("example", "Türkçe 👋\nsecond")])
        XCTAssertTrue(try decoder.feed(Data("event: message_stop\ndata: {\"type\":\"message_stop\"}".utf8)).isEmpty)
        XCTAssertEqual(try decoder.finish(), [event("message_stop", #"{"type":"message_stop"}"#)], "the last event needs no trailing blank line")
        var malformed = ServerSentEventDecoder()
        XCTAssertThrowsError(try malformed.feed(Data([100, 97, 116, 97, 58, 32, 0xff, 10]))) { XCTAssertEqual($0 as? ProviderError, .invalidResponse) }
        var bounded = ServerSentEventDecoder()
        let line = Data(("data: " + String(repeating: "x", count: 1024 * 1024) + "\n").utf8)
        for _ in 0..<4 { XCTAssertTrue(try bounded.feed(line).isEmpty) }
        XCTAssertThrowsError(try bounded.feed(Data("data: x\n".utf8))) { XCTAssertEqual($0 as? ProviderError, .invalidResponse) }
    }

    func testAToolWithoutArgumentsStreamsAnEmptyFragmentAndRunsWithAnEmptyInput() throws {
        // What Anthropic streams for end_conversation: one input_json_delta whose partial_json is "".
        var state = AnthropicToolStreamState()
        for data in [#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tool-1","name":"end_conversation","input":{}}}"#,
                     #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":""}}"#,
                     #"{"type":"content_block_stop","index":0}"#, #"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#, #"{"type":"message_stop"}"#] {
            _ = try state.consume(event("message", data))
        }
        let tools = try state.result().tools
        XCTAssertEqual(tools.map(\.name), ["end_conversation"])
        XCTAssertTrue(tools[0].input.isEmpty)
        XCTAssertEqual(tools[0].arguments, "{}")
    }

    /// An answer that stopped for want of room (max_tokens) or was declined isn't taken as a whole one.
    func testATruncatedAnthropicAnswerIsRefused() throws {
        func text(_ reason: String) throws -> String {
            var state = AnthropicStreamState()
            for data in [#"{"type":"content_block_delta","delta":{"type":"text_delta","text":"Half an"}}"#,
                         #"{"type":"message_delta","delta":{"stop_reason":"\#(reason)"}}"#, #"{"type":"message_stop"}"#] {
                _ = try state.consume(event("message", data))
            }
            return try state.result()
        }
        XCTAssertEqual(try text("end_turn"), "Half an")
        XCTAssertEqual(try text("stop_sequence"), "Half an")
        func tools(_ reason: String) throws {
            var state = AnthropicToolStreamState()
            for data in [#"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
                         #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Half"}}"#,
                         #"{"type":"content_block_stop","index":0}"#, #"{"type":"message_delta","delta":{"stop_reason":"\#(reason)"}}"#, #"{"type":"message_stop"}"#] {
                _ = try state.consume(event("message", data))
            }
            _ = try state.result()
        }
        // Declined is its own case: asking the same again would end the same way, so it isn't suggested.
        for (reason, expected) in [("max_tokens", ProviderError.incompleteAnswer), ("pause_turn", .incompleteAnswer), ("refusal", .refused)] {
            XCTAssertThrowsError(try text(reason), reason) { XCTAssertEqual($0 as? ProviderError, expected) }
            XCTAssertThrowsError(try tools(reason), reason) { XCTAssertEqual($0 as? ProviderError, expected) }
        }
        XCTAssertFalse(ProviderError.refused.localizedDescription.localizedCaseInsensitiveContains("try again"))
        XCTAssertTrue(ProviderError.refused.localizedDescription.contains("declined"))
    }

    func testAModelThatNeedsDataRetentionSaysWhyAndEveryOtherRefusalKeepsItsBodyPrivate() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        ProviderMockURLProtocol.responseHeaders = ["Content-Type": "application/json"]
        func failure(_ status: Int, _ body: String) async -> ProviderError? {
            ProviderMockURLProtocol.handler = { _ in (status, Data(body.utf8)) }
            do {
                _ = try await AnthropicClient(session: session).stream(apiKey: "test-key", model: "claude-opus-5-6", system: "", prompt: "Hi") { _ in }
                XCTFail("Expected a failure"); return nil
            } catch { return error as? ProviderError }
        }
        let body = { (type: String, message: String) in #"{"type":"error","error":{"type":"\#(type)","message":"\#(message)"},"request_id":"req_1"}"# }
        // Anthropic's wording, from its error reference.
        let documented = "In order to access this model, your organization or workspace must have data retention enabled."
        let retention = await failure(400, body("invalid_request_error", documented))
        XCTAssertEqual(retention, .dataRetentionRequired)
        let text = try XCTUnwrap(retention?.localizedDescription)
        XCTAssertTrue(text.contains("30-day data retention") && text.contains("Sonnet 5.6"), text)
        // The command isn't asked again without its picture: that request would be refused too.
        XCTAssertFalse(ScreenContext.rejectsPicture(ProviderError.dataRetentionRequired))
        let runs = Task { try await AnthropicClient(session: session).run(apiKey: "test-key", model: "claude-opus-5-6", system: "", messages: [["role": "user", "content": "Hi"]], tools: [],
                                                                       onText: { _ in }, onTool: { _ in }, executeTool: { _, _ in "" }) }
        do { _ = try await runs.value; XCTFail("Expected a failure") } catch { XCTAssertEqual(error as? ProviderError, .dataRetentionRequired) }
        // Anything else stays the plain status, whatever its body says or however long it is.
        let others: [(Int, String)] = [
            (400, body("invalid_request_error", "messages: secret words from the request")), (400, body("not_found_error", documented)),
            (403, body("invalid_request_error", documented)), (400, "secret, not JSON"), (400, ""), (400, #"{"error":"data retention"}"#),
            (400, body("invalid_request_error", String(repeating: "x", count: 70_000) + "data retention")),
        ]
        for (status, body) in others {
            let error = await failure(status, body)
            XCTAssertEqual(error, .httpStatus(status), String(body.prefix(80)))
            XCTAssertFalse(error?.localizedDescription.contains("secret") ?? true)
        }
    }

    func testStreamStateNeedsMessageStopIgnoresThinkingAndRejectsStreamErrors() throws {
        var state = AnthropicStreamState()
        XCTAssertNil(try state.consume(event("content_block_delta", #"{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"private"}}"#)))
        XCTAssertEqual(try state.consume(event("content_block_delta", #"{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hello"}}"#)), "Hello")
        XCTAssertThrowsError(try state.result()) { XCTAssertEqual($0 as? ProviderError, .interruptedStream) }
        _ = try state.consume(event("message_stop", #"{"type":"message_stop"}"#))
        XCTAssertEqual(try state.result(), "Hello")
        var failing = AnthropicStreamState()
        _ = try failing.consume(event("content_block_delta", #"{"type":"content_block_delta","delta":{"type":"text_delta","text":"Partial"}}"#))
        XCTAssertThrowsError(try failing.consume(event("error", #"{"type":"error","error":{"type":"overloaded_error","message":"secret server detail"}}"#))) {
            XCTAssertEqual($0 as? ProviderError, .streamError)
            XCTAssertFalse($0.localizedDescription.contains("secret"))
        }
    }

    func testModelsUseFixedHostCredentialsAndPaginationAndFailuresHideTheBody() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        ProviderMockURLProtocol.responseHeaders = ["Content-Type": "application/json"]
        ProviderMockURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.host, "api.anthropic.com")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
            XCTAssertFalse(request.url!.absoluteString.contains("test-key"))
            let next = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "after_id" && $0.value == "one" } == true
            return (200, Data((next ? #"{"data":[{"id":"two"},{"id":"one"}],"has_more":false,"last_id":"two"}"# : #"{"data":[{"id":"one"}],"has_more":true,"last_id":"one"}"#).utf8))
        }
        let ids = try await AnthropicClient(session: session).models(apiKey: " test-key ")
        XCTAssertEqual(ids, ["one", "two"])
        // A model's family is the list's own; one it puts in none isn't guessed from the name.
        ProviderMockURLProtocol.handler = { _ in (200, Data(#"{"data":[{"id":"a","line":"opus"},{"id":"b","line":null},{"id":"c"}],"has_more":false}"#.utf8)) }
        let infos = try await AnthropicClient(session: session).modelInfos(apiKey: "test-key")
        XCTAssertEqual(infos.map(\.line), ["opus", "", nil])
        // Failures hide the body, and a cancelled request never starts.
        ProviderMockURLProtocol.handler = { _ in (401, Data("secret echoed credentials".utf8)) }
        do { _ = try await AnthropicClient(session: session).models(apiKey: "test-key"); XCTFail("Expected authentication failure") }
        catch { XCTAssertEqual(error as? ProviderError, .httpStatus(401)); XCTAssertFalse(error.localizedDescription.contains("secret")) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AnthropicClient().stream(apiKey: "test-key", model: "model", system: "", prompt: "") { _ in XCTFail("Cancelled request produced output") }
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
    }

    private func event(_ name: String, _ data: String) -> ServerSentEvent { ServerSentEvent(name: name, data: data) }
    private static var statusTool: [String: Any] {
        ["name": "lookup_status", "description": "Read status", "input_schema": ["type": "object", "properties": ["project": ["type": "string"]]]]
    }
    private func mockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProviderMockURLProtocol.self]
        ProviderMockURLProtocol.responseHeaders = ["Content-Type": "text/event-stream"]
        return URLSession(configuration: config)
    }
    private static func sse(_ events: [[String: Any]]) throws -> Data {
        Data(try events.map { "event: \($0["type"] as? String ?? "message")\ndata: \(String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), as: UTF8.self))\n\n" }.joined().utf8)
    }
    private static func toolResponse(includeThinking: Bool = false, partialJSON: String = #"{"project":"Sayzen"}"#) throws -> Data {
        var events: [[String: Any]] = []
        var index = 0
        if includeThinking {
            events += [["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": "", "signature": ""]],
                       ["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": "Private reasoning."]],
                       ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": "signed-thinking"]], ["type": "content_block_stop", "index": 0],
                       ["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": ""]],
                       ["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": "Checking."]], ["type": "content_block_stop", "index": 1]]
            index = 2
        }
        let split = partialJSON.index(partialJSON.startIndex, offsetBy: partialJSON.count / 2)
        events += [["type": "content_block_start", "index": index, "content_block": ["type": "tool_use", "id": "tool-1", "name": "lookup_status", "input": [:]]],
                   ["type": "content_block_delta", "index": index, "delta": ["type": "input_json_delta", "partial_json": String(partialJSON[..<split])]],
                   ["type": "content_block_delta", "index": index, "delta": ["type": "input_json_delta", "partial_json": String(partialJSON[split...])]],
                   ["type": "content_block_stop", "index": index], ["type": "message_delta", "delta": ["stop_reason": "tool_use"]], ["type": "message_stop"]]
        return try sse(events)
    }
    private static func textResponse(_ text: String) throws -> Data {
        try sse([["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
                 ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": text]], ["type": "content_block_stop", "index": 0],
                 ["type": "message_delta", "delta": ["stop_reason": "end_turn"]], ["type": "message_stop"]])
    }
    private static func body(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); guard count > 0 else { break }; data.append(contentsOf: buffer.prefix(count)) }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private actor ProviderFragmentCollector {
    private(set) var fragments: [String] = []
    func append(_ text: String) { fragments.append(text) }
}
private actor ProviderToolCollector {
    private var text = "", statuses: [String] = [], names: [String] = []
    func appendText(_ fragment: String) { text += fragment }
    func appendCard(_ card: [String: Any]) { statuses.append(card["status"] as? String ?? "") }
    func executed(_ name: String) { names.append(name) }
    func snapshot() -> (text: String, statuses: [String], names: [String]) { (text, statuses, names) }
}
private final class ProviderMockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    static var responseHeaders = ["Content-Type": "text/event-stream"]
    static var chunkSize = 0, finishAfterData = true
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.unsupportedURL) }
            let (status, data) = try handler(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: Self.responseHeaders)!, cacheStoragePolicy: .notAllowed)
            if Self.chunkSize > 0 {
                for offset in stride(from: 0, to: data.count, by: Self.chunkSize) { client?.urlProtocol(self, didLoad: data.subdata(in: offset..<min(data.count, offset + Self.chunkSize))) }
            } else { client?.urlProtocol(self, didLoad: data) }
            if Self.finishAfterData { client?.urlProtocolDidFinishLoading(self) }
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
