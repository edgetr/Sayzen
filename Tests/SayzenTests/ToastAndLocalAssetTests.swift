import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Sayzen

final class ToastAndLocalAssetTests: XCTestCase {
    private func png(red: CGFloat = 0.7,width: Int = 8,height: Int = 8) throws -> Data {
        let context = try XCTUnwrap(CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width * 4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red:red,green:0.3,blue:0.2,alpha:1))
        context.fill(CGRect(x:0,y:0,width:width,height:height))
        let image = try XCTUnwrap(context.makeImage()),output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output,UTType.png.identifier as CFString,1,nil))
        CGImageDestinationAddImage(destination,image,nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-images-test-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
        return url
    }
    func testToastsSitInTheBottomRightCornerWithABoundedHeight() {
        for screen in [CGRect(x: -1728, y: 25, width: 1728, height: 1055), CGRect(x: 1920, y: -1080, width: 1920, height: 1055), CGRect(x: 30, y: 40, width: 100, height: 80)] {
            let frame = ToastPlacement.frame(visibleFrame: screen, height: 200)
            XCTAssertTrue(frame.minX >= screen.minX && frame.maxX <= screen.maxX && frame.midX >= screen.midX, "on the screen, at the right")
            XCTAssertTrue(frame.minY > screen.minY && frame.minY < screen.midY, "at the bottom")
        }
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1055)
        XCTAssertEqual(ToastPlacement.frame(visibleFrame: screen, height: -100).height, 1)
        XCTAssertEqual(ToastPlacement.frame(visibleFrame: screen, height: 100_000).height, 600)
        XCTAssertEqual(ToastPlacement.frame(visibleFrame: screen, height: .nan).height, ToastPlacement.initialHeight)
    }
    func testAnIdenticalNotificationRefreshesTheOneShowingInsteadOfStacking() {
        let first = ToastNotice(kind:"no_speech"), again = ToastNotice(kind:"no_speech")
        XCTAssertNotEqual(first.id,again.id)
        // The repeat takes the shown one's id, so the page replaces it and restarts its timer.
        XCTAssertEqual(again.coalesced(with:[first]).id,first.id)
        // Different words are a different notification.
        let other = ToastNotice(kind:"dictation_failed",variant:"error",data:["message":"b"])
        XCTAssertEqual(other.coalesced(with:[ToastNotice(kind:"dictation_failed",variant:"error",data:["message":"a"])]).id,other.id)
        // Two learned words are two notifications, each with its own Undo.
        let volplane = ToastNotice.learned(["learnedId":"1","word":"Volplane"])!, sayzen = ToastNotice.learned(["learnedId":"2","word":"Sayzen"])!
        XCTAssertEqual(sayzen.coalesced(with:[volplane]).id,sayzen.id)
    }
    func testOnlyRegisteredNormalizedRasterBytesAreServed() throws {
        let registry = LocalAssetRegistry(),data = try png()
        let key = try registry.registerRaster(data)
        XCTAssertEqual(try registry.registerRaster(data),key, "content addressed")
        let url = try XCTUnwrap(LocalAssetRegistry.url(for:key))
        let response = try registry.response(for:url)
        XCTAssertEqual(response.mimeType,"image/png")
        XCTAssertEqual(response.headers["X-Content-Type-Options"],"nosniff")
        XCTAssertThrowsError(try registry.registerRaster(Data("<svg xmlns='http://www.w3.org/2000/svg'/>".utf8)))
        XCTAssertThrowsError(try registry.registerRaster(Data("not an image".utf8)))
    }
    func testAssetRequestRejectsPathsForeignOriginsAndQuerySmuggling() throws {
        let registry = LocalAssetRegistry(),key = try registry.registerRaster(png())
        let requests = [
            "sayzen://localhost/__local_asset__?path=/etc/passwd&protocol=asset",
            "sayzen://localhost/__local_asset__?path=../../private/file&protocol=asset",
            "sayzen://localhost/__local_asset__?path=%252Fetc%252Fpasswd&protocol=asset",
            "https://localhost/__local_asset__?path=\(key)&protocol=asset",
            "sayzen://other/__local_asset__?path=\(key)&protocol=asset",
            "sayzen://user@localhost/__local_asset__?path=\(key)&protocol=asset",
            "sayzen://localhost:9000/__local_asset__?path=\(key)&protocol=asset",
            "sayzen://localhost/__local_asset__?path=\(key)&protocol=file",
            "sayzen://localhost/__local_asset__?path=\(key)&path=\(key)&protocol=asset",
            "sayzen://localhost/__local_asset__?path=\(key)&protocol=asset&protocol=asset",
            "sayzen://localhost/__local_asset__?path=\(key)&unexpected=true",
            "sayzen://localhost/elsewhere?path=\(key)&protocol=asset",
            "sayzen://localhost/__local_asset__?path=sayzen-image-\(String(repeating:"0",count:64))&protocol=asset"
        ]
        for request in requests { XCTAssertThrowsError(try registry.response(for:XCTUnwrap(URL(string:request))),request) }
        XCTAssertNil(LocalAssetRegistry.url(for:"/etc/passwd"))
    }
    func testSelectedFileIsSnapshottedAndSymlinksAreNotImported() throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at:folder) }
        let file = folder.appendingPathComponent("selected.png"),link = folder.appendingPathComponent("link.png")
        try png().write(to:file)
        let registry = LocalAssetRegistry(),key = try registry.registerSelectedRaster(at:file)
        let request = try XCTUnwrap(LocalAssetRegistry.url(for:key))
        let snapshot = try registry.response(for:request).data
        try Data("replaced with non-image private fixture".utf8).write(to:file)
        XCTAssertEqual(try registry.response(for:request).data,snapshot,"requests serve registered bytes, not a later file at the original path")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:file)
        XCTAssertThrowsError(try registry.registerSelectedRaster(at:link))
        XCTAssertThrowsError(try registry.registerSelectedRaster(at:folder))
    }
    func testOwnCacheRestoresOnlyContentAddressedPNGAndHonorsBudgets() throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at:folder) }
        let registry = LocalAssetRegistry(cacheDirectory:folder),key = try registry.registerRaster(png())
        let file = folder.appendingPathComponent(key+".png"),request = try XCTUnwrap(LocalAssetRegistry.url(for:key))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:file.path)[.posixPermissions] as? NSNumber)?.intValue,0o600)
        let restored = LocalAssetRegistry(cacheDirectory:folder)
        XCTAssertEqual(try restored.response(for:request).data,try registry.response(for:request).data)
        try Data("corrupt cache".utf8).write(to:file)
        XCTAssertThrowsError(try LocalAssetRegistry(cacheDirectory:folder).response(for:request))
        try FileManager.default.removeItem(at:file)
        let outside = folder.appendingPathComponent("outside.png"); try png().write(to:outside)
        try FileManager.default.createSymbolicLink(at:file,withDestinationURL:outside)
        XCTAssertThrowsError(try LocalAssetRegistry(cacheDirectory:folder).response(for:request))
        let limited = LocalAssetRegistry(maximumEntries:1)
        _ = try limited.registerRaster(png())
        XCTAssertThrowsError(try limited.registerRaster(png(red:0.1)))
        XCTAssertThrowsError(try LocalAssetRegistry(maximumBytes:1).registerRaster(png()))
        XCTAssertThrowsError(try registry.registerRaster(png(width:4097,height:1)))
        XCTAssertThrowsError(try registry.registerRaster(Data(repeating:0,count:8 * 1024 * 1024 + 1)))
    }
}

/// The pill, island and notification pages start after the main window's page, so a surface can wait to load.
@MainActor final class WebSurfaceLoadingTests: XCTestCase {
    func testADeferredSurfaceStartsOnlyWhenAskedAndOnlyOnce() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-web-\(UUID().uuidString)", isDirectory: true)
        let surface = WebSurface(label: "overlay", page: "app/voice.html", root: root, assets: LocalAssetRegistry(), loadNow: false)
        XCTAssertNil(surface.view.url)
        surface.load(); surface.load()
        XCTAssertEqual(surface.view.url?.absoluteString, "sayzen://localhost/app/voice.html")
    }
}
