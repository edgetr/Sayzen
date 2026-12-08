import XCTest
@testable import Sayzen

/// Misheard agent names in Commands, with transcripts the way Whisper writes them.
final class AgentNameCorrectionTests: XCTestCase {
    func testMishearingsBecomeTheAgentsName() {
        for (heard, expected) in [
            ("Ask codecs to fix the failing tests in the login screen.", "Ask Codex to fix the failing tests in the login screen."),
            ("Tell code x to clean up the build script.", "Tell Codex to clean up the build script."),
            ("Hey jodex, what changed today?", "Hey Codex, what changed today?"),
            ("Ask cloud code to refactor the settings page.", "Ask Claude Code to refactor the settings page."),
            ("Ask cloud to summarize this page.", "Ask Claude to summarize this page."),
            ("Send this to cloud code, please.", "Send this to Claude Code, please."),
            ("Ask codec's to look at it.", "Ask Codex to look at it."),
        ] {
            XCTAssertEqual(AgentNameCorrection.correct(heard), expected, heard)
        }
        XCTAssertEqual(AgentNameCorrection.correct(SpokenEnter.stripping("Ask codecs to fix the tests enter")), "Ask Codex to fix the tests")
    }

    func testRealNamesAndOrdinaryWordsAreLeftAlone() {
        for heard in ["", "Ask Claude Code and Codex to compare their plans.", "Kodeks'e söyle, testleri düzeltsin.",
                      "Which video codecs does Safari support?", "Upload the backup to the cloud.", "Have codecs installed before you build.",
                      "The code x variable is never used.", "The cloud's storage is full.", "Open Google Cloud Code settings."] {
            XCTAssertEqual(AgentNameCorrection.correct(heard), heard, heard)
        }
        // A Codex mishearing never becomes Claude, and a Claude mishearing never becomes Codex.
        XCTAssertFalse(AgentNameCorrection.correct("Ask codecs to fix the tests.").contains("Claude"))
        XCTAssertFalse(AgentNameCorrection.correct("Ask cloud code to fix the tests.").contains("Codex"))
    }
}
