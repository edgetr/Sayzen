import XCTest
@testable import Sayzen

@MainActor final class VoiceActionTests: XCTestCase {
    func testModelCannotSupplyTextOrATarget() {
        XCTAssertEqual(VoiceAction(arguments: ["action":"paste_last"]), .pasteLast)
        XCTAssertEqual(VoiceAction(arguments: ["action":"annotate"]), .annotate)
        XCTAssertNil(VoiceAction(arguments: ["action":"paste_last", "text":"some other text"]))
        XCTAssertNil(VoiceAction(arguments: ["action":"annotate", "display":2]))
        XCTAssertNil(VoiceAction(arguments: ["action":"send"]))
    }

    func testOnlyAttendedSpeechCanRequestTheActionAndBulkApprovalDoesNotApply() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        for catalog in [MCPRuntime.Catalog.coordinator, .all] {
            let definitions = try await fixture.mcp.toolDefinitions(catalog)
            XCTAssertFalse(definitions.contains { $0["name"] as? String == VoiceAction.name })
        }
        let operation = UUID()
        do {
            _ = try await fixture.mcp.callTool(name: VoiceAction.name, arguments: ["action":"annotate"], operationID: operation)
            XCTFail("An ordinary tool call reached a voice action")
        } catch MCPRuntimeError.unavailable {}
        fixture.mcp.unattendedOperations.insert(operation)
        do {
            try await fixture.mcp.authorizeVoiceAction(operation, title: "Record", detail: "Display")
            XCTFail("An unattended action asked to record")
        } catch MCPRuntimeError.unattended {}
        XCTAssertTrue(fixture.cards.isEmpty)
        try await fixture.mcp.authorizeVoiceAction(UUID(), title: "Paste last dictation", detail: "Editor")
        let card = try XCTUnwrap(fixture.cards.first)
        XCTAssertEqual(fixture.closed, [try XCTUnwrap(card["requestId"] as? String)])
        XCTAssertEqual(card["allowsAlwaysAllow"] as? Bool, false)
        XCTAssertEqual(card["arguments"] as? [String:String], ["destination":"Editor"])
    }

    func testDecliningAnActionEndsTheProviderLoopWithoutBlockingNameClarification() {
        let declined = MCPRuntimeError.denied.localizedDescription
        for name in MacControl.tools.union([VoiceAction.name]) {
            XCTAssertEqual(ComputerTool.refusal(name, "Error: " + declined), declined)
        }
        XCTAssertNil(ComputerTool.refusal(MacControl.utilities, "Error: Several apps match."))
    }

    func testAnActionThatCannotRunSaysWhyInPlainWords() {
        for (refusal, words) in [(VoiceAction.Refusal.busy, "Something else is waiting in the island. Answer or close it, then ask again."),
                                 (.changed, "Something changed before Sayzen could do that. Ask again.")] {
            // As AppModel and the conversation hand a thrown error back, and as the turn then answers with it.
            XCTAssertEqual(ComputerTool.refusal(VoiceAction.name, "Error: " + refusal.localizedDescription), words)
        }
    }

    func testWindowContentCannotStartRecordingOrPaste() async {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let turn = fixture.turn()
        _ = await turn.route(ComputerTool.name, ["action":"observe"])
        let result = await turn.route(VoiceAction.name, ["action":"annotate"])
        XCTAssertEqual(result, "Error: " + ComputerError.mixed.localizedDescription)
    }
}
