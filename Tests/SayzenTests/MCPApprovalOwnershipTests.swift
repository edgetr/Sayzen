import Foundation
import XCTest
@testable import Sayzen

/// Inert builtin handlers only: no process, provider, user profile or network.
@MainActor final class MCPApprovalOwnershipTests: XCTestCase {
    @MainActor private final class Fixture {
        let directory: URL
        let runtime: MCPRuntime
        var pending: [String: String] = [:]
        var payloads: [[String: Any]] = []
        var executed: [String] = []
        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-owned-approval-\(UUID())",isDirectory:true)
            runtime = MCPRuntime(directory:directory,approvalTimeout:2)
            runtime.registerBuiltin(server:"fixture",name:"inert",title:"Inert fixture",description:"No effects",inputSchema:["type":"object","properties":[:]]) { [weak self] arguments in
                let value = arguments["value"] as? String ?? ""
                self?.executed.append(value)
                return value
            }
            runtime.eventSink = { [weak self] event,payload in
                guard event == "command-tool-approval-requested",
                      let id = payload["requestId"] as? String,
                      let value = (payload["arguments"] as? [String:Any])?["value"] as? String else { return }
                self?.pending[value] = id
                self?.payloads.append(payload)
            }
        }
        func call(_ value: String, owner: UUID? = nil) -> Task<String,Error> {
            Task { try await runtime.callTool(name:"mcp__fixture__inert",arguments:["value":value],operationID:owner) }
        }
        func waitFor(_ count: Int) async throws {
            for _ in 0..<100 {
                if pending.count >= count { return }
                try await Task.sleep(for:.milliseconds(5))
            }
            XCTFail("Owned approval fixture did not reach its bounded wait")
        }
        func respond(_ value: String) async throws {
            let id = try XCTUnwrap(pending[value])
            _ = try await runtime.invoke("respond_mcp_tool_approval",args:["requestId":id,"decision":"allow_once"])
        }
        func close() {
            runtime.shutdown()
            try? FileManager.default.removeItem(at:directory)
        }
    }

    func testCancellationIsExactOperationScopedAndPreservesUnownedApprovals() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let old = UUID(), newer = UUID()
        let oldA = fixture.call("old-a",owner:old), oldB = fixture.call("old-b",owner:old)
        let newTask = fixture.call("new",owner:newer), unowned = fixture.call("unowned")
        try await fixture.waitFor(4)
        XCTAssertTrue(fixture.runtime.hasPendingApproval(operationID:old))
        XCTAssertTrue(fixture.runtime.hasPendingApproval(operationID:newer))
        XCTAssertFalse(fixture.runtime.hasPendingApproval(operationID:UUID()))
        XCTAssertEqual(fixture.runtime.cancelPendingApprovals(operationID:old),2)
        XCTAssertFalse(fixture.runtime.hasPendingApproval(operationID:old))
        XCTAssertTrue(fixture.runtime.hasPendingApproval(operationID:newer))
        XCTAssertEqual(fixture.runtime.cancelPendingApprovals(operationID:old),0)
        for task in [oldA,oldB] {
            do { _ = try await task.value; XCTFail("Cancelled operation executed") } catch is CancellationError { }
        }
        for value in ["old-a","old-b"] {
            do { try await fixture.respond(value); XCTFail("Late decision resumed a cancelled approval") } catch MCPRuntimeError.unavailable { }
        }
        XCTAssertTrue(fixture.executed.isEmpty)
        try await fixture.respond("new"); try await fixture.respond("unowned")
        let newResult = try await newTask.value, unownedResult = try await unowned.value
        XCTAssertEqual(newResult,"new")
        XCTAssertEqual(unownedResult,"unowned")
        XCTAssertEqual(Set(fixture.executed),["new","unowned"])
        XCTAssertTrue(fixture.payloads.allSatisfy { $0["operationID"] == nil && $0["operationId"] == nil },"Ownership is local metadata, not an added frontend field")
    }

    func testTaskCancellationAndExplicitCancellationConsumeContinuationOnce() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let owner = UUID(), task = fixture.call("race",owner:UUID())
        // This unrelated owner cannot cancel a pending approval.
        try await fixture.waitFor(1)
        XCTAssertEqual(fixture.runtime.cancelPendingApprovals(operationID:owner),0)
        task.cancel()
        do { _ = try await task.value; XCTFail("Task cancellation executed") } catch is CancellationError { }
        try await Task.sleep(for:.milliseconds(5))
        XCTAssertEqual(fixture.runtime.cancelPendingApprovals(operationID:owner),0)
        do { try await fixture.respond("race"); XCTFail("Late response accepted") } catch MCPRuntimeError.unavailable { }
        XCTAssertTrue(fixture.executed.isEmpty)

        let second = fixture.call("explicit",owner:owner)
        try await fixture.waitFor(2)
        second.cancel()
        _ = fixture.runtime.cancelPendingApprovals(operationID:owner)
        do { _ = try await second.value; XCTFail("Double cancellation executed") } catch is CancellationError { }
        XCTAssertEqual(fixture.runtime.cancelPendingApprovals(operationID:owner),0)
        XCTAssertFalse(fixture.runtime.hasPendingApproval(operationID:owner))
    }

    func testAcceptedApprovalIsNoLongerPendingAndCannotBeCancelledAgain() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let owner = UUID(), task = fixture.call("accepted",owner:owner)
        try await fixture.waitFor(1)
        try await fixture.respond("accepted")
        XCTAssertFalse(fixture.runtime.hasPendingApproval(operationID:owner))
        XCTAssertEqual(fixture.runtime.cancelPendingApprovals(operationID:owner),0)
        let result = try await task.value
        XCTAssertEqual(result,"accepted")
        XCTAssertEqual(fixture.executed,["accepted"])
        fixture.runtime.shutdown()
        XCTAssertEqual(fixture.runtime.cancelPendingApprovals(operationID:owner),0)
    }
}
