import AppKit
import ScreenCaptureKit

enum ComputerPicture {
    /// Metadata for ordinary windows in the chosen process only. Consider off-Space matches
    /// before choosing a visible window: another Space can have an identical window behind it.
    struct Candidate {
        let id: CGWindowID
        let frame: CGRect
        let title: String?
        let visible: Bool
    }

    static func uniqueMatch(_ candidates: [Candidate], for window: ComputerWindow) -> CGWindowID? {
        let possible = candidates.filter { candidate in
            candidate.frame == window.frame && (candidate.title == nil || candidate.title == window.title)
        }
        guard possible.count == 1, let match = possible.first, match.visible, match.id != 0,
              (match.title ?? "").utf8.elementsEqual(window.title.utf8) else { return nil }
        return match.id
    }

    static func pixelSize(_ size: CGSize, scale: CGFloat) -> (width: Int, height: Int)? {
        guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1,
              scale.isFinite, scale > 0 else { return nil }
        let factor = min(scale, 1280 / max(size.width, size.height))
        return (max(1, Int((size.width * factor).rounded())), max(1, Int((size.height * factor).rounded())))
    }

    /// A window filter continues to refer to that window even if another app covers it.
    /// Ambiguous matches, hidden controls and permission changes fail closed.
    static func capture(pid: pid_t, window: ComputerWindow, driver: any ComputerOperating,
                        permit: ComputerPermit) async throws -> CommandImageContext {
        guard permit.live, !Task.isCancelled, window.safeForCapture, CGPreflightScreenCaptureAccess() else { throw ComputerError.image }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard permit.live, !Task.isCancelled, CGPreflightScreenCaptureAccess() else { throw ComputerError.image }
        let windows = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
        let candidates = windows.map { Candidate(id: $0.windowID, frame: $0.frame, title: $0.title, visible: $0.isOnScreen) }
        guard let id = uniqueMatch(candidates, for: window), let match = windows.first(where: { $0.windowID == id }) else {
            throw ComputerError.image
        }
        let filter = SCContentFilter(desktopIndependentWindow: match)
        let config = SCStreamConfiguration()
        guard let pixels = pixelSize(filter.contentRect.size, scale: CGFloat(filter.pointPixelScale)) else {
            throw ComputerError.image
        }
        config.width = pixels.width
        config.height = pixels.height
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        guard try await driver.checkWindow() == window, permit.live, !Task.isCancelled,
              CGPreflightScreenCaptureAccess() else { throw ComputerError.changed }
        let frame = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard permit.live, !Task.isCancelled, CGPreflightScreenCaptureAccess(),
              try await driver.checkWindow() == window,
              let picture = CommandImageContext.screen(frame) else { throw ComputerError.image }
        return picture
    }
}

/// A click-through outline. No cursor movement, keyboard focus, captured pixels or window title.
@MainActor final class ComputerGuide {
    private var panel: NSPanel?
    private var removal: Task<Void, Never>?
    private var monitor: Any?
    var color: () -> NSColor = { .controlAccentColor }

    static func appKitFrame(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    private nonisolated static func stillVisible(_ window: ComputerWindow, control: ComputerAX,
                                                 rect: CGRect, pid: pid_t) async -> Bool {
        guard !Task.isCancelled, AXIsProcessTrusted(), let expected = window.identity else { return false }
        let app = ComputerAX(AXUIElementCreateApplication(pid))
        guard let focus = try? app.attributes(["AXFocusedWindow"]), ComputerAX(focus["AXFocusedWindow"]) == expected,
              let geometry = try? expected.attributes(["AXPosition", "AXSize", "AXMinimized", "AXSheets"]),
              (geometry["AXSheets"] as? [AnyObject] ?? []).isEmpty, geometry["AXMinimized"] as? Bool != true,
              ComputerAX.frame(geometry) == window.frame, !Task.isCancelled,
              let current = try? control.attributes(["AXPosition", "AXSize", "AXWindow", "AXHidden"]),
              ComputerAX(current["AXWindow"]) == expected, current["AXHidden"] as? Bool != true,
              let frame = ComputerAX.frame(current) else { return false }
        return frame.intersection(window.frame) == rect
    }

    func show(_ result: ComputerSnapshot, pid: pid_t) throws {
        hide()
        let window = result.window
        guard let rect = result.highlight, let control = result.highlightReference,
              !rect.isEmpty, let primary = NSScreen.screens.first,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw ComputerError.changed }
        let frame = Self.appKitFrame(rect, primaryHeight: primary.frame.height)
        guard NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) else { throw ComputerError.changed }
        let box = NSPanel(contentRect: frame.insetBy(dx: -5, dy: -5), styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
        box.isOpaque = false
        box.hasShadow = false
        box.backgroundColor = .clear
        box.ignoresMouseEvents = true
        box.level = .floating
        box.sharingType = .none
        box.collectionBehavior = [.transient, .fullScreenAuxiliary, .ignoresCycle]
        let outline = NSView(frame: NSRect(origin: .zero, size: box.frame.size))
        outline.wantsLayer = true
        outline.layer?.cornerRadius = 8
        outline.layer?.borderWidth = 1
        outline.layer?.borderColor = NSColor.white.cgColor
        let ring = CALayer()
        ring.frame = outline.bounds.insetBy(dx: 1, dy: 1)
        ring.borderWidth = 3
        ring.cornerRadius = 7
        ring.borderColor = color().cgColor
        outline.layer?.addSublayer(ring)
        box.contentView = outline
        box.orderFrontRegardless()
        panel = box
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] _ in
            self?.hide()
        }
        removal = Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                      await Self.stillVisible(window, control: control, rect: rect, pid: pid) else { break }
            }
            if !Task.isCancelled { self?.hide() }
        }
    }

    func hide() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        removal?.cancel()
        removal = nil
        panel?.orderOut(nil)
        panel = nil
    }
}
