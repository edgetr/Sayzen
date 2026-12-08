import AppKit

/// Liquid Glass under the speaking pill and the words above it. Glass has to see the desktop behind the window,
/// which a web page can't, so it is native: the page draws the bars and the words on top and reports where its
/// shapes are, every frame while they move, and the glass follows. Inside one container the two shapes melt
/// together as the words peel off the pill and wrap back onto it. Before macOS 26 there is no glass and the page
/// draws its own.
@MainActor final class VoiceGlass {
    /// The panel's content: the glass underneath, the page on top.
    let view: NSView
    private var shapes: [String: NSView] = [:]
    /// Counts the times the glass was cleared behind the page's back (the panel hid). The page reports its shapes
    /// only when they change, so a new epoch in the snapshot tells it to report them again, even if unchanged.
    private(set) var epoch = 0

    static var isAvailable: Bool { if #available(macOS 26, *) { true } else { false } }

    init(page: NSView) {
        guard #available(macOS 26, *) else { view = page; return }
        let root = FlippedView()
        let container = NSGlassEffectContainerView()
        // Close enough to touch, the words and the pill begin to merge.
        container.spacing = 18
        let content = FlippedView()
        container.contentView = content
        for name in ["words", "pill"] {
            let glass = NSGlassEffectView()
            glass.isHidden = true
            content.addSubview(glass)
            shapes[name] = glass
        }
        for child in [container, page] {
            child.frame = root.bounds; child.autoresizingMask = [.width, .height]
            root.addSubview(child)
        }
        view = root
    }

    /// Light or dark glass, following the person's setting rather than the system's.
    func setTheme(dark: Bool) {
        let name: NSAppearance.Name = dark ? .darkAqua : .aqua
        if view.appearance?.name != name { view.appearance = NSAppearance(named: name) }
    }

    /// Shapes from the page, in its points from the top left: `{ pill: {x, y, width, height, opacity}, words: … }`.
    func apply(_ value: [String: Any]) {
        guard #available(macOS 26, *) else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (name, glass) in shapes {
            guard let glass = glass as? NSGlassEffectView else { continue }
            let shape = Self.shape(value[name])
            glass.isHidden = shape == nil
            guard let shape else { continue }
            glass.frame = shape.frame
            glass.cornerRadius = Self.cornerRadius(shape.frame)
            glass.alphaValue = shape.opacity
        }
        CATransaction.commit()
    }

    func hide() { epoch += 1; apply([:]) }

    /// Both shapes are capsules, as the page draws them (border-radius 999px): round ends on the short side. That is
    /// half the height for every shape wider than tall, and half the width for a bubble narrower than it is tall
    /// (one short word), which half its height would overrun.
    nonisolated static func cornerRadius(_ frame: NSRect) -> CGFloat {
        min(frame.width, frame.height) / 2
    }

    /// A visible shape, or nil for one that is gone, empty or malformed.
    nonisolated static func shape(_ value: Any?) -> (frame: NSRect, opacity: CGFloat)? {
        guard let value = value as? [String: Any],
              let x = (value["x"] as? NSNumber)?.doubleValue, let y = (value["y"] as? NSNumber)?.doubleValue,
              let width = (value["width"] as? NSNumber)?.doubleValue, let height = (value["height"] as? NSNumber)?.doubleValue,
              [x, y, width, height].allSatisfy(\.isFinite) else { return nil }
        let opacity = min(1, max(0, (value["opacity"] as? NSNumber)?.doubleValue ?? 1))
        guard width >= 1, height >= 1, opacity > 0.01 else { return nil }
        return (NSRect(x: x, y: y, width: min(width, 4_000), height: min(height, 4_000)), CGFloat(opacity))
    }
}

/// Liquid Glass behind the main window's page where the page leaves room for it: the sidebar is a column of real glass
/// over the desktop, and the page draws its text on top. It is the system's own material, so it follows
/// System Settings › Appearance › Liquid Glass and Reduce Transparency by itself; Sayzen sets no tint, style or
/// alpha on it. The page reports where its shapes are (`window_glass`) whenever they move. Until it does, or when
/// it has none (onboarding), the window is plain paper as before; before macOS 26 it always is.
@MainActor final class WindowGlass {
    /// The shapes a page may place, by name.
    nonisolated static let names = ["sidebar"]
    let view: NSView
    private weak var window: NSWindow?
    private var shapes: [String: NSView] = [:]
    private var paper: NSColor = .windowBackgroundColor
    /// Whether any glass shows, so the window is see-through around it.
    private(set) var isShowing = false

    static var isAvailable: Bool { VoiceGlass.isAvailable }

    init(page: NSView) {
        guard #available(macOS 26, *) else { view = page; return }
        let root = FlippedView()
        let container = NSGlassEffectContainerView()
        let content = FlippedView()
        content.autoresizingMask = [.width, .height]
        container.contentView = content
        for name in Self.names {
            let glass = NSGlassEffectView()
            glass.isHidden = true
            content.addSubview(glass)
            shapes[name] = glass
        }
        for child in [container, page] {
            child.frame = root.bounds; child.autoresizingMask = [.width, .height]
            root.addSubview(child)
        }
        view = root
    }

    /// Makes the glass and page the window's content. `paper` shows wherever the page has not painted yet.
    func attach(to window: NSWindow, paper: NSColor) {
        self.window = window
        window.contentView = view
        setPaper(paper)
    }

    func setPaper(_ color: NSColor) { paper = color; updateWindow() }

    /// Shapes from the page, in its points from the top left: `{ sidebar: {x, y, width, height, radius} }`.
    func apply(_ value: [String: Any]) {
        guard #available(macOS 26, *) else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (name, glass) in shapes {
            guard let glass = glass as? NSGlassEffectView else { continue }
            let shape = Self.shape(value[name])
            glass.isHidden = shape == nil
            guard let shape else { continue }
            glass.frame = shape.frame
            glass.cornerRadius = shape.radius
            // A tall shape (the sidebar) keeps its margins while the window is resized, before the page reports again.
            glass.autoresizingMask = shape.frame.height > view.bounds.height / 2 ? [.height] : []
        }
        CATransaction.commit()
        isShowing = shapes.values.contains { !$0.isHidden }
        updateWindow()
    }

    private func updateWindow() {
        guard let window else { return }
        // See-through only while glass shows, so the desktop is what the glass refracts.
        window.isOpaque = !isShowing
        window.backgroundColor = isShowing ? .clear : paper
        window.invalidateShadow()
    }

    /// A visible shape with its corner radius, or nil for one that is gone, empty or malformed.
    nonisolated static func shape(_ value: Any?) -> (frame: NSRect, radius: CGFloat)? {
        guard let shape = VoiceGlass.shape(value) else { return nil }
        let radius = ((value as? [String: Any])?["radius"] as? NSNumber)?.doubleValue ?? 0
        let limit = min(shape.frame.width, shape.frame.height) / 2
        return (shape.frame, radius.isFinite ? min(limit, max(0, CGFloat(radius))) : 0)
    }
}

/// Liquid Glass under the island on a screen without a notch. On a Mac's own screen the island is black and grows out
/// of the hardware notch; on another display there is no notch for it to come from, so it is a piece of glass that
/// drops from under the menu bar instead. The page draws the island's contents and reports the island's shape every
/// frame while it moves (`island_glass`); the glass follows. Before macOS 26 there is no glass and the island stays black.
@MainActor final class IslandGlass {
    let view: NSView
    private var glass: NSView?
    /// Counts the times the glass was cleared behind the page's back (the panel hid), so the page reports again.
    private(set) var epoch = 0

    init(page: NSView) {
        guard #available(macOS 26, *) else { view = page; return }
        let root = FlippedView()
        let container = NSGlassEffectContainerView()
        let content = FlippedView()
        container.contentView = content
        let shape = NSGlassEffectView()
        shape.isHidden = true
        content.addSubview(shape)
        glass = shape
        for child in [container, page] {
            child.frame = root.bounds; child.autoresizingMask = [.width, .height]
            root.addSubview(child)
        }
        view = root
    }

    /// Light or dark glass, following the person's setting, as the pill's does.
    func setTheme(dark: Bool) {
        let name: NSAppearance.Name = dark ? .darkAqua : .aqua
        if view.appearance?.name != name { view.appearance = NSAppearance(named: name) }
    }

    /// The island's shape from the page, in its points from the top left: `{ island: {x, y, width, height, radius, opacity} }`.
    func apply(_ value: [String: Any]) {
        guard #available(macOS 26, *), let glass = glass as? NSGlassEffectView else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let shape = WindowGlass.shape(value["island"]), opacity = VoiceGlass.shape(value["island"])?.opacity ?? 0
        glass.isHidden = shape == nil
        if let shape { glass.frame = shape.frame; glass.cornerRadius = shape.radius; glass.alphaValue = opacity }
        CATransaction.commit()
    }

    func hide() { epoch += 1; apply([:]) }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
