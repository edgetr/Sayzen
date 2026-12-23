import AppKit
import CoreMedia
import ScreenCaptureKit
import VideoToolbox
import os

// Annotate, part three: the screen. One ScreenCaptureKit stream of the display under the pointer, two frames a second,
// scaled to the size frames are sent at, with the pointer in it and every one of Sayzen's own windows left out (the
// island, the pill and the ink window: the ink is drawn into the kept frames from the strokes instead). Frames go
// straight to the recorder, which keeps the few worth keeping; nothing is written to disk.

final class AnnotateScreenStream: NSObject, SCStreamOutput, AnnotateStartableScreen, @unchecked Sendable {
    private static let log = Logger(subsystem: "com.sayzen.mac", category: "annotate")
    /// Frames a second ScreenCaptureKit is asked for: enough to see what changed, little to keep.
    static let framesPerSecond: Int32 = 2

    let displayName: String
    private let stream: SCStream
    private let recorder: AnnotateFrameRecorder
    private let began: Date
    private let queue = DispatchQueue(label: "Sayzen.annotate.screen", qos: .userInitiated)
    private let lock = NSLock()
    private var stopped = false
    private var started = false
    private var ended: (@Sendable () -> Void)?
    /// The stream's delegate, which it doesn't keep alive itself.
    private let relay: StopRelay

    /// Hears the stream stop. It exists before the stream does, which wants its delegate when it is made.
    private final class StopRelay: NSObject, SCStreamDelegate, @unchecked Sendable {
        var onStop: (@Sendable (Error) -> Void)?
        func stream(_ stream: SCStream, didStopWithError error: Error) { onStop?(error) }
    }

    private init(stream: SCStream, relay: StopRelay, recorder: AnnotateFrameRecorder, began: Date, displayName: String) {
        self.stream = stream; self.relay = relay; self.recorder = recorder; self.began = began; self.displayName = displayName
    }

    func whenEnded(_ handler: @escaping @Sendable () -> Void) { lock.withLock { ended = handler } }

    /// Records `displayID` while the recording that asked is still current (AnnotateScreenStart). Throws when Screen
    /// Recording isn't allowed or the display is gone, and CancellationError when the recording ended first.
    static func start(displayID: CGDirectDisplayID, recorder: AnnotateFrameRecorder, began: Date,
                      isCurrent: @escaping @MainActor () -> Bool) async throws -> AnnotateScreenStream {
        try await AnnotateScreenStart.open(make: { try await make(displayID: displayID, recorder: recorder, began: began) }, isCurrent: isCurrent)
    }

    /// The stream for `displayID`, made but not started.
    private static func make(displayID: CGDirectDisplayID, recorder: AnnotateFrameRecorder, began: Date) async throws -> AnnotateScreenStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else { throw CaptureError.cannotRecord }
        let own = ProcessInfo.processInfo.processIdentifier
        let filter = SCContentFilter(display: display, excludingApplications: content.applications.filter { $0.processID == own }, exceptingWindows: [])
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        let pixels = CGSize(width: filter.contentRect.width * scale, height: filter.contentRect.height * scale)
        let fit = min(1, AnnotationFrame.longSide / max(1, max(pixels.width, pixels.height)))
        configuration.width = max(2, Int((pixels.width * fit).rounded()))
        configuration.height = max(2, Int((pixels.height * fit).rounded()))
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: framesPerSecond)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = true
        configuration.queueDepth = 4
        configuration.capturesAudio = false
        let name = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID }?.localizedName ?? "Display"
        let relay = StopRelay()
        let stream = SCStream(filter: filter, configuration: configuration, delegate: relay)
        let source = AnnotateScreenStream(stream: stream, relay: relay, recorder: recorder, began: began, displayName: name)
        relay.onStop = { [weak source] error in source?.stoppedByItself(error) }
        try stream.addStreamOutput(source, type: .screen, sampleHandlerQueue: source.queue)
        source.size = (configuration.width, configuration.height)
        return source
    }
    private var size = (0, 0)

    func startCapture() async throws {
        guard lock.withLock({ !stopped }) else { throw CancellationError() }
        try await stream.startCapture()
        // Stopped while it was starting: stop() found nothing running yet, so the capture just begun ends here.
        let stoppedMeanwhile = lock.withLock { () -> Bool in
            if !stopped { started = true }
            return stopped
        }
        if stoppedMeanwhile { try? await stream.stopCapture(); throw CancellationError() }
        Self.log.info("annotate screen started: \(self.size.0, privacy: .public)×\(self.size.1, privacy: .public)")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, Self.complete(sampleBuffer),
              let pixels = sampleBuffer.imageBuffer else { return }
        lock.lock(); let done = stopped; lock.unlock()
        guard !done else { return }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
        guard let image else { return }
        recorder.receive(image, time: Date().timeIntervalSince(began))
    }

    /// macOS ended the stream. After our own `stop()` this is only its echo; otherwise the recording is told.
    private func stoppedByItself(_ error: Error) {
        guard markStopped() else { return }
        Self.log.error("annotate screen stopped: \(String(describing: error), privacy: .public)")
        lock.withLock { ended }?()
    }

    /// A frame with a new picture (ScreenCaptureKit also sends idle frames when nothing changed).
    private static func complete(_ buffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }

    func stop() async {
        guard markStopped() else { return }
        // Not started (or still starting): startCapture sees `stopped` and ends what it began.
        guard lock.withLock({ started }) else { return }
        try? await stream.stopCapture()
    }
    /// Whether this call is the one that stops it.
    private func markStopped() -> Bool {
        lock.withLock { let first = !stopped; stopped = true; return first }
    }

    /// The display under the pointer, and its screen.
    @MainActor static func displayUnderPointer() -> (id: CGDirectDisplayID, screen: NSScreen?) {
        let point = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
        return (screen.flatMap(displayID) ?? CGMainDisplayID(), screen)
    }

    /// A display chosen earlier and its screen, or nil once it is no longer connected.
    @MainActor static func display(_ id: CGDirectDisplayID) -> (id: CGDirectDisplayID, screen: NSScreen?)? {
        NSScreen.screens.first { displayID($0) == id }.map { (id, $0) }
    }

    @MainActor private static func displayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
