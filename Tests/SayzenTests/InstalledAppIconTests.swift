import AppKit
import CryptoKit
import ImageIO
import XCTest
@testable import Sayzen

/// The add picker's list of installed apps: built without holding the main thread, with each icon drawn once and
/// registered as drawn. Calculator stands in for "an installed app": it is on every Mac.
@MainActor final class InstalledAppIconTests: XCTestCase {
    private let calculator = "com.apple.calculator"

    private func pixels(_ data: Data) throws -> (width: Int, height: Int, bytes: [UInt8]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.png")
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return (image.width, image.height, bytes)
    }
    private func asset(_ registry: LocalAssetRegistry, _ key: String) throws -> Data {
        try registry.response(for: try XCTUnwrap(LocalAssetRegistry.url(for: key))).data
    }

    func testAnIconDrawnOffTheMainThreadIsRegisteredAsItWasDrawn() async throws {
        let look = LocalAssetRegistry.IconAppearance(), id = calculator
        // A thread of its own, as the list's builder uses: never the main one.
        let offMain: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                LocalAssetRegistry.drawApplicationIcons([id, id, "com.example.not-installed"], as: look)
                continuation.resume(returning: !Thread.isMainThread)
            }
        }
        XCTAssertTrue(offMain)
        let drawn = try XCTUnwrap(LocalAssetRegistry.drawnApplicationIcon(bundleIdentifier: calculator))
        XCTAssertNil(LocalAssetRegistry.drawnApplicationIcon(bundleIdentifier: "com.example.not-installed"))

        let registry = LocalAssetRegistry()
        let key = try XCTUnwrap(registry.applicationIcon(bundleIdentifier: calculator))
        XCTAssertEqual(registry.applicationIcon(bundleIdentifier: calculator), key)
        XCTAssertNil(registry.applicationIcon(bundleIdentifier: "com.example.not-installed"))
        let served = try asset(registry, key)
        XCTAssertEqual(served, drawn, "the PNG Sayzen drew is served as it is, not decoded and encoded a second time")
        XCTAssertEqual(key, "sayzen-image-" + SHA256.hash(data: drawn).map { String(format: "%02x", $0) }.joined(), "addressed by its content, like every asset")

        // Leaving out the second encoding changes no pixel.
        let picture = try pixels(served)
        XCTAssertEqual(picture.width, 128); XCTAssertEqual(picture.height, 128)
        XCTAssertTrue(picture.bytes.contains { $0 != 0 }, "something was drawn")
        let again = try pixels(try asset(registry, try registry.registerRaster(drawn)))
        XCTAssertEqual(again.bytes, picture.bytes)

        // Drawn on the main thread it is the same picture, and another registry gets the same bytes without drawing.
        let other = LocalAssetRegistry()
        XCTAssertEqual(other.applicationIcon(bundleIdentifier: calculator), key)
    }

    /// An asset's name is checked and made byte by byte now; it accepts exactly what it did.
    func testAnAssetNameIsStillThePrefixAnd64LowercaseHexDigits() throws {
        func asItWas(_ key: String) -> Bool {
            let prefix = "sayzen-image-"
            return key.count == prefix.count + 64 && key.hasPrefix(prefix) && key.dropFirst(prefix.count).allSatisfy { $0.isASCII && ($0.isNumber || ("a"..."f").contains(String($0))) }
        }
        let digest = SHA256.hash(data: Data("icon".utf8)).map { String(format: "%02x", $0) }.joined()
        let good = "sayzen-image-" + digest
        let lead = "sayzen-image-", short = String(digest.dropLast()), shorter = String(digest.dropLast(2))
        var keys: [String] = [good, good.uppercased(), lead + digest.uppercased(), good + "0", String(good.dropLast()), "sayzen-imagE-" + digest, "", lead]
        for tail in ["g", "/", "٣", "\u{301}"] { keys.append(lead + short + tail) }
        for tail in ["é", "\r\n"] { keys.append(lead + shorter + tail) }
        keys.append("../../etc/passwd"); keys.append(" " + good); keys.append("ſayzen-image-" + String(digest.dropFirst()))
        for index in 0..<16 { keys.append("sayzen-image-" + String(repeating: String(index, radix: 16), count: 64)) }
        for key in keys { XCTAssertEqual(LocalAssetRegistry.validIdentifier(key), asItWas(key), key.debugDescription) }
        XCTAssertTrue(LocalAssetRegistry.validIdentifier(good)); XCTAssertFalse(LocalAssetRegistry.validIdentifier(good.uppercased()))
        // The name made for an asset is the SHA-256 of its bytes in hexadecimal, as before.
        let png = try XCTUnwrap(LocalAssetRegistry.drawnApplicationIcon(bundleIdentifier: calculator))
        XCTAssertEqual(LocalAssetRegistry().applicationIcon(bundleIdentifier: calculator), "sayzen-image-" + SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined())
    }

    func testAnIconIsKeptForTheNextLaunchLikeAnyOtherAsset() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-icons-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = try XCTUnwrap(LocalAssetRegistry(cacheDirectory: folder).applicationIcon(bundleIdentifier: calculator))
        let file = folder.appendingPathComponent(key + ".png")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try asset(LocalAssetRegistry(cacheDirectory: folder), key), try Data(contentsOf: file), "a later launch reads it back")
    }

    func testTheInstalledAppsListLetsTheMainActorGoWhileItIsBuilt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-installed-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let backend = AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false))
        let registry = LocalAssetRegistry()
        var asked: [String] = []
        backend.applicationIcon = { asked.append($0); return registry.applicationIcon(bundleIdentifier: $0) }
        var ranMeanwhile = false
        Task { @MainActor in ranMeanwhile = true }
        let value = try await backend.invoke("get_installed_app_options", [:])
        XCTAssertTrue(ranMeanwhile, "other main-actor work ran before the list was ready: the folders and icons are not read on the main thread")
        let rows = try XCTUnwrap(value as? [[String: Any]])

        let row = try XCTUnwrap(rows.first { $0["bundle_id"] as? String == calculator })
        let installed = try XCTUnwrap(NSWorkspace.shared.urlForApplication(withBundleIdentifier: calculator))
        XCTAssertEqual(row["name"] as? String, AppBackend.applicationName(at: installed)); XCTAssertEqual(row["id"] as? String, calculator)
        XCTAssertEqual((row["identity"] as? [String: Any])?["value"] as? String, calculator)
        XCTAssertEqual(Set(row.keys), ["identity", "id", "bundle_id", "name", "icon_path", "icon_url", "catalog_category"])
        let key = try XCTUnwrap(row["icon_path"] as? String)
        XCTAssertEqual(row["icon_url"] as? String, LocalAssetRegistry.url(for: key)?.absoluteString)
        XCTAssertEqual(try asset(registry, key), LocalAssetRegistry.drawnApplicationIcon(bundleIdentifier: calculator))
        // One row per app, by name, each asked for its icon once.
        let ids = rows.compactMap { $0["bundle_id"] as? String }, names = rows.compactMap { $0["name"] as? String }
        XCTAssertEqual(ids.count, rows.count); XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertEqual(names, names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
        XCTAssertEqual(asked.sorted(), ids.sorted())

        // Without anyone to give icons to, none is drawn and the rows say so.
        let plain = AppBackend(model: AppModel(storageDirectory: directory.appendingPathComponent("plain"), enableSystemIntegration: false))
        let listed = try await plain.invoke("get_installed_app_options", [:])
        let bare = try XCTUnwrap(listed as? [[String: Any]])
        XCTAssertEqual(bare.compactMap { $0["bundle_id"] as? String }, ids)
        XCTAssertTrue(bare.allSatisfy { $0["icon_path"] is NSNull && $0["icon_url"] is NSNull })
    }
}
