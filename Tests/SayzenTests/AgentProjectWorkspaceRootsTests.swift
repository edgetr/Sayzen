import Foundation
import XCTest
@testable import Sayzen

/// Where a task without a project gets its folder: Codex's own `[desktop] projectlessWorkspaceRoot`, or Sayzen's default.
final class AgentProjectWorkspaceRootsTests: XCTestCase {
    func testOnlyTheDesktopTableKeyIsReadAndOnlyAnAbsolutePathCounts() {
        let parse = AgentProjectWorkspaceRoots.configuredCodexRoot
        XCTAssertEqual(parse("[desktop]\nprojectlessWorkspaceRoot = \" /fixture/One \" # comment"), "/fixture/One")
        XCTAssertEqual(parse("[desktop]\nprojectlessWorkspaceRoot = '/first'\nprojectlessWorkspaceRoot = '/second'"), "/first")
        for config in ["projectlessWorkspaceRoot = '/fixture/Wrong'", "[desktop.child]\nprojectlessWorkspaceRoot = '/fixture/Wrong'",
                       "[desktop]\nprojectlessWorkspaceRoot = '~/relative'\nprojectlessWorkspaceRoot = '/later'"] {
            XCTAssertNil(parse(config), config)
        }
    }

    func testTheConfigComesFromAnAbsoluteCodexHomeAndClaudeNeverReadsIt() {
        let home = URL(fileURLWithPath: "/owned/Home"), fallback = home.appendingPathComponent("Documents/Codex")
        let relative = AgentProjectWorkspaceRoots(environment: ["CODEX_HOME": "relative"], readConfiguration: { url in
            XCTAssertEqual(url.path, "/owned/Home/.codex/config.toml"); return "[desktop]\nprojectlessWorkspaceRoot='/custom'"
        })
        XCTAssertEqual(relative.root(agent: "codex", homeDirectory: home, defaultRoot: fallback).path, "/custom")
        let alternate = AgentProjectWorkspaceRoots(environment: ["CODEX_HOME": "/owned/Alternate"], readConfiguration: { url in
            XCTAssertEqual(url.path, "/owned/Alternate/config.toml"); return "[desktop]\nprojectlessWorkspaceRoot='/alternate'"
        })
        XCTAssertEqual(alternate.root(agent: "codex", homeDirectory: nil, defaultRoot: fallback).path, "/alternate")
        let claude = AgentProjectWorkspaceRoots(readConfiguration: { _ in XCTFail("Claude must not read Codex configuration"); return nil })
        XCTAssertEqual(claude.root(agent: "claude", homeDirectory: home, defaultRoot: fallback), fallback)
        let unreadable = AgentProjectWorkspaceRoots(readConfiguration: { _ in throw CocoaError(.fileReadNoPermission) })
        XCTAssertEqual(unreadable.root(agent: "codex", homeDirectory: home, defaultRoot: fallback), fallback)
    }
}

@MainActor
private final class WorkspaceFixtureTransport: AgentCLITransport {
    var onMessage: (([String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onFailure: ((Error) -> Void)?
    var specifications: [AgentLaunchSpecification] = []
    func start(_ specification: AgentLaunchSpecification) throws { specifications.append(specification) }
    func send(_ value: [String: Any]) async throws {
        guard let id = value["id"] as? Int, let method = value["method"] as? String else { return }
        let result: [String: Any] = switch method {
        case "thread/list": ["data": []]
        case "thread/start", "thread/resume": ["thread": ["id": "workspace-thread"]]
        case "turn/start": ["turn": ["id": "workspace-turn"]]
        default: [:]
        }
        onMessage?(["id": id, "result": result])
    }
    func stop() {}
}

@MainActor
final class AgentProjectWorkspaceRuntimeTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-workspace-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func runtime(_ root: URL, _ transport: WorkspaceFixtureTransport, configuration: @escaping () -> String) -> AgentRuntime {
        AgentRuntime(directory: root.appendingPathComponent("Store"), transportFactory: { transport },
                     executableOverrides: ["codex": URL(fileURLWithPath: "/fixture/codex")],
                     projectWorkspaceRoots: .init(readConfiguration: { _ in configuration() }))
    }
    private let start: [String: Any] = ["op": "start", "agent": "codex", "task": "Inert workspace fixture"]

    func testTasksGoInTheConfiguredRootAndTheirFoldersAreNotOfferedAsProjects() async throws {
        let root = try fixture(), custom = root.appendingPathComponent("Custom Codex"), defaults = root.appendingPathComponent("Home/Documents")
        let ordinary = defaults.appendingPathComponent("Codex/Visible Ordinary Project")
        let customChild = custom.appendingPathComponent("Hidden Task"), claudeChild = defaults.appendingPathComponent("Claude/Hidden Task")
        for path in [ordinary, customChild, claudeChild] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        let home = root.appendingPathComponent("Home"), task = WorkspaceFixtureTransport(), query = WorkspaceFixtureTransport()
        var transports = [task, query]
        let runtime = AgentRuntime(directory: root.appendingPathComponent("Store"), transportFactory: { transports.removeFirst() },
            executableOverrides: ["codex": URL(fileURLWithPath: "/fixture/codex")], projectRoot: defaults,
            catalogBaseDirectory: home, catalogPolicy: .init(homeDirectory: home, temporaryRoots: [], excludedRoots: []),
            catalogCandidateLoader: { _, _ in [customChild, ordinary, claudeChild].map { .init(path: $0.path, lastUsedMs: 1) } },
            projectWorkspaceRoots: .init(readConfiguration: { _ in "[desktop]\nprojectlessWorkspaceRoot='\(custom.path)'" }))
        defer { runtime.shutdown() }
        _ = try await runtime.invoke("update_agent_config", args: ["agent": "codex", "patch": ["connected": true]])
        let handoff = try await runtime.runTask(arguments: start, sessionID: nil)
        let expected = custom.appendingPathComponent(try XCTUnwrap(handoff["taskId"] as? String))
        XCTAssertEqual(task.specifications.first?.directory?.path, expected.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: expected.path))
        let values = try await runtime.invoke("get_agent_projects") as? [[String: Any]]
        XCTAssertEqual(values?.compactMap { $0["path"] as? String }, [ordinary.path])
    }

    func testAChangedConfigurationCannotRetargetAnApprovedTask() async throws {
        let root = try fixture(), first = root.appendingPathComponent("Approved"), second = root.appendingPathComponent("Changed")
        var configuration = "[desktop]\nprojectlessWorkspaceRoot='\(first.path)'"
        let transport = WorkspaceFixtureTransport(), runtime = runtime(root, transport) { configuration }
        defer { runtime.shutdown() }
        _ = try await runtime.invoke("update_agent_config", args: ["agent": "codex", "patch": ["connected": true]])
        var arguments = start
        arguments["_prepared"] = try runtime.prepareTask(arguments: arguments)
        configuration = "[desktop]\nprojectlessWorkspaceRoot='\(second.path)'"
        do { _ = try await runtime.runTask(arguments: arguments, sessionID: nil); XCTFail("A changed workspace must not launch") }
        catch { XCTAssertEqual((error as? AgentRuntimeError)?.code, "changed") }
        XCTAssertTrue(transport.specifications.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path)); XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }
}
