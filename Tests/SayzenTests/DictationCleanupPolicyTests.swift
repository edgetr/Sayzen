import XCTest
@testable import Sayzen

/// Which cleanup a dictation gets: a place's rule first, then the preference; "as spoken" never reaches the AI.
final class DictationCleanupPolicyTests: XCTestCase {
    func testARulesPromptWinsUnchangedAndAsSpokenBypassesTheAI() {
        var preferences = Preferences()
        preferences.cleanUpText = false; preferences.formattingPrompt = "Preference instruction"
        let custom = "  Keep names and code exactly.\nDo not translate.  "
        let rule = DictationCleanupPolicy.resolve(preferences: preferences, formatting: (true, custom), style: "formal", required: true)
        XCTAssertTrue(rule.useAI)
        XCTAssertEqual(rule.prompt, custom, "a rule's prompt already carries its style and layout")
        XCTAssertEqual(rule.postprocess("Unchanged CASE."), "Unchanged CASE.")

        preferences.cleanUpText = true
        let raw = DictationCleanupPolicy.resolve(preferences: preferences, formatting: (false, "Inactive raw prompt"), style: "lowercase", required: true)
        XCTAssertFalse(raw.useAI)
        XCTAssertFalse(raw.prompt.contains("Inactive raw prompt"))
        XCTAssertEqual(raw.postprocess("Raw CASE"), "raw case")
    }

    func testABlankRuleFallsBackToThePreferenceAndThenTheDefault() {
        var preferences = Preferences()
        preferences.formattingPrompt = "  Preference cleanup\n"
        let preference = DictationCleanupPolicy.resolve(preferences: preferences, formatting: (true, " \u{3000}\n"), style: "formal", required: true)
        XCTAssertTrue(preference.prompt.hasPrefix("  Preference cleanup\n"))
        preferences.formattingPrompt = "\t "
        let fallback = DictationCleanupPolicy.resolve(preferences: preferences, formatting: (true, " "), style: "formal", required: true)
        XCTAssertTrue(fallback.useAI)
        XCTAssertTrue(fallback.prompt.hasPrefix(Preferences().formattingPrompt))
    }

    func testLowercaseIsAppliedAfterTheProviderAndTheLegacySwitchIsHonoredWhenNotRequired() {
        let required = DictationCleanupPolicy.resolve(preferences: Preferences(), formatting: nil, style: "lowercase", required: true)
        XCTAssertTrue(required.useAI)
        XCTAssertEqual(required.postprocess("CAFÉ, İSTANBUL! Keep punctuation."), TextRules.applyRawStyle("CAFÉ, İSTANBUL! Keep punctuation.", style: "lowercase"))
        var preferences = Preferences(); preferences.cleanUpText = false
        let off = DictationCleanupPolicy.resolve(preferences: preferences, formatting: nil, style: "lowercase", required: false)
        XCTAssertFalse(off.useAI)
        XCTAssertEqual(off.postprocess("Raw Speech."), "raw speech.")
    }

    func testAResolvedPolicyKeepsItsSnapshotWhenPreferencesChangeLater() {
        var preferences = Preferences(); preferences.formattingPrompt = "First operation"
        let policy = DictationCleanupPolicy.resolve(preferences: preferences, formatting: nil, style: "formal", required: true)
        preferences.cleanUpText = false; preferences.formattingPrompt = "Later settings"
        XCTAssertTrue(policy.prompt.hasPrefix("First operation"))
        XCTAssertTrue(policy.useAI)
    }
}
