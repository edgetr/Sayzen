import AppKit
import CoreAudio
import Darwin
import Foundation

// Meetings, part one: knowing when a call starts and ends (docs/NOTES.md, "Meetings"). Core Audio lists every
// process connected to the audio system and whether each is capturing input right now (macOS 14.2's process objects).
// A call is a known meeting app, or a browser showing a meeting site, capturing the microphone. Sayzen never opens the
// microphone to find out: it reads those properties every few seconds while Settings › Meetings is on.

/// A service people meet in: its apps (by bundle identifier, helpers included) and its sites.
struct MeetingService: Equatable, Sendable {
    let id: String
    let name: String
    /// A process belongs to the service when its bundle identifier is one of these or starts with one and a dot
    /// (helpers: `com.tinyspeck.slackmacgap.helper`, `us.zoom.CptHost`).
    let bundles: [String]
    /// Hosts (and their subdomains) whose pages are this service's calls in a browser.
    let hosts: [String]
    /// Only pages under these paths count (Slack's huddles), or every page when empty.
    var paths: [String] = []
    /// The site's calls have no address of their own: they happen on its first page (WhatsApp Web lives at "/"), so
    /// that page counts. For every other service a page at "/" is its home or sign-in, not a call.
    var callsAtRoot = false
}

enum MeetingCatalog {
    /// Bundle identifiers checked on this Mac (mdls and each helper's Info.plist, 2026-11-01): Zoom `us.zoom.xos` with
    /// `us.zoom.CptHost` and `us.zoom.aomhost`, Teams `com.microsoft.teams2` with `.helper`, Slack
    /// `com.tinyspeck.slackmacgap` with `.helper`, Discord `com.hnc.Discord` with `.helper`, WhatsApp
    /// `net.whatsapp.WhatsApp`, FaceTime `com.apple.FaceTime` (its calls run in `com.apple.avconferenced`). From
    /// Installomator's and Homebrew's catalogs: Webex `Cisco-Systems.Spark`, Webex Meetings
    /// `com.cisco.webexmeetingsapp`, classic Teams `com.microsoft.teams`.
    static let services: [MeetingService] = [
        MeetingService(id: "zoom", name: "Zoom", bundles: ["us.zoom"], hosts: ["zoom.us", "zoom.com"]),
        MeetingService(id: "teams", name: "Microsoft Teams", bundles: ["com.microsoft.teams2", "com.microsoft.teams"],
                       hosts: ["teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft"]),
        MeetingService(id: "meet", name: "Google Meet", bundles: [], hosts: ["meet.google.com"]),
        MeetingService(id: "slack", name: "Slack", bundles: ["com.tinyspeck.slackmacgap"], hosts: ["app.slack.com"], paths: ["/huddle"]),
        MeetingService(id: "facetime", name: "FaceTime", bundles: ["com.apple.FaceTime", "com.apple.avconferenced"], hosts: ["facetime.apple.com"]),
        MeetingService(id: "webex", name: "Webex", bundles: ["Cisco-Systems.Spark", "com.cisco.webexmeetingsapp"], hosts: ["webex.com"]),
        MeetingService(id: "discord", name: "Discord", bundles: ["com.hnc.Discord"], hosts: ["discord.com"], paths: ["/channels"]),
        MeetingService(id: "whatsapp", name: "WhatsApp", bundles: ["net.whatsapp.WhatsApp"], hosts: ["web.whatsapp.com"], callsAtRoot: true),
    ]
    static let ids = Set(services.map(\.id))
    static func service(_ id: String) -> MeetingService? { services.first { $0.id == id } }

    static func matches(_ bundleID: String, _ prefix: String) -> Bool {
        bundleID == prefix || bundleID.hasPrefix(prefix + ".")
    }
    /// The service a process's bundle identifier belongs to.
    static func service(bundleID: String) -> MeetingService? {
        guard !bundleID.isEmpty else { return nil }
        return services.first { $0.bundles.contains { matches(bundleID, $0) } }
    }
    /// The service whose call a page is.
    static func service(page: URL) -> MeetingService? {
        guard ["http", "https"].contains(page.scheme?.lowercased() ?? ""), let host = page.host?.lowercased() else { return nil }
        let path = page.path.lowercased()
        return services.first { service in
            service.hosts.contains { host == $0 || host.hasSuffix("." + $0) }
                && (service.paths.isEmpty || service.paths.contains { path.hasPrefix($0) })
                // A service's home page or sign-in isn't a call: a call has a path past "/", except where the
                // site's calls happen on its first page.
                && (service.callsAtRoot || path.count > 1)
        }
    }
}

/// A process connected to Core Audio, as Sayzen sees it.
struct AudioClient: Equatable, Sendable {
    var pid: pid_t
    var bundleID: String
    var input: Bool
    /// The Core Audio process object, for a tap.
    var object: AudioObjectID = 0
}

/// A browser page, for finding a meeting site.
struct BrowserPage: Equatable, Sendable {
    var browser: String
    var browserName: String
    var url: URL?
    var title: String
    /// The browser's main window shows it (the window the person is in), as Accessibility says.
    var isMain = false
}

/// A call under way: the service, where it runs (the app, or the browser showing the site) and its processes.
struct MeetingSighting: Equatable, Sendable {
    var service: String
    var serviceName: String
    /// The app the call is in: the service's own app, or the browser.
    var appBundleID: String
    var appName: String
    /// Processes of that app capturing the microphone now.
    var pids: Set<pid_t>
    /// The page in a browser, when the call is on a site.
    var page: URL?
    var isSite: Bool { page != nil }
    /// Sure that this is the call using the microphone. A site's call is, only when the browser's main window shows it
    /// (or the browser has a single window) and no other window shows another service's page: a browser's pages
    /// don't say which one uses the microphone. Under Always, a call that isn't sure is offered instead of recorded.
    var confident = true
}

/// Turns what Core Audio reports into a sighting. Pure: the running apps, parent processes and browser pages come in
/// as closures, so tests replay any Mac.
struct MeetingResolver {
    /// The bundle identifier and name of the app a process belongs to (itself, or the app that started it).
    var owningApp: (pid_t) -> (bundleID: String, name: String)?
    /// Installed browsers' bundle identifiers and names. Asked only when something that isn't a call app captures the
    /// microphone, and at most once a look.
    var browsers: () -> [String: String]
    /// Pages open in a running browser (each window's front tab), read only when that browser uses the microphone
    /// and its call isn't known already.
    var pages: (_ browser: String) -> [BrowserPage]
    var ownPID: pid_t = ProcessInfo.processInfo.processIdentifier

    /// `current` is the call already under way (`MeetingDetector.current`). When it is a site's, the browser still
    /// capturing the microphone is what says it goes on: its pages aren't read again (the call's tab may be behind
    /// another by now, and reading every window through Accessibility every few seconds for a whole call is the
    /// most this costs).
    func sighting(_ clients: [AudioClient], current: MeetingSighting? = nil) -> MeetingSighting? {
        let capturing = clients.filter { $0.input && $0.pid != ownPID }
        guard !capturing.isEmpty else { return nil }
        var sightings: [MeetingSighting] = []
        var browsersUsing: [String: Set<pid_t>] = [:]
        var found: [String: String]?
        var installedBrowsers: [String: String] {
            if let found { return found }
            let installed = browsers()
            found = installed
            return installed
        }
        for client in capturing {
            let owner = owningApp(client.pid)
            if let service = MeetingCatalog.service(bundleID: client.bundleID) ?? owner.flatMap({ MeetingCatalog.service(bundleID: $0.bundleID) }) {
                // FaceTime's calls run in avconferenced, which has no app: the call is FaceTime's.
                let app = owner.flatMap { MeetingCatalog.service(bundleID: $0.bundleID)?.id == service.id ? $0 : nil }
                if let index = sightings.firstIndex(where: { $0.service == service.id }) { sightings[index].pids.insert(client.pid); continue }
                sightings.append(MeetingSighting(service: service.id, serviceName: service.name, appBundleID: app?.bundleID ?? client.bundleID,
                                                 appName: app?.name ?? service.name, pids: [client.pid], page: nil))
                continue
            }
            // A browser: its own processes, or WebKit's shared ones (Safari's audio runs in com.apple.WebKit.GPU).
            if let browser = installedBrowsers.keys.first(where: { MeetingCatalog.matches(client.bundleID, $0) || owner?.bundleID == $0 }) {
                browsersUsing[browser, default: []].insert(client.pid)
            } else if client.bundleID.hasPrefix("com.apple.WebKit."), installedBrowsers["com.apple.Safari"] != nil {
                browsersUsing["com.apple.Safari", default: []].insert(client.pid)
            }
        }
        // The call under way comes first while it still captures: another call app opening the microphone meanwhile
        // (a second meeting app, a site's call) mustn't end its recording.
        if let current, !current.isSite, let same = sightings.first(where: { $0.service == current.service }) { return same }
        if var current, current.isSite, let pids = browsersUsing[current.appBundleID] { current.pids = pids; return current }
        if let app = sightings.first { return app }
        for (browser, pids) in browsersUsing.sorted(by: { $0.key < $1.key }) {
            let open = pages(browser)
            let calls = open.compactMap { page in Self.service(of: page).map { (page: page, service: $0) } }
            guard let call = calls.first(where: { $0.page.isMain }) ?? calls.first else { continue }
            let sure = Set(calls.map(\.service.id)) == [call.service.id]
                && (call.page.isMain || (!open.contains(where: \.isMain) && open.count == 1))
            return MeetingSighting(service: call.service.id, serviceName: call.service.name, appBundleID: browser,
                                   appName: installedBrowsers[browser] ?? call.page.browserName, pids: pids,
                                   page: call.page.url ?? URL(string: "https://" + (call.service.hosts.first ?? "")), confident: sure)
        }
        return nil
    }

    /// A page's service: by its address, or, when the browser doesn't say which page it shows, by its title.
    static func service(of page: BrowserPage) -> MeetingService? {
        if let url = page.url { return MeetingCatalog.service(page: url) }
        let title = page.title
        // Fallbacks for browsers that give only the tab's title. Google Meet titles a call "Meet - abc-defg-hij".
        if title.hasPrefix("Meet - ") || title.hasPrefix("Meet – ") { return MeetingCatalog.service("meet") }
        if title.hasSuffix("| Microsoft Teams") { return MeetingCatalog.service("teams") }
        return nil
    }
}

/// When a call begins and ends. A call counts once its app has used the microphone for `onset` (a moment's check of
/// the microphone isn't a call), and ends once it hasn't for `grace` (a reconnect or a muted moment isn't the end).
struct MeetingDetector {
    enum Event: Equatable { case began(MeetingSighting), ended(MeetingSighting) }
    var onset: TimeInterval = 4
    var grace: TimeInterval = 15
    private(set) var current: MeetingSighting?
    private var candidate: (sighting: MeetingSighting, since: Date)?
    private var lastSeen: Date?

    init(onset: TimeInterval = 4, grace: TimeInterval = 15) { self.onset = onset; self.grace = grace }

    mutating func observe(_ sighting: MeetingSighting?, at now: Date) -> Event? {
        if let current {
            // The same service still capturing keeps the call going (its processes may change: a helper restarts).
            if let sighting, sighting.service == current.service {
                lastSeen = now; self.current?.pids = sighting.pids
                return nil
            }
            guard now.timeIntervalSince(lastSeen ?? now) >= grace else { return nil }
            self.current = nil; candidate = nil; lastSeen = nil
            return .ended(current)
        }
        guard let sighting else { candidate = nil; return nil }
        if let candidate, candidate.sighting.service == sighting.service {
            guard now.timeIntervalSince(candidate.since) >= onset else { return nil }
            current = sighting; lastSeen = now; self.candidate = nil
            return .began(sighting)
        }
        candidate = (sighting, now)
        return nil
    }

    /// Forgets the call (meetings turned off): the next sighting starts over.
    mutating func reset() { current = nil; candidate = nil; lastSeen = nil }
}

// MARK: This Mac

/// Reads Core Audio's process objects. Each read is a handful of property calls, no audio.
enum AudioProcesses {
    static var available: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    /// Every process connected to Core Audio, and whether it captures input now. That question is the slow one
    /// (measured on a Mac with 44 processes: 0.8 ms each, against 0.04 ms for a PID or a bundle identifier), so
    /// whether a process plays sound, which nothing here needs, isn't asked. Safe on any thread; the meeting watcher
    /// reads away from the main one.
    static func clients() -> [AudioClient] {
        guard available else { return [] }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &objects) == noErr else { return [] }
        return objects.compactMap { object in
            guard let pid = read(object, kAudioProcessPropertyPID, pid_t(0)) else { return nil }
            let bundle = read(object, kAudioProcessPropertyBundleID, "" as CFString).map { $0 as String } ?? ""
            return AudioClient(pid: pid, bundleID: bundle, input: (read(object, kAudioProcessPropertyIsRunningInput, UInt32(0)) ?? 0) != 0, object: object)
        }
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
        return status == noErr ? value : nil
    }

    /// The app a process belongs to: itself when it is an app, or the nearest app among its parents (Electron's and
    /// Zoom's helpers are started by their app; WebKit's shared processes by launchd, so they have none).
    @MainActor static func owningApp(_ pid: pid_t) -> (bundleID: String, name: String)? {
        var current = pid
        for _ in 0..<4 {
            if let app = NSRunningApplication(processIdentifier: current), let id = app.bundleIdentifier {
                return (id, app.localizedName ?? id)
            }
            guard let parent = parentPID(current), parent > 1, parent != current else { return nil }
            current = parent
        }
        return nil
    }

    static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }
}

/// What a browser is asked through Accessibility, with a limit on the wait. Without one, a browser that has stopped
/// answering holds each question for the system's long default, and Sayzen's main thread with it. A question that
/// waited its whole time is the last one asked in that look: the browser is asked again at the next.
struct BrowserQuestions {
    /// Seconds one question may take.
    static let patience: Float = 0.25
    /// Asks for one attribute's value and says how long the answer took.
    var ask: (_ element: AXUIElement, _ attribute: String) -> (error: AXError, value: CFTypeRef?, seconds: Double) = BrowserQuestions.system
    /// A question went unanswered: nothing more is asked.
    private(set) var unanswered = false
    private(set) var asked = 0

    mutating func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        guard !unanswered else { return nil }
        asked += 1
        let answer = ask(element, attribute)
        // "Cannot complete" at once is an element that went away, as before; after the whole wait it is a browser
        // that doesn't answer.
        if answer.error == .cannotComplete, answer.seconds >= Double(Self.patience) * 0.8 { unanswered = true }
        return answer.error == .success ? answer.value : nil
    }

    static func system(_ element: AXUIElement, _ attribute: String) -> (error: AXError, value: CFTypeRef?, seconds: Double) {
        // The limit belongs to the element it is set on, not to the ones it hands back.
        AXUIElementSetMessagingTimeout(element, patience)
        let began = DispatchTime.now().uptimeNanoseconds
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (error, value, Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000_000)
    }
}

/// The front page of each window of a running browser, through Accessibility (which Sayzen already has for
/// dictation): no Apple Events, so no browser asks "Sayzen wants to control…". A meeting in a background tab is
/// found once it is the front tab of some window, which a call's tab usually is when it starts.
@MainActor enum BrowserPages {
    /// Chromium builds its accessibility tree only once asked; each browser process is asked once.
    private static var askedForTree: Set<pid_t> = []

    static func pages(browser bundleID: String, name: String) -> [BrowserPage] {
        guard AXIsProcessTrusted(), let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return [] }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, BrowserQuestions.patience)
        if !askedForTree.contains(app.processIdentifier),
           AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue) != .cannotComplete {
            askedForTree.insert(app.processIdentifier)
        }
        var questions = BrowserQuestions()
        return pages(of: element, browser: bundleID, name: name, questions: &questions)
    }

    /// Each window's front page, for as long as the browser answers.
    static func pages(of application: AXUIElement, browser bundleID: String, name: String, questions: inout BrowserQuestions) -> [BrowserPage] {
        let windows = (questions.value(application, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var pages: [BrowserPage] = [], read: [AXUIElement] = []
        for window in windows.prefix(12) {
            let address = url(window: window, questions: &questions)
            let title = questions.value(window, kAXTitleAttribute) as? String ?? ""
            // A window the browser stopped answering about isn't a page with no address: it is left out.
            guard !questions.unanswered else { break }
            pages.append(BrowserPage(browser: bundleID, browserName: name, url: address, title: title)); read.append(window)
        }
        // The window the person is in, which says which call is theirs when several windows show call sites.
        if !pages.isEmpty, let main = questions.value(application, kAXMainWindowAttribute) ?? questions.value(application, kAXFocusedWindowAttribute) {
            for index in read.indices where CFGetTypeID(main) == AXUIElementGetTypeID() && CFEqual(main, read[index]) { pages[index].isMain = true }
        }
        return pages
    }

    private static func webURL(_ value: CFTypeRef?) -> URL? {
        let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
        return url.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") && $0.host != nil ? $0 : nil }
    }

    /// The window's document (Safari), or the address of the first web area inside it (Chromium), looking at no more
    /// than a few hundred elements.
    private static func url(window: AXUIElement, questions: inout BrowserQuestions) -> URL? {
        if let url = webURL(questions.value(window, kAXDocumentAttribute)) { return url }
        var queue: [(AXUIElement, Int)] = [(window, 0)], next = 0
        while next < queue.count, next < 400, !questions.unanswered {
            let (element, depth) = queue[next]; next += 1
            if questions.value(element, kAXRoleAttribute) as? String == "AXWebArea", let url = webURL(questions.value(element, kAXURLAttribute)) { return url }
            guard depth < 10 else { continue }
            for child in (questions.value(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { queue.append((child, depth + 1)) }
        }
        return nil
    }
}
