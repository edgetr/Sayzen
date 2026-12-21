import XCTest
@testable import Sayzen

final class MacAccessGuideTests: XCTestCase {
    func testSystemSettingsNames() {
        func pane(_ major: Int, _ minor: Int) -> MacAccessPane {
            MacAccessPane.pane(for: .init(majorVersion: major, minorVersion: minor, patchVersion: 0))
        }
        XCTAssertEqual(pane(26, 6), .accessibility)
        XCTAssertEqual(pane(27, 0), .device)
        XCTAssertEqual(pane(27, 2), .device)
        XCTAssertEqual(pane(27, 3), .override)
        XCTAssertEqual(pane(28, 0), .override)
    }

    func testNoRepeatedReminderUntilAccessIsRestored() throws {
        let name = "test.shortcut-notice.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertTrue(ShortcutNotice.take(in: defaults))
        XCTAssertFalse(ShortcutNotice.take(in: try XCTUnwrap(UserDefaults(suiteName: name))))
        ShortcutNotice.restored(in: defaults)
        XCTAssertTrue(ShortcutNotice.take(in: defaults))
    }

    @MainActor func testGuideFitsBesideSettingsAndStaysOnTheSameDisplay() {
        let size = CGSize(width: 268, height: 310)
        let screen = CGRect(x: -1920, y: 100, width: 1920, height: 1010)
        for window in [CGRect(x: -1385, y: 210, width: 740, height: 827),
                       CGRect(x: -760, y: 1020, width: 740, height: 130),
                       CGRect(x: -1900, y: 40, width: 740, height: 220)] {
            let frame = MacAccessGuide.frame(beside: window, size: size, in: screen)
            XCTAssertTrue(screen.contains(frame))
            XCTAssertFalse(frame.intersects(window))
        }
        let small = CGRect(x: 0, y: 0, width: 1024, height: 690)
        let frame = MacAccessGuide.frame(beside: small, size: size, in: small)
        XCTAssertTrue(small.contains(frame))
        XCTAssertLessThan(frame.maxX, small.midX)
    }
}
