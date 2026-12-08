import Foundation
import XCTest
@testable import Sayzen

@MainActor
private final class SteerFixtureTransport: AgentCLITransport {
    enum Steer { case accepted, rejected, held }
    var onMessage: (([String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onFailure: ((Error) -> Void)?
    var sent: [[String: Any]] = []
    var launches: [AgentLaunchSpecification] = []
    var steer: Steer = .accepted
    var heldSteerID: Int?
    var rejectResume = false, stopped = false, holdExit = false, waitingForExit = false
    var onStop: (() -> Void)?
    private var exitContinuation: CheckedContinuation<Void, Never>?
    let turnID: String
    init(turnID: String) { self.turnID = turnID }
    func start(_ specification: AgentLaunchSpecification) throws { launches.append(specification) }
    func send(_ value: [String: Any]) async throws {
        sent.append(value)
        guard let id = value["id"] as? Int, let method = value["method"] as? String else { return }
        switch (method, steer) {
        case ("turn/steer", .accepted): deliver(["id": id, "result": ["turnId": turnID]])
        case ("turn/steer", .rejected): reject(id)
        case ("turn/steer", .held): heldSteerID = id
        case ("thread/resume", _) where rejectResume: reject(id)
        case ("thread/start", _), ("thread/resume", _): deliver(["id": id, "result": ["thread": ["id": "same-fixture-thread"]]])
        case ("turn/start", _): deliver(["id": id, "result": ["turn": ["id": turnID]]])
        default: deliver(["id": id, "result": [:]])
        }
    }
    func stop() { stopped = true; onStop?() }
    func waitUntilStopped() async {
        waitingForExit = true
        guard holdExit else { return }
        await withCheckedContinuation { exitContinuation = $0 }
    }
    func releaseExit() { holdExit = false; exitContinuation?.resume(); exitContinuation = nil }
    func complete() { deliver(["method": "turn/completed", "params": ["threadId": "same-fixture-thread", "turn": ["id": turnID, "status": "completed"]]]) }
    func reject(_ id: Int) { deliver(["id": id, "error": ["code": -32600, "message": "private-fixture-refusal"]]) }
    func deliver(_ value: [String: Any]) { onMessage?(value) }
    func params(_ method: String) -> [String: Any]? { sent.last { $0["method"] as? String == method }?["params"] as? [String: Any] }
    var methods: [String] { sent.compactMap { $0["method"] as? String } }
    func count(_ method: String) -> Int { methods.filter { $0 == method }.count }
}

/// A follow-up the running Codex refuses to steer resumes the same task in a new process, once the old one is gone.
@MainActor
final class AgentSteerFallbackTests: XCTestCase {
    private func temporary() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-steer-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
    private func configure(_ runtime: AgentRuntime, patch: [String: Any] = [:]) async throws {
        var patch = patch; patch["connected"] = true
        _ = try await runtime.invoke("update_agent_config", args: ["agent": "codex", "patch": patch])
    }
    private func status(_ runtime: AgentRuntime) async throws -> String? {
        ((try await runtime.invoke("get_agent_tasks") as? [[String: Any]])?.first?["status"] as? String)
    }
    private func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !predicate(), ProcessInfo.processInfo.systemUptime < deadline { await Task.yield() }
        guard predicate() else { XCTFail("Fixture request did not arrive"); throw CancellationError() }
    }
    /// A started task, with `transports` launched in order (the first runs the task).
    private func started(_ transports: [SteerFixtureTransport], sessionID: UUID? = nil, directory: URL? = nil,
                         retirementSleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws -> (AgentRuntime, String) {
        let folder = try directory ?? temporary()
        var count = 0
        let runtime = AgentRuntime(directory: folder, transportFactory: {
            guard count < transports.count else { XCTFail("Unexpected extra agent launch"); return SteerFixtureTransport(turnID: "unexpected") }
            defer { count += 1 }; return transports[count]
        }, executableOverrides: ["codex": URL(fileURLWithPath: "/fixture/codex")], projectRoot: folder.appendingPathComponent("Projects"), retirementSleep: retirementSleep)
        try await configure(runtime, patch: ["model": "fixture-model"])
        let value = try await runtime.runTask(arguments: ["op": "start", "agent": "codex", "title": "Original fixture title", "task": "Original fixture task"], sessionID: sessionID)
        return (runtime, try XCTUnwrap(value["taskId"] as? String))
    }
    private func reply(_ runtime: AgentRuntime, _ id: String, _ text: String, extra: [String: Any] = [:]) -> Task<[String: Any], Error> {
        var arguments: [String: Any] = ["op": "reply", "task_id": id, "task": text]
        arguments.merge(extra) { _, new in new }
        return Task { try await runtime.runTask(arguments: arguments, sessionID: nil) }
    }
    /// A reply that has reached the old process as a steer.
    private func steered(_ runtime: AgentRuntime, _ old: SteerFixtureTransport, _ id: String, _ text: String, extra: [String: Any] = [:]) async throws -> Task<[String: Any], Error> {
        let before = old.count("turn/steer"), task = reply(runtime, id, text, extra: extra)
        try await waitFor { old.count("turn/steer") > before }
        return task
    }
    private func expect(_ code: String, _ task: Task<[String: Any], Error>) async {
        do { _ = try await task.value; XCTFail("Expected \(code)") } catch { XCTAssertEqual((error as? AgentRuntimeError)?.code, code) }
    }

    func testRefusedSteerResumesSameTaskThreadFolderAndApprovedInputExactlyOnce() async throws {
        let old = SteerFixtureTransport(turnID: "old-turn"), resumed = SteerFixtureTransport(turnID: "resumed-turn"), session = UUID()
        let (runtime, id) = try await started([old, resumed], sessionID: session); defer { runtime.shutdown() }
        old.steer = .rejected
        // A synchronous exit while closing must not duplicate the old result or complete the replacement.
        old.onStop = { old.onExit?(9) }
        var completions: [[String: Any]] = []; runtime.completionSink = { completions.append($0) }
        let pending = try await steered(runtime, old, id, "Approved follow-up", extra: ["_selection": "Selected fixture", "attach_image": true, "_image": ["mediaType": "image/png", "data": Data([1, 2, 3])]])
        old.complete()
        let result = try await pending.value
        XCTAssertEqual(result["taskId"] as? String, id)
        XCTAssertTrue(old.stopped)
        XCTAssertEqual(resumed.methods, ["initialize", "initialized", "thread/resume", "turn/start"])
        XCTAssertEqual(resumed.launches.first?.directory, old.launches.first?.directory)
        XCTAssertEqual(resumed.params("thread/resume")?["threadId"] as? String, "same-fixture-thread")
        XCTAssertEqual(resumed.params("turn/start")?["model"] as? String, "fixture-model")
        let sent = try XCTUnwrap(old.params("turn/steer")?["input"] as? [[String: Any]])
        let replayed = try XCTUnwrap(resumed.params("turn/start")?["input"] as? [[String: Any]])
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: sent, options: .sortedKeys), try JSONSerialization.data(withJSONObject: replayed, options: .sortedKeys),
                       "the approved input, picture included, is replayed exactly")
        XCTAssertEqual(completions.count, 1)
        resumed.deliver(["method": "item/agentMessage/delta", "params": ["threadId": "same-fixture-thread", "delta": "Resumed result"]])
        resumed.deliver(["method": "turn/completed", "params": ["threadId": "same-fixture-thread", "turn": ["id": "resumed-turn", "status": "completed"]]])
        XCTAssertEqual(completions.count, 2)
        XCTAssertEqual(completions.last?["sessionId"] as? String, session.uuidString)
        XCTAssertEqual(completions.last?["answer"] as? String, "Resumed result")
    }

    func testAcceptedSteerDoesNotRelaunchOrResume() async throws {
        let original = SteerFixtureTransport(turnID: "original-turn")
        let (runtime, id) = try await started([original]); defer { runtime.shutdown() }
        _ = try await reply(runtime, id, "Accepted follow-up").value
        XCTAssertEqual(original.launches.count, 1); XCTAssertFalse(original.stopped)
        XCTAssertEqual(original.count("thread/resume"), 0)
    }

    func testRefusedResumeFailsOnceWithoutRecursiveRetry() async throws {
        let old = SteerFixtureTransport(turnID: "old"), resumed = SteerFixtureTransport(turnID: "new")
        let (runtime, id) = try await started([old, resumed]); defer { runtime.shutdown() }
        old.steer = .rejected; resumed.rejectResume = true
        let pending = try await steered(runtime, old, id, "Refused follow-up"); old.complete()
        await expect("agent", pending)
        XCTAssertTrue(resumed.stopped); XCTAssertEqual(resumed.count("turn/start"), 0)
        let state = try await status(runtime); XCTAssertEqual(state, "failed")
    }

    func testFailedReplacementPersistencePreservesTheTaskAsItWas() async throws {
        let directory = try temporary(), old = SteerFixtureTransport(turnID: "old"), resumed = SteerFixtureTransport(turnID: "new")
        let (runtime, id) = try await started([old, resumed], directory: directory); defer { runtime.shutdown() }
        old.steer = .rejected; old.holdExit = true
        let pending = try await steered(runtime, old, id, "Unpersisted follow-up"); old.complete()
        try await waitFor { old.waitingForExit }
        let file = directory.appendingPathComponent("tasks.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        old.releaseExit()
        await expect("storage", pending)
        XCTAssertTrue(resumed.launches.isEmpty)
        let state = try await status(runtime); XCTAssertEqual(state, "done", "the follow-up that couldn't be saved never ran")
    }

    func testConcurrentRefusedRepliesReserveOnlyOneReplacement() async throws {
        let old = SteerFixtureTransport(turnID: "old"), resumed = SteerFixtureTransport(turnID: "new")
        let (runtime, id) = try await started([old, resumed]); defer { runtime.shutdown() }
        old.steer = .held
        let first = try await steered(runtime, old, id, "First approved follow-up")
        let second = try await steered(runtime, old, id, "Second approved follow-up")
        for steerID in old.sent.filter({ $0["method"] as? String == "turn/steer" }).compactMap({ $0["id"] as? Int }) { old.reject(steerID) }
        old.complete()
        var successes = 0
        for task in [first, second] { if (try? await task.value) != nil { successes += 1 } }
        XCTAssertEqual(successes, 1)
        XCTAssertEqual(resumed.count("thread/resume"), 1); XCTAssertEqual(resumed.count("turn/start"), 1)
    }

    func testStopDuringPendingSteerDoesNotRestartTheTask() async throws {
        let old = SteerFixtureTransport(turnID: "old")
        let (runtime, id) = try await started([old]); defer { runtime.shutdown() }
        old.steer = .held
        let pending = try await steered(runtime, old, id, "Stopped follow-up")
        _ = try await runtime.invoke("stop_agent_task", args: ["taskId": id])
        do { _ = try await pending.value; XCTFail("A stopped task must not restart") } catch {}
        let state = try await status(runtime); XCTAssertEqual(state, "interrupted")
        XCTAssertEqual(old.launches.count, 1)
    }

    func testConfigurationChangeWhileSteerPendingInvalidatesFallbackConsent() async throws {
        let old = SteerFixtureTransport(turnID: "old")
        let (runtime, id) = try await started([old]); defer { runtime.shutdown() }
        old.steer = .held
        let pending = try await steered(runtime, old, id, "Pinned follow-up")
        try await configure(runtime, patch: ["permission": "full"])
        old.reject(try XCTUnwrap(old.heldSteerID))
        await expect("changed", pending)
        XCTAssertFalse(old.stopped); XCTAssertEqual(old.launches.count, 1)
    }

    func testRefusalKeepsTheOldRunAliveUntilItEndsAndItsProcessDrains() async throws {
        let old = SteerFixtureTransport(turnID: "old"), resumed = SteerFixtureTransport(turnID: "new")
        let (runtime, id) = try await started([old, resumed]); defer { runtime.shutdown() }
        old.steer = .rejected; old.holdExit = true
        let pending = try await steered(runtime, old, id, "Wait for retirement")
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(old.stopped); let state = try await status(runtime); XCTAssertEqual(state, "working")
        old.complete(); try await waitFor { old.waitingForExit }
        XCTAssertTrue(resumed.launches.isEmpty, "nothing new starts before the old process is gone")
        old.releaseExit(); _ = try await pending.value
        XCTAssertEqual(resumed.count("turn/start"), 1)
    }

    func testThirtySecondRetirementDeadlineDoesNotStopTheOldRunOrStartAReplacement() async throws {
        let old = SteerFixtureTransport(turnID: "old"), resumed = SteerFixtureTransport(turnID: "new")
        var requested: [Duration] = []
        let (runtime, id) = try await started([old, resumed], retirementSleep: { requested.append($0) }); defer { runtime.shutdown() }
        old.steer = .rejected
        await expect("task_running", reply(runtime, id, "Wait timeout"))
        XCTAssertEqual(requested, [.seconds(30)])
        XCTAssertFalse(old.stopped); XCTAssertTrue(resumed.launches.isEmpty)
        let state = try await status(runtime); XCTAssertEqual(state, "working")
    }
}
