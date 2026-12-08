import XCTest
@testable import Sayzen

final class AgentPlanTests: XCTestCase {
    func testClaudeTodoWriteReplacesTheList() throws {
        let steps = try XCTUnwrap(AgentPlan.claude(tool: "TodoWrite", input: ["todos": [
            ["content": "Read the failing test", "status": "completed"],
            ["content": "Fix the date parser", "status": "in_progress"],
            ["content": "Run the suite", "status": "pending"],
        ]], current: []))
        XCTAssertEqual(steps.map { $0["status"] as? String }, ["completed", "in_progress", "pending"])
        XCTAssertEqual(AgentPlan.progress(steps), ["current": 2, "done": 1, "total": 3])
    }

    func testClaudeTaskToolsEditOneItemAtATime() throws {
        var steps = try XCTUnwrap(AgentPlan.claude(tool: "TaskCreate", input: ["subject": "First"], current: []))
        steps = try XCTUnwrap(AgentPlan.claude(tool: "TaskCreate", input: ["subject": "Second"], current: steps))
        steps = try XCTUnwrap(AgentPlan.claude(tool: "TaskUpdate", input: ["taskId": "1", "status": "completed"], current: steps))
        XCTAssertEqual(AgentPlan.progress(steps), ["current": 2, "done": 1, "total": 2])
        steps = try XCTUnwrap(AgentPlan.claude(tool: "TaskUpdate", input: ["taskId": "2", "status": "deleted"], current: steps))
        XCTAssertEqual(steps.count, 1)
        XCTAssertNil(AgentPlan.claude(tool: "Bash", input: ["command": "ls"], current: steps), "other tools leave the plan alone")
    }

    func testCodexPlanUpdates() {
        let steps = AgentPlan.codex([["step": "Inspect", "status": "completed"], ["step": "Patch", "status": "inProgress"], ["step": "Verify", "status": "pending"]])
        XCTAssertEqual(AgentPlan.progress(steps), ["current": 2, "done": 1, "total": 3])
    }

    func testProgressNeedsAPlanOfAtLeastTwoSteps() {
        XCTAssertNil(AgentPlan.progress([]))
        XCTAssertNil(AgentPlan.progress(AgentPlan.codex([["step": "Only", "status": "pending"]])))
        let finished = AgentPlan.codex([["step": "A", "status": "completed"], ["step": "B", "status": "completed"]])
        XCTAssertEqual(AgentPlan.progress(finished), ["current": 2, "done": 2, "total": 2], "a finished plan stays on its last step")
    }

    func testPlansAreBounded() {
        let long = (0..<200).map { ["step": String(repeating: "x", count: 500) + "\($0)", "status": "pending"] }
        let steps = AgentPlan.codex(long)
        XCTAssertEqual(steps.count, AgentPlan.limit)
        XCTAssertEqual((steps[0]["title"] as? String)?.count, 200)
    }
}
