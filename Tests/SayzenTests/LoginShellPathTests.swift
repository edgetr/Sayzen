import Foundation
import XCTest
@testable import Sayzen

/// Finding Claude Code, Codex and MCP tools the way the person's terminal does.
final class LoginShellPathTests: XCTestCase {
    func testTheLoginShellComesFirstThenTheRestOnceEach() {
        let path = LoginShellPath.combined(login: "/Users/a/.hermes/node/bin:/opt/homebrew/bin:relative", launchctl: "/usr/bin:/bin", inherited: "/usr/bin:/custom/")
        XCTAssertEqual(path.split(separator: ":").map(String.init),
                       ["/Users/a/.hermes/node/bin", "/opt/homebrew/bin", "/usr/bin", "/bin", "/custom", "/usr/local/bin", "/usr/sbin", "/sbin"])
        XCTAssertEqual(LoginShellPath.combined(login: nil, launchctl: nil, inherited: nil), LoginShellPath.fallbacks.joined(separator: ":"))
    }

    func testOnlyTheTextBetweenTheMarkersCounts() {
        let output = "Last login: today\nwelcome banner\n__SAYZEN_PATH__/a/bin:/b/bin__SAYZEN_PATH__\n"
        XCTAssertEqual(LoginShellPath.extract(output), "/a/bin:/b/bin")
        XCTAssertNil(LoginShellPath.extract("no markers here"))
        XCTAssertNil(LoginShellPath.extract("__SAYZEN_PATH____SAYZEN_PATH__"))
        XCTAssertTrue(LoginShellPath.captureCommand(for: "/opt/homebrew/bin/fish").contains("string join : $PATH"))
        XCTAssertTrue(LoginShellPath.captureCommand(for: "/bin/zsh").contains("\"$PATH\""))
    }

    func testTheFirstExecutableAlongThePathWins() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-path-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let newer = root.appendingPathComponent("newer"), older = root.appendingPathComponent("older"), empty = root.appendingPathComponent("empty")
        for folder in [newer, older, empty] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for folder in [newer, older] {
            let file = folder.appendingPathComponent("claude")
            try Data("#!/bin/sh\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        // A folder named like the tool is not the tool.
        try FileManager.default.createDirectory(at: empty.appendingPathComponent("claude"), withIntermediateDirectories: true)
        XCTAssertEqual(LoginShellPath.resolve("claude", in: [empty, newer, older].map(\.path).joined(separator: ":"))?.path, newer.appendingPathComponent("claude").path)
        XCTAssertNil(LoginShellPath.resolve("codex", in: newer.path))
    }

    /// An rc file can leave something running that keeps the shell's output open; reading the PATH must not wait
    /// for it, and a shell that never finishes is stopped at the limit.
    func testReadingStopsAtTheShellsEndAndAtTheLimit() {
        var started = Date()
        XCTAssertEqual(LoginShellPath.run("/bin/sh", ["-c", "sleep 6 & printf hello"]), "hello")
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        started = Date()
        XCTAssertEqual(LoginShellPath.run("/bin/sh", ["-c", "printf early; trap '' TERM; sleep 6 & wait"], timeout: 0.5), "early")
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testTheClaudeAppsOwnCopiesAreTriedNewestFirst() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent("Library/Application Support/Claude/claude-code")
        for version in ["2.1.99", "2.1.308", "2.1.304"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("\(version)/build/claude.app/Contents/MacOS"), withIntermediateDirectories: true)
        }
        XCTAssertEqual(AgentRuntime.claudeAppCopies(home: home).map { $0.pathComponents[$0.pathComponents.count - 6] }, ["2.1.308", "2.1.304", "2.1.99"])
    }
}
