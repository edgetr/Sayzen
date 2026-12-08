import AppKit
import Foundation

/// Recording and an island's closing animation can own different displays.
struct OverlayScreenLease<Screen> {
    private(set) var activeScreen: Screen?
    private(set) var commandScreen: Screen?
    private var capturedTurn: String?

    mutating func beginIfNeeded(turn: String, busy: Bool, command: Bool, screen: () -> Screen?) {
        guard busy, capturedTurn != turn else { return }
        capturedTurn = turn; activeScreen = screen()
        if command { commandScreen = activeScreen }
    }
    mutating func finishIdle(commandVisible: Bool) {
        if !commandVisible { activeScreen = nil }
    }
    mutating func commandLeft(operationBusy: Bool) {
        commandScreen = nil
        if !operationBusy { activeScreen = nil }
    }
    mutating func preview(screen: Screen?, command: Bool) {
        activeScreen = screen
        if command { commandScreen = screen }
    }
}

enum SpeakingPlacement {
    static func frame(visibleFrame: NSRect, verticalOffset: CGFloat) -> NSRect {
        let width: CGFloat = 148, height: CGFloat = 52
        let bottom = visibleFrame.minY + 26 + verticalOffset
        return NSRect(x: visibleFrame.midX - width / 2,
                      y: max(visibleFrame.minY, min(bottom, visibleFrame.maxY - height)), width: width, height: height)
    }
}

enum CommandPlacement {
    static let width: CGFloat = 576
    static let initialHeight: CGFloat = 32

    static func height(_ requested: CGFloat) -> CGFloat {
        guard requested.isFinite else { return 480 }
        return max(32, min(480, requested.rounded(.toNearestOrAwayFromZero)))
    }

    static func frame(screenFrame: NSRect, requestedHeight: CGFloat) -> NSRect {
        let value = height(requestedHeight)
        return NSRect(x: screenFrame.midX - width / 2, y: screenFrame.maxY - value, width: width, height: value)
    }
}

/// Shows a file an answer or an agent mentions, selected in Finder. It never opens or runs anything: the path must be
/// absolute (or start with ~), and a file that is gone shows its nearest folder that still exists.
enum FinderReveal {
    static func target(_ raw: String, home: String = NSHomeDirectory()) -> URL? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, path.count <= 4_096, !path.contains("\0") else { return nil }
        if path.hasPrefix("file://"), let url = URL(string: path), url.isFileURL { path = url.path }
        if path == "~" || path.hasPrefix("~/") { path = home + path.dropFirst() }
        guard path.hasPrefix("/") else { return nil }
        var url = URL(fileURLWithPath: path).standardizedFileURL
        while !FileManager.default.fileExists(atPath: url.path) {
            let parent = url.deletingLastPathComponent()
            guard parent.path != url.path else { return nil }
            url = parent
        }
        return url
    }

    @MainActor static func reveal(_ raw: String) -> Bool {
        guard let url = target(raw) else { return false }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return true
    }
}
