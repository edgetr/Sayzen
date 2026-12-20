import Foundation

enum LLMProvider: String, Codable, CaseIterable, Identifiable {
    case anthropic
    case openAI = "openai"
    case openRouter = "openrouter"
    var id: String { rawValue }
    var displayName: String {
        switch self { case .anthropic: return "Anthropic"; case .openAI: return "OpenAI"; case .openRouter: return "OpenRouter" }
    }
}

enum ChatCompletionError: LocalizedError, Equatable {
    case missingAPIKey, missingModel, invalidResponse, streamError, interruptedStream, emptyResponse
    case invalidToolInput, toolLimitReached, responseTooLarge, incompleteResponse
    case httpStatus(Int)
    var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "Add the selected provider's API key in Settings."
        case .missingModel: return "Choose a model in Settings."
        case .invalidResponse: return "The provider returned an unexpected response."
        case .streamError: return "The provider interrupted the answer. Please try again."
        case .interruptedStream: return "The connection ended before the answer completed. Please try again."
        case .emptyResponse: return "The provider returned no answer. Please try again."
        case .invalidToolInput: return "The provider returned an incomplete or invalid tool request. Please try again."
        case .toolLimitReached: return "This request reached the tool limit. Ask a follow-up to continue."
        case .responseTooLarge: return "The provider response exceeded the size limit. Try a smaller request."
        case .incompleteResponse: return "The provider stopped before completing the answer. Try a shorter request or another model."
        case .httpStatus(401): return "The provider rejected this API key. Check it in Settings."
        case .httpStatus(402): return "The provider's credit balance is insufficient."
        case .httpStatus(403): return "This key does not have permission to use the selected model."
        case .httpStatus(404): return "The selected model is unavailable. Refresh models in Settings."
        case .httpStatus(429): return "The provider's usage or rate limit was reached. Try again shortly."
        case .httpStatus(let code): return "The provider could not complete the request (HTTP \(code))."
        }
    }
}

struct ChatToolInvocation {
    let id: String
    let name: String
    let arguments: String
    let input: [String: Any]
}

/// One streamed round. Reasoning is replayed to its provider, never emitted as answer text.
struct ChatCompletionStreamState {
    private struct Tool {
        var id = ""
        var name = ""
        var arguments = ""
    }
    private(set) var text = ""
    private(set) var completed = false
    private var finishReason: String?
    private var tools: [Int: Tool] = [:]
    private var reasoningDetails: [[String: Any]] = []
    private var sawReasoningDetails = false
    private var reasoningStrings: [String: String] = [:]
    private var receivedBytes = 0
    private var reasoningBytes = 0
    private let preserveReasoning: Bool
    init(preserveReasoning: Bool = false) { self.preserveReasoning = preserveReasoning }

    mutating func consume(_ event: ServerSentEvent) throws -> String? {
        guard !completed else { throw ChatCompletionError.invalidResponse }
        if event.name == "error" { throw ChatCompletionError.streamError }
        if event.data.trimmingCharacters(in: .whitespacesAndNewlines) == "[DONE]" {
            guard finishReason != nil else { throw ChatCompletionError.interruptedStream }
            completed = true; return nil
        }
        receivedBytes += event.data.utf8.count
        guard receivedBytes <= 8_000_000 else { throw ChatCompletionError.responseTooLarge }
        guard let value = try? JSONSerialization.jsonObject(with: Data(event.data.utf8)) as? [String: Any] else { throw ChatCompletionError.invalidResponse }
        if let error = value["error"], !(error is NSNull) { throw ChatCompletionError.streamError }
        guard let choices = value["choices"] as? [[String: Any]] else { throw ChatCompletionError.invalidResponse }
        var fragment = ""
        for choice in choices where (choice["index"] as? Int ?? 0) == 0 {
            guard let delta = choice["delta"] as? [String: Any] else { throw ChatCompletionError.invalidResponse }
            let content = delta["content"] as? String ?? ""
            let refusal = delta["refusal"] as? String ?? ""
            let toolDeltas = delta["tool_calls"] as? [[String: Any]] ?? []
            let details = delta["reasoning_details"] as? [[String: Any]] ?? []
            // OpenRouter's final accounting frame repeats finish_reason with an empty delta.
            if finishReason != nil, !content.isEmpty || !refusal.isEmpty || !toolDeltas.isEmpty || !details.isEmpty { throw ChatCompletionError.invalidResponse }
            fragment += content + refusal
            text += content + refusal
            guard text.utf8.count <= 1_000_000 else { throw ChatCompletionError.responseTooLarge }
            for item in toolDeltas {
                guard let index = item["index"] as? Int, (0..<12).contains(index), item["type"] == nil || item["type"] as? String == "function" else { throw ChatCompletionError.invalidToolInput }
                var tool = tools[index] ?? Tool()
                if let id = item["id"] as? String {
                    guard tool.id.isEmpty || tool.id == id else { throw ChatCompletionError.invalidToolInput }
                    tool.id = id
                }
                if let function = item["function"] as? [String: Any] {
                    tool.name += function["name"] as? String ?? ""
                    tool.arguments += function["arguments"] as? String ?? ""
                }
                guard tool.id.utf8.count <= 256, tool.name.utf8.count <= 128, tool.arguments.utf8.count <= 512_000 else { throw ChatCompletionError.responseTooLarge }
                tools[index] = tool
            }
            if preserveReasoning {
                if delta["reasoning_details"] != nil { sawReasoningDetails = true }
                appendReasoning(details)
                reasoningBytes += (try? JSONSerialization.data(withJSONObject: details).count) ?? 0
                for key in ["reasoning", "reasoning_content"] {
                    if let value = delta[key] as? String { reasoningStrings[key, default: ""] += value; reasoningBytes += value.utf8.count }
                }
                guard reasoningBytes <= 1_000_000 else { throw ChatCompletionError.responseTooLarge }
            }
            if let reason = choice["finish_reason"] as? String {
                guard finishReason == nil || finishReason == reason else { throw ChatCompletionError.invalidResponse }
                finishReason = reason
            }
        }
        return fragment.isEmpty ? nil : fragment
    }

    private mutating func appendReasoning(_ fragments: [[String: Any]]) {
        for fragment in fragments {
            let type = fragment["type"] as? String ?? ""
            guard ["reasoning.text", "reasoning.summary"].contains(type), var last = reasoningDetails.last,
                  last["type"] as? String == type,
                  Self.compatible(last["id"], fragment["id"]), Self.compatible(last["format"], fragment["format"]) else {
                reasoningDetails.append(fragment); continue
            }
            // Streaming indices can all be zero. Reassemble adjacent logical
            // text/summary blocks; opaque encrypted blobs remain separate.
            let field = type == "reasoning.text" ? "text" : "summary"
            last[field] = (last[field] as? String ?? "") + (fragment[field] as? String ?? "")
            for (key, value) in fragment {
                if last[key] == nil || last[key] is NSNull || (last[key] as? String) == "" { last[key] = value }
            }
            reasoningDetails[reasoningDetails.count - 1] = last
        }
    }
    private static func compatible(_ left: Any?, _ right: Any?) -> Bool {
        let a = left as? String ?? "", b = right as? String ?? ""
        return a.isEmpty || b.isEmpty || a == b
    }

    func result() throws -> (assistant: [String: Any], tools: [ChatToolInvocation]) {
        guard completed else { throw ChatCompletionError.interruptedStream }
        guard finishReason == "stop" || finishReason == "tool_calls" else { throw ChatCompletionError.incompleteResponse }
        let invocations = try tools.keys.sorted().map { index -> ChatToolInvocation in
            let tool = tools[index]!
            guard !tool.id.isEmpty, !tool.name.isEmpty else { throw ChatCompletionError.invalidToolInput }
            let arguments = tool.arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : tool.arguments
            guard let object = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] else { throw ChatCompletionError.invalidToolInput }
            return .init(id: tool.id, name: tool.name, arguments: arguments, input: object)
        }
        // OpenRouter documents a Gemini signature compatibility case: a valid
        // encrypted tool round can end with stop and still require continuation.
        let encryptedToolStop = preserveReasoning && finishReason == "stop" && !invocations.isEmpty && reasoningDetails.contains {
            $0["type"] as? String == "reasoning.encrypted" && !($0["data"] as? String ?? "").isEmpty
        }
        guard (finishReason == "tool_calls" || encryptedToolStop) == !invocations.isEmpty else { throw ChatCompletionError.invalidToolInput }
        var assistant: [String: Any] = ["role": "assistant", "content": text.isEmpty ? NSNull() : text as Any]
        if !invocations.isEmpty {
            assistant["tool_calls"] = invocations.map { ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments]] as [String: Any] }
        }
        if preserveReasoning {
            if sawReasoningDetails { assistant["reasoning_details"] = reasoningDetails }
            for (key, value) in reasoningStrings { assistant[key] = value }
        }
        return (assistant, invocations)
    }
}

/// Native, fixed-host Chat Completions for OpenAI and OpenRouter. No credential logging.
final class ChatCompletionClient: @unchecked Sendable {
    private let provider: LLMProvider
    private let session: URLSession
    private let redirects = ChatCompletionRedirectGuard()
    init(provider: LLMProvider, session: URLSession = PrivateSession.shared) { self.provider = provider; self.session = session }

    func stream(apiKey: String, model: String, system: String, systemContext: String = "", prompt: String, onText: @escaping @Sendable (String) async -> Void) async throws -> String {
        try await run(apiKey: apiKey, model: model, system: system, systemContext: systemContext, messages: [["role": "user", "content": prompt]], tools: [], onText: onText, onTool: { _ in }, executeTool: { _, _ in "Error: Tools are unavailable for this request." })
    }

    /// The system message is `system` then `systemContext`, as one text. OpenAI caches a stable prefix by itself, so the
    /// part that changes comes last; an Anthropic model on OpenRouter is told where that part begins (systemMessage).
    func run(apiKey: String, model: String, system: String, systemContext: String = "", messages: [[String: Any]], tools: [[String: Any]], onText: @escaping @Sendable (String) async -> Void, onTool: @escaping @Sendable ([String: Any]) async -> Void, executeTool: @escaping @Sendable (_ name: String, _ arguments: [String: Any]) async -> String, onRetainedContext: (@Sendable (CommandToolContext) async -> Void)? = nil, maxToolCalls: Int = 12) async throws -> String {
        try Task.checkCancellation()
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ChatCompletionError.missingModel }
        var conversation = try Self.convertMessages(messages)
        if let message = Self.systemMessage(provider: provider, model: model, system: system, context: systemContext) { conversation.insert(message, at: 0) }
        let definitions = try Self.convertTools(tools)
        let allowedNames = Set(tools.compactMap { $0["name"] as? String })
        var seenIDs = Set<String>(), executed = 0, answer = ""
        var retainedContext = CommandToolContext()
        var events = ComputerEventFilter()
        // A Commands answer may call tools 12 times; a conversation turn, which can start and check several tasks, more.
        let limit = max(1, maxToolCalls)
        for iteration in 0..<limit {
            try Task.checkCancellation()
            var state = ChatCompletionStreamState(preserveReasoning: provider == .openRouter)
            // The island shows native progress during computer use. Only the final reply
            // should be spoken, after the driver has checked the result.
            let privateRound = events.privateTurn
            if privateRound { answer = "" }
            var separatorNeeded = !answer.isEmpty
            var effort = provider == .openAI ? ReasoningEffort.openAI(model) : nil
            var refusedEffort: String?
            while true {
                var request = try makeRequest(apiKey: apiKey, path: "chat/completions")
                request.httpMethod = "POST"; request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                var payload: [String: Any] = ["model": model, "messages": conversation, "stream": true, "max_completion_tokens": 16000]
                if provider == .openAI { payload["store"] = false }
                if let effort { payload["reasoning_effort"] = effort }
                if !definitions.isEmpty { payload["tools"] = definitions }
                let body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                guard body.count <= 32_000_000 else { throw ChatCompletionError.responseTooLarge }
                request.httpBody = body
                do {
                    try await consumeEvents(request) { event in
                        if let fragment = try state.consume(event) {
                            if separatorNeeded { separatorNeeded = false; answer += "\n\n"; await onText("\n\n"); try Task.checkCancellation() }
                            answer += fragment
                            if !privateRound { await onText(fragment) }
                            guard answer.utf8.count <= 1_000_000 else { throw ChatCompletionError.responseTooLarge }
                        }
                        return state.completed
                    }
                    break
                } catch ChatCompletionError.httpStatus(400) where effort != nil {
                    // A model that doesn't take a reasoning effort is asked again without one. Only that second
                    // answer tells: a 400 can be anything else (a conversation too long, a picture refused), and
                    // then the same request fails again and the model keeps its effort.
                    refusedEffort = effort; effort = nil
                }
            }
            let round = try state.result()
            // Answered (with words or a tool call) without the effort it had refused: this model doesn't take that
            // level, from now on. An empty answer proves nothing, as on Windows.
            if let refusedEffort, !round.tools.isEmpty || !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ReasoningEffort.refuse(model, level: refusedEffort)
            }
            try Task.checkCancellation()
            if round.tools.isEmpty {
                guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ChatCompletionError.emptyResponse }
                try Task.checkCancellation()
                await onRetainedContext?(events.privateTurn ? CommandToolContext() : retainedContext)
                try Task.checkCancellation()
                return answer
            }
            guard iteration < limit - 1, executed + round.tools.count <= limit else { throw ChatCompletionError.toolLimitReached }
            for tool in round.tools { guard seenIDs.insert(tool.id).inserted else { throw ChatCompletionError.invalidToolInput } }
            conversation.append(round.assistant)
            var retainedRound: [CommandToolCall] = []
            for tool in round.tools {
                try Task.checkCancellation()
                var card: [String: Any] = ["id": tool.id, "name": tool.name, "input": tool.input, "status": "running", "result": ""]
                if let shown = events.display(card) { await onTool(shown) }
                try Task.checkCancellation()
                let result: String
                if allowedNames.contains(tool.name) { result = await executeTool(tool.name, tool.input) }
                else { result = "Error: This tool was not enabled for the request." }
                try Task.checkCancellation()
                guard result.utf8.count <= 512_000 else { throw ChatCompletionError.responseTooLarge }
                card["result"] = result; card["status"] = Self.isToolError(result) ? "error" : "completed"
                if let shown = events.display(card) { await onTool(shown) }
                try Task.checkCancellation()
                if allowedNames.contains(tool.name), let reason = ComputerTool.refusal(tool.name, result) {
                    await onRetainedContext?(CommandToolContext())
                    try Task.checkCancellation()
                    return reason
                }
                conversation.append(["role": "tool", "tool_call_id": tool.id, "content": result]); executed += 1
                retainedRound.append(CommandToolCall(id: tool.id, name: tool.name, argumentsJSON: tool.arguments,
                    resultJSON: CommandToolCall.resultJSON(result), isError: Self.isToolError(result)))
            }
            if !events.privateTurn { retainedContext.append(round: retainedRound) }
        }
        throw ChatCompletionError.toolLimitReached
    }

    func models(apiKey: String) async throws -> [String] {
        struct Models: Decodable { struct Model: Decodable { let id: String }; let data: [Model] }
        let data = try await get(apiKey: apiKey, path: "models")
        guard let result = try? JSONDecoder().decode(Models.self, from: data) else { throw ChatCompletionError.invalidResponse }
        var seen = Set<String>()
        return result.data.map(\.id).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    func openAIModels(apiKey: String) async throws -> [ModelCatalogBuilder.OpenAIModel] {
        struct Models: Decodable { struct Model: Decodable { let id: String; let created: Int? }; let data: [Model] }
        let data = try await get(apiKey: apiKey, path: "models")
        guard let result = try? JSONDecoder().decode(Models.self, from: data) else { throw ChatCompletionError.invalidResponse }
        return result.data.filter { !$0.id.isEmpty }.map { .init(id: $0.id, created: $0.created ?? 0) }
    }

    /// OpenRouter's public model list. It needs no key, so none is sent: the request carries no credentials or cookies.
    static func openRouterDirectoryRequest() -> URLRequest {
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/models")!)
        request.timeoutInterval = 60; request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    func openRouterPublicModels() async throws -> [ModelCatalogBuilder.OpenRouterModel] {
        try Task.checkCancellation()
        return try ModelCatalogBuilder.parseOpenRouterModels(try await download(Self.openRouterDirectoryRequest()))
    }

    /// Token usage per model per day from OpenRouter's public rankings dataset (CC BY 4.0).
    func openRouterRankings(apiKey: String, days: Int = 7, now: Date = Date()) async throws -> [ModelCatalogBuilder.RankingRow] {
        struct Rankings: Decodable { struct Row: Decodable { let model_permaslug: String; let total_tokens: String }; let data: [Row] }
        let format = DateFormatter()
        format.calendar = Calendar(identifier: .gregorian); format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC"); format.dateFormat = "yyyy-MM-dd"
        let end = now.addingTimeInterval(-86_400), start = end.addingTimeInterval(-Double(days - 1) * 86_400)
        let path = "datasets/rankings-daily?start_date=\(format.string(from: start))&end_date=\(format.string(from: end))"
        let data = try await get(apiKey: apiKey, path: path)
        guard let result = try? JSONDecoder().decode(Rankings.self, from: data) else { throw ChatCompletionError.invalidResponse }
        return result.data.map { .init(permaslug: $0.model_permaslug, tokens: Double($0.total_tokens) ?? 0) }
    }

    private func get(apiKey: String, path: String) async throws -> Data {
        try await download(try makeRequest(apiKey: apiKey, path: path))
    }

    private func download(_ request: URLRequest) async throws -> Data {
        let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
        try check(response)
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation(); data.append(byte)
            guard data.count <= 16_000_000 else { throw ChatCompletionError.responseTooLarge }
        }
        try Task.checkCancellation()
        return data
    }

    private func consumeEvents(_ request: URLRequest, onEvent: (ServerSentEvent) async throws -> Bool) async throws {
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
        try check(response)
        guard response.mimeType?.lowercased() == "text/event-stream" else { throw ChatCompletionError.invalidResponse }
        var decoder = ServerSentEventDecoder(), chunk = Data()
        for try await byte in bytes {
            try Task.checkCancellation(); chunk.append(byte)
            guard byte == 10 || chunk.count >= 8192 else { continue }
            let events = try decoder.feed(chunk); chunk.removeAll(keepingCapacity: true)
            for event in events {
                let done = try await onEvent(event); try Task.checkCancellation()
                if done { return }
            }
        }
        var events = try decoder.feed(chunk); events += try decoder.finish()
        for event in events { let done = try await onEvent(event); try Task.checkCancellation(); if done { return } }
    }
    private func makeRequest(apiKey: String, path: String) throws -> URLRequest {
        try Task.checkCancellation()
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !key.contains("\n"), !key.contains("\r") else { throw ChatCompletionError.missingAPIKey }
        let base: String
        switch provider {
        case .openAI: base = "https://api.openai.com/v1/"
        case .openRouter: base = "https://openrouter.ai/api/v1/"
        case .anthropic: throw ChatCompletionError.invalidResponse
        }
        var request = URLRequest(url: URL(string: base + path)!)
        request.timeoutInterval = 120; request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }
    private func check(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else { throw ChatCompletionError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else { throw ChatCompletionError.httpStatus(response.statusCode) }
    }
    /// OpenRouter passes Anthropic's cache marker through on a system message's text parts, so for an Anthropic model
    /// the stable part carries one (AnthropicPromptCache); every other model gets the plain text it always had.
    static func systemMessage(provider: LLMProvider, model: String, system: String, context: String) -> [String: Any]? {
        let text = system + context
        guard !text.isEmpty else { return nil }
        let anthropic = model.hasPrefix("anthropic/") || model.hasPrefix("~anthropic/")
        let parts = provider == .openRouter && anthropic ? AnthropicPromptCache.system(system, context: context) : []
        return ["role": "system", "content": parts.isEmpty ? text as Any : parts]
    }
    private static func convertTools(_ tools: [[String: Any]]) throws -> [[String: Any]] {
        guard tools.count <= 128 else { throw ChatCompletionError.invalidToolInput }
        return try tools.map { tool in
            guard let name = tool["name"] as? String, !name.isEmpty, let schema = tool["input_schema"] as? [String: Any] else { throw ChatCompletionError.invalidToolInput }
            var function: [String: Any] = ["name": name, "parameters": schema]
            if let description = tool["description"] as? String { function["description"] = description }
            return ["type": "function", "function": function]
        }
    }
    private static func convertMessages(_ messages: [[String: Any]]) throws -> [[String: Any]] {
        guard !messages.isEmpty else { throw ChatCompletionError.invalidResponse }
        return try CommandToolContext.canonicalMessages(messages).map { message in
            if message["role"] as? String == "tool" || message["tool_calls"] != nil { return message }
            guard let role = message["role"] as? String, ["user", "assistant", "system", "developer"].contains(role) else { throw ChatCompletionError.invalidResponse }
            if let text = message["content"] as? String { return ["role": role, "content": text] }
            guard let blocks = message["content"] as? [[String: Any]], !blocks.isEmpty else { throw ChatCompletionError.invalidResponse }
            let content: [[String: Any]] = try blocks.map { block in
                if block["type"] as? String == "text", let text = block["text"] as? String { return ["type": "text", "text": text] }
                guard role == "user", block["type"] as? String == "image", let source = block["source"] as? [String: Any], source["type"] as? String == "base64",
                      let mime = source["media_type"] as? String, ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mime),
                      let encoded = source["data"] as? String, encoded.utf8.count <= 7_000_000, let data = Data(base64Encoded: encoded), !data.isEmpty, data.count <= 5_000_000 else { throw ChatCompletionError.invalidResponse }
                return ["type": "image_url", "image_url": ["url": "data:\(mime);base64,\(encoded)"]]
            }
            return ["role": role, "content": content]
        }
    }
    private static func isToolError(_ result: String) -> Bool {
        let value = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("error:") || value.lowercased().hasPrefix("tool reported an error:") { return true }
        guard let json = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any] else { return false }
        if json["is_error"] as? Bool == true || json["isError"] as? Bool == true { return true }
        if let error = json["error"], !(error is NSNull), error as? Bool != false { return true }
        return false
    }
}

final class ChatCompletionRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
