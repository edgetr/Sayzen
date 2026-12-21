import AppKit
import ApplicationServices

enum MacAccessPane: String {
    case accessibility, device, override

    static func pane(for version: OperatingSystemVersion) -> Self {
        if version.majorVersion < 27 { return .accessibility }
        if version.majorVersion == 27 && version.minorVersion < 3 { return .device }
        return .override
    }

    static let current = pane(for: ProcessInfo.processInfo.operatingSystemVersion)
}

/// Show setup once per interruption. Home and Settings remain available after dismissal.
enum ShortcutNotice {
    private static let key = "sayzen.shortcut-setup-shown"

    static func take(in defaults: UserDefaults = .standard) -> Bool {
        guard !defaults.bool(forKey: key) else { return false }
        defaults.set(true, forKey: key)
        return true
    }

    static func restored(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}

/// A companion to System Settings. It must work before Sayzen can read controls, so use only
/// the window bounds. Never capture the screen, guess the row position or interact with the pane.
@MainActor final class MacAccessGuide {
    private var panel: NSPanel?
    private var watch: Task<Void, Never>?
    private let words = MenuStrings(language: "en")
    private var repairing = false

    func open() -> Bool {
        dismiss()
        guard !AXIsProcessTrusted() else { return false }
        if MacAccessPane.current != .override {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            if AXIsProcessTrustedWithOptions(options as CFDictionary) { return false }
        }
        guard NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) else { return false }
        repairing = false
        watch = Task { [weak self] in
            var appeared = false
            for tick in 0..<240 {
                guard !Task.isCancelled, let self else { return }
                if AXIsProcessTrusted() { break }
                if let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.apple.systempreferences" {
                    appeared = true
                    self.position(pid: app.processIdentifier)
                } else if appeared || tick >= 16 { break }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
            self?.dismiss()
        }
        return true
    }

    @objc func dismiss() {
        watch?.cancel()
        watch = nil
        panel?.orderOut(nil)
        panel = nil
    }

    @objc private func toggleHelp() {
        repairing.toggle()
        panel?.orderOut(nil)
        panel = nil
        if let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.apple.systempreferences" {
            position(pid: app.processIdentifier)
        }
    }

    static func frame(beside window: CGRect, size: CGSize, in screen: CGRect) -> CGRect {
        let bounds = screen.insetBy(dx: 10, dy: 10)
        let right = window.maxX + 12, left = window.minX - size.width - 12
        let x = right + size.width <= bounds.maxX ? right : left >= bounds.minX ? left : bounds.minX
        let y = min(bounds.maxY - size.height, max(bounds.minY, window.midY - size.height / 2))
        return CGRect(origin: CGPoint(x: x, y: y), size: size).integral
    }

    private func position(pid: pid_t) {
        guard let primary = NSScreen.screens.first,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return }
        let frames = windows.compactMap { entry -> CGRect? in
            guard entry[kCGWindowOwnerPID as String] as? pid_t == pid, entry[kCGWindowLayer as String] as? Int == 0,
                  let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.width > 400 else { return nil }
            return ComputerGuide.appKitFrame(rect, primaryHeight: primary.frame.height)
        }
        guard let window = frames.max(by: { $0.width * $0.height < $1.width * $1.height }),
              let screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: window.midX, y: window.midY)) }) else {
            panel?.orderOut(nil)
            return
        }
        let guide = panel ?? makePanel()
        panel = guide
        let frame = Self.frame(beside: window, size: guide.frame.size, in: screen.visibleFrame)
        if guide.frame != frame { guide.setFrame(frame, display: true) }
        if !guide.isVisible { guide.orderFrontRegardless() }
    }

    private func makePanel() -> NSPanel {
        let pane = MacAccessPane.current.rawValue
        let width: CGFloat = 236
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        func label(_ string: String, _ font: NSFont) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: string)
            field.font = font
            field.preferredMaxLayoutWidth = width
            return field
        }
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let title = label(words["guide.title"], .systemFont(ofSize: 14, weight: .semibold))
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: words["guide.close"])!,
                             target: self, action: #selector(dismiss))
        close.isBordered = false
        close.contentTintColor = .secondaryLabelColor
        close.toolTip = words["guide.close"]
        let header = NSStackView(views: [icon, title, NSView(), close])
        header.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.addArrangedSubview(header)
        let heading = label(words[repairing ? "guide.old" : "guide.\(pane)"], .systemFont(ofSize: 13, weight: .medium))
        heading.textColor = .secondaryLabelColor
        stack.addArrangedSubview(heading)
        let steps = repairing ? ["remove", "add", "confirm"] : [pane == "override" ? "info" : "switch", "missing", "confirm"]
        for (index, step) in steps.enumerated() {
            let number = label("\(index + 1)", .monospacedDigitSystemFont(ofSize: 13, weight: .semibold))
            number.textColor = .controlAccentColor
            let body = label(words["guide.\(step)"], .systemFont(ofSize: 13))
            body.preferredMaxLayoutWidth = width - 22
            body.widthAnchor.constraint(equalToConstant: width - 22).isActive = true
            let row = NSStackView(views: [number, body])
            row.alignment = .firstBaseline
            row.spacing = 12
            stack.addArrangedSubview(row)
        }
        let help = NSButton(title: words[repairing ? "guide.back" : "guide.repair"], target: self, action: #selector(toggleHelp))
        help.bezelStyle = .rounded
        help.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.addArrangedSubview(help)
        let size = NSSize(width: width + 32, height: stack.fittingSize.height + 32)
        let window = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = .floating
        window.collectionBehavior = [.transient, .fullScreenAuxiliary, .ignoresCycle, .moveToActiveSpace]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.sharingType = .none
        window.isMovableByWindowBackground = false
        let card = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        card.material = .popover
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.masksToBounds = true
        stack.frame = card.bounds.insetBy(dx: 16, dy: 16)
        card.addSubview(stack)
        window.contentView = card
        return window
    }
}
