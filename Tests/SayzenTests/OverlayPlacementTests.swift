import Foundation
import XCTest
@testable import Sayzen

/// Which display the pill and island use, where they sit, and how a closing island lets go of its display.
final class OverlayPlacementTests: XCTestCase {
    func testANewDictationTakesItsDisplayWhileTheLeavingIslandKeepsItsOwn() {
        var lease = OverlayScreenLease<String>()
        lease.beginIfNeeded(turn: "command-A", busy: true, command: true) { "display-A" }
        // The completed command still owns its display even if the pointer moves.
        lease.beginIfNeeded(turn: "command-A", busy: false, command: true) { "display-B" }
        lease.finishIdle(commandVisible: true)
        lease.beginIfNeeded(turn: "dictation-B", busy: true, command: false) { "display-B" }
        XCTAssertEqual(lease.activeScreen, "display-B")
        XCTAssertEqual(lease.commandScreen, "display-A")
        lease.commandLeft(operationBusy: true)
        XCTAssertNil(lease.commandScreen)
        lease.finishIdle(commandVisible: false)
        XCTAssertNil(lease.activeScreen)
    }

    func testTheIslandGrowsDownFromTheNotchCenteredAndBounded() {
        for (input, expected): (CGFloat, CGFloat) in [(0, 32), (100.5, 101), (900, 480), (.nan, 480)] {
            XCTAssertEqual(CommandPlacement.height(input), expected)
        }
        let display = NSRect(x: -1800, y: 200, width: 1800, height: 1169)
        let expanded = CommandPlacement.frame(screenFrame: display, requestedHeight: 255.5)
        XCTAssertEqual(expanded.midX, display.midX)
        XCTAssertEqual(expanded.maxY, display.maxY)
        let visible = NSRect(x: 100, y: 40, width: 1400, height: 860)
        XCTAssertEqual(SpeakingPlacement.frame(visibleFrame: visible, verticalOffset: 2000).maxY, visible.maxY)
    }
}

/// The island's leave animation: the page acknowledges it, or a deadline hides it, exactly once and only for its own presentation.
@MainActor final class CommandLeaveAcknowledgementTests: XCTestCase {
    func testAcknowledgementHidesOnceAndTheDeadlineIsTheFallback() async {
        let clock = LeaveClock(), owner = CommandLeaveAcknowledgement(sleep: { try await clock.sleep($0) })
        var hidden = [String]()
        let id = owner.begin { hidden.append($0) }
        await waitForSleep(clock)
        XCTAssertTrue(owner.acknowledge(id))
        XCTAssertFalse(owner.acknowledge(id))
        await clock.release(0); await drain()
        XCTAssertEqual(hidden, [id], "the later deadline hides nothing more")
        let fallback = owner.begin { hidden.append($0) }
        await waitForSleep(clock, count: 2)
        await clock.release(1); await drain()
        XCTAssertEqual(hidden, [id, fallback], "without an acknowledgement the deadline hides it")
    }

    func testAnOldCloseCannotReleaseTheDisplayOfANewerCommand() async {
        let clock = LeaveClock(), owner = CommandLeaveAcknowledgement(sleep: { try await clock.sleep($0) })
        var lease = OverlayScreenLease<String>()
        lease.beginIfNeeded(turn: "old-command", busy: true, command: true) { "display-A" }
        let old = owner.begin { _ in lease.commandLeft(operationBusy: false) }
        await waitForSleep(clock)
        // Wake the old timer, then invalidate on this actor before it can run.
        await clock.take(0)?.resume()
        owner.invalidate()
        lease.beginIfNeeded(turn: "new-command", busy: true, command: true) { "display-B" }
        XCTAssertFalse(owner.acknowledge(old))
        await drain()
        XCTAssertEqual(lease.commandScreen, "display-B")
    }

    private func waitForSleep(_ clock: LeaveClock, count: Int = 1) async {
        for _ in 0..<200 { if await clock.count >= count { return }; await Task.yield() }
        XCTFail("The injected timeout was not scheduled")
    }
    private func drain() async { for _ in 0..<40 { await Task.yield() } }
}

private actor LeaveClock {
    private var waits: [CheckedContinuation<Void, Error>?] = []
    private(set) var count = 0
    func sleep(_ duration: Duration) async throws { count += 1; try await withCheckedThrowingContinuation { waits.append($0) } }
    func release(_ index: Int) { take(index)?.resume() }
    func take(_ index: Int) -> CheckedContinuation<Void, Error>? {
        guard waits.indices.contains(index), let wait = waits[index] else { return nil }
        waits[index] = nil; return wait
    }
}
