import XCTest
@testable import Sayzen

/// The bundled pages' scheme: hashed assets are kept in memory and may be cached, pages never, and the policy and the
/// path check hold whether a file came from disk or from memory.
final class BundledWebSchemeTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-scheme-\(UUID().uuidString)", isDirectory: true)
        let assets = root.appendingPathComponent("app/assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        try Data("<!doctype html>".utf8).write(to: root.appendingPathComponent("app/index.html"))
        try Data("window.theme=1".utf8).write(to: root.appendingPathComponent("app/theme.js"))
        try Data("console.log(1)".utf8).write(to: assets.appendingPathComponent("index-abc123.js"))
        try Data("body{}".utf8).write(to: assets.appendingPathComponent("index-abc123.css"))
        try Data("secret".utf8).write(to: root.deletingLastPathComponent().appendingPathComponent("\(root.lastPathComponent)-outside.txt"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent().appendingPathComponent("\(root.lastPathComponent)-outside.txt"))
    }

    private func load(_ path: String) -> (HTTPURLResponse, Data)? {
        BundledWebScheme(root: root, assets: LocalAssetRegistry()).bundledResponse(for: URL(string: "sayzen://localhost/\(path)")!)
    }

    func testHashedAssetsAreImmutableAndServedFromMemoryAfterTheFirstRead() throws {
        let (first, data) = try XCTUnwrap(load("app/assets/index-abc123.js"))
        XCTAssertEqual(first.value(forHTTPHeaderField: "Cache-Control"), "public, max-age=31536000, immutable")
        XCTAssertEqual(first.value(forHTTPHeaderField: "Content-Type"), "application/javascript")
        XCTAssertEqual(first.value(forHTTPHeaderField: "X-Content-Type-Options"), "nosniff")
        XCTAssertNil(first.value(forHTTPHeaderField: "Content-Security-Policy"))
        XCTAssertEqual(data, Data("console.log(1)".utf8))
        // Another surface's handler gets the same bytes without the disk: the file is gone, the answer is not.
        try FileManager.default.removeItem(at: root.appendingPathComponent("app/assets/index-abc123.js"))
        let (second, again) = try XCTUnwrap(load("app/assets/index-abc123.js"))
        XCTAssertEqual(again, data)
        XCTAssertEqual(second.value(forHTTPHeaderField: "Cache-Control"), "public, max-age=31536000, immutable")
        XCTAssertEqual(second.value(forHTTPHeaderField: "Content-Length"), String(data.count))
        XCTAssertEqual(try XCTUnwrap(load("app/assets/index-abc123.css")).0.value(forHTTPHeaderField: "Content-Type"), "text/css")
    }

    func testPagesAndUnhashedFilesAreNeverCachedAndPagesKeepThePolicy() throws {
        let (page, _) = try XCTUnwrap(load("app/index.html"))
        XCTAssertEqual(page.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertEqual(page.value(forHTTPHeaderField: "Content-Type"), "text/html")
        XCTAssertEqual(page.value(forHTTPHeaderField: "Content-Security-Policy"), BundledWebScheme.contentSecurityPolicy)
        XCTAssertEqual(try XCTUnwrap(load("app/theme.js")).0.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        // A page is read each time, so a rebuilt page is what loads next.
        try Data("<!doctype html><p>new".utf8).write(to: root.appendingPathComponent("app/index.html"))
        XCTAssertEqual(try XCTUnwrap(load("app/index.html")).1, Data("<!doctype html><p>new".utf8))
        try FileManager.default.removeItem(at: root.appendingPathComponent("app/theme.js"))
        XCTAssertNil(load("app/theme.js"))
    }

    func testPathsOutsideTheRootAreRefusedAndNeverCached() throws {
        let outside = "\(root.lastPathComponent)-outside.txt"
        XCTAssertNil(load("../\(outside)"))
        XCTAssertNil(load("app/assets/../../../\(outside)"))
        XCTAssertNil(load("app/assets/%2E%2E/%2E%2E/../\(outside)"))
        // A link inside app/assets that leads out is refused too, and stays refused.
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("app/assets/leak.js"),
                                                   withDestinationURL: root.deletingLastPathComponent().appendingPathComponent(outside))
        XCTAssertNil(load("app/assets/leak.js"))
        XCTAssertNil(load("app/assets/leak.js"))
        // A path that reaches an asset another way is served but isn't kept under that spelling.
        let (indirect, _) = try XCTUnwrap(load("app/assets/../assets/index-abc123.css"))
        XCTAssertEqual(indirect.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertNil(BundledWebScheme.cache.file(root.resolvingSymlinksInPath().path + "/app/assets/../assets/index-abc123.css"))
        XCTAssertNil(load("app/assets/missing-000.js"))
    }
}
