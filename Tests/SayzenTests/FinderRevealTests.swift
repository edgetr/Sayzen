import Foundation
import XCTest
@testable import Sayzen

/// File paths in island answers open in Finder: only absolute or ~ paths, the nearest existing folder for a file
/// that is gone, and never anything that isn't a path.
final class FinderRevealTests: XCTestCase {
    func testPathsResolveToWhatExists() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-reveal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Documents/move log.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: file)
        XCTAssertEqual(FinderReveal.target(file.path)?.path, file.standardizedFileURL.path)
        XCTAssertEqual(FinderReveal.target(file.absoluteString)?.path, file.standardizedFileURL.path, "file:// URLs too")
        XCTAssertEqual(FinderReveal.target("  \(file.path)\n")?.path, file.standardizedFileURL.path)
        // Gone: its folder.
        XCTAssertEqual(FinderReveal.target(root.appendingPathComponent("Documents/gone/x.json").path)?.path,
                       file.deletingLastPathComponent().standardizedFileURL.path)
        // ~ is the home folder given.
        XCTAssertEqual(FinderReveal.target("~/Documents/move log.json", home: root.path)?.path, file.standardizedFileURL.path)
        for value in ["", "relative/path.txt", "https://example.com/a", "~other/x", "/tmp/\0x"] { XCTAssertNil(FinderReveal.target(value), value) }
    }
}
