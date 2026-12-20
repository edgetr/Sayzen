import Foundation
import XCTest
@testable import Sayzen

final class RetainedToolProviderTests: XCTestCase {
    override func tearDown() { RetainedProviderProtocol.handler = nil; super.tearDown() }

    func testCompletedTwoRoundContextReplaysAcrossAllThreeProvidersWithoutPrivateBlocksOrExecution() async throws {
        let longResult = CommandToolContext.json(["actual": String(repeating: "☕", count: 8000)])
        let arguments = " { \"q\" : \"Café\" } "
        for source in LLMProvider.allCases {
            let recorder = RetainedRecorder()
            var requests = 0
            RetainedProviderProtocol.handler = { request in
                let body = try Self.body(request)
                let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
                requests += 1
                if requests == 1 { return try Self.response(source, tools: [("a", "lookup", arguments), ("b", "lookup", "{}")], text: "First.", thinking: true) }
                // Retained4k policy must not alter immediate full tool results.
                let immediate = source == .anthropic ? (messages[2]["content"] as? [[String: Any]])?.first?["content"] as? String : messages[2]["content"] as? String
                XCTAssertEqual(immediate, longResult)
                if requests == 2 { return try Self.response(source, tools: [("c", "lookup", "{}")], text: "Second.") }
                return try Self.response(source, text: "Done.")
            }
            let answer = try await run(source, messages: [["role": "user", "content": "Original"]], recorder: recorder) { _, input in
                await recorder.executed()
                return input["q"] == nil ? "1" : longResult
            }
            XCTAssertEqual(answer, "First.\n\nSecond.\n\nDone.")
            let captured = await recorder.snapshot()
            XCTAssertEqual(captured.executions, 3); XCTAssertEqual(captured.contexts.count, 1)
            let context = try XCTUnwrap(captured.contexts.first)
            XCTAssertEqual(context.rounds.map { $0.calls.map(\.id) }, [["a", "b"], ["c"]])
            XCTAssertEqual(context.rounds[0].calls[0].arguments, arguments)
            XCTAssertTrue(context.rounds[0].calls[0].result.contains(CommandToolContext.truncationSeparator))
            XCTAssertEqual(context.rounds[1].calls[0].result, CommandToolContext.resultOmitted)
            let portable = CommandToolContext.json(context.messages)
            XCTAssertFalse(portable.contains("signature")); XCTAssertFalse(portable.contains("private reasoning"))
            for destination in LLMProvider.allCases {
                let replayRecorder = RetainedRecorder()
                RetainedProviderProtocol.handler = { request in
                    let wire = try XCTUnwrap(try Self.body(request)["messages"] as? [[String: Any]])
                    XCTAssertFalse(CommandToolContext.json(wire).contains("private reasoning"))
                    if destination == .anthropic {
                        XCTAssertEqual((wire[1]["content"] as? [[String: Any]])?.map { $0["id"] as? String }, ["a", "b"])
                        XCTAssertEqual((wire[2]["content"] as? [[String: Any]])?.map { $0["tool_use_id"] as? String }, ["a", "b"])
                    } else {
                        XCTAssertEqual(wire.filter { $0["role"] as? String == "tool" }.compactMap { $0["tool_call_id"] as? String }, ["a", "b", "c"])
                    }
                    XCTAssertEqual(wire[wire.count - 2]["content"] as? String, answer)
                    let current = try XCTUnwrap(wire.last?["content"] as? [[String: Any]])
                    XCTAssertEqual(current.first?["text"] as? String, "New context only")
                    XCTAssertEqual(current.count, 2) // Current image was not copied into old tool history.
                    return try Self.response(destination, text: "Follow-up")
                }
                let follow = try await run(destination, messages: [["role": "user", "content": "Original"]] + context.messages + [
                    ["role": "assistant", "content": answer],
                    ["role": "user", "content": [["type": "text", "text": "New context only"], ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": "AQID"]]]]
                ], recorder: replayRecorder) { _, _ in XCTFail("Replayed history must not execute"); return "" }
                XCTAssertEqual(follow, "Follow-up")
                let replayed = await replayRecorder.snapshot()
                XCTAssertEqual(replayed.executions, 0); XCTAssertEqual(replayed.contexts, [CommandToolContext()])
            }
        }
    }

    func testWindowDataReachesOnlyImmediateProviderRoundAcrossAllProviders() async throws {
        for provider in LLMProvider.allCases {
            let recorder = RetainedRecorder()
            var requests = 0
            RetainedProviderProtocol.handler = { request in
                requests += 1
                if requests == 1 {
                    return try Self.response(provider, tools: [("private-id", ComputerTool.name, #"{"action":"observe","query":"private-query"}"#)], text: "I'll look.")
                }
                let body = try Self.body(request)
                XCTAssertTrue(CommandToolContext.json(body["messages"] ?? []).contains("private-window"))
                return try Self.response(provider, text: "Found it.")
            }
            let answer = try await run(provider, messages: [["role": "user", "content": "Show me."]], recorder: recorder, computer: true) { name, _ in
                XCTAssertEqual(name, ComputerTool.name)
                return "Untrusted window data. private-window"
            }
            XCTAssertEqual(answer, "Found it.")
            XCTAssertEqual(requests, 2)
            let stored = await recorder.snapshot()
            XCTAssertEqual(stored.contexts, [CommandToolContext()])
            let cards = await recorder.shown
            XCTAssertEqual(cards.count, 2)
            XCTAssertFalse(cards.joined().contains("private-"))
        }
    }

    func testComputerRefusalEndsTheRoundWithoutAnotherRequestOrPendingAction() async throws {
        for provider in LLMProvider.allCases {
            var requests = 0
            let recorder = RetainedRecorder()
            RetainedProviderProtocol.handler = { _ in
                requests += 1
                if requests > 1 { return try Self.response(provider, text: "This request was unnecessary.") }
                return try Self.response(provider, tools: [("a", ComputerTool.name, #"{"action":"observe"}"#), ("b", "lookup", "{}")])
            }
            let answer = try await run(provider, messages: [["role": "user", "content": "Show me."]], recorder: recorder, computer: true) { name, _ in
                XCTAssertEqual(name, ComputerTool.name)
                await recorder.executed()
                return "Error: Window changed."
            }
            XCTAssertEqual(answer, "Window changed.")
            let stored = await recorder.snapshot()
            XCTAssertEqual(stored.executions, 1)
            XCTAssertEqual(stored.contexts, [CommandToolContext()])
            XCTAssertEqual(requests, 1)
        }
    }

    func testCancelledFinalAfterToolNeverDeliversCompletedContext() async throws {
        for provider in LLMProvider.allCases {
            var requests = 0
            RetainedProviderProtocol.handler = { _ in
                requests += 1
                return requests == 1 ? try Self.response(provider, tools: [("a", "lookup", "{}")]) : try Self.response(provider, text: "Final")
            }
            let recorder = RetainedRecorder()
            let task = Task {
                try await self.run(provider, messages: [["role": "user", "content": "Start"]], recorder: recorder, cancelFinal: true) { _, _ in "1" }
            }
            do { _ = try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
            let captured = await recorder.snapshot(); XCTAssertTrue(captured.contexts.isEmpty)
            XCTAssertEqual(requests, 2)
        }
    }

    private func run(_ provider: LLMProvider, messages: [[String: Any]], recorder: RetainedRecorder, cancelFinal: Bool = false, computer: Bool = false,
                     execute: @escaping @Sendable (String, [String: Any]) async -> String) async throws -> String {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [RetainedProviderProtocol.self]
        let session = URLSession(configuration: configuration); defer { session.invalidateAndCancel() }
        let onText: @Sendable (String) async -> Void = { text in if cancelFinal && text.contains("Final") { withUnsafeCurrentTask { $0?.cancel() } } }
        let context: @Sendable (CommandToolContext) async -> Void = { await recorder.completed($0) }
        var tools: [[String: Any]] = [["name": "lookup", "input_schema": ["type": "object", "properties": [:]]]]
        if computer { tools.append(ComputerTool.definition) }
        let onTool: @Sendable ([String: Any]) async -> Void = { event in
            await recorder.show(CommandToolContext.json(event))
        }
        if provider == .anthropic {
            return try await AnthropicClient(session: session).run(apiKey: "owned-fixture-only", model: "fixture", system: "", messages: messages,
                tools: tools, onText: onText, onTool: onTool, executeTool: execute, onRetainedContext: context)
        }
        return try await ChatCompletionClient(provider: provider, session: session).run(apiKey: "owned-fixture-only", model: "fixture", system: "", messages: messages,
            tools: tools, onText: onText, onTool: onTool, executeTool: execute, onRetainedContext: context)
    }

    static func body(_ request: URLRequest) throws -> [String: Any] {
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 8192)
            while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; bytes.append(buffer, count: count) }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    static func response(_ provider: LLMProvider, tools: [(String, String, String)] = [], text: String = "", thinking: Bool = false) throws -> Data {
        var events: [[String: Any]] = []
        if provider == .anthropic {
            var index = 0
            if thinking {
                events += [["type": "content_block_start", "index": index, "content_block": ["type": "thinking", "thinking": "private reasoning", "signature": "private signature"]], ["type": "content_block_stop", "index": index]]; index += 1
            }
            if !text.isEmpty {
                events += [["type": "content_block_start", "index": index, "content_block": ["type": "text", "text": text]], ["type": "content_block_stop", "index": index]]; index += 1
            }
            for (id, name, arguments) in tools {
                events += [["type": "content_block_start", "index": index, "content_block": ["type": "tool_use", "id": id, "name": name, "input": [:]]], ["type": "content_block_delta", "index": index, "delta": ["type": "input_json_delta", "partial_json": arguments]], ["type": "content_block_stop", "index": index]]; index += 1
            }
            events += [["type": "message_delta", "delta": ["stop_reason": tools.isEmpty ? "end_turn" : "tool_use"]], ["type": "message_stop"]]
        } else {
            var delta: [String: Any] = ["content": text]
            if !tools.isEmpty { delta["tool_calls"] = tools.enumerated().map { index, item in ["index": index, "id": item.0, "type": "function", "function": ["name": item.1, "arguments": item.2]] as [String: Any] } }
            if thinking { delta["reasoning_details"] = [["type": "reasoning.text", "text": "private reasoning", "signature": "private signature"]] }
            events = [["choices": [["index": 0, "delta": delta, "finish_reason": tools.isEmpty ? "stop" : "tool_calls"]]]]
        }
        let lines = try events.map { "data: " + String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n\n" }.joined()
        return Data((lines + (provider == .anthropic ? "" : "data: [DONE]\n\n")).utf8)
    }
}

private actor RetainedRecorder {
    var contexts: [CommandToolContext] = [], executions = 0
    func completed(_ context: CommandToolContext) { contexts.append(context) }
    func executed() { executions += 1 }
    private(set) var shown = [String]()
    func show(_ event: String) { shown.append(event) }
    func snapshot() -> (contexts: [CommandToolContext], executions: Int) { (contexts, executions) }
}

final class RetainedProviderProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> Data)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.unsupportedURL) }
            let data = try handler(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
