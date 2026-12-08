import Foundation
import XCTest
@testable import Sayzen

/// Settings › AI › Reasoning: each provider's level reaches its requests, and only levels it takes are saved.
final class ReasoningSettingsTests: XCTestCase {
    override func tearDown() { ReasoningEffort.adopt(Preferences()) }

    func testCurrentFamiliesTakeTheChosenLevelAndOlderModelsTakeNone() {
        ReasoningEffort.adopt(Preferences())
        for id in ["claude-haiku-5-5", "claude-fable-5-1", "claude-sonnet-6"] { XCTAssertEqual(ReasoningEffort.anthropic(id), "medium", id) }
        for id in ["claude-haiku-4-5", "claude-3-7-sonnet", "anthropic/claude-haiku-5-5"] { XCTAssertNil(ReasoningEffort.anthropic(id), id) }
        for id in ["gpt-6.1-sol", "gpt-7-astra-2027-01-02"] { XCTAssertEqual(ReasoningEffort.openAI(id), "medium", id) }
        for id in ["gpt-4o", "o4-mini", "manual/model"] { XCTAssertNil(ReasoningEffort.openAI(id), id) }
        var preferences = Preferences()
        preferences.anthropicReasoning = "max"; preferences.openAIReasoning = "high"
        ReasoningEffort.adopt(preferences)
        XCTAssertEqual(ReasoningEffort.anthropic("claude-haiku-5-5"), "max")
        XCTAssertEqual(ReasoningEffort.openAI("gpt-5-luna"), "high")
        preferences.anthropicReasoning = "turbo"
        ReasoningEffort.adopt(preferences)
        XCTAssertEqual(ReasoningEffort.anthropic("claude-opus-5-5"), "medium", "an unknown saved level falls back to medium")
    }

    func testARefusedLevelIsDroppedOnlyForThatLevel() {
        var preferences = Preferences()
        preferences.openAIReasoning = "high"
        ReasoningEffort.adopt(preferences)
        ReasoningEffort.refuse("gpt-5-sol", level: "high")
        XCTAssertNil(ReasoningEffort.openAI("gpt-5-sol"))
        preferences.openAIReasoning = "low"
        ReasoningEffort.adopt(preferences)
        XCTAssertEqual(ReasoningEffort.openAI("gpt-5-sol"), "low", "choosing another level asks again")
    }

    @MainActor func testTheSettingIsSavedValidatedAndReloaded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-reasoning-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false),
                                 migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent.sqlite")))
        let response = try await backend.invoke("sayzen_save_provider_settings", ["settings": ["anthropic_reasoning": "xhigh", "openai_reasoning": "low"]])
        XCTAssertEqual((response as? [String: Any])?["anthropic_reasoning"] as? String, "xhigh")
        XCTAssertEqual(ReasoningEffort.anthropic("claude-sonnet-5-5"), "xhigh", "the next request uses it")
        for bad: [String: Any] in [["anthropic_reasoning": "turbo"], ["openai_reasoning": "max"], ["anthropic_reasoning": 3]] {
            do { _ = try await backend.invoke("sayzen_save_provider_settings", ["settings": bad]); XCTFail("\(bad) must be refused") }
            catch let error as LocalCommandError { XCTAssertEqual(error.code, "invalid_reasoning") }
        }
        let reloaded = AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false),
                                  migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent.sqlite")))
        let later = try await reloaded.invoke("sayzen_get_provider_settings", [:])
        let after = try XCTUnwrap(later as? [String: Any])
        XCTAssertEqual(after["anthropic_reasoning"] as? String, "xhigh")
        XCTAssertEqual(after["openai_reasoning"] as? String, "low")
    }
}
