import Foundation
import XCTest
@testable import Sayzen

/// Which app a media provider name stands for: a validated name matched against app bundles, never a fixed map.
final class ProviderAppIconTests: XCTestCase {
    func testProviderNamesAreValidatedAsApplicationStems() {
        XCTAssertEqual(ProviderAppIcon.validatedName("  Music \n"), "Music")
        XCTAssertEqual(ProviderAppIcon.validatedName("third.party App"), "third.party App")
        for name in ["", "  ", ".hidden", "/Applications/Music.app", "..", "app:name", "app\\name", "app\u{0}name", "app\nname", String(repeating: "a", count: 61)] { XCTAssertNil(ProviderAppIcon.validatedName(name), name) }
    }

    func testNestedAppsAreFoundByStemInRootOrder() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let first = base.appendingPathComponent("first"), second = base.appendingPathComponent("second")
        try makeApp(first.appendingPathComponent("Utilities/Fixture Podcast.app"), bundleID: "com.fixture.podcast", displayName: "Different Display Name")
        try makeApp(first.appendingPathComponent("Fixture Player.app"), bundleID: "com.fixture.first")
        try makeApp(second.appendingPathComponent("Fixture Player.app"), bundleID: "com.fixture.second")
        let podcast = await ProviderAppIcon.bundleIdentifier(for: " fixture PODCAST ", applicationRoots: [first])
        XCTAssertEqual(podcast, "com.fixture.podcast")
        let display = await ProviderAppIcon.bundleIdentifier(for: "Different Display Name", applicationRoots: [first])
        XCTAssertNil(display, "only the bundle's file name counts")
        let player = await ProviderAppIcon.bundleIdentifier(for: "Fixture Player", applicationRoots: [first, second])
        XCTAssertEqual(player, "com.fixture.first")
    }

    private func makeApp(_ url: URL, bundleID: String, displayName: String? = nil) throws {
        let contents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info = ["CFBundleIdentifier": bundleID, "CFBundlePackageType": "APPL"]
        if let displayName { info["CFBundleDisplayName"] = displayName }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
    }
}
