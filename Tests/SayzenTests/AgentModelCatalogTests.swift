import Foundation
import XCTest
@testable import Sayzen

final class AgentModelCatalogTests: XCTestCase {
    func testLabelsAndAliasesKeepTheIdentityTheTaskRunsWith() {
        for (value, label) in [("gpt-6.1-sol", "GPT-6.1 Sol"), ("claude-opus-4-6-20260101", "Claude Opus 4.6"), ("\t x__1_2 [  fast ]]  \n", "X 1.2 (fast)")] {
            XCTAssertEqual(AgentModelLabel.display(value, agent: "codex"), label, value)
        }
        let claude = AgentModelCatalog(agent: "claude")
        XCTAssertEqual(claude.resolve(configuredModel: " OpUs ", configuredReasoning: nil).model, "claude-opus-5-6", "a configured alias is normalized")
        XCTAssertEqual(claude.resolve(configuredModel: "opus", configuredReasoning: nil, taskModel: " OPUS ").model, " OPUS ", "an explicit task model stays literal")
        let older = claude.resolve(configuredModel: nil, configuredReasoning: nil, taskModel: "claude-fable-5-1")
        XCTAssertEqual(older.model, "claude-fable-5-1", "a task keeps an older model the built-in list has moved past")
        XCTAssertEqual(older.models.map(\.label), ["Claude Opus 5.6", "Claude Sonnet 5.6", "Claude Haiku 5.5", "Claude Fable 5.2", "Claude Fable 5.1"])
        XCTAssertEqual(AgentModelCatalog(agent: "codex").resolve(configuredModel: "OpUs", configuredReasoning: nil).model, "OpUs")
        let codex = AgentModelCatalog(agent: "codex", models: [.init(value: "gpt-6.1-sol", label: "Provider's exact label", reasoningLevels: ["high"])])
        XCTAssertEqual(codex.resolve(configuredModel: "gpt-6.1-sol", configuredReasoning: nil).models.map(\.label), ["Provider's exact label"])
    }

    func testReasoningFollowsTheEffectiveModelsOwnCapabilities() {
        let catalog = AgentModelCatalog(agent: "codex", models: [
            .init(value: "first", label: "First", reasoningLevels: ["high", "low", "high"]),
            .init(value: "second", label: "Second", reasoningLevels: ["medium", "high", "xhigh"])
        ])
        XCTAssertEqual(catalog.resolve(configuredModel: "first", configuredReasoning: "xhigh").reasoningLevels, ["high", "low"])
        XCTAssertNil(catalog.resolve(configuredModel: "first", configuredReasoning: "xhigh").reasoning)
        XCTAssertEqual(catalog.resolve(configuredModel: "second", configuredReasoning: " xHIGH ").reasoning, "xhigh")
        XCTAssertNil(catalog.resolve(configuredModel: "second", configuredReasoning: "medium", taskModel: "first").reasoning, "an inherited effort is checked against the task's model")
        let options = catalog.resolve(configuredModel: "saved", configuredReasoning: "high", taskModel: "different")
        XCTAssertEqual(options.models.map(\.value), ["first", "second", "saved", "different"], "unknown saved and task models stay choices")
        XCTAssertEqual(options.reasoningLevels, catalog.defaultReasoningLevels)
    }
}

@MainActor
private final class RunOptionsTransport: AgentCLITransport {
    var onMessage: (([String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onFailure: ((Error) -> Void)?
    let modelResult: [String: Any]
    var holdModels = false
    var holdAccount = false
    var heldAccountID: Int?
    var heldID: Int?
    var sentMethods: [String] = []
    init(models: [String: Any]) { modelResult = models }
    func start(_ specification: AgentLaunchSpecification) throws {}
    func send(_ message: [String: Any]) async throws {
        guard let id = message["id"] as? Int, let method = message["method"] as? String else { return }
        sentMethods.append(method)
        if method == "account/read", holdAccount { heldAccountID = id; return }
        if method == "model/list", holdModels { heldID = id; return }
        let result: [String: Any] = switch method {
        case "account/read": ["account": ["type": "chatgpt"]]
        case "model/list": modelResult
        case "thread/start", "thread/resume": ["thread": ["id": "fixture-thread"]]
        case "turn/start": ["turn": ["id": "fixture-turn"]]
        default: [:]
        }
        onMessage?(["id": id, "result": result])
    }
    func releaseModels() { if let id = heldID { onMessage?(["id": id, "result": modelResult]); heldID = nil } }
    func releaseAccount() { if let id = heldAccountID { onMessage?(["id": id, "result": ["account": ["type": "chatgpt"]]]); heldAccountID = nil } }
    func stop() {}
}

/// A saved task's model and reasoning: the picker's choices, overrides and what a reply would run with.
@MainActor
final class AgentRunOptionsTests: XCTestCase {
    func testAccountAndModelsAreRequestedBeforeEitherResponseArrives() async throws {
        let directory = try seeded(agent: "codex", config: [:])
        let transport = RunOptionsTransport(models: catalog())
        transport.holdModels = true; transport.holdAccount = true
        let runtime = codexRuntime(directory) { transport }
        defer { runtime.shutdown() }
        let work = Task { try await runtime.invoke("refresh_agents", args: ["agent": "codex"]) }
        for _ in 0..<200 {
            if transport.heldID != nil && transport.heldAccountID != nil { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let overlapped = transport.heldID != nil && transport.heldAccountID != nil
        transport.releaseAccount()
        for _ in 0..<200 {
            if transport.heldID != nil { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        transport.releaseModels()
        let payload = try await work.value
        let rows = try XCTUnwrap(payload as? [[String: Any]])
        XCTAssertTrue(overlapped)
        XCTAssertEqual(rows.first { $0["id"] as? String == "codex" }?["status"] as? String, "ready")
    }

    private func seeded(agent: String, config: [String: Any]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-run-options-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        var settings = AgentRuntime.defaultConfig; settings["connected"] = true; settings.merge(config) { _, new in new }
        try JSONSerialization.data(withJSONObject: [agent: settings]).write(to: directory.appendingPathComponent("config.json"))
        try JSONSerialization.data(withJSONObject: [["id": "saved-task", "agent": agent, "status": "done", "project": directory.path, "model": NSNull(), "reasoning": NSNull(), "updatedAtMs": 1]]).write(to: directory.appendingPathComponent("tasks.json"))
        return directory
    }
    private func object(_ runtime: AgentRuntime, _ command: String, args: [String: Any] = ["taskId": "saved-task"]) async throws -> [String: Any] {
        let value = try await runtime.invoke(command, args: args)
        return try XCTUnwrap(value as? [String: Any])
    }
    private func run(_ runtime: AgentRuntime, model: Any, reasoning: Any) async throws -> [String: Any] {
        try await object(runtime, "set_agent_task_run", args: ["taskId": "saved-task", "model": model, "reasoning": reasoning])
    }
    private func catalog(_ first: String = "first", _ second: String = "second") -> [String: Any] {
        ["data": [["model": first, "supportedReasoningEfforts": [["reasoningEffort": "high"]]],
                  ["model": second, "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"]]]]]
    }
    private func codexRuntime(_ directory: URL, _ fixture: @escaping () -> RunOptionsTransport) -> AgentRuntime {
        AgentRuntime(directory: directory, transportFactory: fixture, executableOverrides: ["codex": URL(fileURLWithPath: "/fixture/codex")])
    }

    func testTaskOverridesPersistAndNullResetFallsBackToTheConfigWithoutAnyCLIProbe() async throws {
        let directory = try seeded(agent: "claude", config: ["model": "saved-custom", "reasoning": "xhigh"])
        let runtime = AgentRuntime(directory: directory, transportFactory: { XCTFail("History must not launch a probe"); return RunOptionsTransport(models: [:]) }, executableOverrides: [:])
        let explicit = try await run(runtime, model: "claude-fable-5-2", reasoning: "max")
        XCTAssertEqual(explicit["model"] as? String, "claude-fable-5-2"); XCTAssertEqual(explicit["reasoning"] as? String, "max")
        let preview = try runtime.prepareTask(arguments: ["op": "reply", "task_id": "saved-task", "task": "Fixture", "model": "request-custom"])
        XCTAssertEqual(preview["model"] as? String, "request-custom", "the request's own arguments come first")
        _ = try await run(runtime, model: NSNull(), reasoning: NSNull())
        let restored = AgentRuntime(directory: directory, executableOverrides: [:])
        let result = try await object(restored, "get_agent_task_run_options")
        XCTAssertEqual(result["model"] as? String, "saved-custom"); XCTAssertEqual(result["reasoning"] as? String, "xhigh")
        runtime.shutdown(); restored.shutdown()
    }

    func testSelectedCodexModelChangesTheReasoningChoicesAndClearsAnUnsupportedOverride() async throws {
        let directory = try seeded(agent: "codex", config: ["model": "first", "reasoning": "high"]), fixture = RunOptionsTransport(models: catalog())
        let runtime = codexRuntime(directory) { fixture }; defer { runtime.shutdown() }
        _ = try await runtime.invoke("refresh_agents", args: ["agent": "codex"])
        let second = try await run(runtime, model: "second", reasoning: "low")
        XCTAssertEqual(second["reasoningLevels"] as? [String], ["low", "high"]); XCTAssertEqual(second["reasoning"] as? String, "low")
        let firstAgain = try await run(runtime, model: "first", reasoning: "low")
        XCTAssertEqual(firstAgain["reasoning"] as? String, "high", "An unsupported override is cleared, so the config value applies")
        for value in ["unoffered", ""] {
            do { _ = try await run(runtime, model: value, reasoning: "high"); XCTFail("Unlisted picker model must fail") }
            catch { XCTAssertEqual((error as? AgentRuntimeError)?.code, "invalid_request") }
        }
    }

    func testLateModelDiscoveryCannotReplaceNewerCatalog() async throws {
        let directory = try seeded(agent: "codex", config: ["model": "first"])
        let old = RunOptionsTransport(models: catalog("old-first", "old-second")), new = RunOptionsTransport(models: catalog())
        old.holdModels = true; var count = 0
        let runtime = codexRuntime(directory) { defer { count += 1 }; return count == 0 ? old : new }; defer { runtime.shutdown() }
        let pending = Task { try await runtime.invoke("refresh_agents", args: ["agent": "codex"]) }
        for _ in 0..<1000 where old.heldID == nil { await Task.yield() }
        _ = try await runtime.invoke("refresh_agents", args: ["agent": "codex"])
        old.releaseModels(); _ = try await pending.value
        let latest = try await object(runtime, "get_agent_task_run_options")
        XCTAssertEqual((latest["models"] as? [[String: String]])?.map { $0["value"] ?? "" }, ["first", "second"])
    }

    func testByteDistinctModelCannotSteerACanonicallyEquivalentRunningIdentity() async throws {
        let model = "mod\u{e9}l", differentModel = "mode\u{301}l"
        let directory = try seeded(agent: "codex", config: ["model": model])
        let fixture = RunOptionsTransport(models: catalog(model, differentModel))
        let runtime = codexRuntime(directory) { fixture }; defer { runtime.shutdown() }
        _ = try await runtime.invoke("refresh_agents", args: ["agent": "codex"])
        let started = try await runtime.runTask(arguments: ["op": "start", "agent": "codex", "task": "Fixture"], sessionID: nil)
        var arguments: [String: Any] = ["op": "reply", "task_id": try XCTUnwrap(started["taskId"] as? String), "task": "Follow up", "model": model]
        var prepared = try runtime.prepareTask(arguments: arguments)
        arguments["model"] = differentModel
        do { _ = try runtime.prepareTask(arguments: arguments); XCTFail("Preview must reject a byte-distinct running model") }
        catch { XCTAssertEqual((error as? AgentRuntimeError)?.code, "task_running") }
        prepared["model"] = differentModel; arguments["_prepared"] = prepared
        do { _ = try await runtime.runTask(arguments: arguments, sessionID: nil); XCTFail("Input guard must reject a byte-distinct running model") }
        catch { XCTAssertEqual((error as? AgentRuntimeError)?.code, "task_running") }
        XCTAssertFalse(fixture.sentMethods.contains("turn/steer"))
    }
}
