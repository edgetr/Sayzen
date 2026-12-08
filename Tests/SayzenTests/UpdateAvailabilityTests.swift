import Foundation
import XCTest
@testable import Sayzen

/// The sidebar's update states: what each step of an update shows, and when Sayzen asks quietly. No network, no Sparkle.
@MainActor
final class UpdateAvailabilityTests: XCTestCase {
    func testAFoundUpdateIsReportedOnceAndOnlyAnOfferIsClearedByANewerCheck() {
        let availability = UpdateAvailability()
        var changes = 0
        availability.onChange = { _ in changes += 1 }
        availability.found(version: " 1.0.1 "); availability.found(version: "1.0.1")
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(availability.status, .init(phase: .available, version: "1.0.1"))
        availability.notFound()
        XCTAssertEqual(availability.status, .none)
        // Downloading keeps the version; the same version found again doesn't undo it; an ended session clears it.
        availability.found(version: "1.0.5"); availability.downloading(0.4); availability.found(version: "1.0.5")
        XCTAssertEqual(availability.status.phase, .downloading)
        XCTAssertEqual(availability.status.version, "1.0.5")
        availability.sessionEnded()
        XCTAssertEqual(availability.status, .none)
        // A downloaded update stays offered whatever comes after.
        availability.ready(version: "1.0.5")
        availability.notFound(); availability.sessionEnded(); availability.checking()
        XCTAssertEqual(availability.status.phase, .ready)
    }

    /// Check for Updates…: "Checking", then "Up to date" or a failure for a few seconds, then nothing.
    func testCheckingUpToDateAndFailureClearThemselves() {
        let availability = UpdateAvailability()
        var pending: [@MainActor () -> Void] = []
        availability.clearAfter = { _, work in pending.append(work) }
        availability.checking(); availability.upToDate()
        XCTAssertEqual(availability.status.phase, .current)
        pending.removeFirst()()
        XCTAssertEqual(availability.status, .none)
        availability.found(version: "1.0.5"); availability.downloading(0.2); availability.failed("The network went away.")
        XCTAssertEqual(availability.status.phase, .failed)
        XCTAssertEqual(availability.status.version, "1.0.5")
        pending.removeFirst()()
        XCTAssertEqual(availability.status, .none)
    }

    /// Someone two releases behind reads both releases' notes, newest first, and none they already have.
    func testNotesShowEveryReleaseNewerThanTheInstalledOneAsPlainText() {
        let html = "<h2>Sayzen 1.0.4</h2>\n<h3>Settings</h3>\n<ul><li>Words &amp; <b>phrases</b></li><li>  </li></ul>\n<h2>Sayzen 1.0.3</h2>\n<p>Open it\n  via <a href=\"x\">Settings</a>.</p><script>alert(1)</script>\n<h2>Sayzen 1.0.2</h2>\n<ul><li>New icon</li></ul>"
        let blocks = ReleaseNotes.parse(html)
        XCTAssertEqual(ReleaseNotes.since("1.0.2", blocks), [
            .init(kind: .version, text: "1.0.4"), .init(kind: .heading, text: "Settings"), .init(kind: .item, text: "Words & phrases"),
            .init(kind: .version, text: "1.0.3"), .init(kind: .text, text: "Open it via Settings."),
        ])
        XCTAssertEqual(ReleaseNotes.since("1.0.2.1", blocks).filter { $0.kind == .version }.map(\.text), ["1.0.4", "1.0.3"], "a test build sits between releases")
        XCTAssertEqual(ReleaseNotes.parse(String(repeating: "<li>x</li>", count: 200)).count, ReleaseNotes.maxBlocks)
    }

    // MARK: Probe

    private final class FakeClock {
        var pending: [(delay: TimeInterval, work: @MainActor @Sendable () -> Void)] = []
        @MainActor func run() { let next = pending.removeFirst(); next.work() }
    }

    func testProbeWaitsAfterLaunchThenAsksRegularlyAndSkipsWhileSparkleIsBusy() {
        let clock = FakeClock()
        var busy = false, probes = 0
        let probe = UpdateProbe(canProbe: { !busy }, probe: { probes += 1 }, schedule: { clock.pending.append(($0, $1)) })
        probe.start(); probe.start()
        XCTAssertEqual(clock.pending.map(\.delay), [UpdateProbe.launchDelay], "one launch probe, off the launch path")
        clock.run()
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(clock.pending.map(\.delay), [UpdateProbe.interval])
        busy = true; clock.run()
        XCTAssertEqual(probes, 1, "no probe while Sparkle's window or a check is running")
        XCTAssertEqual(clock.pending.count, 1, "but it tries again later")
        probe.stop(); clock.run()
        XCTAssertTrue(clock.pending.isEmpty)
    }

    func testComingBackAsksAgainOnlyAfterAWhile() {
        var probes = 0, time = Date(timeIntervalSince1970: 0)
        var pending: [@MainActor @Sendable () -> Void] = []
        let probe = UpdateProbe(canProbe: { true }, probe: { probes += 1 }, schedule: { _, work in pending.append(work) }, now: { time })
        probe.returned()
        XCTAssertEqual(probes, 0, "nothing before the launch ask")
        probe.start(); pending.removeFirst()()
        time += 30; probe.returned()
        XCTAssertEqual(probes, 1, "half a minute later is too soon")
        time += UpdateProbe.returnInterval; probe.returned()
        XCTAssertEqual(probes, 2)
    }
}

/// The update feed comes from Info.plist, or from the local test feed; any other address in the defaults is ignored.
final class UpdateFeedTests: XCTestCase {
    func testOnlyThePublishedOrTheLocalTestFeedIsUsed() throws {
        let published = "https://github.com/edgetr/sayzen-releases/releases/latest/download/appcast.xml"
        XCTAssertEqual(AppUpdater.feedURL(override: nil, bundled: published), published)
        XCTAssertEqual(AppUpdater.feedURL(override: "https://updates.example.invalid/appcast.xml", bundled: published), published)
        XCTAssertEqual(AppUpdater.feedURL(override: "http://127.0.0.1:9999/appcast.xml", bundled: published), published)
        XCTAssertEqual(AppUpdater.feedURL(override: AppUpdater.testFeed, bundled: published), AppUpdater.testFeed)
        // The script's feed is the one this allows.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("scripts/test-update.mjs"), encoding: .utf8)
        XCTAssertTrue(script.contains("const PORT = 8765") && script.contains("http://127.0.0.1:${PORT}/appcast.xml"))
    }
}
