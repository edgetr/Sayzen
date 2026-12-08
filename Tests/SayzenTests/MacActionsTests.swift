import Foundation
import XCTest
@testable import Sayzen

/// Sayzen's own command, script and Shortcuts tools run local programs only; nothing here reaches the network.
final class MacActionsTests: XCTestCase {
    private func decode(_ text: String) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) }

    func testCommandReportsOutputErrorsAndExitCodeInTheNamedFolderOnly() async throws {
        let result = try decode(try await MacActions.shell(["command": "printf 'hello'; printf 'oops' >&2; exit 3"]))
        XCTAssertEqual(result["output"] as? String, "hello")
        XCTAssertEqual(result["errors"] as? String, "oops")
        XCTAssertEqual(result["exit_code"] as? Int, 3)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-command-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let inFolder = try decode(try await MacActions.shell(["command": "pwd -P", "folder": folder.path]))
        XCTAssertEqual((inFolder["output"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), ProjectNameScanner.realPath(folder.path))
        do { _ = try await MacActions.shell(["command": "true", "folder": "/no/such/folder"]); XCTFail("A missing folder must be refused") } catch {}
        do { _ = try await MacActions.shell(["command": "  "]); XCTFail("An empty command must be refused") } catch {}
    }

    func testTimeoutAndCancellationStopTheWholeGroupAndABackgroundChildDoesNotHoldTheTool() async throws {
        var started = Date()
        let timedOut = try await LocalProcess.run("/bin/sh", ["-c", "sleep 30 & sleep 30"], timeout: 0.5)
        XCTAssertTrue(timedOut.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "the command and what it started are stopped")
        started = Date()
        let detached = try await LocalProcess.run("/bin/sh", ["-c", "sleep 30 & echo started"], timeout: 20)
        XCTAssertEqual(detached.output.trimmingCharacters(in: .whitespacesAndNewlines), "started")
        XCTAssertFalse(detached.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        let task = Task { try await LocalProcess.run("/bin/sleep", ["30"], timeout: 60) }
        try await Task.sleep(for: .milliseconds(200))
        started = Date()
        task.cancel()
        _ = try? await task.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    /// A program that exits without reading its input must not take Sayzen with it: writing into a pipe nobody
    /// reads raises SIGPIPE unless the pipe says otherwise.
    func testInputAProgramNeverReadsIsDroppedQuietly() async throws {
        let result = try await LocalProcess.run("/usr/bin/true", [], input: String(repeating: "x", count: 1_000_000), timeout: 20)
        XCTAssertEqual(result.status, 0)
        try await Task.sleep(for: .milliseconds(300))
    }

    /// A program started outside the command's group outlives it and keeps its output open; the tool answers with
    /// what was printed and doesn't wait for that program.
    func testAProgramThatLeftTheGroupDoesNotHoldTheTool() async throws {
        let started = Date()
        let result = try await LocalProcess.run("/bin/sh", ["-c", "/usr/bin/perl -MPOSIX -e 'setsid(); sleep 6' & echo started"], timeout: 20)
        XCTAssertEqual(result.output.trimmingCharacters(in: .whitespacesAndNewlines), "started")
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }

    func testScriptsRunThroughStandardInput() async throws {
        let result = try decode(try await MacActions.script(["script": "return 6 * 7"]))
        XCTAssertEqual((result["output"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), "42")
        let javascript = try decode(try await MacActions.script(["script": "[1, 2, 3].length", "language": "javascript"]))
        XCTAssertEqual((javascript["output"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), "3")
        let broken = try decode(try await MacActions.script(["script": "this is not applescript ((("]))
        XCTAssertNotEqual(broken["exit_code"] as? Int, 0)
    }
}
