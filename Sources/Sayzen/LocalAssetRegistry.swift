import AppKit
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct LocalRasterAsset {
    let data: Data
    let mimeType = "image/png"
    var headers: [String:String] { ["Content-Type":mimeType,"Content-Length":String(data.count),"Cache-Control":"private, max-age=31536000, immutable","X-Content-Type-Options":"nosniff"] }
}

enum LocalAssetError: LocalizedError {
    case denied, invalidImage, tooLarge, full
    var errorDescription: String? {
        switch self {
        case .denied: return "This local image is not registered."
        case .invalidImage: return "The selected file is not a supported raster image."
        case .tooLarge: return "The local image exceeds the display size limit."
        case .full: return "The local image cache is full."
        }
    }
}

/// An explicit image-byte registry, not a filesystem proxy. A request's `path`
/// parameter is only an opaque registered identifier and is never opened.
final class LocalAssetRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String:Data] = [:]
    private var byteCount = 0
    private let cacheDirectory: URL?
    private let maximumBytes: Int
    private let maximumEntries: Int
    private static let imageLimit = 8 * 1024 * 1024
    private static let prefix = "sayzen-image-"
    @MainActor private var applicationIcons: [String:String] = [:]

    init(cacheDirectory: URL? = nil,maximumBytes: Int = 32 * 1024 * 1024,maximumEntries: Int = 1024) {
        self.cacheDirectory = cacheDirectory?.standardizedFileURL.resolvingSymlinksInPath()
        self.maximumBytes = max(1,maximumBytes); self.maximumEntries = max(1,maximumEntries)
        if let directory = self.cacheDirectory {
            try? FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            preload(directory)
        }
    }
    @discardableResult func registerRaster(_ data: Data) throws -> String { try store(Self.normalizedPNG(data)) }
    /// Registers a PNG as it is. Only for bytes Sayzen made itself (an icon it drew, a picture `registerRaster` decoded
    /// and encoded again); anything from outside goes through `registerRaster`.
    private func store(_ png: Data) throws -> String {
        guard !png.isEmpty,png.count <= Self.imageLimit else { throw LocalAssetError.tooLarge }
        let key = Self.identifier(png)
        try insert(png,key:key)
        if let cacheDirectory {
            let file = cacheDirectory.appendingPathComponent(key+".png")
            if !FileManager.default.fileExists(atPath:file.path) {
                try png.write(to:file,options:.atomic)
                try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
            }
        }
        return key
    }
    /// Use only after a native image picker or another explicit native selection.
    /// It is intentionally separate from response(for:), which never opens files.
    @discardableResult func registerSelectedRaster(at url: URL) throws -> String {
        try registerRaster(Self.readRegularFile(url,maximum:Self.imageLimit))
    }
    /// The app's icon, registered: drawn here unless `drawApplicationIcons` drew it already. The PNG Sayzen draws is
    /// registered as it is; it used to be decoded and encoded a second time like a picture from outside.
    @MainActor func applicationIcon(bundleIdentifier: String) -> String? {
        if let key = applicationIcons[bundleIdentifier] { return key }
        guard let png = Self.drawnApplicationIcon(bundleIdentifier:bundleIdentifier),let key = try? store(png) else { return nil }
        applicationIcons[bundleIdentifier] = key; return key
    }

    /// The appearance icons are drawn in (some differ between light and dark): the one the calling thread draws with.
    /// Taken on the main thread, so icons drawn elsewhere look as they would have there.
    struct IconAppearance: @unchecked Sendable {
        let appearance: NSAppearance
        init() { appearance = NSAppearance.currentDrawing() }
    }
    /// Draws the icons of these apps that this process hasn't drawn yet, a few at a time, and returns when they are
    /// done. For a list of many apps, off the main thread: `applicationIcon` then only registers what was drawn.
    static func drawApplicationIcons(_ bundleIdentifiers: [String],as look: IconAppearance) {
        let missing = drawn.missing(bundleIdentifiers)
        guard !missing.isEmpty else { return }
        let workers = min(4,missing.count)
        DispatchQueue.concurrentPerform(iterations:workers) { worker in
            for index in stride(from:worker,to:missing.count,by:workers) {
                look.appearance.performAsCurrentDrawingAppearance { _ = drawnApplicationIcon(bundleIdentifier:missing[index]) }
            }
        }
    }
    /// The app's icon as a 128 × 128 PNG, drawn once per launch; nil for an app that isn't installed.
    static func drawnApplicationIcon(bundleIdentifier: String) -> Data? {
        if let known = drawn.icon(bundleIdentifier) { return known }
        guard let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier:bundleIdentifier) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile:application.path)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:128,pixelsHigh:128,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),let context = NSGraphicsContext(bitmapImageRep:bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        icon.draw(in:NSRect(x:0,y:0,width:128,height:128),from:.zero,operation:.copy,fraction:1)
        NSGraphicsContext.restoreGraphicsState()
        guard let data = bitmap.representation(using:.png,properties:[:]) else { return nil }
        return drawn.keep(data,for:bundleIdentifier)
    }
    /// The icons drawn in this process, by bundle ID. Their bytes are the ones a registry holds, not a second copy.
    private static let drawn = DrawnIcons()
    private final class DrawnIcons: @unchecked Sendable {
        private let lock = NSLock()
        private var icons: [String:Data] = [:]
        func icon(_ bundleIdentifier: String) -> Data? { lock.lock(); defer { lock.unlock() }; return icons[bundleIdentifier] }
        func missing(_ bundleIdentifiers: [String]) -> [String] {
            lock.lock(); defer { lock.unlock() }
            var seen = Set<String>()
            return bundleIdentifiers.filter { icons[$0] == nil && seen.insert($0).inserted }
        }
        /// The first drawing of an app's icon is the one everybody gets.
        func keep(_ data: Data,for bundleIdentifier: String) -> Data {
            lock.lock(); defer { lock.unlock() }
            if let known = icons[bundleIdentifier] { return known }
            icons[bundleIdentifier] = data; return data
        }
    }
    func response(for url: URL) throws -> LocalRasterAsset {
        guard url.scheme == BundledWebScheme.scheme,url.host == BundledWebScheme.host,url.user == nil,url.password == nil,url.port == nil,url.path == "/__local_asset__",let components = URLComponents(url:url,resolvingAgainstBaseURL:false) else { throw LocalAssetError.denied }
        let query = components.queryItems ?? []
        guard query.allSatisfy({["path","protocol"].contains($0.name)}),query.filter({$0.name == "path"}).count == 1,query.filter({$0.name == "protocol"}).count <= 1,
              let key = query.first(where:{$0.name == "path"})?.value,Self.validIdentifier(key),(query.first(where:{$0.name == "protocol"})?.value ?? "asset") == "asset" else { throw LocalAssetError.denied }
        lock.lock(); let data = entries[key]; lock.unlock()
        guard let data else { throw LocalAssetError.denied }
        return LocalRasterAsset(data:data)
    }
    static func url(for identifier: String) -> URL? {
        guard validIdentifier(identifier) else { return nil }
        var components = URLComponents(); components.scheme = BundledWebScheme.scheme; components.host = BundledWebScheme.host; components.path = "/__local_asset__"; components.queryItems = [URLQueryItem(name:"path",value:identifier),URLQueryItem(name:"protocol",value:"asset")]
        return components.url
    }
    private func insert(_ data: Data,key: String) throws {
        lock.lock(); defer { lock.unlock() }
        if entries[key] != nil { return }
        guard entries.count < maximumEntries,byteCount + data.count <= maximumBytes else { throw LocalAssetError.full }
        entries[key] = data; byteCount += data.count
    }
    private func preload(_ directory: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil,options:[.skipsHiddenFiles])) ?? []
        for file in files.sorted(by:{$0.lastPathComponent < $1.lastPathComponent}).prefix(maximumEntries) {
            let key = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "png",Self.validIdentifier(key),let data = try? Self.readRegularFile(file,maximum:Self.imageLimit),Self.identifier(data) == key,let source = try? Self.validateRaster(data),CGImageSourceGetType(source) == UTType.png.identifier as CFString else { continue }
            try? insert(data,key:key)
        }
    }
    /// The prefix, then 64 lowercase hexadecimal digits, and nothing else. Read as bytes: a list of apps checks and
    /// makes a few hundred of these at once.
    static func validIdentifier(_ key: String) -> Bool {
        let bytes = key.utf8,lead = prefix.utf8
        return bytes.count == lead.count + 64 && bytes.starts(with:lead) && bytes.dropFirst(lead.count).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static let hexDigits = Array("0123456789abcdef".utf8)
    private static func identifier(_ data: Data) -> String {
        var text = Array(prefix.utf8); text.reserveCapacity(text.count + 64)
        for byte in SHA256.hash(data:data) { text.append(hexDigits[Int(byte >> 4)]); text.append(hexDigits[Int(byte & 0x0F)]) }
        return String(decoding:text,as:UTF8.self)
    }
    private static func validateRaster(_ data: Data) throws -> CGImageSource {
        guard !data.isEmpty,data.count <= imageLimit else { throw LocalAssetError.tooLarge }
        let allowedTypes: Set<String> = ["public.png","public.jpeg","public.tiff","com.compuserve.gif","com.microsoft.bmp","public.heic","public.heif","org.webmproject.webp","com.microsoft.ico"]
        guard let source = CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),let type = CGImageSourceGetType(source),allowedTypes.contains(type as String),CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,width.intValue > 0,height.intValue > 0,width.intValue <= 4096,height.intValue <= 4096 else { throw LocalAssetError.invalidImage }
        return source
    }
    private static func normalizedPNG(_ data: Data) throws -> Data {
        let source = try validateRaster(data)
        guard let image = CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCache:false] as CFDictionary) else { throw LocalAssetError.invalidImage }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output,UTType.png.identifier as CFString,1,nil) else { throw LocalAssetError.invalidImage }
        CGImageDestinationAddImage(destination,image,nil)
        guard CGImageDestinationFinalize(destination),output.length <= imageLimit else { throw LocalAssetError.tooLarge }
        return output as Data
    }
    private static func readRegularFile(_ file: URL,maximum: Int) throws -> Data {
        guard file.isFileURL else { throw LocalAssetError.denied }
        let descriptor = Darwin.open(file.path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC)
        guard descriptor >= 0 else { throw LocalAssetError.denied }; defer { Darwin.close(descriptor) }
        var information = stat()
        guard fstat(descriptor,&information) == 0,(information.st_mode & S_IFMT) == S_IFREG,information.st_size >= 0,information.st_size <= maximum else { throw LocalAssetError.denied }
        let handle = FileHandle(fileDescriptor:descriptor,closeOnDealloc:false)
        let data = try handle.read(upToCount:maximum+1) ?? Data()
        guard data.count <= maximum else { throw LocalAssetError.tooLarge }; return data
    }
}
