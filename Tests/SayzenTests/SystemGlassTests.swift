import XCTest
@testable import Sayzen

/// The pages' glass follows System Settings › Appearance › Liquid Glass, Reduce Transparency and Increase Contrast.
final class SystemGlassTests: XCTestCase {
    func testTheSliderIsReadClampedAndMovesEveryValueSteadily() {
        for (stored, tint) in [(NSNumber(value: 0.25) as Any?, 0.25), ("0.5", 0.5), (NSNumber(value: 3), 1), (nil, 0), (NSNumber(value: true), 0), (NSNumber(value: Double.nan), 0)] {
            XCTAssertEqual(SystemGlass.tint(stored), tint, "\(String(describing: stored))")
        }
        let clear = SystemGlass(tint: 0).look, tinted = SystemGlass(tint: 1).look, middle = SystemGlass(tint: 0.5).look
        for key in [\SystemGlass.Look.fill, \.panel, \.wash, \.blur, \.saturate, \.rim] {
            XCTAssertEqual(middle[keyPath: key], (clear[keyPath: key] + tinted[keyPath: key]) / 2, accuracy: 1e-9)
        }
        let solid = SystemGlass(tint: 0.5, reduceTransparency: true).look
        XCTAssertTrue(solid.solid && solid.blur == 0, "Reduce Transparency is solid")
        XCTAssertLessThanOrEqual(SystemGlass(tint: 1, increaseContrast: true).look.fill, 1, "more contrast never goes past solid")
    }

    @MainActor func testAnUnchangedSettingSerializesTheSameSoPagesAreNotRepainted() {
        XCTAssertEqual(WebSurface.json(SystemGlass(tint: NSNumber(value: Float(0.3))).payload), WebSurface.json(SystemGlass(tint: "0.3").payload))
    }

    @MainActor func testTheWindowIsPaperUntilThePagePlacesTheSystemsOwnGlass() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Native glass needs macOS 26") }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 700), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        let glass = WindowGlass(page: NSView())
        glass.attach(to: window, paper: .red)
        XCTAssertTrue(window.isOpaque)
        glass.apply(["sidebar": ["x": 8, "y": 8, "width": 236, "height": 684, "radius": 18]])
        XCTAssertFalse(window.isOpaque, "the desktop shows through the glass")
        let placed = try XCTUnwrap(glass.view.subviews.first?.subviews.first?.subviews.first as? NSGlassEffectView)
        // Sayzen leaves the system's look alone: no tint and the regular style, so the person's setting applies.
        XCTAssertNil(placed.tintColor)
        XCTAssertEqual(placed.style, .regular)
        glass.apply([:])
        XCTAssertTrue(window.isOpaque, "a page with no sidebar goes back to paper")
    }

    func testShapesFromThePageAreValidatedAndRoundedAsCapsules() {
        XCTAssertEqual(WindowGlass.shape(["x": 0, "y": 0, "width": 100, "height": 40, "radius": 90])?.radius, 20, "past half the short side is a capsule")
        XCTAssertNil(WindowGlass.shape(["x": 0, "y": 0, "width": 0, "height": 40, "radius": 8]))
        XCTAssertEqual(VoiceGlass.shape(["x": 232, "y": 120.5, "width": 176, "height": 42, "opacity": 0.5])?.frame, NSRect(x: 232, y: 120.5, width: 176, height: 42))
        for invalid: Any? in [nil, ["x": 0, "y": 0, "width": 176, "height": 42, "opacity": 0], ["x": "0", "y": 0, "width": 176, "height": 42]] {
            XCTAssertNil(VoiceGlass.shape(invalid), "gone, invisible or malformed shapes hide their glass")
        }
        XCTAssertEqual(VoiceGlass.cornerRadius(NSRect(x: 0, y: 0, width: 46, height: 49.5)), 23, "a short word's bubble stays round")
    }
}
