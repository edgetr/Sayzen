import XCTest
@testable import Sayzen

@MainActor final class AssistantTasksTests: XCTestCase {
    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<1_000 { if condition() { return }; await Task.yield() }
        XCTFail("The task did not reach the expected state.")
    }

    func testCompletionOrderDoesNotChangeTaskIdentityAndTheQueueHasABound() async throws {
        let tasks = AssistantTasks(limit: 2)
        var waiting: [String: CheckedContinuation<String, Error>] = [:]
        tasks.run = { item, _ in try await withCheckedThrowingContinuation { waiting[item.prompt] = $0 } }
        let a = try tasks.submit(title: "First", prompt: "a")
        let b = try tasks.submit(title: "Second", prompt: "b")
        let c = try tasks.submit(title: "Third", prompt: "c")
        await settle { waiting.count == 2 }
        XCTAssertEqual(tasks.items[2].status, "queued")
        waiting.removeValue(forKey: "b")?.resume(returning: "second result")
        await settle { waiting["c"] != nil }
        XCTAssertEqual(tasks.items.map(\.id), [a.id, b.id, c.id])
        XCTAssertEqual(tasks.items[1].reply, "second result")
        waiting.removeValue(forKey: "c")?.resume(returning: "third result")
        waiting.removeValue(forKey: "a")?.resume(returning: "first result")
        await settle { !tasks.active }
        XCTAssertEqual(tasks.items.map(\.number), [1, 2, 3])
    }

    func testALateSupersededReplyCannotOverwriteACorrection() async throws {
        let tasks = AssistantTasks(limit: 1)
        var waiting: [String: CheckedContinuation<String, Error>] = [:]
        var cancelled: [UUID] = []
        tasks.cancelOperation = { cancelled.append($0) }
        tasks.run = { item, _ in try await withCheckedThrowingContinuation { waiting[item.prompt] = $0 } }
        let original = try tasks.submit(title: "Announcement", prompt: "English")
        await settle { waiting["English"] != nil }
        _ = try tasks.submit(title: "Announcement", prompt: "Turkish", id: original.id)
        XCTAssertEqual(cancelled, [original.operation])
        waiting.removeValue(forKey: "English")?.resume(returning: "obsolete English reply")
        await settle { waiting["Turkish"] != nil }
        XCTAssertEqual(tasks.items.count, 1)
        XCTAssertEqual(tasks.items[0].reply, "")
        waiting.removeValue(forKey: "Turkish")?.resume(returning: "Türkçe duyuru")
        await settle { !tasks.active }
        XCTAssertEqual(tasks.items[0].reply, "Türkçe duyuru")
    }

    func testStoppingQueuedWorkDoesNotStartItAndLateCallbacksAreFenced() async throws {
        let tasks = AssistantTasks(limit: 1)
        var finish: CheckedContinuation<String, Error>?
        tasks.run = { _, _ in try await withCheckedThrowingContinuation { finish = $0 } }
        var ended: [String] = []
        tasks.completed = { ended.append($0.title + ":" + $0.status) }
        let first = try tasks.submit(title: "First", prompt: "wait")
        let queued = try tasks.submit(title: "Queued", prompt: "never run")
        await settle { finish != nil }
        try tasks.stop(queued.id)
        try tasks.stop(first.id)
        tasks.toolEvent(["id": "late", "name": "tool", "result": "late"], item: first)
        finish?.resume(returning: "late reply")
        await settle { !tasks.active }
        XCTAssertTrue(tasks.items.allSatisfy { $0.status == "stopped" && $0.reply.isEmpty && $0.tools.isEmpty })
        XCTAssertEqual(ended, ["Queued:stopped", "First:stopped"], "a stopped task is kept in History, once")
        try tasks.stop(first.id)
        XCTAssertEqual(ended.count, 2, "stopping what already ended records nothing more")
    }

    func testTheTaskLimitMakesRoomFromEarlierConversations() async throws {
        let tasks = AssistantTasks(limit: 1)
        tasks.run = { _, _ in "done" }
        for index in 0..<200 { try tasks.submit(title: "Task \(index)", prompt: "go"); await settle { !tasks.active } }
        XCTAssertThrowsError(try tasks.submit(title: "One too many", prompt: "go"), "this conversation's own tasks all stay")
        tasks.beginSession()
        let next = try tasks.submit(title: "Next", prompt: "go")
        await settle { !tasks.active }
        XCTAssertEqual(tasks.items.count, 200)
        XCTAssertEqual(tasks.items.last?.id, next.id)
        XCTAssertEqual(tasks.items.first?.title, "Task 1", "the oldest ended task of an earlier conversation went")
    }

    func testANewSessionStartsACleanIslandAndNumbersFromOne() async throws {
        let tasks = AssistantTasks(limit: 3)
        var waiting: [String: CheckedContinuation<String, Error>] = [:]
        tasks.run = { item, _ in try await withCheckedThrowingContinuation { waiting[item.prompt] = $0 } }
        tasks.beginSession()
        let done = try tasks.submit(title: "Done", prompt: "done")
        let stopped = try tasks.submit(title: "Stopped", prompt: "stopped")
        let still = try tasks.submit(title: "Still working", prompt: "still")
        await settle { waiting.count == 3 }
        waiting.removeValue(forKey: "done")?.resume(returning: "result")
        try tasks.stop(stopped.id)
        await settle { tasks.items[0].status == "completed" }
        // During the conversation: its finished work stays; a stopped task leaves at once.
        XCTAssertEqual(tasks.shown(sessionOnScreen: true).map(\.id), [done.id, still.id])
        // Once the conversation is gone, a finished task stays only a moment.
        XCTAssertEqual(tasks.shown(sessionOnScreen: false).map(\.id), [done.id, still.id])
        XCTAssertEqual(tasks.shown(sessionOnScreen: false, now: Date().addingTimeInterval(13)).map(\.id), [still.id])
        // The next conversation shows only work still under way, and numbers after it.
        tasks.beginSession()
        XCTAssertEqual(tasks.shown(sessionOnScreen: true).map(\.id), [still.id])
        let next = try tasks.submit(title: "Next", prompt: "next")
        XCTAssertEqual(next.number, 4, "numbered after the task still at work")
        waiting.removeValue(forKey: "still")?.resume(returning: "late")
        await settle { tasks.items[2].status == "completed" }
        XCTAssertEqual(tasks.shown(sessionOnScreen: true).map(\.id), [next.id], "an earlier session's late finish stays out of this one")
        tasks.beginSession()
        waiting.removeValue(forKey: "next")?.resume(returning: "done")
        await settle { !tasks.active }
        XCTAssertEqual(try tasks.submit(title: "Fresh", prompt: "fresh").number, 1)
        let listed = try JSONSerialization.jsonObject(with: Data(tasks.digest().utf8)) as! [[String: Any]]
        XCTAssertEqual(listed.map { $0["title"] as? String }, ["Fresh"], "the orchestrator lists this session's tasks")
    }

    func testAnAgentThatFinishesBeforeTheHandoffReplyIsNotLeftWorking() async throws {
        let tasks = AssistantTasks()
        var finish: CheckedContinuation<String, Error>?
        tasks.run = { item, event in
            event(["id": "handoff", "name": AgentToolDefinition.name, "result": "{\"taskId\":\"agent-1\"}"])
            return try await withCheckedThrowingContinuation { finish = $0 }
        }
        _ = try tasks.submit(title: "Website", prompt: "Fix it")
        await settle { finish != nil }
        tasks.agentChanged(["id": "agent-1", "status": "done", "outcome": "finished", "finalText": "Build passed"])
        finish?.resume(returning: "Agent started")
        await settle { !tasks.active }
        XCTAssertEqual(tasks.items[0].reply, "Build passed")
        XCTAssertEqual(tasks.items[0].status, "completed")
    }

    func testCodingStaysWorkingUntilDeliveryFinishes() async throws {
        let tasks = AssistantTasks()
        tasks.run = { _, event in
            event(["id": "handoff", "name": AgentToolDefinition.name, "result": "{\"taskId\":\"agent-1\"}"])
            return "Agent started"
        }
        _ = try tasks.submit(title: "Website", prompt: "Fix it")
        await settle { tasks.items[0].status == "delegated" }
        tasks.agentChanged(["id": "agent-1", "status": "done", "finalText": "Code finished"])
        XCTAssertTrue(tasks.active)
        tasks.agentChanged(["id": "agent-1", "status": "done", "outcome": "finished", "finalText": "PR ready"])
        XCTAssertFalse(tasks.active)
        XCTAssertEqual(tasks.items[0].reply, "PR ready")
    }

    func testSharedModelUsesOneChoiceAndSeparateRolesCanCrossProviders() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        model.preferences.assistantOrchestratorProvider = "anthropic"
        model.preferences.assistantOrchestratorModel = "claude-opus-5-5"
        model.preferences.assistantTaskProvider = "openai"
        model.preferences.assistantTaskModel = "gpt-6-luna"
        XCTAssertEqual(model.assistantModel(task: true).provider, .anthropic)
        model.preferences.assistantSharedModel = false
        XCTAssertEqual(model.assistantModel().model, "claude-opus-5-5")
        XCTAssertEqual(model.assistantModel(task: true).provider, .openAI)
        XCTAssertEqual(model.assistantModel(task: true).model, "gpt-6-luna")
        model.preferences.assistantSharedModel = true
        XCTAssertEqual(model.assistantModel(task: true).model, "claude-opus-5-5")
        XCTAssertEqual(model.preferences.assistantTaskModel, "gpt-6-luna")
    }

    func testAnExplanationAfterCodingDoesNotGetReplacedByTheOldAgentResult() async throws {
        let tasks = AssistantTasks()
        tasks.run = { item, event in
            if item.revision == 0 { event(["id": "handoff", "name": AgentToolDefinition.name, "result": "{\"taskId\":\"agent-1\"}"]) }
            return item.revision == 0 ? "Agent started" : "Here is why the fix works."
        }
        let original = try tasks.submit(title: "Website", prompt: "Fix it")
        await settle { tasks.items[0].status == "delegated" }
        tasks.agentChanged(["id": "agent-1", "status": "done", "outcome": "finished", "finalText": "Old coding result"])
        _ = try tasks.submit(title: "Website", prompt: "Explain the fix", id: original.id)
        await settle { !tasks.active }
        XCTAssertEqual(tasks.items[0].reply, "Here is why the fix works.")
    }

    func testRefusedAgentFollowUpDoesNotReplayItsPreviousSuccess() async throws {
        let tasks = AssistantTasks()
        tasks.run = { item, event in
            let result = item.revision == 0 ? "{\"taskId\":\"agent-1\"}" : "{\"taskId\":\"agent-1\",\"handoff\":{\"refused\":\"openInApp\"}}"
            event(["id": "handoff", "name": AgentToolDefinition.name, "input": ["op": "reply"], "result": result])
            return item.revision == 0 ? "Agent started" : "Continue this task in the agent app."
        }
        let original = try tasks.submit(title: "Website", prompt: "Fix it")
        await settle { tasks.items[0].status == "delegated" }
        tasks.agentChanged(["id": "agent-1", "status": "done", "outcome": "finished", "finalText": "Old coding result"])
        _ = try tasks.submit(title: "Website", prompt: "Fix another thing", id: original.id)
        await settle { !tasks.active }
        XCTAssertEqual(tasks.items[0].reply, "Continue this task in the agent app.")
    }

    func testOldCompletionCannotFinishACorrectedAgentExecution() async throws {
        let tasks = AssistantTasks()
        tasks.run = { item, event in
            let generation = item.revision == 0 ? "original" : "correction"
            event(["id": "handoff", "name": AgentToolDefinition.name,
                   "result": "{\"taskId\":\"agent-1\",\"executionGeneration\":\"" + generation + "\"}"])
            return "Agent started"
        }
        let original = try tasks.submit(title: "Code", prompt: "Fix it")
        await settle { tasks.items[0].status == "delegated" }
        let old: [String: Any] = ["id": "agent-1", "executionGeneration": "original", "status": "done", "outcome": "finished", "answer": "Old result"]
        tasks.agentChanged(old)
        _ = try tasks.submit(title: "Code", prompt: "Correct it", id: original.id)
        await settle { tasks.items[0].status != "running" && tasks.items[0].status != "queued" }
        XCTAssertEqual(tasks.items[0].status, "delegated", "Cached results belong to their execution")
        tasks.agentChanged(old)
        XCTAssertEqual(tasks.items[0].status, "delegated", "Delayed delivery belongs to the old execution")
        tasks.agentChanged(["id": "agent-1", "executionGeneration": "correction", "status": "done", "outcome": "finished", "answer": "Correct result"])
        XCTAssertEqual(tasks.items[0].status, "completed")
        XCTAssertEqual(tasks.items[0].reply, "Correct result")
    }

    func testEarlyCorrectedCompletionSurvivesALateOldObservationBeforeHandoff() async throws {
        let tasks = AssistantTasks()
        tasks.run = { item, event in
            let generation = item.revision == 0 ? "original" : "correction"
            if item.revision > 0 {
                tasks.agentChanged(["id": "agent-1", "executionGeneration": "correction", "status": "done", "outcome": "finished", "answer": "Correct result"])
                tasks.agentChanged(["id": "agent-1", "executionGeneration": "original", "status": "done", "outcome": "finished", "answer": "Old result"])
            }
            event(["id": "handoff", "name": AgentToolDefinition.name,
                   "result": "{\"taskId\":\"agent-1\",\"executionGeneration\":\"" + generation + "\"}"])
            return "Agent started"
        }
        let original = try tasks.submit(title: "Code", prompt: "Fix it")
        await settle { tasks.items[0].status == "delegated" }
        _ = try tasks.submit(title: "Code", prompt: "Correct it", id: original.id)
        await settle { !tasks.active }
        XCTAssertEqual(tasks.items[0].status, "completed")
        XCTAssertEqual(tasks.items[0].reply, "Correct result")
    }

    /// Every agent task reports here, the ones Commands or the main window started included. Only reports an item
    /// may need are kept, and they go when the item goes.
    func testAgentReportsAreKeptOnlyForTasksAnItemHasAndGoWithIt() async throws {
        let tasks = AssistantTasks()
        let report = { (id: String, state: String) -> [String: Any] in
            ["id": id, "status": state, "outcome": "finished", "finalText": "Result", "steps": [["id": "1", "title": "Step", "status": "completed"]], "title": "Not read here"]
        }
        // Nobody's: no item, no worker that could take it.
        for index in 0..<50 { tasks.agentChanged(report("stray-\(index)", "working")); tasks.agentChanged(report("stray-\(index)", "done")) }
        XCTAssertEqual(tasks.agentSnapshotCount, 0, "an agent task no item has is not remembered")

        // While a worker runs, a task that finishes before its handoff returns is still caught.
        var finish: CheckedContinuation<String, Error>?
        var announce: (@MainActor ([String: Any]) -> Void)?
        tasks.run = { _, event in
            announce = event
            return try await withCheckedThrowingContinuation { finish = $0 }
        }
        _ = try tasks.submit(title: "Website", prompt: "Fix it")
        await settle { finish != nil }
        tasks.agentChanged(report("agent-1", "done"))
        tasks.agentChanged(report("someone-elses", "done"))
        XCTAssertEqual(tasks.agentSnapshotCount, 2, "either could be the one this worker's handoff names")
        announce?(["id": "handoff", "name": AgentToolDefinition.name, "result": "{\"taskId\":\"agent-1\"}"])
        finish?.resume(returning: "Agent started")
        await settle { !tasks.active }
        XCTAssertEqual(tasks.items[0].status, "completed")
        XCTAssertEqual(tasks.items[0].reply, "Result", "the early completion was not lost")
        XCTAssertEqual(tasks.agentSnapshotCount, 1, "the other task's report went when the worker ended")

        // Its item makes room for a later session's: the report goes with it.
        tasks.run = { _, _ in "Done" }
        tasks.beginSession()
        for index in 0..<200 { _ = try tasks.submit(title: "Task \(index)", prompt: "Do it") }
        await settle { !tasks.active }
        XCTAssertFalse(tasks.items.contains { $0.agentID == "agent-1" })
        XCTAssertEqual(tasks.agentSnapshotCount, 0)
    }

    func testUpdatingATaskMovesItsLiveAnswerToTheRequestingTurn() async throws {
        let tasks = AssistantTasks()
        tasks.run = { item, event in
            event(["id": "calendar", "name": "mcp__system__calendar"])
            return item.prompt
        }
        let first = UUID(), next = UUID()
        let task = try tasks.submit(title: "Calendar", prompt: "Today", homeTurn: first)
        await settle { !tasks.active }
        _ = try tasks.submit(title: "Calendar", prompt: "Tomorrow", id: task.id, homeTurn: next)
        await settle { !tasks.active }
        XCTAssertTrue(tasks.homeResults(for: first).isEmpty)
        XCTAssertEqual(tasks.homeResults(for: next).first?["reply"], "Tomorrow")
        _ = try tasks.submit(title: "Calendar", prompt: "Friday", id: task.id)
        await settle { !tasks.active }
        XCTAssertTrue(tasks.homeResults(for: next).isEmpty)
    }

    func testPersonalToolContentsDoNotEnterTheNextWorkerOrOrchestratorContext() async throws {
        let tasks = AssistantTasks()
        tasks.run = { _, event in
            event(["id": "mail", "name": "mcp__system__mail", "input": ["body": "private input"], "result": "private mail"])
            return "A private appointment is at 12:00."
        }
        let turn = UUID()
        _ = try tasks.submit(title: "Mail", prompt: "Read my mail", homeTurn: turn)
        await settle { !tasks.active }
        XCTAssertEqual(tasks.homeResults(for: turn).first?["reply"], "A private appointment is at 12:00.")
        XCTAssertTrue(tasks.homeResults(for: UUID()).isEmpty)
        XCTAssertTrue(tasks.homeResults(for: nil).isEmpty)
        XCTAssertFalse(tasks.digest().contains("private appointment"))
        XCTAssertFalse(WebSurface.json(tasks.items[0].contextPayload).contains("private appointment"))
        XCTAssertFalse(WebSurface.json(tasks.items[0].history).contains("private appointment"))
        XCTAssertFalse(WebSurface.json(tasks.items[0].tools).contains("private mail"))
        XCTAssertFalse(WebSurface.json(tasks.items[0].tools).contains("private input"))
        let report = AssistantTasks.Report(tasks.items[0])
        tasks.expirePersonalResults()
        XCTAssertTrue(tasks.homeResults(for: turn).isEmpty)
        XCTAssertFalse(tasks.items[0].reply.contains("private appointment"))
        XCTAssertEqual(report.reply, "A private appointment is at 12:00.", "The one-time spoken report survives later context redaction.")
    }
}
