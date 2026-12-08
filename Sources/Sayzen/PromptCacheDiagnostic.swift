#if SAYZEN_DIAGNOSTICS
import Foundation

/// An explicit, non-UI check run by the signed app, so credentials follow the normal helper path.
/// Only fixture prompts and tools are used; the report contains token counts, never credentials or personal data.
enum PromptCacheDiagnostic {
    private final class Usage: @unchecked Sendable {
        let lock = NSLock()
        private var entries: [AnthropicUsage] = []
        func add(_ value: AnthropicUsage) { lock.lock(); defer { lock.unlock() }; entries.append(value) }
        var values: [AnthropicUsage] { lock.lock(); defer { lock.unlock() }; return entries }
    }

    @MainActor static func run(report: URL) async -> Int32 {
        let usage = Usage()
        let client = AnthropicClient(onUsage: { usage.add($0) })
        let model = "claude-haiku-5-5"
        var passed = false, failure = ""
        do {
            let store = CredentialStore.live(directory: LocalStore.defaultDirectory)
            guard let data = try store.read(CredentialStore.apiKeyAccount(.anthropic)), let key = String(data: data, encoding: .utf8), !key.isEmpty else { throw ProviderError.missingAPIKey }
            let stable = "You are checking a fixture. Answer briefly and never use real files or services.\n" + (1...90).map { "Rule \($0): preserve this stable instruction prefix and use only the fixture information in the current request." }.joined(separator: "\n")
            for prompt in ["Return only the word first.", "Return only the word second."] {
                _ = try await client.stream(apiKey: key, model: model, system: stable, prompt: prompt) { _ in }
            }
            guard usage.values.count == 2, usage.values[1].cacheReadInputTokens > 0 else { throw ProviderError.invalidResponse }
            var history: [[String: Any]] = []
            var previousRead = 0
            for (index, question) in ["What is the capital of France?", "And Türkiye?", "Which is further east?"].enumerated() {
                let messages = AnthropicPromptCache.contextualMessages(history + [["role": "user", "content": question]], context: "Fixture time: 10:0\(index). No tasks are running.")
                let text = try await client.run(apiKey: key, model: model, system: stable, messages: messages, tools: [], onText: { _ in }, onTool: { _ in }, executeTool: { _, _ in "Error: No tools." })
                let read = usage.values.last?.cacheReadInputTokens ?? 0
                if index > 0, read <= previousRead { throw ProviderError.invalidResponse }
                previousRead = read
                history = messages + [["role": "assistant", "content": text]]
            }
            let before = usage.values.count
            let tool: [String: Any] = ["name": "read_fixture", "description": "Read a synthetic fixture, without accessing any files.", "input_schema": ["type": "object", "properties": [:] as [String: Any]]]
            _ = try await client.run(apiKey: key, model: model, system: stable,
                messages: [["role": "user", "content": "Call read_fixture once, then reply with just its result."]], tools: [tool], onText: { _ in }, onTool: { _ in }, executeTool: { _, _ in "Fixture passed." })
            let loop = Array(usage.values.dropFirst(before))
            guard loop.count >= 2, loop[1].cacheReadInputTokens > 0 else { throw ProviderError.invalidResponse }
            passed = true
        } catch { failure = error.localizedDescription }
        let values = usage.values
        let cost = values.reduce(0.0) { total, value in
            let tier = value.inputTokens + value.cacheReadInputTokens + value.cacheCreationInputTokens > 100_000 ? 5.0 : 1.0
            return total + tier * (Double(value.inputTokens) * 0.10 + Double(value.cacheCreationInputTokens) * 0.125 + Double(value.cacheReadInputTokens) * 0.01 + Double(value.outputTokens) * 0.50) / 1_000_000
        }
        let result: [String: Any] = ["passed": passed, "model": model, "estimatedCostUsd": cost, "error": failure,
            "requests": values.map { ["input": $0.inputTokens, "cacheWrite": $0.cacheCreationInputTokens, "cacheRead": $0.cacheReadInputTokens, "output": $0.outputTokens] }]
        do {
            let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: report, options: .atomic)
        } catch { return 2 }
        print("Prompt cache verification \(passed ? "passed" : "failed"); \(values.count) requests; estimated USD \(cost).")
        return passed ? 0 : 1
    }
}

#endif
