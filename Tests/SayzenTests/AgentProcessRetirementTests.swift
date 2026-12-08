import Darwin
import Foundation
import XCTest
@testable import Sayzen

/// Only owned short-lived shell fixtures. No installed agent, profile, authentication, provider, desktop or microphone.
@MainActor
final class AgentProcessRetirementTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-agent-retirement-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    /// A tool the CLI leaves running: it writes `marker` once `gate` appears, and exits by itself within about 2 s.
    private func tool(gate: URL, marker: URL) -> String {
        let loop = "i=0; while [ \"$i\" -lt 200 ]; do if [ -e \(quote(gate.path)) ]; then /usr/bin/touch \(quote(marker.path)); exit 0; fi; i=$((i + 1)); /bin/sleep 0.01; done"
        return "/usr/bin/nohup /bin/sh -c \(quote(loop)) >/dev/null 2>&1 &"
    }

    func testStopUsesImmediateKillAndWaitsForOwnedParentExit() async throws {
        let root = try directory(), marker = root.appendingPathComponent("term-handler-ran")
        let transport = ProcessAgentCLITransport(), ready = expectation(description: "owned shell ready")
        defer { transport.stop() }
        var pid: Int32?
        transport.onMessage = { value in pid = (value["pid"] as? Int).map(Int32.init); ready.fulfill() }
        let script = "trap '/usr/bin/touch \(quote(marker.path)); exit 0' TERM; printf '{\"pid\":%d}\\n' \"$$\"; /bin/sleep 4"
        try transport.start(AgentLaunchSpecification(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], directory: root))
        await fulfillment(of: [ready], timeout: 2)
        let parent = try XCTUnwrap(pid)
        XCTAssertEqual(getpgid(parent), parent, "Fixture must own a separate process group")
        transport.stop(); await transport.waitUntilStopped()
        XCTAssertEqual(kill(parent, 0), -1); XCTAssertEqual(errno, ESRCH)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "Native signal 9 must not run a graceful TERM handler")
    }

    func testStopDoesNotLeaveAnOwnedToolDescendantRunning() async throws {
        let root = try directory(), gate = root.appendingPathComponent("release"), marker = root.appendingPathComponent("unexpected-tool-write")
        let transport = ProcessAgentCLITransport(), ready = expectation(description: "owned descendant is running")
        defer { transport.stop(); try? Data().write(to: gate) }
        transport.onMessage = { value in if value["ready"] as? Bool == true { ready.fulfill() } }
        let script = tool(gate: gate, marker: marker) + "\nprintf '{\"ready\":true}\\n'\nwait"
        try transport.start(AgentLaunchSpecification(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], directory: root))
        await fulfillment(of: [ready], timeout: 2)
        transport.stop()
        try Data().write(to: gate)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "The stopped CLI's tool was still able to write")
    }

    func testNaturalParentExitCleansOwnedDescendantBeforeExitCallback() async throws {
        let root = try directory(), gate = root.appendingPathComponent("release"), marker = root.appendingPathComponent("late-tool-write")
        let transport = ProcessAgentCLITransport(), ready = expectation(description: "owned descendant ready"), exited = expectation(description: "owned parent exited")
        defer { transport.stop(); try? Data().write(to: gate) }
        let script = tool(gate: gate, marker: marker) + "\nprintf '{\"ready\":true}\\n'\nexit 0"
        transport.onMessage = { _ in ready.fulfill() }
        transport.onExit = { _ in exited.fulfill() }
        try transport.start(AgentLaunchSpecification(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], directory: root))
        await fulfillment(of: [ready, exited], timeout: 2)
        try Data().write(to: gate)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "Reaped parent must not leave its owned tools running")
    }
}
