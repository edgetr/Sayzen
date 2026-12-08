import Foundation
import XCTest
@testable import Sayzen

/// The microphone-startup deadline, with an injected sleeper: one timeout per operation, never for a stale one.
@MainActor final class CaptureStartupWatchdogTests: XCTestCase {
    func testSequentialDeadlinesProduceASingleOwnedTimeoutUnlessInputArrives() async {
        let clock = StartupFixtureClock(), policy = CaptureStartupWatchdog(sleep: clock.sleep)
        let operation = UUID(); var timeouts: [UUID] = []
        policy.start(operation: operation, admitTimeout: { _ in true }, timedOut: { timeouts.append($0) })
        await advanceToAdmission(clock)
        XCTAssertEqual(timeouts, [operation])
        XCTAssertEqual(clock.requested, [.milliseconds(800), .milliseconds(700), .milliseconds(4_500)])
        policy.receivedInputCallback(operation: operation); policy.cancel(operation: operation)
        XCTAssertEqual(timeouts, [operation])
        // An input callback while it waits prevents the timeout.
        let quiet = StartupFixtureClock(), received = CaptureStartupWatchdog(sleep: quiet.sleep)
        received.start(operation: operation, admitTimeout: { _ in true }, timedOut: { _ in XCTFail("Input arrived in time") })
        await quiet.waitForCount(1); quiet.resumeFirst(); await drain()
        await quiet.waitForCount(1)
        received.receivedInputCallback(operation: operation)
        quiet.resumeAll(); await drain()
    }

    func testOldCallbackOrCancellationCannotClearTheReplacementDeadline() async {
        let clock = StartupFixtureClock(), policy = CaptureStartupWatchdog(sleep: clock.sleep)
        let old = UUID(), fresh = UUID(); var timeouts: [UUID] = []
        policy.start(operation: old, admitTimeout: { _ in XCTFail("Stale admission"); return true }, timedOut: { timeouts.append($0) })
        await clock.waitForCount(1)
        let oldSleeps = clock.takeAll()
        policy.start(operation: fresh, admitTimeout: { _ in true }, timedOut: { timeouts.append($0) })
        policy.receivedInputCallback(operation: old); policy.cancel(operation: old)
        oldSleeps.forEach { $0.resume() }; await drain()
        await advanceToAdmission(clock)
        XCTAssertEqual(timeouts, [fresh])
    }

    func testAStopDuringAPendingAdmissionFencesItsLateReply() async {
        let clock = StartupFixtureClock(), policy = CaptureStartupWatchdog(sleep: clock.sleep), gate = StartupAdmissionGate()
        let operation = UUID()
        policy.start(operation: operation, admitTimeout: { _ in await gate.wait() }, timedOut: { _ in XCTFail("Stopped before admission") })
        await advanceToAdmission(clock); await gate.waitUntilEntered()
        policy.cancel(operation: operation)
        gate.resume(true); await drain()
    }

    private func advanceToAdmission(_ clock: StartupFixtureClock) async {
        for _ in 0..<3 { await clock.waitForCount(1); clock.resumeFirst(); await drain() }
    }
    private func drain() async { for _ in 0..<24 { await Task.yield() } }
}

@MainActor private final class StartupFixtureClock {
    private(set) var requested: [Duration] = []
    private var waits: [CheckedContinuation<Void, Error>] = []
    func sleep(_ duration: Duration) async throws {
        requested.append(duration)
        try await withCheckedThrowingContinuation { waits.append($0) }
    }
    func waitForCount(_ count: Int) async {
        for _ in 0..<200 where waits.count < count { await Task.yield() }
        XCTAssertEqual(waits.count, count)
    }
    func resumeFirst() { guard !waits.isEmpty else { return XCTFail("No fixture sleep") }; waits.removeFirst().resume() }
    func takeAll() -> [CheckedContinuation<Void, Error>] { defer { waits.removeAll() }; return waits }
    func resumeAll() { takeAll().forEach { $0.resume() } }
}

@MainActor private final class StartupAdmissionGate {
    private var continuation: CheckedContinuation<Bool, Never>?
    func wait() async -> Bool { await withCheckedContinuation { continuation = $0 } }
    func waitUntilEntered() async { for _ in 0..<200 where continuation == nil { await Task.yield() }; XCTAssertNotNil(continuation) }
    func resume(_ value: Bool) { continuation?.resume(returning: value); continuation = nil }
}
