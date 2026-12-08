import AppKit

/// The person's own glass settings, and the look Sayzen's pages draw from them.
///
/// - System Settings › Appearance › Liquid Glass is a slider from clear to tinted. macOS keeps it in the global
///   default `NSGlassTintAmount` (a float, 0 at the clear end), which AppKit's own `NSGlassEffectView` reads. There
///   is no public API to read it or to hear it change, so Sayzen reads the default and observes it.
/// - Accessibility › Display › Reduce Transparency and Increase Contrast are public (`NSWorkspace`).
///
/// Native glass (the pill, the words, the main window's sidebar) follows all of this by itself. The pages' own
/// glass (cards, menus, dialogs, notifications) can only blur page content, so it follows through the numbers in
/// `look`, which native passes to every page as CSS variables (web/src/lib/glass.ts).
struct SystemGlass: Equatable, Sendable {
    static let tintKey = "NSGlassTintAmount"

    /// The Liquid Glass slider: 0 is clear, 1 tinted.
    var tint: Double
    var reduceTransparency: Bool
    var increaseContrast: Bool

    init(tint: Any?, reduceTransparency: Bool = false, increaseContrast: Bool = false) {
        self.tint = Self.tint(tint)
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
    }

    /// The slider's stored value, clamped to 0…1. Missing or unreadable values mean the clear end, macOS's default.
    static func tint(_ value: Any?) -> Double {
        let number: Double?
        switch value {
        case let value as NSNumber where CFGetTypeID(value) != CFBooleanGetTypeID(): number = value.doubleValue
        case let value as String: number = Double(value.trimmingCharacters(in: .whitespaces))
        default: number = nil
        }
        guard let number, number.isFinite else { return 0 }
        return min(1, max(0, number))
    }

    @MainActor static func current(defaults: UserDefaults = .standard, workspace: NSWorkspace = .shared) -> SystemGlass {
        SystemGlass(tint: defaults.object(forKey: tintKey),
                    reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
                    increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast)
    }

    /// What the pages' glass looks like.
    struct Look: Equatable, Sendable {
        /// Reduce Transparency: surfaces are solid and nothing is blurred.
        var solid: Bool
        /// Increase Contrast: glass gets a visible outline.
        var contrast: Bool
        /// How much paper a glass surface of its own (a notification, the pill without native glass) holds, 0…1.
        var fill: Double
        /// How much of the raised colour a glass panel on the page keeps, 0…1 (it scales `bg-raised/70` and the like).
        var panel: Double
        /// How much of the surface colour the page lays over native glass where its text sits (the sidebar), 0…1.
        var wash: Double
        /// The blur of what is behind, in points.
        var blur: Double
        /// The saturation of what is behind.
        var saturate: Double
        /// The strength of the bright rim along the top edge, 0…1.
        var rim: Double
    }

    /// Clear glass is thin, barely blurred and defined by its bright edges; tinted glass holds more colour, frosts
    /// more and needs less edge. The wash over native glass stays thin, so the sidebar reads as glass and not as a
    /// grey panel; the system's glass carries the text. Reduce Transparency makes every surface solid.
    var look: Look {
        if reduceTransparency {
            return Look(solid: true, contrast: increaseContrast, fill: 1, panel: 1, wash: 1, blur: 0, saturate: 1, rim: increaseContrast ? 1 : 0.5)
        }
        let t = tint
        // More contrast asks for more body behind the text, as macOS's own glass does.
        let lift = increaseContrast ? 0.12 : 0
        return Look(solid: false, contrast: increaseContrast,
                    fill: min(1, 0.42 + 0.4 * t + lift), panel: min(1, 0.8 + 0.2 * t + lift), wash: min(1, 0.1 + 0.45 * t + lift),
                    blur: 12 + 20 * t, saturate: 1.9 - 0.6 * t, rim: increaseContrast ? 1 : 1 - 0.4 * t)
    }

    /// The look as the pages receive it. Numbers are rounded so an unchanged look serializes the same.
    var payload: [String: Any] {
        let look = look
        func round(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
        return ["solid": look.solid, "contrast": look.contrast, "tint": round(tint),
                "fill": round(look.fill), "panel": round(look.panel), "wash": round(look.wash),
                "blur": round(look.blur), "saturate": round(look.saturate), "rim": round(look.rim)]
    }
}

/// Watches the glass settings and reports each change once. The slider's default is observed directly (macOS
/// tells observers of a default when another process, here System Settings, changes it); accessibility changes
/// come from `NSWorkspace`. Coming back to Sayzen reads everything again, in case a change was missed.
@MainActor final class SystemGlassMonitor: NSObject {
    private(set) var current: SystemGlass
    var onChange: ((SystemGlass) -> Void)?
    private let defaults: UserDefaults
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        current = SystemGlass.current(defaults: defaults)
        super.init()
        defaults.addObserver(self, forKeyPath: SystemGlass.tintKey, options: [], context: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
    }

    deinit {
        defaults.removeObserver(self, forKeyPath: SystemGlass.tintKey)
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0); NotificationCenter.default.removeObserver($0) }
    }

    nonisolated override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        // Changes from another process arrive on any thread.
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
    }

    func refresh() {
        let next = SystemGlass.current(defaults: defaults)
        guard next != current else { return }
        current = next
        onChange?(next)
    }
}
