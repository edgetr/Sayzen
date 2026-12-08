import Foundation
import XCTest
@testable import Sayzen

final class AgentJSONLineDecoderTests: XCTestCase {
    func testFragmentedUnicodeCRLFMultipleFramesAndFinalFrame() throws {
        var decoder = AgentJSONLineDecoder()
        let bytes = Data("{\"text\":\"Türkçe🙂\"}\r\n\n{\"id\":2}\n{\"last\":true}".utf8)
        var rows: [[String: Any]] = []
        for byte in bytes { rows += try decoder.append(Data([byte])) }
        rows += try decoder.finish()
        XCTAssertEqual(rows.count, 3); XCTAssertEqual(rows[0]["text"] as? String, "Türkçe🙂")
        XCTAssertEqual(rows[1]["id"] as? Int, 2); XCTAssertEqual(rows[2]["last"] as? Bool, true)
    }
    func testUnterminatedFrameIsBoundedAndMalformedFramesFail() throws {
        var decoder = AgentJSONLineDecoder(limit: 8)
        XCTAssertThrowsError(try decoder.append(Data(repeating: 65, count: 9)))
        var invalid = AgentJSONLineDecoder()
        XCTAssertThrowsError(try invalid.append(Data("not json\n".utf8)))
        var interrupted = AgentJSONLineDecoder()
        _ = try interrupted.append(Data("{\"partial\":".utf8))
        XCTAssertThrowsError(try interrupted.finish())
    }
}

/// These are self-contained shell fixtures, never an agent executable, login,
/// profile, provider, microphone or desktop action.
@MainActor
final class AgentCLITransportTests: XCTestCase {
    private func specification(_ script: String, format: AgentOutputFormat = .jsonLines) -> AgentLaunchSpecification {
        AgentLaunchSpecification(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], directory: FileManager.default.temporaryDirectory, outputFormat: format)
    }
    func testActualPipeDeliversSplitFinalFrameBeforeParentExit() async throws {
        let transport = ProcessAgentCLITransport(), exited = expectation(description: "fixture exits")
        var messages: [[String: Any]] = [], failures: [Error] = []
        transport.onMessage = { messages.append($0) }; transport.onFailure = { failures.append($0); exited.fulfill() }
        transport.onExit = { status in XCTAssertEqual(status, 0); exited.fulfill() }
        try transport.start(specification("printf '{\"type\":\"result\",'; /bin/sleep 0.01; printf '\"result\":\"fixture final\"}\\n'"))
        await fulfillment(of: [exited], timeout: 3)
        XCTAssertTrue(failures.isEmpty); XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?["result"] as? String, "fixture final")
        transport.stop()
    }
    func testParentExitWithDescendantHoldingPipeDoesNotBlockMainActor() async throws {
        let transport = ProcessAgentCLITransport(), exited = expectation(description: "bounded drain")
        let tick = expectation(description: "main actor remains available")
        var rows: [[String: Any]] = []
        let started = ProcessInfo.processInfo.systemUptime
        transport.onMessage = { rows.append($0) }
        transport.onFailure = { error in XCTFail(error.localizedDescription); exited.fulfill() }
        transport.onExit = { _ in exited.fulfill() }
        try transport.start(specification("(/bin/sleep 1.2) & printf '{\"result\":\"parent final\"}\\n'; exit 0"))
        Task { @MainActor in tick.fulfill() }
        await fulfillment(of: [tick], timeout: 0.3)
        await fulfillment(of: [exited], timeout: 1.1)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 1.1)
        XCTAssertEqual(rows.first?["result"] as? String, "parent final")
        transport.stop()
    }
    func testPrettyPrintedStatusDocumentAndSignedOutExitOne() async throws {
        let transport = ProcessAgentCLITransport(), exited = expectation(description: "status document")
        var rows: [[String: Any]] = []
        transport.onMessage = { rows.append($0) }
        transport.onFailure = { error in XCTFail(error.localizedDescription); exited.fulfill() }
        transport.onExit = { code in XCTAssertEqual(code, 1); exited.fulfill() }
        try transport.start(specification("printf '{\\n  \"loggedIn\": false,\\n  \"email\": null\\n}\\n'; exit 1", format: .jsonDocument))
        await fulfillment(of: [exited], timeout: 3)
        XCTAssertEqual(rows.count, 1); XCTAssertEqual(rows[0]["loggedIn"] as? Bool, false)
        transport.stop()
    }
    func testChannelCancellationResumesWithoutWaitingForTimeout() async throws {
        let transport = SilentFixtureTransport(), channel = AgentCLIChannel(transport: transport)
        try channel.start(specification("unused"))
        let task = Task { try await channel.request("initialize", timeout: .seconds(30)) }
        while transport.messages.isEmpty { await Task.yield() }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled request must fail") } catch { XCTAssertTrue(error is CancellationError) }
        channel.close(); XCTAssertTrue(transport.stopped)
    }
}

@MainActor
private final class SilentFixtureTransport: AgentCLITransport {
    var onMessage: (([String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onFailure: ((Error) -> Void)?
    var messages: [[String: Any]] = []
    var stopped = false
    func start(_ specification: AgentLaunchSpecification) throws {}
    func send(_ message: [String: Any]) async throws { messages.append(message) }
    func stop() { stopped = true }
}
