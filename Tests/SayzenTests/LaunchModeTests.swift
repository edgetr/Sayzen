import XCTest
@testable import Sayzen

final class LaunchModeTests: XCTestCase {
    func testPromptCacheDiagnosticIsNotAvailableInOrdinaryBuilds() {
        #if !SAYZEN_DIAGNOSTICS
        XCTAssertEqual(LaunchMode.parse(["Sayzen", "--verify-prompt-cache", "/tmp/report.json"]), .app)
        #endif
        XCTAssertEqual(LaunchMode.parse(["Sayzen", "mcp"]), .mcp(NotesAgentAccess.defaultSocket))
    }
}
