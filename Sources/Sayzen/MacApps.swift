import AppKit

/// The Mac's apps by the names people say, read from the apps themselves. Nothing here knows any particular app.
/// Everything that reaches the Mac is a closure, so tests never open anything.
@MainActor struct MacApps {
    struct App: Equatable {
        /// What the Finder shows first, then the bundle's other names.
        let names: [String]
        let bundle: String
        let url: URL
        var name: String { names.first ?? bundle }
    }
    struct Front: Equatable { let pid: pid_t; let bundle: String }
    struct Opened: Equatable { let name: String; let bundle: String; let inFront: Bool }

    var installed: () -> [App] = { Self.scan() }
    var launch: (URL) async throws -> (name: String, bundle: String) = Self.launch
    /// Opens a document, folder or page: in the given app, or in the one macOS uses for it.
    var openItem: (URL, App?) async throws -> (name: String, bundle: String) = Self.openItem
    /// Bundle IDs of the apps that open an item: the same app can be reached by more than one path.
    var handlers: (URL) -> [String] = { NSWorkspace.shared.urlsForApplications(toOpen: $0).compactMap { Bundle(url: $0)?.bundleIdentifier } }
    var front: () -> Front? = {
        NSWorkspace.shared.frontmostApplication.flatMap { app in app.bundleIdentifier.map { Front(pid: app.processIdentifier, bundle: $0) } }
    }
    /// How long an opened app has to come to the front before the result says it hasn't.
    var patience: Duration = .seconds(4)

    // MARK: Finding

    /// The one app a spoken name means. Two equally good matches are a question for the person, never a guess.
    func find(_ spoken: String) throws -> App {
        let name = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200 else { throw LocalCommandError(message: "Name the app to open.") }
        let apps = installed()
        if let exact = apps.first(where: { $0.bundle.caseInsensitiveCompare(name) == .orderedSame }) { return exact }
        let ranked = apps.compactMap { app in app.names.compactMap { Self.distance(name, from: $0) }.min().map { (app, $0) } }
        guard let best = ranked.map(\.1).min() else {
            throw LocalCommandError(message: "No installed app is called “\(name)”. Look for its name with list_apps.")
        }
        var seen = Set<String>()
        let matches = ranked.filter { $0.1 == best }.map(\.0).filter { seen.insert($0.bundle).inserted }
        guard matches.count == 1 else {
            throw LocalCommandError(message: "Several apps match “\(name)”: \(matches.prefix(6).map(\.name).joined(separator: ", ")). Ask which one.")
        }
        return matches[0]
    }

    /// How many words of an app's name a spoken name leaves out: 0 for the whole name however it is spaced, nil when
    /// it isn't that app. Only whole words count, next to each other. Initials ("VS Code") stand for such words without
    /// counting as them, so a full name always wins.
    nonisolated static func distance(_ spoken: String, from name: String) -> Int? {
        let said = words(spoken), full = words(name)
        guard !said.isEmpty, !full.isEmpty else { return nil }
        if said.joined() == full.joined() { return 0 }
        func used(_ said: ArraySlice<String>, _ full: ArraySlice<String>) -> Int? {
            guard let word = said.first else { return 0 }
            guard let next = full.first else { return nil }
            if word == next, let rest = used(said.dropFirst(), full.dropFirst()) { return rest + 1 }
            let count = word.count
            guard count >= 2, full.count >= count, word == String(full.prefix(count).compactMap(\.first)),
                  let rest = used(said.dropFirst(), full.dropFirst(count)) else { return nil }
            return rest
        }
        return full.indices.compactMap { used(said[...], full[$0...]) }.max().map { full.count - $0 }
    }

    nonisolated static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    // MARK: Opening

    func open(_ app: App) async throws -> Opened {
        try Task.checkCancellation()
        let opened = try await launch(app.url)
        guard opened.bundle == app.bundle else { throw ComputerError.opening }
        return Opened(name: opened.name, bundle: opened.bundle, inFront: try await comesToFront(opened.bundle))
    }

    func open(_ item: URL, in app: App?) async throws -> Opened {
        try Task.checkCancellation()
        let opened = try await openItem(item, app)
        if let app, opened.bundle != app.bundle { throw ComputerError.opening }
        return Opened(name: opened.name, bundle: opened.bundle, inFront: try await comesToFront(opened.bundle))
    }

    /// An app that says it opens this kind of item, so a document never goes to one that would run it.
    func handles(_ item: URL, _ app: App) -> Bool {
        handlers(item).contains { $0.caseInsensitiveCompare(app.bundle) == .orderedSame }
    }

    private func comesToFront(_ bundle: String) async throws -> Bool {
        let deadline = ContinuousClock.now + patience
        while true {
            try Task.checkCancellation()
            if front()?.bundle == bundle { return true }
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: This Mac

    nonisolated static let folders = [URL(fileURLWithPath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
                          URL(fileURLWithPath: "/System/Applications")]

    static func scan(_ roots: [URL] = folders, running: [URL]? = nil) -> [App] {
        let files = FileManager.default
        // macOS lists some of its own apps through links it marks hidden, so only dot names are left out.
        func contents(_ folder: URL) -> [URL] {
            ((try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []).filter { !$0.lastPathComponent.hasPrefix(".") }
        }
        // Suites and Utilities keep their apps one folder down.
        var found = roots.flatMap { contents($0).flatMap { $0.pathExtension == "app" ? [$0] : $0.hasDirectoryPath ? contents($0) : [] } }
        // Apps kept elsewhere (the Finder among them) count while they run.
        found += running ?? NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.bundleURL)
        var seen = Set<String>()
        return found.filter { $0.pathExtension == "app" && seen.insert($0.standardizedFileURL.path).inserted }.compactMap { url in
            guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { return nil }
            func plain(_ name: String) -> String { name.hasSuffix(".app") ? String(name.dropLast(4)) : name }
            var known = Set<String>()
            let names = [files.displayName(atPath: url.path), url.lastPathComponent,
                         bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                         bundle.object(forInfoDictionaryKey: "CFBundleName") as? String]
                .compactMap { $0.map(plain) }.filter { !$0.isEmpty && known.insert($0).inserted }
            return App(names: names, bundle: id, url: url)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func launch(_ url: URL) async throws -> (name: String, bundle: String) {
        identity(try await NSWorkspace.shared.openApplication(at: url, configuration: .init()))
    }

    private static func openItem(_ item: URL, _ app: App?) async throws -> (name: String, bundle: String) {
        if let app { return identity(try await NSWorkspace.shared.open([item], withApplicationAt: app.url, configuration: .init())) }
        return identity(try await NSWorkspace.shared.open(item, configuration: .init()))
    }

    private static func identity(_ app: NSRunningApplication) -> (name: String, bundle: String) {
        (app.localizedName ?? app.bundleIdentifier ?? "", app.bundleIdentifier ?? "")
    }
}

/// The ordinary tools a turn with the person there (a held Command, a conversation, Home's chat) uses itself to act on
/// the Mac, instead of handing every small thing to a task. Each keeps its own policy and approval.
enum MacControl {
    static let utilities = "mcp__system__utilities"
    static let files = "mcp__system__find_read_open"
    static let script = "mcp__system__run_script"
    static let shortcuts = "mcp__system__shortcuts"
    static let tools: Set<String> = [utilities, files, script, shortcuts]

    /// What such a turn is offered of the catalog: these and the others it names. Everything else is a task's.
    static func direct(_ definitions: [[String: Any]], and others: String...) -> [[String: Any]] {
        definitions.filter { ($0["name"] as? String).map { tools.contains($0) || others.contains($0) } ?? false }
    }

    static func opensApp(_ name: String, _ arguments: [String: Any]) -> Bool {
        name == utilities && arguments["action"] as? String == "open_app"
    }
    /// Brings an app to the front: by name, or with a page, file or folder.
    static func opens(_ name: String, _ arguments: [String: Any]) -> Bool {
        opensApp(name, arguments) || name == files && arguments["action"] as? String == "open"
    }

    /// Written from what this turn is really offered, so the model neither promises nor denies too much.
    static func instructions(for definitions: [[String: Any]]) -> String {
        let offered = Set(definitions.compactMap { $0["name"] as? String }).intersection(tools)
        var lines = ["""


        Decide whether the person wants an explanation or an action. For instructions ("How do I…?", "Tell me how to…"), \
        explain the steps without calling any tools. For a request to act, do it now with your tools. \
        Work out the steps the request needs, across as many apps as it takes, and \
        carry them out in order. Read each result before the next step, and say something is done only when a result shows it.
        """]
        if offered.contains(utilities) {
            lines.append("- utilities open_app opens any installed app or brings it to the front, by its everyday name. in_front says whether it got there. If the name isn't found, look with list_apps; if several match, ask which.")
        } else {
            lines.append("- Opening apps by name is turned off. If it's needed, say that Apps, math and dates in Settings › Connections turns it on.")
        }
        if offered.contains(files) {
            lines.append("- find_read_open action open opens a web page, file or folder, in its default app or in the one named in app.")
        } else {
            lines.append("- Opening files and pages is turned off. If it's needed, say that Files and apps in Settings › Connections turns it on.")
        }
        if offered.contains(script) {
            lines.append("- run_script tells an app to do something through its own scripting commands (create, send, play, change, read). Use one script for steps that belong together and have it return the resulting state, so you can check it. Never simulate clicks or keystrokes in a script.")
        }
        if offered.contains(shortcuts) { lines.append("- shortcuts lists and runs the person's own shortcuts.") }
        lines.append("- These tools ask for approval themselves, so don't ask first. If one is declined or fails, stop there and say what was and wasn't done. Never reach the same result another way after a refusal.")
        lines.append("Never perform an example, a hypothetical, or an action the person just asked how to do. Answer those questions in words only.")
        return lines.joined(separator: "\n")
    }
}
