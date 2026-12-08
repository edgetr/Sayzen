import Foundation
import XCTest
@testable import Sayzen

/// A stand-in for the `t3` command: answers each call from a script, records what was asked. The real `t3` never runs.
@MainActor
private final class FakeT3 {
    struct Call { var arguments: [String]; var input: String? }
    var calls: [Call] = []
    var projectKnown = false
    var shows: [String] = []
    /// What a longer read (more messages) shows, when set.
    var longShow: String?
    var appRunning = true

    var runner: T3Code.Runner {
        { _, arguments, input in self.answer(arguments, input: input) }
    }

    private func answer(_ arguments: [String], input: String?) -> LocalProcess.Result {
        calls.append(Call(arguments: arguments, input: input))
        guard appRunning else { return .init(status: 1, output: "", errors: "No running T3 Code server uses /fixture/.t3. Start T3 Code, then retry.\n", timedOut: false) }
        switch (arguments.first, arguments.dropFirst().first) {
        case ("thread", "start"):
            guard projectKnown else { return .init(status: 1, output: "", errors: "No T3 Code project matches '/x'. Pass a project id or a path inside a project.\n", timedOut: false) }
            return .init(status: 0, output: #"{"threadId":"thread-1","projectId":"project-1","runId":"run:thread-1:1"}"#, errors: "", timedOut: false)
        case ("project", "add"):
            projectKnown = true
            return .init(status: 0, output: "Added project project-1 (Fixture) at /x.\n", errors: "", timedOut: false)
        case ("thread", "send"):
            return .init(status: 0, output: #"{"threadId":"thread-1","messageId":"m2","runId":"run:thread-1:2","status":"queued","delivery":"queued"}"#, errors: "", timedOut: false)
        case ("thread", "show"):
            if let longShow, let count = arguments.firstIndex(of: "--messages").map({ Int(arguments[$0 + 1]) ?? 0 }), count > 12 {
                return .init(status: 0, output: longShow, errors: "", timedOut: false)
            }
            let output = shows.count > 1 ? shows.removeFirst() : shows.first ?? T3CodeAgentTests.show(status: "running", latest: "run:thread-1:1", active: "run:thread-1:1")
            return .init(status: 0, output: output, errors: "", timedOut: false)
        default:
            return .init(status: 0, output: "", errors: "", timedOut: false)
        }
    }
}

@MainActor
final class T3CodeAgentTests: XCTestCase {
    static func show(status: String, latest: String?, active: String?, pending: Int = 0, messages: [[String: Any]] = [], pullRequests: [[String: Any]] = [],
                     branch: String? = nil) -> String {
        let thread: [String: Any] = ["threadId": "thread-1", "projectId": "project-1", "status": status, "latestRunId": latest as Any? ?? NSNull(),
                                     "activeRunId": active as Any? ?? NSNull(), "pendingRequestCount": pending, "pullRequests": pullRequests,
                                     "branch": branch as Any? ?? NSNull(), "worktreePath": NSNull()]
        let data = try! JSONSerialization.data(withJSONObject: ["thread": thread, "messages": messages])
        return String(decoding: data, as: UTF8.self)
    }

    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-t3-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func waitUntil(_ condition: @autoclosure () -> Bool, timeout: Double = 5) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    // MARK: Reading threads

    func testThreadParsingReadsStatusRunsRequestsPullRequestAndMessages() throws {
        let thread = try T3Code.Thread.parse(Self.show(status: "running", latest: "run:1", active: "run:1", pending: 2,
            messages: [["role": "user", "runId": "run:1", "text": "Do it"], ["role": "assistant", "runId": "run:1", "text": "Working on it"]],
            pullRequests: [["url": "https://github.com/o/r/pull/1", "state": "merged"], ["url": "https://github.com/o/r/pull/2", "state": "open"],
                           ["url": "http://insecure.example/pull/3", "state": "open"]], branch: "sayzen/fix"))
        XCTAssertEqual(thread.status, "running"); XCTAssertEqual(thread.latestRun, "run:1"); XCTAssertEqual(thread.activeRun, "run:1")
        XCTAssertEqual(thread.pendingRequests, 2); XCTAssertEqual(thread.branch, "sayzen/fix")
        XCTAssertEqual(thread.pullRequest, "https://github.com/o/r/pull/2", "The open pull request, and never a non-HTTPS link")
        XCTAssertEqual(thread.answer(run: "run:1"), "Working on it")
        XCTAssertNil(thread.answer(run: "run:other"), "An answer from another run is never this task's")
        XCTAssertThrowsError(try T3Code.Thread.parse("No T3 Code project matches"))
    }

    func testProgressMapsEachStatus() throws {
        func phase(_ status: String, latest: String? = "r1", active: String? = nil, pending: Int = 0, run: String? = "r1", seen: Bool = true) throws -> T3Code.Phase {
            try T3Code.Thread.parse(Self.show(status: status, latest: latest, active: active, pending: pending)).progress(run: run, seen: seen).phase
        }
        XCTAssertEqual(try phase("running", active: "r1"), .working(waiting: false))
        XCTAssertEqual(try phase("running", active: "r1", pending: 1), .working(waiting: true), "A request waiting in T3 Code")
        XCTAssertEqual(try phase("waiting", active: "r1"), .working(waiting: true))
        XCTAssertEqual(try phase("preparing"), .working(waiting: false))
        XCTAssertEqual(try phase("someday-new-status"), .working(waiting: false), "An unknown status is still running")
        XCTAssertEqual(try phase("completed"), .finished(error: nil))
        XCTAssertEqual(try phase("failed"), .finished(error: "agent"))
        XCTAssertEqual(try phase("interrupted"), .finished(error: "interrupted"))
        XCTAssertEqual(try phase("cancelled"), .finished(error: "interrupted"))
        XCTAssertEqual(try phase("rolled_back"), .finished(error: "interrupted"))
        XCTAssertEqual(try phase("idle", latest: nil, run: nil, seen: false), .idle)
        // The follow-up's run hasn't shown up yet: the old run completing is not the task ending.
        XCTAssertEqual(try phase("completed", latest: "r1", run: "r2", seen: false), .idle)
        XCTAssertEqual(try phase("running", latest: "r1", active: "r1", run: "r2", seen: false), .working(waiting: false))
        // A later run, sent from T3 Code, followed this task's run: the task's run has ended.
        XCTAssertEqual(try phase("running", latest: "r3", active: "r3", run: "r2", seen: true), .finished(error: nil))
        // A launch that gave no run id adopts the thread's run.
        let adopted = try T3Code.Thread.parse(Self.show(status: "running", latest: "r9", active: "r9")).progress(run: nil, seen: false)
        XCTAssertEqual(adopted, T3Code.Progress(phase: .working(waiting: false), run: "r9", seen: true))
    }

    func testLaunchOutputAndFailures() throws {
        let launched = try T3Code.launched(#"{"threadId":"t-1","projectId":"p","runId":"run:t-1:1"}"#)
        XCTAssertEqual(launched.thread, "t-1"); XCTAssertEqual(launched.run, "run:t-1:1")
        XCTAssertEqual(try T3Code.launched("t-2\n").thread, "t-2")
        XCTAssertThrowsError(try T3Code.launched(#"{"threadId":"--help"}"#))
        let notRunning = T3Code.failure(.init(status: 1, output: "", errors: "No running T3 Code server uses /Users/x/.t3. Start T3 Code, then retry.", timedOut: false))
        XCTAssertEqual(notRunning.code, "app_not_running")
        XCTAssertEqual(T3Code.failure(.init(status: 127, output: "", errors: "T3 Code has moved or been removed.", timedOut: false)).code, "not_installed")
        XCTAssertEqual(T3Code.failure(.init(status: 1, output: "", errors: "", timedOut: true)).code, "timedOut")
        XCTAssertEqual(T3Code.failure(.init(status: 1, output: "", errors: "trace\nThread x stopped with status failed.\n", timedOut: false)).errorDescription,
                       "T3 Code: Thread x stopped with status failed.")
    }

    func testStartArgumentsAndThreadLink() {
        XCTAssertEqual(T3Code.startArguments(project: "/p", title: "--Fix it", worktree: (base: "main", branch: "sayzen/fix-it-abc123")),
                       ["thread", "start", "--json", "--title", "Fix it", "--worktree", "main", "--branch", "sayzen/fix-it-abc123", "/p", "-"])
        XCTAssertEqual(T3Code.startArguments(project: "/p", title: "", worktree: nil), ["thread", "start", "--json", "/p", "-"])
        XCTAssertEqual(T3Code.threadLink(environmentID: "env-1", threadID: "thread-1")?.absoluteString, "t3code://threads/env-1/thread-1")
        XCTAssertNil(T3Code.threadLink(environmentID: "env-1", threadID: "../x"))
        XCTAssertNil(T3Code.threadLink(environmentID: nil, threadID: "thread-1"))
    }

    // MARK: Install buttons

    func testInstallStepForEachAgent() {
        XCTAssertEqual(AgentInstall.step(agent: "claude", hasNPM: false, hasBrew: false), .terminal("curl -fsSL https://claude.ai/install.sh | bash"))
        XCTAssertEqual(AgentInstall.step(agent: "codex", hasNPM: true, hasBrew: true), .terminal("npm install -g @openai/codex"))
        XCTAssertEqual(AgentInstall.step(agent: "codex", hasNPM: false, hasBrew: true), .terminal("brew install --cask codex"))
        XCTAssertEqual(AgentInstall.step(agent: "codex", hasNPM: false, hasBrew: false), .web(URL(string: "https://developers.openai.com/codex")!))
        XCTAssertEqual(AgentInstall.step(agent: "t3", hasNPM: true, hasBrew: true), .terminal("brew install --cask t3-code && open -a \"T3 Code\""))
        XCTAssertEqual(AgentInstall.step(agent: "t3", hasNPM: true, hasBrew: false), .web(URL(string: "https://t3.codes")!))
    }

    // MARK: Tasks

    private func runtime(_ fake: FakeT3, directory: URL, t3: Bool = true) -> AgentRuntime {
        AgentRuntime(directory: directory, executableOverrides: t3 ? ["t3": URL(fileURLWithPath: "/fixture/t3")] : [:],
                     projectRoot: directory.appendingPathComponent("Projects"), t3Runner: fake.runner, t3PollInterval: .milliseconds(10))
    }

    func testAgentListHasThreeAgentsAndT3IsReadyOnceFound() async throws {
        let missing = try await AgentRuntime(directory: try temporary(), executableOverrides: [:]).invoke("get_agents") as? [[String: Any]]
        XCTAssertEqual(missing?.map { $0["id"] as? String }, ["claude", "codex", "t3"])
        XCTAssertEqual(missing?[2]["name"] as? String, "T3 Code"); XCTAssertEqual(missing?[2]["status"] as? String, "missing")
        XCTAssertTrue(missing?[2]["installCommand"] is String || missing?[2]["installUrl"] is String, "Every missing agent can be installed")
        XCTAssertEqual(missing?[2]["permissionModes"] as? [String], [])
        let model = runtime(FakeT3(), directory: try temporary())
        let connected = try await model.invoke("connect_agent", args: ["agent": "t3"]) as? [String: Any]
        XCTAssertEqual(connected?["status"] as? String, "ready")
        XCTAssertEqual(connected?["connected"] as? Bool, true)
    }

    func testStartAddsTheProjectThenFollowsTheThreadToItsAnswer() async throws {
        let directory = try temporary(), project = try temporary(), fake = FakeT3()
        fake.shows = [Self.show(status: "running", latest: "run:thread-1:1", active: "run:thread-1:1", pending: 1),
                      Self.show(status: "completed", latest: "run:thread-1:1", active: nil,
                                messages: [["role": "assistant", "runId": "run:thread-1:1", "text": "Fixed the test."]],
                                pullRequests: [["url": "https://github.com/o/r/pull/7", "state": "open"]])]
        let model = runtime(fake, directory: directory)
        var completions: [[String: Any]] = []
        model.completionSink = { completions.append($0) }
        _ = try await model.invoke("connect_agent", args: ["agent": "t3"])
        let result = try await model.runTask(arguments: ["op": "start", "agent": "t3", "task": "Fix the test", "title": "Fix the test", "project": project.path], sessionID: nil)
        let id = try XCTUnwrap(result["taskId"] as? String)
        XCTAssertEqual(fake.calls.map { Array($0.arguments.prefix(2)) }, [["thread", "start"], ["project", "add"], ["thread", "start"]])
        XCTAssertEqual(fake.calls[1].arguments.last, project.standardizedFileURL.resolvingSymlinksInPath().path, "The folder is added as a project")
        XCTAssertTrue(fake.calls[2].input?.hasSuffix("Fix the test") == true, "The brief goes on standard input")
        XCTAssertFalse(fake.calls[2].arguments.contains("--worktree"), "Not a git repository: no worktree")
        await waitUntil(completions.count == 1)
        let listed = try await model.invoke("get_agent_tasks"); let rows = try XCTUnwrap(listed as? [[String: Any]])
        let row = try XCTUnwrap(rows.first { $0["id"] as? String == id })
        XCTAssertEqual(row["status"] as? String, "done"); XCTAssertEqual(row["finalText"] as? String, "Fixed the test.")
        XCTAssertEqual(row["threadId"] as? String, "thread-1"); XCTAssertEqual(row["pullRequest"] as? String, "https://github.com/o/r/pull/7")
        XCTAssertEqual(completions.first?["answer"] as? String, "Fixed the test.")
        XCTAssertEqual(completions.first?["agent"] as? String, "t3")
        model.shutdown()
    }

    func testWaitingInT3ShowsOnTheTaskAndTheIsland() async throws {
        let fake = FakeT3(); fake.projectKnown = true
        fake.shows = [Self.show(status: "running", latest: "run:thread-1:1", active: "run:thread-1:1", pending: 1)]
        let model = runtime(fake, directory: try temporary()), project = try temporary()
        _ = try await model.invoke("connect_agent", args: ["agent": "t3"])
        _ = try await model.runTask(arguments: ["op": "start", "agent": "t3", "task": "Fixture", "project": project.path], sessionID: nil)
        await waitUntil(model.workingTaskSummaries.first?["waitingInApp"] as? Bool == true)
        XCTAssertEqual(model.workingTaskSummaries.first?["waitingInApp"] as? Bool, true)
        XCTAssertEqual(model.workingTaskSummaries.first?["canStop"] as? Bool, false)
        XCTAssertTrue(model.pendingPermissions.isEmpty, "T3 Code's requests are answered in T3 Code")
        model.shutdown()
    }

    func testStopOpensTheThreadInT3InsteadOfPretendingAndAReplyIsQueuedThere() async throws {
        let directory = try temporary(), fake = FakeT3(); fake.projectKnown = true
        let environment = directory.appendingPathComponent(".t3/userdata")
        try FileManager.default.createDirectory(at: environment, withIntermediateDirectories: true)
        try Data("env-1\n".utf8).write(to: environment.appendingPathComponent("environment-id"))
        let model = runtime(fake, directory: directory), project = try temporary()
        var opened: [URL] = []
        model.urlOpener = { opened.append($0); return true }
        _ = try await model.invoke("connect_agent", args: ["agent": "t3"])
        let result = try await model.runTask(arguments: ["op": "start", "agent": "t3", "task": "Fixture", "project": project.path], sessionID: nil)
        let id = try XCTUnwrap(result["taskId"] as? String)
        do { _ = try await model.invoke("stop_agent_task", args: ["taskId": id]); XCTFail("A T3 Code task is not stopped from Sayzen") }
        catch { XCTAssertEqual((error as? AgentRuntimeError)?.code, "stop_in_app") }
        XCTAssertEqual(opened.map(\.absoluteString), ["t3code://threads/env-1/thread-1"])
        let listed = try await model.invoke("get_agent_tasks"); let rows = try XCTUnwrap(listed as? [[String: Any]])
        XCTAssertEqual(rows.first?["status"] as? String, "working", "Still running: it is stopped in T3 Code")
        do { _ = try model.discardTarget(["op": "discard", "task_id": id]); XCTFail("Discarded in T3 Code") }
        catch { XCTAssertEqual((error as? AgentRuntimeError)?.code, "discard_in_app") }
        _ = try await model.runTask(arguments: ["op": "reply", "task_id": id, "task": "Also update the docs"], sessionID: nil)
        XCTAssertEqual(fake.calls.last?.arguments, ["thread", "send", "--json", "thread-1", "-"])
        XCTAssertEqual(fake.calls.last?.input, "Also update the docs")
        model.shutdown()
    }

    func testAClosedAppIsSaidPlainlyAndAPictureIsRefusedBeforeAnythingRuns() async throws {
        let fake = FakeT3(); fake.appRunning = false
        let model = runtime(fake, directory: try temporary()), project = try temporary()
        _ = try await model.invoke("connect_agent", args: ["agent": "t3"])
        do { _ = try await model.runTask(arguments: ["op": "start", "agent": "t3", "task": "Fixture", "project": project.path], sessionID: nil); XCTFail() }
        catch { XCTAssertEqual((error as? AgentRuntimeError)?.code, "app_not_running") }
        let calls = fake.calls.count
        do { _ = try model.prepareTask(arguments: ["op": "start", "agent": "t3", "task": "Fix what's on screen", "attach_image": true]); XCTFail() }
        catch { XCTAssertEqual((error as? AgentRuntimeError)?.code, "invalid_request") }
        XCTAssertEqual(fake.calls.count, calls)
        model.shutdown()
    }

    func testARunningThreadIsFollowedAgainAfterARelaunch() async throws {
        let directory = try temporary(), fake = FakeT3(); fake.projectKnown = true
        let first = runtime(fake, directory: directory), project = try temporary()
        _ = try await first.invoke("connect_agent", args: ["agent": "t3"])
        let result = try await first.runTask(arguments: ["op": "start", "agent": "t3", "task": "Fixture", "project": project.path], sessionID: nil)
        let id = try XCTUnwrap(result["taskId"] as? String)
        first.shutdown()
        fake.shows = [Self.show(status: "completed", latest: "run:thread-1:1", active: nil, messages: [["role": "assistant", "runId": "run:thread-1:1", "text": "Done."]])]
        let second = runtime(fake, directory: directory)
        var completions: [[String: Any]] = []
        second.completionSink = { completions.append($0) }
        await waitUntil(completions.count == 1)
        XCTAssertEqual(completions.first?["taskId"] as? String, id)
        XCTAssertEqual(completions.first?["answer"] as? String, "Done.")
        second.shutdown()
    }

    // MARK: Stopped before T3 Code has it

    func testAStopWhileTheProjectIsAddedNeverStartsTheThread() async {
        let fake = FakeT3(), original = fake.runner
        var wanted = true
        // The person stops the task while T3 Code is adding its project.
        let runner: T3Code.Runner = { executable, arguments, input in
            let result = try await original(executable, arguments, input)
            if arguments.first == "project" { wanted = false }
            return result
        }
        do {
            _ = try await T3Code.launch(runner, executable: URL(fileURLWithPath: "/fixture/t3"), project: "/x", addRoot: "/x", title: "Fix", message: "Fix the test",
                                        worktree: nil, stillWanted: { if !wanted { throw CancellationError() } })
            XCTFail("a stopped task is not started")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(fake.calls.map { Array($0.arguments.prefix(2)) }, [["thread", "start"], ["project", "add"]], "the second start never happens")
    }

    func testARunThatEndedBeforeSayzenLookedIsStillSeenToHaveEnded() throws {
        // Ours was turn 1; by the first look turn 2 has started and turn 1's answer is in the messages.
        let shown = try T3Code.Thread.parse(Self.show(status: "running", latest: "run:thread:thread-1:ordinal:2", active: "run:thread:thread-1:ordinal:2",
            messages: [["role": "assistant", "runId": "run:thread:thread-1:ordinal:1", "text": "Fixed the date test."]]))
        let progress = shown.progress(run: "run:thread:thread-1:ordinal:1", seen: false)
        XCTAssertEqual(progress.phase, .finished(error: nil))
        XCTAssertEqual(shown.answer(run: progress.run), "Fixed the date test.")
        XCTAssertEqual(T3Code.Thread.ordinal("run:thread:a:b:ordinal:12"), 12)
        XCTAssertNil(T3Code.Thread.ordinal("run-1"))
    }

    func testATurnQueuedBehindOursDoesntFinishIt() throws {
        let queued = try T3Code.Thread.parse(Self.show(status: "running", latest: "run:thread:thread-1:ordinal:2", active: "run:thread:thread-1:ordinal:1"))
        XCTAssertEqual(queued.progress(run: "run:thread:thread-1:ordinal:1", seen: true).phase, .working(waiting: false), "ours is still the active one")
        let waiting = try T3Code.Thread.parse(Self.show(status: "running", latest: "run:thread:thread-1:ordinal:3", active: "run:thread:thread-1:ordinal:1"))
        XCTAssertNotEqual(waiting.progress(run: "run:thread:thread-1:ordinal:2", seen: false).phase, .finished(error: nil), "ours hasn't started yet")
    }

    func testAnAnswerFurtherBackIsReadBeforeTheTaskFinishes() async throws {
        let directory = try temporary(), project = try temporary(), fake = FakeT3(); fake.projectKnown = true
        let answer: [String: Any] = ["role": "assistant", "runId": "run:thread-1:1", "text": "Fixed the date test."]
        // The latest messages don't reach back to turn 1's answer; a longer read does.
        fake.shows = [Self.show(status: "completed", latest: "run:thread-1:1", active: nil)]
        fake.longShow = Self.show(status: "completed", latest: "run:thread-1:1", active: nil, messages: [answer])
        let model = runtime(fake, directory: directory)
        _ = try await model.invoke("connect_agent", args: ["agent": "t3"])
        _ = try await model.runTask(arguments: ["op": "start", "agent": "t3", "project": project.path, "task": "Fix the test"], sessionID: nil)
        var tasks: [[String: Any]]?
        let end = Date().addingTimeInterval(5)
        repeat {
            tasks = try await model.invoke("get_agent_tasks") as? [[String: Any]]
            if tasks?.first?["status"] as? String == "done" { break }
            try await Task.sleep(for: .milliseconds(10))
        } while Date() < end
        XCTAssertEqual(tasks?.first?["finalText"] as? String, "Fixed the date test.")
    }

    func testAQueuedTurnSeenOnceIsntFinishedWhenAnotherQueuesBehindIt() throws {
        let ours = "run:thread:thread-1:ordinal:2"
        // First look: turn 1 runs, ours (2) is queued and the latest.
        let first = try T3Code.Thread.parse(Self.show(status: "running", latest: ours, active: "run:thread:thread-1:ordinal:1"))
        let looked = first.progress(run: ours, seen: false)
        XCTAssertEqual(looked.phase, .working(waiting: false))
        // Second look: turn 3 queued behind ours, turn 1 still running.
        let second = try T3Code.Thread.parse(Self.show(status: "running", latest: "run:thread:thread-1:ordinal:3", active: "run:thread:thread-1:ordinal:1"))
        XCTAssertEqual(second.progress(run: ours, seen: looked.seen).phase, .working(waiting: false), "ours hasn't even started")
        // Third look: ours runs, then ends with turn 3 running.
        let third = try T3Code.Thread.parse(Self.show(status: "running", latest: "run:thread:thread-1:ordinal:3", active: "run:thread:thread-1:ordinal:3"))
        XCTAssertEqual(third.progress(run: ours, seen: true).phase, .finished(error: nil))
    }
}
