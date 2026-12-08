import XCTest
@testable import Sayzen

@MainActor final class BackgroundAudioTests: XCTestCase {
    func testLeaseRestoresOnceAndDoesNotRetargetOrClobberManualVolume() {
        let left = OutputVolumePoint(device: 100, uid: "fixture-output", channel: 1)
        let right = OutputVolumePoint(device: 100, uid: "fixture-output", channel: 2)
        var values: [OutputVolumePoint: Float] = [left: 0.8, right: 0.6]
        var writes = 0
        var points = [left, right]
        let audio = BackgroundAudio(points: { points }, read: { values[$0] }, write: { values[$0] = $1; writes += 1; return true })
        audio.update(recording: true, enabled: true)
        XCTAssertEqual(values[left]!, 0.16, accuracy: 0.001)
        XCTAssertEqual(values[right]!, 0.12, accuracy: 0.001)
        audio.update(recording: true, enabled: true)
        XCTAssertEqual(writes, 2)
        values[right] = 0.4 // The user changes one channel while recording.
        points = [] // Default device changes; the original device still owns its lease.
        audio.update(recording: false, enabled: true)
        XCTAssertEqual(values[left], 0.8)
        XCTAssertEqual(values[right], 0.4)
        audio.restore(); XCTAssertEqual(writes, 3)
    }
    func testDisabledAndFailedOutputNeverAcquireLease() {
        let point = OutputVolumePoint(device: 100, uid: "fixture", channel: 0)
        var writes = 0
        let audio = BackgroundAudio(points: { [point] }, read: { _ in 0.5 }, write: { _, _ in writes += 1; return false })
        audio.update(recording: true, enabled: false); XCTAssertEqual(writes, 0)
        audio.update(recording: true, enabled: true); XCTAssertEqual(writes, 1)
        audio.restore(); XCTAssertEqual(writes, 1)
    }
    /// A device that rounds to its own volume steps keeps something other than what was asked; restoring still
    /// recognises its own change.
    func testAQuantisingDeviceIsStillRestored() {
        let point = OutputVolumePoint(device: 100, uid: "fixture-steps", channel: 0)
        var values: [OutputVolumePoint: Float] = [point: 0.75]
        let audio = BackgroundAudio(points: { [point] }, read: { values[$0] }, write: { values[$0] = ($1 * 16).rounded() / 16; return true })
        audio.update(recording: true, enabled: true)
        XCTAssertEqual(values[point]!, 0.125, accuracy: 0.0001, "0.15 asked, a 1/16 step kept")
        audio.update(recording: false, enabled: true)
        XCTAssertEqual(values[point]!, 0.75, accuracy: 0.0001)
    }
}
