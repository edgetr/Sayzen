import Foundation
import XCTest
@testable import Sayzen

@MainActor
private final class ProjectFixtureTransport: AgentCLITransport {
    var onMessage: (([String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onFailure: ((Error) -> Void)?
    var specifications: [AgentLaunchSpecification] = []
    var sent: [[String: Any]] = []
    var threadRows: [[String: Any]] = []
    var holdList = false, holdInitialize = false, rejectList = false, stopped = false
    var heldListID: Int?
    func start(_ specification: AgentLaunchSpecification) throws { specifications.append(specification) }
    func send(_ value: [String: Any]) async throws {
        sent.append(value)
        guard let id = value["id"] as? Int, let method = value["method"] as? String else { return }
        switch method {
        case "initialize" where holdInitialize: return
        case "thread/list": heldListID = id; if !holdList { respondList() }
        case "account/read": onMessage?(["id": id, "result": ["account": ["type": "chatgpt", "email": "fixture@example.invalid"]]])
        case "model/list": onMessage?(["id": id, "result": ["data": []]])
        case "thread/start", "thread/resume": onMessage?(["id": id, "result": ["thread": ["id": "fixture-thread"]]])
        case "turn/start": onMessage?(["id": id, "result": ["turn": ["id": "fixture-turn"]]])
        default: onMessage?(["id": id, "result": [:]])
        }
    }
    func respondList() {
        guard let id = heldListID else { return }
        onMessage?(rejectList ? ["id": id, "error": ["code": -1, "message": "private-fixture-catalog-error"]] : ["id": id, "result": ["data": threadRows]])
    }
    func stop() { stopped = true }
    var methods: [String] { sent.compactMap { $0["method"] as? String } }
}

/// The projects a task can name: the person's Claude Code sessions and Codex threads, read without starting a task.
@MainActor
final class AgentProjectRuntimeTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("Home") }
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-project-runtime-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func project(_ name: String) throws -> URL {
        let directory = root.appendingPathComponent("Repositories/\(name)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.resolvingSymlinksInPath()
    }
    private func claudeSession(_ cwd: URL) throws {
        let folder = home.appendingPathComponent(".claude/projects/fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data((#"{"cwd":"\#(cwd.path)"}"# + "\n").utf8).write(to: folder.appendingPathComponent("fixture.jsonl"))
    }
    private func runtime(_ transports: [ProjectFixtureTransport], timeout: Duration = .seconds(8), store: String = "Agents") -> AgentRuntime {
        var created = 0
        return AgentRuntime(directory: root.appendingPathComponent(store), transportFactory: {
            guard created < transports.count else { XCTFail("Unexpected catalog/task process"); return ProjectFixtureTransport() }
            defer { created += 1 }; return transports[created]
        }, executableOverrides: ["codex": URL(fileURLWithPath: "/fixture/codex")], projectRoot: root.appendingPathComponent("Tasks"),
            catalogBaseDirectory: home, catalogPolicy: .init(homeDirectory: home, temporaryRoots: [], excludedRoots: []), catalogQueryTimeout: timeout)
    }
    private func connect(_ runtime: AgentRuntime) async throws {
        _ = try await runtime.invoke("update_agent_config", args: ["agent": "codex", "patch": ["connected": true]])
    }
    private func paths(_ runtime: AgentRuntime) async throws -> [String] {
        let value = try await runtime.invoke("get_agent_projects")
        return try XCTUnwrap(value as? [[String: Any]]).compactMap { $0["path"] as? String }
    }
    private func named(_ name: String) -> [String: Any] { ["op": "start", "agent": "codex", "task": "Read only fixture task", "project": name] }

    func testCatalogMergesClaudeSessionsAndAReadOnlyCodexQuery() async throws {
        let local = try project("Claude Fixture"), remote = try project("Codex Fixture")
        try claudeSession(local)
        let query = ProjectFixtureTransport()
        query.threadRows = [["cwd": remote.path, "updatedAt": 3], ["environments": [["cwd": local.path]], "updatedAt": 4]]
        let runtime = runtime([query]); defer { runtime.shutdown() }
        let found = try await paths(runtime)
        XCTAssertEqual(found, [local.path, remote.path])
        XCTAssertEqual(query.methods, ["initialize", "initialized", "thread/list"], "the query never starts a turn")
        XCTAssertTrue(query.stopped)
    }

    func testNamedProjectAfterRelaunchIsFoundBeforeTheTaskStartsInIt() async throws {
        let folder = try project("Existing Project")
        let setup = runtime([]); try await connect(setup); setup.shutdown()
        let query = ProjectFixtureTransport(), task = ProjectFixtureTransport()
        query.threadRows = [["cwd": folder.path, "createdAt": 3]]
        let runtime = runtime([query, task]); defer { runtime.shutdown() }
        _ = try await runtime.runTask(arguments: named("existing-project"), sessionID: UUID())
        XCTAssertTrue(query.stopped)
        XCTAssertEqual(task.specifications.first?.directory?.path, folder.path)
    }

    func testUnknownProjectListsTheChoicesWithoutStartingATask() async throws {
        let folder = try project("Known Codex Folder")
        let query = ProjectFixtureTransport(); query.threadRows = [["cwd": folder.path, "updatedAt": 4]]
        let runtime = runtime([query]); defer { runtime.shutdown() }
        try await connect(runtime)
        do { _ = try await runtime.runTask(arguments: named("Not a known project"), sessionID: nil); XCTFail("Unknown project must reject") }
        catch {
            XCTAssertEqual((error as? AgentRuntimeError)?.code, "project_not_found")
            XCTAssertTrue(error.localizedDescription.contains(folder.path))
        }
        XCTAssertFalse(query.methods.contains("turn/start"))
    }

    func testTimedOutOrRejectedQueryKeepsTheClaudeProjectsAndClosesTheProbe() async throws {
        let folder = try project("Local Survives")
        try claudeSession(folder)
        for reject in [false, true] {
            let query = ProjectFixtureTransport(); query.holdInitialize = !reject; query.rejectList = reject
            let runtime = runtime([query], timeout: .milliseconds(25), store: "Agents-\(reject)")
            let found = try await paths(runtime)
            XCTAssertEqual(found.first, folder.path); XCTAssertTrue(query.stopped)
            runtime.shutdown()
        }
    }

    func testConfigChangeAndShutdownInvalidateAPendingCatalogAndNeverLaunchATask() async throws {
        let folder = try project("Held")
        for shutdown in [false, true] {
            let query = ProjectFixtureTransport(); query.holdList = true; query.threadRows = [["cwd": folder.path]]
            let runtime = runtime([query], store: "Agents-\(shutdown)"); try await connect(runtime)
            let work = Task { try await runtime.refreshProjectCatalogIfNeeded(arguments: named("Held")) }
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while query.heldListID == nil, ProcessInfo.processInfo.systemUptime < deadline { await Task.yield() }
            if shutdown { runtime.shutdown() }
            else { _ = try await runtime.invoke("update_agent_config", args: ["agent": "codex", "patch": ["permission": "full"]]) }
            do { try await work.value; XCTFail("An old query must not authorize a task") }
            catch { XCTAssertTrue(error is CancellationError || (error as? AgentRuntimeError)?.code == "changed") }
            XCTAssertTrue(query.stopped); query.respondList()
            XCTAssertFalse(query.methods.contains("turn/start")); runtime.shutdown()
        }
    }
}
