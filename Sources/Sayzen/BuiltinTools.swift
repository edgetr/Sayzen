import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The server id Sayzen's own tools (agent tasks, history search, notes, schedules…) are registered under.
enum BuiltinServer {
    static let sayzen = "sayzen"
}

@MainActor final class BuiltinTools {
    private unowned let model: AppModel
    private let clipboard: ClipboardHistory
    private var clipboardTimer: Timer?
    private weak var runtime: MCPRuntime?
    /// Whether the clipboard is being watched: only while the model can be given `clipboard_history`.
    private(set) var watchesClipboard = false
    private let apps: MacApps
    init(model: AppModel, clipboard: ClipboardHistory? = nil, apps: MacApps? = nil) {
        self.apps = apps ?? MacApps()
        self.model = model; self.clipboard = clipboard ?? ClipboardHistory()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in Task { @MainActor in self?.observeClipboard() } }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common); clipboardTimer = timer
    }
    func shutdown() { clipboardTimer?.invalidate(); clipboardTimer = nil; clipboard.clear() }
    /// One look at the clipboard, if the tool that searches its history is on (not switched off, not set to Never).
    /// While it is off the clipboard isn't read at all and nothing is kept; turned on again, the history starts
    /// from then, without whatever is on the clipboard at that moment.
    func observeClipboard() {
        let offered = runtime?.offersBuiltin(server: "system", name: "clipboard_history") ?? false
        if offered != watchesClipboard { watchesClipboard = offered; clipboard.clear() }
        if offered { clipboard.observe() }
    }
    func install(into runtime: MCPRuntime) {
        self.runtime = runtime
        func schema(_ properties: [String: Any], required: [String] = []) -> [String: Any] { ["type": "object", "properties": properties, "required": required] }
        let string: [String: Any] = ["type": "string"]
        runtime.registerBuiltin(server: "system", name: "utilities", title: "Apps, math and dates", description: "Open an installed Mac app or bring it to the front, list the installed apps, calculate arithmetic, or get the current date/time in requested IANA timezones. action: list_apps, open_app, calculate, date_time. open_app takes name, the app's everyday name or bundle id, and returns what opened and whether it is in front. Optional timezone or timezones selects zones such as Europe/Istanbul.", inputSchema: schema(["action": ["type": "string", "enum": ["list_apps", "open_app", "calculate", "date_time"]], "name": string, "expression": string, "timezone": string, "timezones": ["type": "array", "items": string]], required: ["action"]), approvalContext: { [apps = self.apps] arguments in
            guard arguments["action"] as? String == "open_app" else { return MCPBuiltinApprovalContext() }
            // The card names the app this will open, and exactly that one opens.
            let app = try apps.find(arguments["name"] as? String ?? "")
            return MCPBuiltinApprovalContext(arguments: ["action": "open_app", "name": app.name, "bundle_id": app.bundle, "path": app.url.path],
                                             authorizedHandler: { _ in Self.report(try await apps.open(app)) })
        }) { [weak self] arguments in
            guard let self else { throw CancellationError() }; return try await self.utilities(arguments)
        }
        runtime.registerBuiltin(server: "system", name: "find_read_open", title: "Files and apps", description: "Find files in an explicitly named folder, read a text file, or open a file/folder/URL. action: find, read, open. Supply a path, and query for find. open uses the default app, or the installed app named in app, and returns which app it opened in and whether that is in front.", inputSchema: schema(["action": ["type": "string", "enum": ["find", "read", "open"]], "path": string, "query": string, "app": string], required: ["action", "path"]), approvalContext: { [apps = self.apps] arguments in
            guard arguments["action"] as? String == "open" else { return MCPBuiltinApprovalContext() }
            var shown = arguments
            let app = try (arguments["app"] as? String).flatMap { $0.isEmpty ? nil : $0 }.map(apps.find)
            if let app { shown["app"] = app.name; shown["bundle_id"] = app.bundle }
            return MCPBuiltinApprovalContext(arguments: shown, authorizedHandler: { try await Self.files($0, apps: apps, in: app) })
        }) { [apps = self.apps] arguments in try await Self.files(arguments, apps: apps) }
        runtime.registerBuiltin(server: "system", name: "clipboard_history", title: "Search clipboard history", description: "Find text, file URLs, and image previews copied earlier today since this app started. History is bounded and remains in memory.", inputSchema: schema(["query": string])) { [weak self] arguments in
            guard let self else { throw CancellationError() }
            self.observeClipboard()
            // A picture copied a moment ago may still be getting its preview.
            await self.clipboard.settle()
            return Self.json(self.clipboard.records(query: arguments["query"] as? String ?? ""))
        }
        runtime.registerBuiltin(server: "sayzen", name: "search_history", title: "Search your history", description: "Search this app's saved local transcripts and answers.", inputSchema: schema(["query": string], required: ["query"])) { [weak self] arguments in
            guard let self else { throw CancellationError() }; let query = arguments["query"] as? String ?? ""
            return Self.json(self.model.history.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) || $0.answer.localizedCaseInsensitiveContains(query) }.prefix(15).map { ["date": ISO8601DateFormatter().string(from: $0.date), "transcript": $0.text, "answer": $0.answer] })
        }
        runtime.registerBuiltin(server: "web", name: "fetch_url", title: "Read a page", description: "Read a public webpage and return its readable text with source URL. Omit url to use the selected link or browser page captured when this command started.", inputSchema: schema(["url": string]), approvalContext: { [weak self] arguments in
            guard let self else { throw CancellationError() }
            return try self.model.webApprovalContext(arguments: arguments, execute: Self.fetch)
        }) { _ in throw CancellationError() }
        // Sayzen's own hands on the Mac. Each asks first by default; the approval shows exactly what runs.
        runtime.registerBuiltin(server: "system", name: "run_command", title: "Run a command", description: "Run a shell command on this Mac with the user's terminal PATH (zsh). Use it for file work (find, move, rename, organize), git, scripts and command-line tools. folder sets the working directory; timeout_seconds defaults to 120. Returns exit_code, output and errors. Prefer one clear command; never use it to delete outside the folder the user named.", inputSchema: schema(["command": string, "folder": string, "timeout_seconds": ["type": "number"]], required: ["command"])) { arguments in try await MacActions.shell(arguments) }
        runtime.registerBuiltin(server: "system", name: "run_script", title: "Run a script", description: "Run AppleScript (default) or JavaScript for Automation (language: javascript) to control Mac apps: Mail (drafts, sending), Calendar (events), Reminders, Notes, Music (play, pause, next), Finder, the user's web browsers, System Events (volume, dark mode; never clicks or keystrokes) and any scriptable app. Returns the script's result as output.", inputSchema: schema(["script": string, "language": ["type": "string", "enum": ["applescript", "javascript"]], "timeout_seconds": ["type": "number"]], required: ["script"])) { arguments in try await MacActions.script(arguments) }
        // Looking at the person's day changes nothing, so it runs without asking (Settings can still set it to ask).
        runtime.registerBuiltin(server: "system", name: "calendar", title: "Read your calendar", description: "Read Calendar events (repeating ones included) from now, or from from_hours_ago back, to hours ahead (default 12, up to 336): title, start, end, calendar, location, attendees, notes. Read only.", inputSchema: schema(["hours": ["type": "number"], "from_hours_ago": ["type": "number"]]), defaultApproval: "auto") { arguments in try await MacInfo.calendar(arguments) }
        runtime.registerBuiltin(server: "system", name: "reminders", title: "Read your reminders", description: "Read Reminders not yet done: those due within days from today, overdue included (omit days for all). Read only.", inputSchema: schema(["days": ["type": "number"]]), defaultApproval: "auto") { arguments in try await MacInfo.reminders(arguments) }
        runtime.registerBuiltin(server: "system", name: "mail", title: "Read your mail", description: "Read messages received in Mail.app's inboxes in the last hours (default 24): sender, subject, date, read and flagged status, and the start of each message, newest first. unread_only limits to unread mail; limit caps the count (default 25). Mail isn't opened unless open_mail is true: pass it only when the user asked about their mail. Read only.", inputSchema: schema(["hours": ["type": "number"], "limit": ["type": "number"], "unread_only": ["type": "boolean"], "open_mail": ["type": "boolean"]]), defaultApproval: "auto") { arguments in try await MacInfo.mail(arguments) }
        runtime.registerBuiltin(server: "system", name: "shortcuts", title: "Shortcuts", description: "List the user's Shortcuts (action: list) or run one by its exact name (action: run) with optional text input. Returns what the shortcut outputs.", inputSchema: schema(["action": ["type": "string", "enum": ["list", "run"]], "name": string, "input": string], required: ["action"])) { arguments in try await MacActions.shortcuts(arguments) }
        // How many pages a search reads, and how much of each, are chosen in Settings › AI.
        runtime.registerBuiltin(server: "web", name: "web_search", title: "Web search", description: "Search public web pages for a query and return result titles, snippets, URLs, and readable text from the top result pages.", inputSchema: schema(["query": string], required: ["query"])) { [weak runtime] arguments in
            let options = runtime?.toolOptions ?? MCPToolOptions()
            return try await Self.search(arguments["query"] as? String ?? "", readPages: true, pages: options.searchPages, characters: options.pageCharacters)
        }
        runtime.registerBuiltin(server: "sayzen", name: "search_docs", title: "Search documentation", description: "Search Sayzen's public documentation and read the best-matching pages.", inputSchema: schema(["query": string], required: ["query"])) { arguments in try await Self.searchDocs(arguments["query"] as? String ?? "", cache: .shared) }
        runtime.registerBuiltin(server: "web", name: "deep_research", title: "Deep research", description: "Investigate a public-web question with several complementary searches and source pages. Results include original URLs.", inputSchema: schema(["query": string], required: ["query"])) { [weak runtime] arguments in
            let query = arguments["query"] as? String ?? ""
            let options = runtime?.toolOptions ?? MCPToolOptions()
            var reports: [String] = []
            for suffix in ["", " primary source", " evidence limitations"] {
                try Task.checkCancellation(); reports.append(try await Self.search(query + suffix, readPages: true, pages: options.searchPages, characters: options.pageCharacters))
            }
            return reports.joined(separator: "\n\n").prefixString(60_000)
        }
        runtime.registerBuiltin(server: "web", name: "youtube_summary", title: "Summarize a YouTube video", description: "Read public YouTube video metadata and available caption tracks. Omit url to use the selected link or browser page captured when this command started. Returns a transcript when public captions can be retrieved; never claims to have heard unprovided audio.", inputSchema: schema(["url": string]), approvalContext: { [weak self] arguments in
            guard let self else { throw CancellationError() }
            return try self.model.webApprovalContext(arguments: arguments, execute: Self.youtube)
        }) { _ in throw CancellationError() }
        // The copied picture is looked at without an approval step only when the user mentions something copied (or it
        // was already looked at in this conversation): asking is the user's request. Otherwise the call shows a card
        // with the picture first (CommandImageSession.approvalContext). Settings can still set this tool to ask or deny.
        runtime.registerBuiltin(server: "sayzen", name: "analyze_image", title: "Analyze image", description: "Inspect the picture the user copied to the clipboard. Call it only when the request refers to something they copied. Ask a specific question. The picture stays available for follow-up questions in the same conversation.", inputSchema: schema(["question": string]), defaultApproval: "auto", approvalContext: { [weak self] _ in
            guard let self else { throw CancellationError() }
            return try self.model.imageApprovalContext()
        }) { _ in throw CancellationError() }
    }
    private func utilities(_ args: [String: Any]) async throws -> String {
        try Task.checkCancellation()
        switch args["action"] as? String ?? "" {
        case "list_apps":
            return Self.json(apps.installed().map { ["name": $0.name, "path": $0.url.path, "bundle_id": $0.bundle] })
        case "calculate":
            let expression = args["expression"] as? String ?? ""
            return Self.json(["expression": expression, "result": try Arithmetic.evaluate(expression)])
        case "date_time", "timezones":
            var requested = args["timezones"] as? [String] ?? []
            if let timezone = args["timezone"] as? String { requested.insert(timezone, at: 0) }
            return Self.json(try BuiltinDateTime.report(timezones: requested))
        default: throw LocalCommandError(message: "Unknown utilities action.")
        }
    }
    private static func report(_ opened: MacApps.Opened, item: String? = nil) -> String {
        var value: [String: Any] = ["opened": item ?? opened.name, "app": opened.name, "bundle_id": opened.bundle, "in_front": opened.inFront]
        if !opened.inFront { value["note"] = "It hasn't come to the front yet." }
        return json(value)
    }
    static func files(_ args: [String: Any], apps: MacApps? = nil, in app: MacApps.App? = nil) async throws -> String {
        try Task.checkCancellation()
        let action = args["action"] as? String ?? ""
        let given = (args["path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (given as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { throw LocalCommandError(message: "Provide a file or folder path.") }
        if action == "open" {
            // The address as given: expanding it as a path folds the two slashes after the scheme into one.
            var url = URL(string: given).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") && $0.host() != nil ? $0 : nil } ?? URL(fileURLWithPath: expanded)
            if url.isFileURL { url = try documentToOpen(url) }
            try Task.checkCancellation()
            let apps = apps ?? MacApps()
            if let app, !apps.handles(url, app) { throw LocalCommandError(message: "\(app.name) doesn't open this kind of item.") }
            let opened: MacApps.Opened
            do { opened = try await apps.open(url, in: app) }
            catch is CancellationError { throw CancellationError() }
            catch { throw LocalCommandError(message: "The selected item could not be opened.") }
            return report(opened, item: url.absoluteString)
        }
        let query = args["query"] as? String ?? ""
        let worker = Task.detached { try fileResult(action: action, path: expanded, query: query) }
        return try await withTaskCancellationHandler(operation: {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        }, onCancel: { worker.cancel() })
    }
    static func documentToOpen(_ input: URL) throws -> URL {
        let refusal = LocalCommandError(message: "Sayzen opens documents and folders, not programs or scripts. Ask to run it as a command instead.")
        var url = input.standardizedFileURL
        var seen = Set<URL>()
        while true {
            guard seen.insert(url).inserted else { throw refusal }
            url = url.resolvingSymlinksInPath()
            let values = try url.resourceValues(forKeys: [.isAliasFileKey])
            guard values.isAliasFile == true else { break }
            url = try URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting])
        }
        let values = try url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey])
        let types = [values.contentType, UTType(filenameExtension: url.pathExtension)].compactMap { $0 }
        let blocked: [UTType] = [.executable, .applicationBundle, .script, .shellScript, .unixExecutable,
                                 .internetLocation, .internetShortcut, .systemPreferencesPane]
        let identifiers = ["com.apple.installer-package-archive", "com.apple.installer-package",
                           "com.apple.terminal.settings", "com.apple.automator-workflow", "com.apple.systempreference.screen-saver"]
        if types.contains(where: { type in blocked.contains(where: { type.conforms(to: $0) }) || identifiers.contains(where: { type.conforms(to: UTType(importedAs: $0)) }) }) { throw refusal }
        // Launch Services declarations in Automator and System Settings may not be registered yet.
        if ["workflow", "prefpane", "saver"].contains(url.pathExtension.lowercased()) { throw refusal }
        if values.isDirectory != true {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let mode = attributes[.posixPermissions] as? NSNumber, mode.intValue & 0o111 != 0 { throw refusal }
        }
        return url
    }
    nonisolated private static func fileResult(action: String, path: String, query: String) throws -> String {
        try Task.checkCancellation()
        let url = URL(fileURLWithPath: path).standardizedFileURL
        switch action {
        case "read":
            let metadata = try FileManager.default.attributesOfItem(atPath: url.path)
            guard metadata[.type] as? FileAttributeType == .typeRegular else { throw LocalCommandError(message: "Select a regular UTF-8 text file smaller than 1 MB.") }
            guard ((metadata[.size] as? NSNumber)?.intValue ?? 0) <= 1_000_000 else { throw LocalCommandError(message: "Select a UTF-8 text file smaller than 1 MB.") }
            let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
            var data = Data()
            while true {
                try Task.checkCancellation()
                let chunk = try handle.read(upToCount: min(65_536, 1_000_001 - data.count)) ?? Data()
                if chunk.isEmpty { break }
                data.append(chunk)
                guard data.count <= 1_000_000 else { throw LocalCommandError(message: "Select a UTF-8 text file smaller than 1 MB.") }
            }
            guard let text = String(data: data, encoding: .utf8) else { throw LocalCommandError(message: "The selected file is not UTF-8 text.") }
            return json(["path": url.path, "text": text])
        case "find":
            guard (try url.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true,
                  let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { throw LocalCommandError(message: "The selected folder could not be read.") }
            var found: [String] = [], examined = 0
            while let file = enumerator.nextObject() as? URL {
                try Task.checkCancellation(); examined += 1
                if file.lastPathComponent.localizedCaseInsensitiveContains(query) { found.append(file.path) }
                if found.count >= 50 || examined >= 20_000 { break }
            }
            try Task.checkCancellation()
            return json(["files": found, "examined": examined, "bounded": examined >= 20_000 || found.count >= 50])
        default: throw LocalCommandError(message: "Unknown file action.")
        }
    }
    static func search(_ query: String, readPages: Bool, pages: Int = 3, characters: Int = 10_000, reader: @escaping @Sendable (URL) async throws -> String = { try await PublicWeb.read($0) }) async throws -> String {
        try Task.checkCancellation()
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LocalCommandError(message: "Enter a search query.") }
        guard query.utf8.count <= 4_000 else { throw LocalCommandError(message: "The search query is too long.") }
        var components = URLComponents(string: "https://html.duckduckgo.com/html/")!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        let html = try await reader(components.url!)
        try Task.checkCancellation()
        let parsed = PublicSearch.parse(html)
        let contents = try await AsyncWork.map(readPages ? Array(parsed.prefix(max(0, pages))) : []) { result -> (text: String?, failed: Bool) in
            try Task.checkCancellation()
            do {
                let source = try await reader(result.url)
                try Task.checkCancellation()
                return (PublicWeb.text(source).prefixString(characters), false)
            } catch {
                try Task.checkCancellation()
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                return (nil, true)
            }
        }
        let results = parsed.enumerated().map { index, result -> [String: Any] in
            var row: [String: Any] = ["url": result.url.absoluteString, "title": result.title, "snippet": result.snippet]
            if index < contents.count {
                if let text = contents[index].text { row["text"] = text }
                if contents[index].failed { row["read_error"] = "This result page could not be read." }
            }
            return row
        }
        guard !results.isEmpty else { throw LocalCommandError(message: "The search service returned no readable results. Try a direct page URL.") }
        return json(["query": query, "results": results])
    }
    /// Sayzen's documentation is read from the site itself: its sitemap lists the pages, and the pages that mention
    /// the question most are returned in full. A search engine is no use here, as none has indexed the site.
    /// With a `cache`, the pages read are kept a few minutes: a second question then reads nothing from the site.
    static func searchDocs(_ query: String, site: URL = DocsSearch.site, cache: DocsSearch.Cache? = nil, now: Date = Date(),
                           reader: @escaping @Sendable (URL) async throws -> String = { try await PublicWeb.read($0) }) async throws -> String {
        try Task.checkCancellation()
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LocalCommandError(message: "Enter a search query.") }
        guard query.utf8.count <= 4_000 else { throw LocalCommandError(message: "The search query is too long.") }
        let pages: [DocsSearch.Page]
        if let kept = cache?.pages(site: site, now: now) { pages = kept }
        else {
            let urls = DocsSearch.pages(sitemap: try await reader(site.appendingPathComponent("sitemap.xml")), site: site)
            guard !urls.isEmpty else { throw LocalCommandError(message: "The documentation could not be listed. Try again later.") }
            pages = try await withThrowingTaskGroup(of: (Int, DocsSearch.Page?).self) { group in
                for (index, url) in urls.enumerated() {
                    group.addTask {
                        do { return (index, DocsSearch.Page(url: url, html: try await reader(url))) }
                        catch { if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }; return (index, nil) }
                    }
                }
                var read: [(Int, DocsSearch.Page)] = []
                for try await (index, page) in group { if let page { read.append((index, page)) } }
                return read.sorted { $0.0 < $1.0 }.map(\.1)
            }
            try Task.checkCancellation()
            // Kept only when every page was read: one that failed is asked for again next time.
            if pages.count == urls.count { cache?.keep(pages, site: site, now: now) }
        }
        try Task.checkCancellation()
        guard !pages.isEmpty else { throw LocalCommandError(message: "The documentation could not be read. Try again later.") }
        let ranked = DocsSearch.rank(query, pages: pages)
        let matches = ranked.prefix(3).map { ["url": $0.url.absoluteString, "title": $0.title, "text": $0.text.prefixString(10_000)] }
        let others = ranked.dropFirst(3).map { ["url": $0.url.absoluteString, "title": $0.title] }
        return json(["query": query, "results": matches, "other_pages": others])
    }
    private static func fetch(_ value: String) async throws -> String {
        guard let url = URL(string: value) else { throw LocalCommandError(message: "Invalid URL.") }
        let html = try await PublicWeb.read(url)
        return json(["url": url.absoluteString, "text": PublicWeb.text(html).prefixString(40_000)])
    }
    private static func youtube(_ value: String) async throws -> String {
        guard let url = URL(string: value), ["youtube.com", "www.youtube.com", "youtu.be", "m.youtube.com"].contains(url.host?.lowercased() ?? "") else { throw LocalCommandError(message: "Provide a public YouTube video URL.") }
        let html = try await PublicWeb.read(url)
        let regex = try NSRegularExpression(pattern: #""captionTracks"\s*:\s*(\[.*?\])"#, options: .dotMatchesLineSeparators)
        if let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)), let range = Range(match.range(at: 1), in: html), let data = String(html[range]).data(using: .utf8), let tracks = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]], let path = tracks.first?["baseUrl"] as? String, let captionsURL = URL(string: path) {
            let captions = try await PublicWeb.read(captionsURL)
            return json(["url": value, "captions": PublicWeb.text(captions).prefixString(50_000)])
        }
        return json(["url": value, "page_text": PublicWeb.text(html).prefixString(15_000), "caption_status": "No public caption track was available; do not claim to have heard the video."])
    }
    nonisolated static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]), let encoded = String(data: data, encoding: .utf8) else { return "null" }
        return encoded
    }
}

private extension String { func prefixString(_ length: Int) -> String { String(prefix(length)) } }

enum PublicWeb {
    /// A public HTTPS URL: no credentials, no local names, and no IP literals.
    static func allowed(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil, var host = url.host?.lowercased(), !host.isEmpty else { return false }
        if host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || [".localhost", ".local", ".internal", ".home.arpa", ".lan"].contains(where: host.hasSuffix) || !host.contains(where: { $0 == "." || $0 == ":" }) {
            // A bare name like "router" or a lone number ("2130706433" is 127.0.0.1) never means a public site.
            return false
        }
        if host.contains(":") || ipAddress(host) != nil { return false }
        return true
    }

    /// Whether every address the host resolves to is public; checked before connecting and on each redirect.
    static func resolvesPublicly(_ host: String) -> Bool { !resolvedAddresses(host).isEmpty }

    static func resolvedAddresses(_ host: String) -> [String] {
        var hints = addrinfo(); hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        let name = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard getaddrinfo(name, "443", &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(first) }
        var addresses: [String] = []
        for info in sequence(first: first, next: { $0.pointee.ai_next }) {
            guard let address = info.pointee.ai_addr else { return [] }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, info.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { return [] }
            let name = String(cString: buffer)
            guard let bytes = ipAddress(name), isPublic(bytes) else { return [] }
            addresses.append(name)
        }
        return addresses
    }

    /// The bytes of an IPv4 (4) or IPv6 (16) literal, including the shorthand IPv4 forms inet_aton accepts.
    static func ipAddress(_ host: String) -> [UInt8]? {
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        var v6 = in6_addr()
        if inet_pton(AF_INET6, bare, &v6) == 1 { return withUnsafeBytes(of: v6) { Array($0) } }
        var v4 = in_addr()
        if inet_aton(bare, &v4) != 0 { return withUnsafeBytes(of: v4) { Array($0) } }
        return nil
    }

    static func isPublic(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 16 {
            // IPv4-mapped (::ffff:a.b.c.d) and NAT64 (64:ff9b::a.b.c.d) addresses are judged by their IPv4 part.
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff { return isPublic(Array(bytes[12...])) }
            if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xff && bytes[3] == 0x9b && bytes[4..<12].allSatisfy({ $0 == 0 }) { return isPublic(Array(bytes[12...])) }
            // Only global unicast; excludes compatible, local NAT64, discard, site/link-local and multicast.
            guard bytes[0] & 0xe0 == 0x20 else { return false }
            if bytes[0] == 0x20 && bytes[1] == 0x02 { return isPublic(Array(bytes[2..<6])) } // 6to4
            if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 { return false }   // documentation
            return true
        }
        guard bytes.count == 4 else { return false }
        let (a, b) = (bytes[0], bytes[1])
        switch a {
        case 0, 10, 127: return false
        case 100 where b & 0xc0 == 64: return false                                            // 100.64.0.0/10 shared
        case 169 where b == 254: return false
        case 172 where b & 0xf0 == 16: return false                                            // 172.16.0.0/12
        case 192 where b == 168 || (b == 0 && bytes[2] == 0) || (b == 0 && bytes[2] == 2): return false
        case 198 where b & 0xfe == 18 || (b == 51 && bytes[2] == 100): return false            // benchmarking, documentation
        case 203 where b == 0 && bytes[2] == 113: return false
        case 224...255: return false                                                            // multicast, reserved, broadcast
        default: return true
        }
    }

    static func read(_ url: URL) async throws -> String {
        try await read(url, resolve: { host in await Task.detached { resolvedAddresses(host) }.value }, fetch: { url, address in try await PinnedWebRequest.fetch(url, address: address) })
    }

    static func read(_ initial: URL,
                     resolve: @Sendable (String) async -> [String],
                     fetch: @Sendable (URL, String) async throws -> PinnedWebRequest.Response) async throws -> String {
        var url = initial
        for _ in 0...10 {
            try Task.checkCancellation()
            guard allowed(url) else { throw LocalCommandError(message: "Provide a public HTTPS URL.") }
            let addresses = await resolve(url.host ?? "")
            guard !addresses.isEmpty, addresses.allSatisfy({ ipAddress($0).map(isPublic) == true }) else {
                throw LocalCommandError(message: "That address is not on the public internet.")
            }
            // The transport receives an address, never a name it could resolve again.
            let response = try await fetch(url, addresses[0])
            if (300..<400).contains(response.status), let location = response.location,
               let next = URL(string: location, relativeTo: url)?.absoluteURL { url = next; continue }
            guard (200..<300).contains(response.status) else { throw LocalCommandError(message: "The public page could not be read.") }
            guard response.body.count <= 3_000_000 else { throw LocalCommandError(message: "The page exceeds the text size limit.") }
            guard let text = String(data: response.body, encoding: .utf8) else { throw LocalCommandError(message: "The page did not return UTF-8 text.") }
            return text
        }
        throw LocalCommandError(message: "The page redirected too many times.")
    }
    static func entities(_ value: String) -> String {
        var text = value.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&nbsp;", with: " ")
        if let pattern = try? NSRegularExpression(pattern: "&#(x[0-9a-fA-F]+|[0-9]+);") {
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let capture = Range(match.range(at: 1), in: text), let range = Range(match.range, in: text) else { continue }
                let raw = String(text[capture]); let value = raw.hasPrefix("x") ? UInt32(raw.dropFirst(), radix: 16) : UInt32(raw)
                if let value, let scalar = UnicodeScalar(value) { text.replaceSubrange(range, with: String(scalar)) }
            }
        }
        return text
    }
    static func text(_ html: String) -> String {
        entities(html.replacingOccurrences(of: #"(?is)<(script|style|noscript)\b.*?</\1>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        ).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Small arithmetic parser: no shell, JavaScript evaluator, selectors, or KVC.
enum Arithmetic {
    static func evaluate(_ input: String) throws -> Double {
        guard input.utf8.count <= 1_000 else { throw LocalCommandError(message: "Arithmetic expressions must be at most 1,000 bytes.") }
        var parser = Parser(input); let result = try parser.expression(); parser.skip()
        guard parser.index == parser.chars.count, result.isFinite else { throw LocalCommandError(message: "Invalid arithmetic expression.") }; return result
    }
    private struct Parser {
        let chars: [Character]; var index = 0; var depth = 0
        init(_ text: String) { chars = Array(text) }
        mutating func skip() { while index < chars.count && chars[index].isWhitespace { index += 1 } }
        mutating func expression() throws -> Double {
            var value = try term()
            while true { skip(); if take("+") { value += try term() } else if take("-") { value -= try term() } else { return value } }
        }
        mutating func term() throws -> Double {
            var value = try atom()
            while true { skip(); if take("*") { value *= try atom() } else if take("/") { let divisor = try atom(); guard divisor != 0 else { throw LocalCommandError(message: "Division by zero.") }; value /= divisor } else { return value } }
        }
        mutating func atom() throws -> Double {
            guard depth < 64 else { throw LocalCommandError(message: "Arithmetic parentheses or unary operators are nested too deeply.") }
            depth += 1; defer { depth -= 1 }
            skip(); if take("-") { return -(try atom()) }; if take("+") { return try atom() }
            if take("(") { let value = try expression(); skip(); guard take(")") else { throw LocalCommandError(message: "Unclosed parenthesis.") }; return value }
            let start = index
            while index < chars.count && (chars[index].isNumber || chars[index] == ".") { index += 1 }
            guard start < index, let value = Double(String(chars[start..<index])) else { throw LocalCommandError(message: "Invalid arithmetic expression.") }; return value
        }
        mutating func take(_ character: Character) -> Bool { guard index < chars.count, chars[index] == character else { return false }; index += 1; return true }
    }
}

/// Sayzen's documentation pages, found through the site's sitemap and ranked by how often they mention the question.
enum DocsSearch {
    static let site = URL(string: "https://sayzen-app.vercel.app")!
    /// The documentation as last read, in memory for a few minutes: a conversation about Sayzen asks several
    /// questions, and each used to fetch the sitemap and every page again, one `curl` each.
    final class Cache: @unchecked Sendable {
        static let shared = Cache()
        static let lifetime: TimeInterval = 300
        private let lock = NSLock()
        private var kept: (site: URL, pages: [Page], at: Date)?
        /// The pages of this site, if they were read less than `lifetime` ago.
        func pages(site: URL, now: Date) -> [Page]? {
            lock.lock(); defer { lock.unlock() }
            guard let kept, kept.site == site, now >= kept.at, now.timeIntervalSince(kept.at) < Self.lifetime else { return nil }
            return kept.pages
        }
        func keep(_ pages: [Page], site: URL, now: Date) {
            lock.lock(); kept = (site, pages, now); lock.unlock()
            // Not held for the rest of the launch when nobody asks again.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.lifetime + 1) { [weak self] in self?.dropIfOlder(than: now) }
        }
        private func dropIfOlder(than date: Date) {
            lock.lock(); defer { lock.unlock() }
            if let kept, kept.at <= date { self.kept = nil }
        }
        var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return kept == nil }
    }
    struct Page: Sendable {
        let url: URL, title: String, text: String
        init(url: URL, html: String) {
            self.url = url
            let title = html.range(of: #"(?is)<title[^>]*>(.*?)</title>"#, options: .regularExpression).map { PublicWeb.text(String(html[$0])) } ?? ""
            self.title = title.isEmpty ? url.lastPathComponent : title
            // The navigation repeats on every page, so only the page's own content is ranked and returned.
            let main = html.range(of: #"(?is)<main\b.*?</main>"#, options: .regularExpression).map { String(html[$0]) } ?? html
            text = PublicWeb.text(main)
        }
    }
    /// The documentation pages the sitemap lists: on the site's own host, under /docs.
    static func pages(sitemap: String, site: URL = site) -> [URL] {
        guard let pattern = try? NSRegularExpression(pattern: #"<loc>\s*([^<\s]+)\s*</loc>"#) else { return [] }
        var seen = Set<String>()
        return pattern.matches(in: sitemap, range: NSRange(sitemap.startIndex..., in: sitemap)).compactMap { match in
            guard let range = Range(match.range(at: 1), in: sitemap), let url = URL(string: PublicWeb.entities(String(sitemap[range]))),
                  url.scheme == "https", url.host?.lowercased() == site.host?.lowercased(),
                  url.path == "/docs" || url.path.hasPrefix("/docs/"), seen.insert(url.absoluteString).inserted else { return nil }
            return url
        }.prefix(40).map { $0 }
    }
    /// Words that say nothing about which page answers: question words, and the app's own name, which is everywhere.
    private static let ignored: Set<String> = ["the", "and", "for", "how", "does", "what", "when", "where", "why", "which", "who", "can", "with", "work", "works", "use", "using", "into", "from", "about", "this", "that", "there", "you", "your", "sayzen"]
    static func terms(_ query: String) -> [String] {
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        // A long word is matched by its start, so "transcription" also finds "transcribe".
        return Array(Set(words.filter { $0.count >= 3 && !ignored.contains($0) }.map { $0.count > 7 ? String($0.prefix(7)) : $0 })).sorted()
    }
    /// Best first; pages that tie keep the sitemap's order, so with no matching words the overview pages lead.
    static func rank(_ query: String, pages: [Page]) -> [Page] {
        let words = terms(query)
        func score(_ page: Page) -> Int {
            let title = page.title.lowercased(), text = page.text.lowercased()
            return words.reduce(0) { total, word in total + (title.contains(word) ? 6 : 0) + min(10, text.components(separatedBy: word).count - 1) }
        }
        return pages.enumerated().map { ($0.offset, score($0.element), $0.element) }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }.map(\.2)
    }
}

struct PublicSearchResult: Equatable, Sendable {
    let url: URL
    let title: String
    let snippet: String
}

enum PublicSearch {
    /// Search markup is untrusted. Attribute order, quoting, and redirect links vary.
    static func parse(_ html: String) -> [PublicSearchResult] {
        guard let anchors = try? NSRegularExpression(pattern: #"(?is)<a\b([^>]*)>(.*?)</a>"#),
              let attributes = try? NSRegularExpression(pattern: #"(?is)([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')"#) else { return [] }
        var results: [PublicSearchResult] = []
        var seen = Set<URL>()
        for match in anchors.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let attributeRange = Range(match.range(at: 1), in: html), let contentRange = Range(match.range(at: 2), in: html) else { continue }
            let rawAttributes = String(html[attributeRange]); var fields: [String: String] = [:]
            for attribute in attributes.matches(in: rawAttributes, range: NSRange(rawAttributes.startIndex..., in: rawAttributes)) {
                guard let name = Range(attribute.range(at: 1), in: rawAttributes),
                      let value = Range(attribute.range(at: attribute.range(at: 2).location != NSNotFound ? 2 : 3), in: rawAttributes) else { continue }
                fields[String(rawAttributes[name]).lowercased()] = PublicWeb.entities(String(rawAttributes[value]))
            }
            let classes = Set((fields["class"] ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
            if classes.contains("result__snippet"), let last = results.last, last.snippet.isEmpty {
                results[results.count - 1] = .init(url: last.url, title: last.title, snippet: PublicWeb.text(String(html[contentRange])))
                continue
            }
            guard classes.contains("result__a"), results.count < 5, let href = fields["href"],
                  let encoded = URL(string: href, relativeTo: URL(string: "https://html.duckduckgo.com"))?.absoluteURL else { continue }
            let target = URLComponents(url: encoded, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "uddg" })?.value
            let url = target.flatMap(URL.init(string:)) ?? encoded
            guard PublicWeb.allowed(url), seen.insert(url).inserted else { continue }
            let title = PublicWeb.text(String(html[contentRange]))
            guard !title.isEmpty else { continue }
            results.append(.init(url: url, title: title, snippet: ""))
        }
        return results
    }
}

enum BuiltinDateTime {
    static func report(timezones requested: [String], at date: Date = Date()) throws -> [String: Any] {
        guard requested.count <= 10 else { throw LocalCommandError(message: "Request at most ten timezones.") }
        let names = requested.isEmpty ? [TimeZone.current.identifier] : requested
        var zones: [TimeZone] = []
        for name in names {
            guard let zone = TimeZone(identifier: name) else { throw LocalCommandError(message: "Unknown timezone: \(name). Use an IANA timezone such as Europe/Istanbul or America/New_York.") }
            if !zones.contains(zone) { zones.append(zone) }
        }
        let reports: [[String: Any]] = zones.map { zone in
            let formatter = ISO8601DateFormatter(); formatter.timeZone = zone
            return ["date_time": formatter.string(from: date), "timezone": zone.identifier,
                    "abbreviation": zone.abbreviation(for: date) ?? zone.identifier, "utc_offset_seconds": zone.secondsFromGMT(for: date)]
        }
        var result = reports[0]
        result["timezones"] = reports; result["unix_timestamp"] = date.timeIntervalSince1970
        return result
    }
}

/// Only observes changes after construction. It never imports another app's clipboard database.
@MainActor final class ClipboardHistory {
    struct Entry {
        let id: Int
        let date: Date
        let text: String?
        let files: [String]
        var image: [String: Any]?
    }
    private let board: NSPasteboard
    private let clock: () -> Date
    private let calendar: Calendar
    private var lastChange: Int
    private(set) var entries: [Entry] = []
    /// The day the entries were last checked against: they are gone through again only once it is over.
    private var day: DateInterval?
    private var nextID = 0
    /// Previews still being made, by entry.
    private var previews: [Int: Task<Void, Never>] = [:]
    init(board: NSPasteboard = .general, calendar: Calendar = .current, clock: @escaping () -> Date = Date.init) {
        self.board = board; self.clock = clock; self.calendar = calendar; lastChange = board.changeCount
    }
    func clear() {
        entries.removeAll(); lastChange = board.changeCount
        for preview in previews.values { preview.cancel() }
        previews.removeAll()
    }
    /// One tick: with nothing new on the clipboard, a comparison or two.
    func observe() {
        let now = clock()
        if !entries.isEmpty, day.map({ now >= $0.start && now < $0.end }) != true { dropEarlierDays(now) }
        guard lastChange != board.changeCount else { return }
        lastChange = board.changeCount
        // Password managers and other apps mark secrets so clipboard tools skip them; never read those.
        guard !Self.isPrivate(board.types ?? []) else { return }
        let copiedText = board.string(forType: .string)
        let text = copiedText.flatMap { !$0.isEmpty && $0.utf8.count <= 128_000 ? $0 : nil }
        let files = ((board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []).prefix(20).map(\.path)
        let picture = Self.imageMetadata(board)
        guard text != nil || !files.isEmpty || picture != nil else { return }
        if entries.isEmpty { day = calendar.dateInterval(of: .day, for: now) }
        nextID += 1
        let id = nextID
        entries.insert(.init(id: id, date: now, text: text, files: files, image: picture?.metadata), at: 0)
        if entries.count > 50 { entries.removeLast(entries.count - 50) }
        // The preview means decoding the whole picture (tens of milliseconds for a screenshot): not on the main thread.
        if let data = picture?.previewSource {
            previews[id] = Task.detached(priority: .utility) { [weak self] in
                let preview = Self.preview(of: data)
                await self?.attach(preview, to: id)
            }
        }
    }
    /// Waits for the previews still being made.
    func settle() async { for preview in Array(previews.values) { await preview.value } }
    private func attach(_ preview: String?, to id: Int) {
        previews[id] = nil
        guard let preview, let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].image?["thumbnail_mime"] = "image/jpeg"; entries[index].image?["thumbnail_base64"] = preview
    }
    private func dropEarlierDays(_ now: Date) {
        entries.removeAll { !calendar.isDate($0.date, inSameDayAs: now) }
        day = calendar.dateInterval(of: .day, for: now)
    }
    /// The nspasteboard.org markers for concealed (passwords), transient and auto-generated clipboard contents,
    /// plus the private types some password managers use instead.
    static let privateTypes: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword", "net.antelle.keeweb", "de.petermaurer.TransientPasteboardType",
        "com.typeit4me.clipping", "Pasteboard generator type",
    ]
    static func isPrivate(_ types: [NSPasteboard.PasteboardType]) -> Bool { types.contains { privateTypes.contains($0.rawValue) } }
    func records(query: String) -> [[String: Any]] {
        dropEarlierDays(clock())
        var output: [[String: Any]] = []; var thumbnails = 0
        for entry in entries {
            let searchable = [entry.text ?? "", entry.files.joined(separator: " "), entry.image == nil ? "" : "image picture screenshot"].joined(separator: " ")
            guard query.isEmpty || searchable.localizedCaseInsensitiveContains(query) else { continue }
            var kinds: [String] = []
            var row: [String: Any] = ["copied_at": ISO8601DateFormatter().string(from: entry.date)]
            if let text = entry.text { kinds.append("text"); row["text"] = text.prefixString(8_000); row["text_truncated"] = text.count > 8_000 }
            if !entry.files.isEmpty {
                kinds.append("files")
                row["files"] = entry.files.map { ["path": $0, "name": URL(fileURLWithPath: $0).lastPathComponent] }
            }
            if var image = entry.image {
                kinds.append("image")
                if thumbnails >= 3 { image.removeValue(forKey: "thumbnail_base64") }
                else if image["thumbnail_base64"] != nil { thumbnails += 1 }
                row["image"] = image
            }
            row["kinds"] = kinds
            let candidate = output + [row]
            if BuiltinTools.json(candidate).utf8.count > 100_000 { break }
            output.append(row)
            if output.count == 20 { break }
        }
        return output
    }
    /// The copied picture's size, read from its header, and its bytes when it is small enough for a preview. The
    /// pasteboard gives no size without the bytes themselves, so they are fetched once here; nothing is decoded.
    private static func imageMetadata(_ board: NSPasteboard) -> (metadata: [String: Any], previewSource: Data?)? {
        guard let type = board.availableType(from: [.png, .tiff]), let data = board.data(forType: type),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
        let metadata: [String: Any] = ["width": width.intValue, "height": height.intValue, "source_bytes": data.count, "source_type": type.rawValue]
        return (metadata, data.count <= 5_000_000 ? data : nil)
    }
    /// A JPEG at most 128 points wide or high, as base64; nil when it wouldn't stay under 16 kB.
    nonisolated static func preview(of data: Data) -> String? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 128,
                                      kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, thumbnail, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        guard CGImageDestinationFinalize(destination), encoded.length <= 16_000 else { return nil }
        return (encoded as Data).base64EncodedString()
    }
}
