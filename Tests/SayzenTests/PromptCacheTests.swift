import XCTest
@testable import Sayzen

/// Prompt caching: where the `cache_control` markers sit in each request, and that what repeats is the same bytes.
final class PromptCacheTests: XCTestCase {
    override func tearDown() {
        CacheMockURLProtocol.handler = nil; CacheMockURLProtocol.bodies = []
        super.tearDown()
    }

    // MARK: Dictation (stream)

    func testDictationCachesTheFormattingPromptAndDictionaryButNotTheSnippetsOrTheWords() async throws {
        let vocabulary = [VocabularyEntry(spoken: "wall plane", written: "Volplane")]
        let snippet = DictationVocabulary.Inserted(trigger: "my email", content: "ada@example.com")
        let parts = DictationVocabulary.cleanupSystemParts("Fix punctuation.", vocabulary: vocabulary, snippets: [snippet])
        XCTAssertEqual(parts.stable + parts.context, DictationVocabulary.cleanupSystem("Fix punctuation.", vocabulary: vocabulary, snippets: [snippet]),
                       "the model is told the same words as before")
        XCTAssertEqual(parts.stable, DictationVocabulary.cleanupSystemParts("Fix punctuation.", vocabulary: vocabulary).stable, "snippets don't touch the cached part")
        XCTAssertFalse(parts.stable.contains("⟦"))
        XCTAssertEqual(DictationVocabulary.cleanupSystemParts("Fix punctuation.", vocabulary: vocabulary).context, "")

        let session = mockSession(); defer { session.invalidateAndCancel() }
        CacheMockURLProtocol.handler = { _ in try Self.textResponse("Done.") }
        let client = AnthropicClient(session: session)
        for words in ["first dictation", "second dictation"] {
            _ = try await client.stream(apiKey: "fixture-key", model: "claude-haiku-5-5", system: parts.stable, systemContext: parts.context, prompt: words) { _ in }
        }
        let bodies = try CacheMockURLProtocol.bodies.map(Self.object)
        XCTAssertEqual(bodies.count, 2)
        let system = try XCTUnwrap(bodies[0]["system"] as? [[String: Any]])
        XCTAssertEqual(system.count, 2)
        XCTAssertEqual(system[0]["text"] as? String, parts.stable)
        XCTAssertEqual(system[0]["cache_control"] as? [String: String], ["type": "ephemeral"])
        XCTAssertEqual(system[1]["text"] as? String, parts.context)
        XCTAssertNil(system[1]["cache_control"], "the snippets said change every time")
        XCTAssertEqual(bodies[0]["messages"] as? [[String: String]], [["role": "user", "content": "first dictation"]], "the dictated words are never marked")
        XCTAssertEqual(Self.markers(in: bodies[0]), 1)
        XCTAssertEqual(try Self.prefix(bodies[0]), try Self.prefix(bodies[1]), "two dictations share the same cached bytes")
    }

    func testABlankPartIsNeverItsOwnBlockAndNoSystemSendsNone() {
        XCTAssertEqual(AnthropicPromptCache.system("", context: "").count, 0)
        let onlyStable = AnthropicPromptCache.system("Stable.", context: "")
        XCTAssertEqual(onlyStable.count, 1); XCTAssertNotNil(onlyStable[0]["cache_control"])
        let onlyContext = AnthropicPromptCache.system(" ", context: "\n\nNow: today.")
        XCTAssertEqual(onlyContext.count, 1); XCTAssertNil(onlyContext[0]["cache_control"])
        XCTAssertEqual(onlyContext[0]["text"] as? String, " \n\nNow: today.")
    }

    // MARK: Tool loop and conversation (run)

    func testAToolLoopMarksTheToolsTheSystemAndTheNewestMessageAndEachRoundExtendsTheLast() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        var responses = [try Self.toolResponse(id: "tool-1"), try Self.toolResponse(id: "tool-2"), try Self.textResponse("All done.")]
        CacheMockURLProtocol.handler = { _ in responses.removeFirst() }
        let tools: [[String: Any]] = [Self.tool("a_tool"), Self.tool("lookup_status")]
        let prior: [[String: Any]] = [["role": "user", "content": "Earlier question"], ["role": "assistant", "content": "Earlier answer"],
                                      ["role": "user", "content": [["type": "text", "text": "Check the status twice."]]]]
        let answer = try await AnthropicClient(session: session).run(
            apiKey: "fixture-key", model: "claude-haiku-5-5", system: "You are Sayzen.", systemContext: "\n\nNow: 10:00.",
            messages: prior, tools: tools, onText: { _ in }, onTool: { _ in }, executeTool: { _, _ in "ok" })
        XCTAssertEqual(answer, "All done.")
        let bodies = try CacheMockURLProtocol.bodies.map(Self.object)
        XCTAssertEqual(bodies.count, 3)
        for body in bodies {
            let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
            XCTAssertNil(tools[0]["cache_control"]); XCTAssertEqual(tools[1]["cache_control"] as? [String: String], ["type": "ephemeral"])
            let system = try XCTUnwrap(body["system"] as? [[String: Any]])
            XCTAssertNotNil(system[0]["cache_control"]); XCTAssertNil(system[1]["cache_control"])
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            let last = try XCTUnwrap((messages.last?["content"] as? [[String: Any]])?.last)
            XCTAssertEqual(last["cache_control"] as? [String: String], ["type": "ephemeral"], "the newest block is the moving marker")
            XCTAssertEqual(Self.markers(in: body), 3)
            XCTAssertLessThanOrEqual(Self.markers(in: body), 4)
        }
        let second = try XCTUnwrap(bodies[1]["messages"] as? [[String: Any]])
        XCTAssertEqual((second.last?["content"] as? [[String: Any]])?.last?["type"] as? String, "tool_result")
        XCTAssertEqual(Self.markers(in: ["messages": second]), 1, "the earlier round's marker is gone, not added to")
        XCTAssertEqual(try Self.prefix(bodies[0]), try Self.prefix(bodies[2]))
        // Each round's messages, markers aside, begin with the round before's: the cache's prefix.
        for index in 1..<bodies.count {
            let previous = try Self.unmarkedMessages(bodies[index - 1]), next = try Self.unmarkedMessages(bodies[index])
            XCTAssertEqual(Array(next.prefix(previous.count)), previous)
        }
    }

    func testARunWithoutToolsCachesTheConversationAndAStringMessageBecomesOneTextBlockWhenMarked() async throws {
        let session = mockSession(); defer { session.invalidateAndCancel() }
        CacheMockURLProtocol.handler = { _ in try Self.textResponse("Seen.") }
        _ = try await AnthropicClient(session: session).run(apiKey: "fixture-key", model: "claude-haiku-5-5", system: "Inspect the picture.",
            messages: [["role": "user", "content": "What is this?"]], tools: [], onText: { _ in }, onTool: { _ in }, executeTool: { _, _ in "" })
        let body = try Self.object(try XCTUnwrap(CacheMockURLProtocol.bodies.first))
        XCTAssertNil(body["tools"])
        XCTAssertEqual(Self.markers(in: body), 2)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertNotNil((messages.last?["content"] as? [[String: Any]])?.last?["cache_control"])
        let marked = AnthropicPromptCache.markingLastBlock([["role": "user", "content": "Hello"]])
        let block = try XCTUnwrap((marked.first?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(block["type"] as? String, "text"); XCTAssertEqual(block["text"] as? String, "Hello")
        XCTAssertEqual(block["cache_control"] as? [String: String], ["type": "ephemeral"])
        let thinking: [[String: Any]] = [["role": "assistant", "content": [["type": "thinking", "thinking": "x", "signature": "s"]]]]
        XCTAssertNil((AnthropicPromptCache.markingLastBlock(thinking).first?["content"] as? [[String: Any]])?.first?["cache_control"], "a thinking block can't carry a marker")
    }

    func testEqualRequestsAreEqualBytesWhateverOrderTheirKeysWereBuiltIn() throws {
        var forward: [String: Any] = [:], backward: [String: Any] = [:]
        let keys = (0..<40).map { "property_\($0)" }
        for key in keys { forward[key] = ["type": "string", "description": key] }
        for key in keys.reversed() { backward[key] = ["description": key, "type": "string"] }
        let a = try AnthropicPromptCache.body(model: "m", system: "S", systemContext: "", messages: [["role": "user", "content": "Q"]],
                                              tools: [["name": "t", "description": "d", "input_schema": ["type": "object", "properties": forward]]])
        let b = try AnthropicPromptCache.body(model: "m", system: "S", systemContext: "", messages: [["content": "Q", "role": "user"]],
                                              tools: [["input_schema": ["properties": backward, "type": "object"], "description": "d", "name": "t"]])
        XCTAssertEqual(a, b)
    }

    // MARK: OpenAI and OpenRouter

    func testOnlyAnAnthropicModelOnOpenRouterGetsTheMarkerAndEveryOtherGetsThePlainText() {
        let plain = ChatCompletionClient.systemMessage(provider: .openAI, model: "gpt-6-luna", system: "Stable.", context: "\n\nNow.")
        XCTAssertEqual(plain?["content"] as? String, "Stable.\n\nNow.")
        XCTAssertEqual(ChatCompletionClient.systemMessage(provider: .openRouter, model: "google/gemini-3.5-flash", system: "Stable.", context: "")?["content"] as? String, "Stable.")
        XCTAssertNil(ChatCompletionClient.systemMessage(provider: .openRouter, model: "anthropic/claude-sonnet-5.5", system: "", context: ""))
        let parts = ChatCompletionClient.systemMessage(provider: .openRouter, model: "anthropic/claude-sonnet-5.5", system: "Stable.", context: "\n\nNow.")?["content"] as? [[String: Any]]
        XCTAssertEqual(parts?.count, 2)
        XCTAssertEqual(parts?[0]["cache_control"] as? [String: String], ["type": "ephemeral"])
        XCTAssertEqual(parts?.compactMap { $0["text"] as? String }.joined(), "Stable.\n\nNow.")
    }

    // MARK: Usage

    func testUsageKeepsCacheWritesAndReadsFromTheStream() throws {
        var state = AnthropicToolStreamState()
        _ = try state.consume(ServerSentEvent(name: "message_start", data: #"{"type":"message_start","message":{"usage":{"input_tokens":12,"cache_creation_input_tokens":3000,"cache_read_input_tokens":0,"output_tokens":1}}}"#))
        _ = try state.consume(ServerSentEvent(name: "message_delta", data: #"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":42}}"#))
        XCTAssertEqual(state.usage, AnthropicUsage(inputTokens: 12, cacheCreationInputTokens: 3000, cacheReadInputTokens: 0, outputTokens: 42))
        var text = AnthropicStreamState()
        _ = try text.consume(ServerSentEvent(name: "message_start", data: #"{"type":"message_start","message":{"usage":{"input_tokens":5,"cache_read_input_tokens":2900}}}"#))
        XCTAssertEqual(text.usage.cacheReadInputTokens, 2900)
    }

    // MARK: Helpers

    private func mockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CacheMockURLProtocol.self]
        return URLSession(configuration: config)
    }
    private static func tool(_ name: String) -> [String: Any] {
        ["name": name, "description": "Fixture tool", "input_schema": ["type": "object", "properties": ["project": ["type": "string"]]]]
    }
    private static func object(_ data: Data) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]) }
    /// What comes before the messages, in the order the API reads it.
    private static func prefix(_ body: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [body["tools"] ?? NSNull(), body["system"] ?? NSNull()], options: [.sortedKeys])
    }
    private static func unmarkedMessages(_ body: [String: Any]) throws -> [Data] {
        func strip(_ value: Any) -> Any {
            if let object = value as? [String: Any] { return object.filter { $0.key != "cache_control" }.mapValues(strip) }
            if let array = value as? [Any] { return array.map(strip) }
            return value
        }
        // A string message and one text block are the same to the API.
        func normal(_ message: [String: Any]) -> Any {
            var message = message
            if let text = message["content"] as? String { message["content"] = [["type": "text", "text": text]] }
            return strip(message)
        }
        return try (body["messages"] as? [[String: Any]] ?? []).map { try JSONSerialization.data(withJSONObject: normal($0), options: [.sortedKeys]) }
    }
    private static func markers(in value: Any) -> Int {
        if let object = value as? [String: Any] { return (object["cache_control"] == nil ? 0 : 1) + object.values.reduce(0) { $0 + markers(in: $1) } }
        if let array = value as? [Any] { return array.reduce(0) { $0 + markers(in: $1) } }
        return 0
    }
    private static func sse(_ events: [[String: Any]]) throws -> Data {
        Data(try events.map { "event: \($0["type"] as? String ?? "message")\ndata: \(String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), as: UTF8.self))\n\n" }.joined().utf8)
    }
    private static func textResponse(_ text: String) throws -> Data {
        try sse([["type": "message_start", "message": ["usage": ["input_tokens": 1]]],
                 ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
                 ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": text]], ["type": "content_block_stop", "index": 0],
                 ["type": "message_delta", "delta": ["stop_reason": "end_turn"]], ["type": "message_stop"]])
    }
    private static func toolResponse(id: String) throws -> Data {
        try sse([["type": "content_block_start", "index": 0, "content_block": ["type": "tool_use", "id": id, "name": "lookup_status", "input": [:]]],
                 ["type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": #"{"project":"Sayzen"}"#]],
                 ["type": "content_block_stop", "index": 0], ["type": "message_delta", "delta": ["stop_reason": "tool_use"]], ["type": "message_stop"]])
    }
}

private final class CacheMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> Data)?
    nonisolated(unsafe) static var bodies: [Data] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.unsupportedURL) }
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); guard count > 0 else { break }; body.append(contentsOf: buffer.prefix(count)) }
            }
            Self.bodies.append(body)
            let data = try handler(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
