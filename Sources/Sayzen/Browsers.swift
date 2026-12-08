import AppKit
import Foundation
import os

/// The person's web browsers, so the assistant scripts the one they use rather than assuming Safari.
enum Browsers {
    enum Dialect: Equatable { case safari, chromium, none }
    struct Browser: Equatable { let name: String; let bundleID: String; let dialect: Dialect; let isDefault: Bool }

    /// Browsers that can't be scripted but are still worth naming, so pages open in them rather than in Safari.
    private static let known: Set<String> = ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
                                             "app.zen-browser.zen", "io.gitlab.librewolf-community", "net.waterfox.waterfox"]

    /// The default browser first, then the others that open web pages: scriptable ones and known browsers only (apps
    /// that merely accept links, like chat apps, aren't browsers). Copies inside caches and hidden folders are skipped.
    static func installed(workspace: NSWorkspace = .shared) -> [Browser] {
        let page = URL(string: "https://example.com")!
        let defaultApp = workspace.urlForApplication(toOpen: page)?.standardizedFileURL
        var seen = Set<String>(), browsers: [Browser] = []
        for app in [defaultApp].compactMap({ $0 }) + workspace.urlsForApplications(toOpen: page) {
            let path = app.standardizedFileURL.path
            guard !path.contains("/Library/Caches/"), !path.contains("/."), let bundle = Bundle(url: app),
                  let id = bundle.bundleIdentifier, seen.insert(id).inserted else { continue }
            let isDefault = app.standardizedFileURL == defaultApp
            let dialect = dialect(of: bundle)
            guard isDefault || dialect != .none || known.contains(id) else { continue }
            let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? app.deletingPathExtension().lastPathComponent
            browsers.append(Browser(name: name, bundleID: id, dialect: dialect, isDefault: isDefault))
        }
        return browsers
    }

    private static let found = OSAllocatedUnfairLock<(at: Date, browsers: [Browser])?>(initialState: nil)
    /// `installed()`, looked up again at most every five minutes: it asks Launch Services and reads every candidate's
    /// bundle and scripting definition from disk, and the meeting watcher (every few seconds) and each assistant
    /// turn ask for it.
    static func recent(now: Date = Date()) -> [Browser] {
        if let cached = found.withLock({ $0 }), abs(now.timeIntervalSince(cached.at)) < 300 { return cached.browsers }
        let browsers = installed()
        found.withLock { $0 = (now, browsers) }
        return browsers
    }

    /// Which AppleScript dictionary the browser has, read from its scripting definition.
    static func dialect(of bundle: Bundle) -> Dialect {
        // A boolean in most browsers, the string "Yes" in Safari.
        let enabled = bundle.object(forInfoDictionaryKey: "NSAppleScriptEnabled")
        guard enabled as? Bool == true || ["yes", "true"].contains((enabled as? String)?.lowercased()),
              let file = bundle.object(forInfoDictionaryKey: "OSAScriptingDefinition") as? String,
              let url = bundle.url(forResource: (file as NSString).deletingPathExtension, withExtension: (file as NSString).pathExtension),
              let sdef = try? String(contentsOf: url, encoding: .utf8) else { return .none }
        return dialect(sdef: sdef)
    }

    static func dialect(sdef: String) -> Dialect {
        if sdef.contains(#"name="do JavaScript""#), sdef.contains(#"name="current tab""#) { return .safari }
        if sdef.contains(#"name="active tab""#), sdef.contains(#"name="execute""#) { return .chromium }
        return .none
    }

    /// One paragraph for the model's instructions; empty when no browser was found.
    static func context(_ browsers: [Browser] = recent()) -> String {
        guard !browsers.isEmpty else { return "" }
        let listed = browsers.map { browser -> String in
            var notes: [String] = []
            if browser.isDefault { notes.append("default") }
            switch browser.dialect {
            case .safari: notes.append("Safari-style AppleScript")
            case .chromium: notes.append("Chrome-style AppleScript")
            case .none: notes.append("not scriptable")
            }
            return "\(browser.name) (\(notes.joined(separator: ", ")))"
        }
        return """
        Browsers on this Mac: \(listed.joined(separator: "; ")). Use the default browser unless the user names another, and \
        address it by that name in run_script (never assume Safari). Chrome-style: URL/title of active tab of front window, \
        tell active tab of front window to execute javascript "…" (the browser must allow JavaScript from Apple Events), make new tab with properties {URL:"…"}. Safari-style: \
        URL/name of current tab of front window, do JavaScript "…" in current tab of front window (Develop › Allow JavaScript from Apple Events). Open a page with \
        find_read_open action open, which uses the default browser.
        """
    }
}
