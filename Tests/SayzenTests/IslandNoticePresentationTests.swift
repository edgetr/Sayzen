import Foundation
import XCTest
@testable import Sayzen

/// Agent notices in the island: one at a time, never over a voice turn, and a stale acknowledgement never touches its successor.
@MainActor final class IslandNoticePresentationTests: XCTestCase {
    private func notice(_ task: String = "task-1") -> [String: Any] {
        ["agent": "claude", "taskId": task, "agentName": "Claude Code", "appName": "Claude",
         "outcome": "finished", "line": "Owned fixture completed", "canOpen": true, "autoHideMs": 20_000]
    }

    func testNoticesQueueUntilVoiceAndSurfaceAreFreeThenShowBeforeMeasurement() throws {
        let fixture = Fixture(), owner = fixture.owner
        let first = try XCTUnwrap(owner.submit(notice()))
        _ = try XCTUnwrap(owner.submit(notice("task-2")))
        owner.setAvailability(voiceBusy: true, surfaceReady: true)
        owner.setAvailability(voiceBusy: false, surfaceReady: false)
        XCTAssertTrue(fixture.order.isEmpty)
        owner.setAvailability(voiceBusy: false, surfaceReady: true)
        XCTAssertEqual(owner.currentID, first)
        XCTAssertEqual(fixture.order, ["show:\(first):32.0", "island-notice-show"], "the panel is placed before the page is told")
        XCTAssertTrue(owner.ready(id: first, height: 210))
        XCTAssertEqual(owner.phase, .shown)
        XCTAssertEqual(fixture.order.count, 3, "native ready resizes without repeating the page's show")
        XCTAssertFalse(owner.ready(id: first, height: 220))
    }

    func testStaleOrInvalidAcknowledgementsCannotHideOrResizeTheSuccessor() throws {
        let fixture = Fixture(), owner = fixture.owner
        owner.setAvailability(voiceBusy: false, surfaceReady: true)
        let first = try XCTUnwrap(owner.submit(notice()))
        let second = try XCTUnwrap(owner.submit(notice("task-2")))
        XCTAssertTrue(owner.ready(id: first, height: 180))
        XCTAssertTrue(owner.ended(id: first))
        XCTAssertEqual(owner.currentID, second)
        for invalid in [first, .nan, .infinity, -1, second + 0.5] {
            XCTAssertFalse(owner.ready(id: invalid, height: 200) || owner.resize(id: invalid, height: 200) || owner.ended(id: invalid))
        }
        for height in [Double.nan, .infinity, -1, 0] { XCTAssertFalse(owner.ready(id: second, height: height)) }
        XCTAssertEqual(fixture.hides, [first])
        XCTAssertTrue(owner.ready(id: second, height: 190) && owner.ended(id: second))
        XCTAssertEqual(fixture.hides, [first, second])
    }

    func testAVoiceTurnDismissesTheVisibleNoticeWithoutRequeueingItOrLettingItsAckHideTheCommand() throws {
        let fixture = Fixture(), owner = fixture.owner
        owner.setAvailability(voiceBusy: false, surfaceReady: true)
        let old = try XCTUnwrap(owner.submit(notice()))
        let queued = try XCTUnwrap(owner.submit(notice("task-2")))
        XCTAssertTrue(owner.ready(id: old, height: 180))
        owner.setAvailability(voiceBusy: true, surfaceReady: true)
        XCTAssertNil(owner.currentID)
        XCTAssertEqual(owner.queuedCount, 1)
        XCTAssertFalse(owner.ended(id: old) || owner.resize(id: old, height: 400))
        XCTAssertEqual(fixture.hides, [old])
        owner.setAvailability(voiceBusy: false, surfaceReady: true)
        XCTAssertEqual(owner.currentID, queued)
    }

    func testAContinuationTransfersTheShownCardWithoutHidingItOrShowingTheNext() throws {
        let fixture = Fixture(), owner = fixture.owner
        owner.setAvailability(voiceBusy: false, surfaceReady: true)
        let first = try XCTUnwrap(owner.submit(notice()))
        let second = try XCTUnwrap(owner.submit(notice("task-2")))
        XCTAssertNil(owner.continueCurrent(id: first), "an unmeasured notice cannot own a follow-up")
        XCTAssertTrue(owner.ready(id: first, height: 180))
        var continuation: [String: Any]?
        owner.eventSink = { event, payload in
            guard event == "island-notice-continue" else { return }
            XCTAssertFalse(owner.ended(id: first), "a reentrant acknowledgement cannot hide a transferring panel")
            continuation = payload
        }
        let returned = try XCTUnwrap(owner.continueCurrent(id: first, turns: [["answer": "Prior owned answer"], ["answer": "", "card": ["id": first]]]))
        XCTAssertEqual(returned["taskId"] as? String, "task-1")
        XCTAssertTrue(fixture.hides.isEmpty)
        let turns = try XCTUnwrap(continuation?["turns"] as? [[String: Any]])
        XCTAssertEqual((turns.last?["card"] as? [String: Any])?["agent"] as? String, "claude", "the caller's history cannot replace the current card")
        _ = owner.submit(notice("task-3"))
        XCTAssertNil(owner.currentID, "pending notices cannot steal the transferred panel")
        owner.setAvailability(voiceBusy: true, surfaceReady: true)
        owner.setAvailability(voiceBusy: false, surfaceReady: true)
        XCTAssertEqual(owner.currentID, second)
    }

    func testThePayloadIsASafeSnapshotThatKeepsTheNoticesIdentity() throws {
        var invalid = notice(); invalid["agent"] = "other"
        XCTAssertNil(IslandNoticePresentation().submit(invalid), "an unknown agent is refused")
        let fixture = Fixture(), owner = fixture.owner
        var value = notice(); value["id"] = "ignored"
        let id = try XCTUnwrap(owner.submit(value))
        owner.payloadContext = { ["notchWidth": 200, "notice": ["id": -1], "invalid": Double.nan] }
        owner.setAvailability(voiceBusy: false, surfaceReady: true)
        let payload = try XCTUnwrap(fixture.events.last)
        XCTAssertEqual((payload["notice"] as? [String: Any])?["id"] as? Double, id, "context cannot replace the notice's identity")
        XCTAssertTrue(JSONSerialization.isValidJSONObject(payload))
    }

    @MainActor private final class Fixture {
        let owner = IslandNoticePresentation()
        var hides: [Double] = []
        var events: [[String: Any]] = []
        var order: [String] = []
        init() {
            owner.onShow = { [weak self] notice, height in self?.order.append("show:\(notice["id"] as? Double ?? -1):\(height)") }
            owner.onHide = { [weak self] in self?.hides.append($0) }
            owner.eventSink = { [weak self] event, payload in self?.events.append(payload); self?.order.append(event) }
        }
    }
}
