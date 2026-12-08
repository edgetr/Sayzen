import AppKit

struct CommandImageContext: Sendable {
    /// Where a picture came from: the clipboard, or a capture of the screen taken when a command was spoken.
    enum Source: String, Sendable { case clipboard = "Clipboard", screen = "Screen" }
    let data: Data
    let mediaType: String
    let thumbnail: String
    let identity: String
    var source: Source = .clipboard

    /// A picture read from the clipboard and not yet encoded. Reading is quick; `encoded()` does the slow part
    /// (scaling and JPEG encoding) and may run off the main thread, since nothing else uses this image.
    struct ClipboardImage: @unchecked Sendable {
        fileprivate let image: NSImage
        func encoded() -> CommandImageContext? { CommandImageContext.encode(image) }
    }

    @MainActor static func clipboardImage(_ pasteboard: NSPasteboard = .general) -> ClipboardImage? {
        guard let image = NSImage(pasteboard: pasteboard), image.size.width > 0, image.size.height > 0 else { return nil }
        return ClipboardImage(image: image)
    }

    @MainActor static func fromClipboard(_ pasteboard: NSPasteboard = .general) -> CommandImageContext? {
        clipboardImage(pasteboard)?.encoded()
    }

    /// A screen capture, already scaled by ScreenCaptureKit. Runs off the main thread.
    static func screen(_ image: CGImage) -> CommandImageContext? {
        encode(NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)), maximum: ScreenContext.longSide, quality: 0.75, source: .screen)
    }

    private static func encode(_ image: NSImage, maximum: CGFloat = 2048, quality: Double = 0.82, source: Source = .clipboard) -> CommandImageContext? {
        func jpeg(maximum: CGFloat, quality: Double) -> Data? {
            let scale = min(1, maximum / max(image.size.width, image.size.height))
            let size = NSSize(width: max(1, image.size.width * scale), height: max(1, image.size.height * scale))
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
            // The graphics context is per thread, so this is safe wherever it runs.
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
            NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
            image.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            return bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality])
        }
        guard let data = jpeg(maximum: maximum, quality: quality), data.count <= 5_000_000, let thumbnail = jpeg(maximum: 320, quality: 0.7) else { return nil }
        return CommandImageContext(data: data, mediaType: "image/jpeg", thumbnail: "data:image/jpeg;base64," + thumbnail.base64EncodedString(), identity: UUID().uuidString, source: source)
    }
}
