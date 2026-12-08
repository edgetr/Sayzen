import CryptoKit
import Security
import XCTest
@testable import Sayzen

/// Prompt caching against the real Anthropic API. Off unless asked for, since it spends (a few cents):
///
///     SAYZEN_LIVE_ANTHROPIC=1 swift test --filter LivePromptCacheTests
///
/// It uses `ANTHROPIC_API_KEY` when set, otherwise the Anthropic key saved in Sayzen on this Mac. The Keychain is read
/// without any dialog (if macOS would ask, the test is skipped) and nothing is written to it or to the credentials
/// file. The key is never printed.
/// Each request's usage is printed on a "prompt-cache" line; a cache that works shows `write` on the first request
/// of a path and `read` on the next. `SAYZEN_LIVE_MODEL` picks another model (Haiku 5.5 by default, Sayzen's default).
@MainActor final class LivePromptCacheTests: XCTestCase {
    private let model = ProcessInfo.processInfo.environment["SAYZEN_LIVE_MODEL"] ?? "claude-haiku-5-5"

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SAYZEN_LIVE_ANTHROPIC"] == "1",
                          "Live API test: set SAYZEN_LIVE_ANTHROPIC=1 to run it (it spends a few cents).")
    }

    /// Dictation formatting: the email rule's prompt and a Dictionary, two dictations in a row.
    func testDictationReadsTheFormattingPromptFromCacheOnTheSecondDictation() async throws {
        let log = UsageLog(), client = AnthropicClient(onUsage: { log.add($0) })
        let key = try savedKey()
        let vocabulary = Self.vocabulary
        let base = FormattingPrompt.system(style: "formal", category: .email, markdown: false, custom: "")
        let snippet = DictationVocabulary.Inserted(trigger: "my email", content: "ada@example.com")
        for (words, snippets) in [("so um can we move the wall plane review to tuesday at three", [snippet]),
                                  ("thanks ada I'll send the say zen build notes to ⟦1:my email⟧ tonight", [snippet])] {
            let system = DictationVocabulary.cleanupSystemParts(base, vocabulary: vocabulary, snippets: snippets)
            _ = try await client.stream(apiKey: key, model: model, system: system.stable, systemContext: system.context, prompt: words) { _ in }
        }
        let usage = log.all
        report("dictation", usage)
        XCTAssertEqual(usage.count, 2)
        XCTAssertGreaterThan(usage[0].cacheCreationInputTokens + usage[0].cacheReadInputTokens, 0, "the first dictation writes the prefix (or reads an earlier run's)")
        XCTAssertGreaterThan(usage[1].cacheReadInputTokens, 0, "the second dictation reads it")
    }

    /// A hands-free conversation, three turns, with Sayzen's built-in tools. The time and tasks stay the same, as
    /// within one minute; a fourth request with the next minute shows what is still read when they change.
    func testAConversationReadsMoreOfItselfEveryTurn() async throws {
        let log = UsageLog(), client = AnthropicClient(onUsage: { log.add($0) })
        let key = try savedKey(), tools = try await builtinTools() + [AssistantConversation.endTool]
        let system = AssistantConversation.system(for: .voice)
        func context(_ time: String) -> String { "\n\nNow: Monday, 26 October 2026 at \(time).\n\nAgent tasks: none yet." }
        var history: [[String: Any]] = [], firsts: [AnthropicUsage] = []
        for said in ["What's the capital of France? Just the city.", "And the capital of Türkiye?", "Which of those two is further east?"] {
            let before = log.all.count
            let messages = AnthropicPromptCache.contextualMessages(history + [["role": "user", "content": said]], context: context("14:0\(firsts.count)"))
            let reply = try await client.run(apiKey: key, model: model, system: system, messages: messages, tools: tools,
                                             onText: { _ in }, onTool: { _ in }, executeTool: { _, _ in "Error: Not available in this test." }, maxToolCalls: 32)
            firsts.append(log.all[before])
            history = messages + [["role": "assistant", "content": reply]]
        }
        let changed = log.all.count
        _ = try await client.run(apiKey: key, model: model, system: system, messages: AnthropicPromptCache.contextualMessages(history + [["role": "user", "content": "Thanks."]], context: context("14:04")),
                                 tools: tools, onText: { _ in }, onTool: { _ in }, executeTool: { _, _ in "Error: Not available in this test." }, maxToolCalls: 32)
        report("conversation", log.all)
        XCTAssertGreaterThan(firsts[1].cacheReadInputTokens, 0)
        XCTAssertGreaterThan(firsts[2].cacheReadInputTokens, firsts[1].cacheReadInputTokens, "turn three reads more than turn two")
        XCTAssertGreaterThan(firsts[1].cacheReadInputTokens, firsts[0].cacheReadInputTokens, "turn two reads more than turn one")
        XCTAssertGreaterThan(log.all[changed].cacheReadInputTokens, firsts[2].cacheReadInputTokens, "changing the current time keeps the older conversation prefix reusable")
    }

    /// A tool loop: the model reads three parts of a log, one call at a time; each round reads the rounds before.
    func testAToolLoopReadsEveryEarlierRoundFromCache() async throws {
        let log = UsageLog(), client = AnthropicClient(onUsage: { log.add($0) })
        let key = try savedKey()
        let fixture: [String: Any] = ["name": "read_build_log", "description": "Read one part of the fixture build log.",
                                      "input_schema": ["type": "object", "properties": ["part": ["type": "integer"]], "required": ["part"]]]
        let tools = (try await builtinTools() + [fixture]).sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
        let prompt = "Read parts 1, 2 and 3 of the build log with read_build_log: one call per reply, waiting for each result before the next. Then reply with only the word done."
        _ = try await client.run(apiKey: key, model: model, system: AssistantConversation.system(for: .scheduled), systemContext: "\n\nNow: Monday, 26 October 2026 at 14:00.",
                                 messages: [["role": "user", "content": prompt]], tools: tools, onText: { _ in }, onTool: { _ in },
                                 executeTool: { _, arguments in Self.logPart(arguments["part"] as? Int ?? 0) }, maxToolCalls: 12)
        let usage = log.all
        report("tool loop", usage)
        XCTAssertGreaterThanOrEqual(usage.count, 3, "at least two tool rounds")
        for index in 1..<usage.count {
            XCTAssertGreaterThan(usage[index].cacheReadInputTokens, usage[index - 1].cacheReadInputTokens, "round \(index + 1) reads more than round \(index)")
        }
    }

    // MARK: Helpers

    /// The key from the environment, or the one Sayzen saved, read without a dialog and without writing anything.
    private func savedKey() throws -> String {
        if let key = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return key.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: MasterKey.service, kSecAttrAccount: MasterKey.account,
                                      kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne, kSecUseAuthenticationUI: kSecUseAuthenticationUIFail]
        var allowed: DarwinBoolean = true
        SecKeychainGetUserInteractionAllowed(&allowed)
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(allowed.boolValue) }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let master = result as? Data, master.count == MasterKey.length else {
            throw XCTSkip("Sayzen's master key can't be read without a Keychain dialog here (status \(status)). Run this at the Mac and allow access.")
        }
        let store = CredentialStore(file: LocalStore.defaultDirectory.appendingPathComponent(CredentialStore.fileName), master: { SymmetricKey(data: master) })
        guard let data = try store.read(CredentialStore.apiKeyAccount(.anthropic)), let key = String(data: data, encoding: .utf8),
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw XCTSkip("No Anthropic key is saved in Sayzen.") }
        return key
    }

    /// Sayzen's built-in tools as a conversation offers them, from a throwaway folder.
    private func builtinTools() async throws -> [[String: Any]] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-live-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        let runtime = MCPRuntime(directory: directory.appendingPathComponent("MCP"))
        let builtins = BuiltinTools(model: model)
        defer { builtins.shutdown(); try? FileManager.default.removeItem(at: directory) }
        builtins.install(into: runtime)
        runtime.registerBuiltin(server: BuiltinServer.sayzen, name: "agent_task", title: "Agent task", description: AgentToolDefinition.description,
                                inputSchema: AgentToolDefinition.schema) { _ in "" }
        return try await runtime.toolDefinitions().filter { !WebCoordinator.pictureTools.contains($0["name"] as? String ?? "") }
    }

    private func report(_ path: String, _ usage: [AnthropicUsage]) {
        for (index, item) in usage.enumerated() {
            print("prompt-cache \(path) request \(index + 1) [\(model)]: input \(item.inputTokens), write \(item.cacheCreationInputTokens), read \(item.cacheReadInputTokens), output \(item.outputTokens)")
        }
        if model == "claude-haiku-5-5" {
            let estimate = usage.reduce(0.0) { cost, item in
                let tier = item.inputTokens + item.cacheCreationInputTokens + item.cacheReadInputTokens > 100_000 ? 5.0 : 1.0
                return cost + tier * (Double(item.inputTokens) * 0.10 + Double(item.cacheCreationInputTokens) * 0.125 + Double(item.cacheReadInputTokens) * 0.01 + Double(item.outputTokens) * 0.50) / 1_000_000
            }
            print("prompt-cache \(path) estimated API cost USD \(estimate)")
        }
    }

    /// Fictional build output, the same every run.
    nonisolated private static func logPart(_ part: Int) -> String {
        guard (1...3).contains(part) else { return "Error: There are parts 1, 2 and 3." }
        return (1...60).map { "[part \(part)] step \($0): compiled module Fixture\(part)_\($0).swift in \(($0 * 37 + part * 11) % 900) ms, 0 warnings" }.joined(separator: "\n")
    }

    /// A Dictionary of the size a person who uses one has (fictional words).
    private static let vocabulary: [VocabularyEntry] = {
        let words = ["Volplane", "Sayzen", "FitLink", "Edgetr", "Gökay", "Ada Yılmaz", "Kadıköy", "Moda", "WhisperKit", "Sparkle", "Convex", "Vercel",
                     "Tailwind", "i18next", "Funnel Display", "Geist Mono", "ensō", "Ultramarine", "Graphite", "Rose", "Iris", "Clay", "notch island",
                     "Istanbul", "Beşiktaş", "Üsküdar", "TestFlight", "Xcode", "SwiftPM", "Codex", "Claude Code", "T3 Code", "OpenRouter", "Haiku",
                     "Sonnet", "Opus", "Fable", "Liquid Glass", "Icon Composer", "Sofia Sans"]
        return words.map { VocabularyEntry(spoken: $0.lowercased(), written: $0) }
    }()
}

private final class UsageLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AnthropicUsage] = []
    var all: [AnthropicUsage] { lock.withLock { items } }
    func add(_ usage: AnthropicUsage) { lock.withLock { items.append(usage) } }
}
