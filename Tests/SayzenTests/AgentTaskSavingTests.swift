import Foundation
import XCTest
@testable import Sayzen

/// A Codex app-server that answers at once; the test decides what else arrives.
@MainActor
private final class SavingAgentTransport: AgentCLITransport {
    var onMessage: (([String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onFailure: ((Error) -> Void)?
    var launches = 0
    func start(_ specification: AgentLaunchSpecification) throws { launches += 1 }
    func send(_ message: [String: Any]) async throws {
        guard let id = message["id"] as? Int, let method = message["method"] as? String else { return }
        let result: [String: Any]
        switch method {
        case "thread/start", "thread/resume": result = ["thread": ["id": "saving-thread"]]
        case "turn/start": result = ["turn": ["id": "saving-turn"]]
        default: result = [:]
        }
        onMessage?(["id": id, "result": result])
    }
    func stop() {}
    func deliver(_ value: [String: Any]) { onMessage?(value) }
    func delta(_ text: String) { deliver(["method": "item/agentMessage/delta", "params": ["threadId": "saving-thread", "delta": text]]) }
    func finish() { deliver(["method": "turn/completed", "params": ["threadId": "saving-thread", "turn": ["id": "saving-turn", "status": "completed"]]]) }
}

/// tasks.json is written by one writer (`AgentTaskFile`): what must survive a crash is on disk before the call
/// returns, a running task's progress follows within a moment, and the file keeps the format it always had.
@MainActor final class AgentTaskSavingTests: XCTestCase {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-task-saving-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    private func runtime(_ transport: SavingAgentTransport, directory: URL) async throws -> AgentRuntime {
        let runtime = AgentRuntime(directory: directory, transportFactory: { transport },
                                   executableOverrides: ["codex": URL(fileURLWithPath: "/fixture/codex")], projectRoot: directory.appendingPathComponent("Projects"))
        _ = try await runtime.invoke("update_agent_config", args: ["agent": "codex", "patch": ["connected": true, "askBeforeStart": false]])
        return runtime
    }
    private func start(_ runtime: AgentRuntime) async throws -> String {
        let started = try await runtime.runTask(arguments: ["op": "start", "agent": "codex", "task": "Saving"], sessionID: nil)
        return try XCTUnwrap(started["taskId"] as? String)
    }
    private func shownTasks(_ runtime: AgentRuntime) async throws -> [[String: Any]] {
        let value = try await runtime.invoke("get_agent_tasks")
        return try XCTUnwrap(value as? [[String: Any]])
    }
    private func saved(_ directory: URL) throws -> [[String: Any]] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("tasks.json"))) as? [[String: Any]])
    }
    private func row(_ index: Int, text: String = "Result") -> [String: Any] {
        ["id": "task-\(index)", "agent": "codex", "title": "Task \(index) \"quoted\" / slashed", "status": "done", "canOpen": index % 2 == 0, "createdAtMs": Double(index) + 0.5,
         "updatedAtMs": Double(index), "model": NSNull(), "finalText": text + " – naïve café ☕ \(index)\n\ttabbed", "steps": [["id": "1", "title": "Step", "status": "completed"]],
         "delivery": ["state": "merged", "detail": "Merged.", "url": NSNull()], "costUsd": 0.25]
    }

    // MARK: The file

    func testTheFileIsByteForByteWhatItAlwaysWasAndOnlyChangedRowsAreEncodedAgain() throws {
        let url = try temporary().appendingPathComponent("tasks.json"), file = AgentTaskFile(url: url)
        var rows = (0..<40).map { row($0) }
        try file.write(rows)
        XCTAssertEqual(try Data(contentsOf: url), try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys]))
        XCTAssertEqual(file.counts.rowsEncoded, 40)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // One row changes, one is added, one leaves, and the rows as the file gives them back (text held another way).
        rows[7]["status"] = "failed"; rows[7]["finalText"] = "Changed"
        rows.append(row(99)); rows.remove(at: 3)
        try file.write(rows)
        XCTAssertEqual(try Data(contentsOf: url), try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys]))
        XCTAssertEqual(file.counts.rowsEncoded, 42, "only the changed row and the new one were put into JSON again")
        let reread = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        try file.write(reread)
        XCTAssertEqual(try Data(contentsOf: url), try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys]))
        try file.write(reread)
        XCTAssertEqual(file.counts.rowsEncoded, 42 + reread.count, "rows read back are compared by their text, then known")

        try file.write([])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "[]")
        XCTAssertEqual(file.counts.writes, 5)
    }

    func testRowsThatAreSavedDifferentlyAreNeverTakenForTheSame() {
        XCTAssertTrue(AgentTaskFile.same(row(1), row(1)))
        XCTAssertFalse(AgentTaskFile.same(["a": true], ["a": 1]), "true and 1")
        XCTAssertFalse(AgentTaskFile.same(["a": 1], ["a": 1.5]))
        XCTAssertFalse(AgentTaskFile.same(["a": "1"], ["a": 1]))
        XCTAssertFalse(AgentTaskFile.same(["a": NSNull()], ["a": ""]))
        XCTAssertFalse(AgentTaskFile.same(["a": "x"], ["a": "x", "b": "y"]))
        XCTAssertFalse(AgentTaskFile.same(["a": ["b": [1, 2]]], ["a": ["b": [1, 3]]]))
        XCTAssertTrue(AgentTaskFile.same(["a": ["b": [1, 2], "c": NSNull()]], ["a": ["b": [1, 2], "c": NSNull()]]))
        // The same letter written two ways is equal as text and different in the file.
        XCTAssertEqual("caf\u{E9}", "cafe\u{301}")
        XCTAssertFalse(AgentTaskFile.same(["a": "caf\u{E9}"], ["a": "cafe\u{301}"]))
        XCTAssertFalse(AgentTaskFile.same(["a": String(repeating: "x", count: 5_000) + "a"], ["a": String(repeating: "x", count: 5_000) + "b"]))
    }

    func testChangesThatArriveTogetherAreOneWriteAndTheLastIsAlwaysWritten() async throws {
        let url = try temporary().appendingPathComponent("tasks.json"), file = AgentTaskFile(url: url, delay: 0.05)
        for index in 0..<50 { file.writeSoon([row(0, text: "Version \(index)")]) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path) && file.counts.writes > 1)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(file.counts.writes, 1, "fifty changes within the delay are one write")
        XCTAssertEqual(try Data(contentsOf: url), try JSONSerialization.data(withJSONObject: [row(0, text: "Version 49")], options: [.sortedKeys]), "and it is the last of them")

        // Asked for at once, what is waiting is written before the call returns.
        file.writeSoon([row(0, text: "Waiting")])
        XCTAssertTrue(file.flush())
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Waiting"))
        XCTAssertEqual(file.counts.writes, 2)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(file.counts.writes, 2, "nothing is written twice")
    }

    func testRowsSavedAtOnceAreNeverReplacedByOlderOnesThatWereWaiting() async throws {
        let url = try temporary().appendingPathComponent("tasks.json"), file = AgentTaskFile(url: url, delay: 0.05)
        file.writeSoon([row(0, text: "Older, waiting")])
        try file.write([row(0, text: "Newer, saved at once")])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Newer, saved at once"))
        XCTAssertEqual(file.counts.writes, 1)
    }

    func testAWriteThatFailsThrowsAndWhatWasWaitingIsTriedAgain() async throws {
        let directory = try temporary(), url = directory.appendingPathComponent("tasks.json"), file = AgentTaskFile(url: url, delay: 0.02)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)       // a folder where the file belongs
        XCTAssertThrowsError(try file.write([row(0)])) { XCTAssertEqual(($0 as? AgentRuntimeError)?.code, "storage") }
        file.writeSoon([row(1)])
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(file.flush(), "still can't be written")
        try FileManager.default.removeItem(at: url)
        XCTAssertTrue(file.flush())
        XCTAssertEqual(try Data(contentsOf: url), try JSONSerialization.data(withJSONObject: [row(1)], options: [.sortedKeys]))
        // Rows that aren't JSON, or are too large for the file, are refused as before.
        XCTAssertThrowsError(try file.write([["id": "bad", "when": Date()]])) { XCTAssertEqual(($0 as? AgentRuntimeError)?.code, "storage") }
        XCTAssertThrowsError(try file.write((0..<17).map { ["id": "large-\($0)", "finalText": String(repeating: "x", count: 1_048_576)] })) {
            XCTAssertEqual($0.localizedDescription, "Agent history exceeded the local limit.")
        }
        XCTAssertEqual(try Data(contentsOf: url), try JSONSerialization.data(withJSONObject: [row(1)], options: [.sortedKeys]), "the file is as the last good write left it")
    }

    func testWhatIsWaitingIsWrittenBeforeTheFileIsReadAgain() throws {
        let url = try temporary().appendingPathComponent("tasks.json"), file = AgentTaskFile(url: url, delay: 30)
        file.writeSoon([row(5)])
        AgentTaskFile.settle(url)
        XCTAssertEqual(try Data(contentsOf: url), try JSONSerialization.data(withJSONObject: [row(5)], options: [.sortedKeys]))
    }

    // MARK: A task's life

    func testAStartedTaskAndItsThreadAreOnDiskAtOnceAndItsProgressFollows() async throws {
        let directory = try temporary(), transport = SavingAgentTransport(), runtime = try await runtime(transport, directory: directory)
        let id = try await start(runtime)
        // No wait, no shutdown: the file already has the task and the thread to come back to.
        let atOnce = try XCTUnwrap(try saved(directory).first { $0["id"] as? String == id })
        XCTAssertEqual(atOnce["threadId"] as? String, "saving-thread")
        XCTAssertEqual(atOnce["canOpen"] as? Bool, true)
        XCTAssertTrue(["starting", "working"].contains(atOnce["status"] as? String ?? ""))

        // Another reader of the file (the next launch, here a second runtime) finds the progress too.
        let second = AgentRuntime(directory: directory, transportFactory: { SavingAgentTransport() }, executableOverrides: [:])
        let seen = try await shownTasks(second).first { $0["id"] as? String == id }
        XCTAssertEqual(seen?["turnId"] as? String, "saving-turn", "the turn, saved a moment later, was written before the file was read")
        XCTAssertEqual(seen?["status"] as? String, "interrupted", "as after a crash: a task that was running is interrupted, not gone")
        second.shutdown()

        // Its end is on disk before anyone is told.
        var told: [String: Any]?
        runtime.completionSink = { completion in
            told = completion
            let row = (try? self.saved(directory))?.first { $0["id"] as? String == id }
            XCTAssertEqual(row?["status"] as? String, "done", "saved before the island hears of it")
            XCTAssertEqual(row?["finalText"] as? String, "The answer.")
        }
        transport.delta("The answer."); transport.finish()
        XCTAssertEqual(told?["answer"] as? String, "The answer.")
        runtime.shutdown()
        XCTAssertEqual(try saved(directory).first { $0["id"] as? String == id }?["status"] as? String, "done")
    }

    func testProgressStillWaitingIsWrittenWhenSayzenQuits() async throws {
        let directory = try temporary(), transport = SavingAgentTransport(), runtime = try await runtime(transport, directory: directory)
        let id = try await start(runtime)
        runtime.shutdown()
        let row = try XCTUnwrap(try saved(directory).first { $0["id"] as? String == id })
        XCTAssertEqual(row["status"] as? String, "interrupted")
        XCTAssertEqual(row["turnId"] as? String, "saving-turn")
    }

    func testAFileThatCouldNotBeReadIsNeverOverwritten() async throws {
        let directory = try temporary(), transport = SavingAgentTransport()
        let unreadable = Data("{ this is not the tasks file".utf8)
        try unreadable.write(to: directory.appendingPathComponent("tasks.json"))
        let runtime = AgentRuntime(directory: directory, transportFactory: { transport },
                                   executableOverrides: ["codex": URL(fileURLWithPath: "/fixture/codex")], projectRoot: directory.appendingPathComponent("Projects"))
        do { _ = try await runtime.invoke("update_agent_config", args: ["agent": "codex", "patch": ["connected": true]]); XCTFail("nothing is saved over it") }
        catch { XCTAssertEqual((error as? AgentRuntimeError)?.code, "storage") }
        do { _ = try await runtime.runTask(arguments: ["op": "start", "agent": "codex", "task": "Saving"], sessionID: nil); XCTFail("no task starts") } catch {}
        XCTAssertEqual(transport.launches, 0)
        try await Task.sleep(for: .milliseconds(250))
        runtime.shutdown()
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("tasks.json")), unreadable)
    }

    // MARK: An answer that streams

    func testAStreamingAnswerIsAppendedInOrderAndNeverSentToThePages() async throws {
        let directory = try temporary(), transport = SavingAgentTransport(), runtime = try await runtime(transport, directory: directory)
        let id = try await start(runtime)
        var events: [[String: Any]] = []
        runtime.eventSink = { event, payload in if event == "agent-task-updated" { events.append(payload) } }
        let pieces = (0..<500).map { "piece \($0); " }
        for piece in pieces { transport.delta(piece) }
        XCTAssertLessThanOrEqual(events.count, 1, "500 pieces at once are not 500 events")
        XCTAssertTrue(events.allSatisfy { $0["pendingText"] == nil })

        // The assistant can still hear how it is going, and the tool's list still has the text.
        let status = try await runtime.runTask(arguments: ["op": "status", "task_id": id], sessionID: nil)
        XCTAssertEqual(((status["tasks"] as? [[String: Any]])?.first?["latest"] as? String), String(pieces.joined().suffix(400)))
        let listed = try await runtime.runTask(arguments: ["op": "list"], sessionID: nil)
        XCTAssertEqual((listed["tasks"] as? [[String: Any]])?.first { $0["id"] as? String == id }?["pendingText"] as? String, pieces.joined())
        let rows = try await shownTasks(runtime)
        XCTAssertNil(rows.first { $0["id"] as? String == id }?["pendingText"], "the main window's list leaves it out")

        // The last state reaches the pages by itself, a moment later.
        try await Task.sleep(for: .milliseconds(300))
        let current = try await shownTasks(runtime).first { $0["id"] as? String == id }
        XCTAssertGreaterThanOrEqual(events.count, 1)
        XCTAssertLessThanOrEqual(events.count, 2)
        XCTAssertEqual(events.last?["updatedAtMs"] as? Double, current?["updatedAtMs"] as? Double, "what was sent last is the task as it is now")

        var answer = ""
        runtime.completionSink = { answer = $0["answer"] as? String ?? "" }
        transport.finish()
        XCTAssertEqual(answer, pieces.joined(), "every piece, in the order it came")
        XCTAssertNil(try saved(directory).first { $0["id"] as? String == id }?["pendingText"])
        runtime.shutdown()
    }

    func testNothingOlderIsSentAfterATaskHasFinished() async throws {
        let directory = try temporary(), transport = SavingAgentTransport(), runtime = try await runtime(transport, directory: directory)
        _ = try await start(runtime)
        var states: [String] = []
        runtime.eventSink = { event, payload in if event == "agent-task-updated" { states.append(payload["status"] as? String ?? "") } }
        for index in 0..<50 { transport.delta("piece \(index) ") }
        transport.finish()
        XCTAssertEqual(states.last, "done")
        let count = states.count
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(states.count, count, "the event that was waiting its turn was overtaken by the end, and is not sent after it")
        XCTAssertEqual(states.last, "done")
        runtime.shutdown()
    }

    func testAStreamSpreadOverTimeIsSentAtMostEvery120Milliseconds() async throws {
        let directory = try temporary(), transport = SavingAgentTransport(), runtime = try await runtime(transport, directory: directory)
        _ = try await start(runtime)
        try await Task.sleep(for: .milliseconds(150))
        var times: [UInt64] = []
        runtime.eventSink = { event, _ in if event == "agent-task-updated" { times.append(DispatchTime.now().uptimeNanoseconds) } }
        let begun = DispatchTime.now().uptimeNanoseconds
        while DispatchTime.now().uptimeNanoseconds - begun < 500_000_000 {
            transport.delta("x")
            try await Task.sleep(for: .milliseconds(2))
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertGreaterThanOrEqual(times.count, 3, "a stream is still followed while it goes")
        XCTAssertLessThanOrEqual(times.count, 7, "half a second of pieces is a handful of events, not one per piece")
        for (earlier, later) in zip(times, times.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later - earlier, AgentRuntime.streamingEmitInterval - 5_000_000)
        }
        runtime.shutdown()
    }

    func testTheWholeMessageReplacesItsPiecesAndTheSizeLimitStillHolds() async throws {
        let directory = try temporary(), transport = SavingAgentTransport(), runtime = try await runtime(transport, directory: directory)
        _ = try await start(runtime)
        var completions: [[String: Any]] = []
        runtime.completionSink = { completions.append($0) }
        transport.delta("A first dra")
        transport.deliver(["method": "item/completed", "params": ["threadId": "saving-thread", "item": ["type": "agentMessage", "id": "m1", "text": "The whole message."]]])
        transport.finish()
        XCTAssertEqual(completions.last?["answer"] as? String, "The whole message.")

        _ = try await start(runtime)
        let piece = String(repeating: "y", count: 65_536)
        for _ in 0..<16 { transport.delta(piece) }
        XCTAssertEqual(completions.count, 1, "exactly a megabyte is allowed")
        transport.delta("z")
        XCTAssertEqual(completions.count, 2)
        XCTAssertEqual(completions.last?["answer"] as? String, "The agent answer exceeded the local limit.")
        XCTAssertEqual(completions.last?["outcome"] as? String, "error")
        runtime.shutdown()
    }
}
