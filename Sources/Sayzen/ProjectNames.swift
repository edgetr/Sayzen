import Darwin
import Foundation

/// Finds the person's local projects and the names they would say for them, so the Dictionary can teach Whisper
/// "Volplane" and "Sayzen". The scan is bounded (folders, entries, time and a project cap), stays inside the home
/// folder, never follows a symbolic link and reads only folder listings, small manifests and a README heading.
/// It returns names alone: no path or file content leaves this type. Run it off the main thread.
struct ProjectNameScanner: Sendable {
    struct Found: Equatable, Sendable {
        var name: String
        var lastUsedMs: Int64
    }
    /// A project folder an agent has worked in, with when. `name` is set instead of a usable path when only the
    /// project's name is known: a T3 Code or Codex worktree that has since been removed.
    struct Known: Equatable, Sendable {
        var path: String
        var lastUsedMs: Int64
        var name: String? = nil
    }
    struct Limits: Sendable {
        var projects = 200
        var directories = 4_000
        var entriesPerDirectory = 2_000
        var seconds: Double = 8
        var manifestBytes = 262_144
    }
    /// Folders people keep their code in, relative to home. Each is looked into one and two levels deep.
    static let commonRoots = ["Developer", "Projects", "Code", "code", "src", "Sites", "GitHub", "Repositories", "repos", "dev", "Workspace", "workspace"]
    /// Folders right under home that macOS guards with a privacy prompt (Desktop, Documents, Downloads, and the media
    /// and Library folders, iCloud Drive included). The scan never opens them: opening one asks the person for
    /// access, and until that is answered the call waits, which ran the scan out of time before it reached ~/Sayzen
    /// or ~/Glide. A project inside one that Claude Code or Codex has worked in still gives its folder's name, read
    /// from the agent's own records rather than from the folder.
    static let guardedFolders: Set<String> = ["desktop", "documents", "downloads", "library", "pictures", "movies", "music", "public", "applications"]
    /// Folders never worth opening: dependencies, build output, system and media folders.
    static let skippedFolders: Set<String> = [
        "node_modules", "library", "applications", "movies", "music", "pictures", "public", "pods", "carthage",
        "deriveddata", "build", "dist", "out", "target", "vendor", "venv", "env", "__pycache__", "site-packages",
        "miniconda3", "anaconda3", "opt", "virtualbox vms", "parallels", "go", "sdk",
    ]
    static let skippedExtensions: Set<String> = ["app", "bundle", "framework", "photoslibrary", "musiclibrary", "tvlibrary", "xcodeproj", "xcworkspace", "playground", "lproj"]
    static let markers: Set<String> = [
        ".git", "package.json", "Package.swift", "Cargo.toml", "pyproject.toml", "go.mod", "Gemfile", "pom.xml", "build.gradle",
        "build.gradle.kts", "composer.json", "deno.json", "pubspec.yaml", "mix.exs", "CMakeLists.txt", "vercel.json",
    ]

    let home: URL
    /// Folders the agents already know as projects (Claude Code and Codex sessions, Codex trusted projects, T3 Code
    /// worktrees), each with when it was last used. They count as projects, and their parent folders are looked into.
    var knownProjects: [Known] = []
    var limits = Limits()
    /// Lists a folder. Tests replace it to make a folder slow.
    var listDirectory: @Sendable (String) -> [String]? = { try? FileManager.default.contentsOfDirectory(atPath: $0) }

    func scan() -> [Found] {
        guard let homePath = Self.realPath(home.path) else { return [] }
        var walk = Walk(scanner: self, homePath: homePath, homes: Self.homeForms(home))
        var roots: [String] = []
        for known in knownProjects.sorted(by: { $0.lastUsedMs > $1.lastUsedMs }) {
            if let name = known.name { walk.record(name: name, lastUsedMs: known.lastUsedMs); continue }
            // A project in a guarded folder is named from its path alone; the folder is never opened.
            if walk.isGuarded(known.path) {
                walk.record(name: (known.path as NSString).lastPathComponent, lastUsedMs: known.lastUsedMs); continue
            }
            guard let path = walk.insideHome(known.path) else { continue }
            walk.consider(path, depth: 0, maxDepth: 0, lastUsedMs: known.lastUsedMs)
            let parent = (path as NSString).deletingLastPathComponent
            if parent != homePath, walk.insideHome(parent) != nil, !roots.contains(parent) { roots.append(parent) }
        }
        // The roots go before home's own folders, which are only checked for being projects themselves.
        for root in Self.commonRoots.map({ (homePath as NSString).appendingPathComponent($0) }) + roots {
            guard let path = walk.insideHome(root) else { continue }
            walk.consider(path, depth: -1, maxDepth: 1)
        }
        walk.consider(homePath, depth: -1, maxDepth: 0)
        var seen = Set<String>(), names: [Found] = []
        for project in walk.projects.sorted(by: { $0.lastUsedMs == $1.lastUsedMs ? $0.order < $1.order : $0.lastUsedMs > $1.lastUsedMs }) {
            for name in project.names where seen.insert(Self.key(name)).inserted { names.append(Found(name: name, lastUsedMs: project.lastUsedMs)) }
        }
        return names
    }

    /// Home as written and as resolved, for telling whether a path lies in a guarded folder without touching it.
    static func homeForms(_ home: URL) -> [String] {
        var forms = [home.standardizedFileURL.path]
        if let real = realPath(home.path), !forms.contains(real) { forms.append(real) }
        return forms.map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
    }

    /// Whether `path`, read as written, lies in one of home's guarded folders.
    static func isGuarded(_ path: String, homes: [String]) -> Bool {
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        for home in homes where path.hasPrefix(home + "/") {
            let first = path.dropFirst(home.count + 1).split(separator: "/").first.map { $0.lowercased() } ?? ""
            if guardedFolders.contains(first) { return true }
        }
        return false
    }

    private struct Project { var names: [String]; var lastUsedMs: Int64; var order: Int }

    private struct Walk {
        let scanner: ProjectNameScanner
        let homePath: String
        let homes: [String]
        var visited = Set<String>()
        var projects: [Project] = []
        var listed = 0
        let deadline: Date
        init(scanner: ProjectNameScanner, homePath: String, homes: [String]) {
            self.scanner = scanner; self.homePath = homePath; self.homes = homes
            deadline = Date().addingTimeInterval(scanner.limits.seconds)
        }

        var full: Bool { projects.count >= scanner.limits.projects }
        var exhausted: Bool { full || listed >= scanner.limits.directories || Date() >= deadline }

        func isGuarded(_ path: String) -> Bool { ProjectNameScanner.isGuarded(path, homes: homes) }

        /// A project known by its name alone. It costs no file access, so the time limit doesn't apply.
        mutating func record(name raw: String, lastUsedMs: Int64) {
            guard !full, let name = ProjectNameScanner.spokenName(raw) else { return }
            projects.append(Project(names: [name], lastUsedMs: lastUsedMs, order: projects.count))
        }

        /// The folder's real path when it lies inside home (home itself excluded) and outside its guarded folders,
        /// and no part of it below home is hidden.
        func insideHome(_ path: String) -> String? {
            guard path.hasPrefix("/"), !isGuarded(path), let real = ProjectNameScanner.realPath(path), real.hasPrefix(homePath + "/"), !isGuarded(real) else { return nil }
            let below = real.dropFirst(homePath.count + 1).split(separator: "/")
            guard !below.contains(where: { $0.hasPrefix(".") }) else { return nil }
            return real
        }

        /// Records `path` as a project if it is one; otherwise, above `maxDepth`, looks into its subfolders.
        /// Only real, local directories are opened: a symbolic link is never followed, so a loop can't form, and a
        /// folder iCloud keeps only in the cloud isn't downloaded. A guarded folder is never opened.
        mutating func consider(_ path: String, depth: Int, maxDepth: Int, lastUsedMs: Int64 = 0) {
            guard !exhausted, !isGuarded(path), visited.insert(path).inserted, ProjectNameScanner.isLocal(path, type: S_IFDIR) else { return }
            guard let children = scanner.listDirectory(path) else { return }
            listed += 1
            if depth >= 0, ProjectNameScanner.isProject(children: children) {
                let names = ProjectNameScanner.names(forProjectAt: path, children: children, manifestBytes: scanner.limits.manifestBytes)
                if !names.isEmpty {
                    let used = max(lastUsedMs, ProjectNameScanner.lastModifiedMs(path, children: children))
                    projects.append(Project(names: names, lastUsedMs: used, order: projects.count))
                }
                return
            }
            guard depth < maxDepth, children.count <= scanner.limits.entriesPerDirectory else { return }
            for child in children.sorted() where !ProjectNameScanner.skips(child) {
                guard !exhausted else { return }
                consider((path as NSString).appendingPathComponent(child), depth: depth + 1, maxDepth: maxDepth)
            }
        }
    }

    // MARK: Folders

    static func skips(_ name: String) -> Bool {
        name.hasPrefix(".") || skippedFolders.contains(name.lowercased()) || skippedExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func isProject(children: [String]) -> Bool {
        children.contains { markers.contains($0) || ($0 as NSString).pathExtension == "xcodeproj" }
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Whether `path` is itself (not through a link) an item of `type` whose contents are on this Mac.
    static func isLocal(_ path: String, type: mode_t) -> Bool {
        var info = stat()
        let dataless: UInt32 = 0x4000_0000 // SF_DATALESS: evicted to iCloud; reading it would download it.
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == type && info.st_flags & dataless == 0
    }

    private static func modifiedMs(_ path: String) -> Int64 {
        var info = stat()
        guard lstat(path, &info) == 0 else { return 0 }
        return Int64(info.st_mtimespec.tv_sec) * 1_000 + Int64(info.st_mtimespec.tv_nsec / 1_000_000)
    }

    /// When the project last changed: the folder itself, or Git's index and HEAD, which move with every commit.
    static func lastModifiedMs(_ path: String, children: [String]) -> Int64 {
        var paths = [path]
        if children.contains(".git") { paths += ["index", "HEAD"].map { (path as NSString).appendingPathComponent(".git/\($0)") } }
        return paths.map(modifiedMs).max() ?? 0
    }

    // MARK: Names

    /// The names a person would say for the project: its product name (package.json productName, then the Xcode
    /// or SwiftPM product, then a short README or AGENTS.md title, then the package name), and the folder's name
    /// when that differs. Volplane's folder is Glide, so it gives both.
    static func names(forProjectAt path: String, children: [String], manifestBytes: Int = 262_144) -> [String] {
        func read(_ name: String) -> String? {
            guard children.contains(name) else { return nil }
            let file = (path as NSString).appendingPathComponent(name)
            guard isLocal(file, type: S_IFREG), let handle = FileHandle(forReadingAtPath: file) else { return nil }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: manifestBytes) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        let package = read("package.json").flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let readme = children.first { ["readme.md", "readme"].contains($0.lowercased()) }
        let tiers: [[String?]] = [
            [package?["productName"] as? String, (package?["build"] as? [String: Any])?["productName"] as? String],
            [children.first { ($0 as NSString).pathExtension == "xcodeproj" }.map { ($0 as NSString).deletingPathExtension },
             read("Package.swift").flatMap(swiftPackageName)],
            [readme.flatMap(read).flatMap(headingName), read("AGENTS.md").flatMap(headingName)],
            [package?["name"] as? String, read("Cargo.toml").flatMap { tomlName($0, tables: ["package"]) },
             read("pyproject.toml").flatMap { tomlName($0, tables: ["project", "tool.poetry"]) }],
        ]
        let folder = spokenName((path as NSString).lastPathComponent)
        let product = tiers.lazy.compactMap { $0.lazy.compactMap { $0.flatMap(spokenName) }.first }.first
        var names: [String] = []
        for name in [product, folder].compactMap({ $0 }) {
            let joined = { (text: String) in key(text).replacingOccurrences(of: " ", with: "") }
            if let index = names.firstIndex(where: { joined($0) == joined(name) }) {
                // The same name twice (carvis and Carvis, Extension Studio and ExtensionStudio): one is enough.
                // Of a spelling that differs only in capitals, keep the one a person capitalised.
                if key(name) == key(names[index]), capitals(name) > capitals(names[index]) { names[index] = name }
            } else { names.append(name) }
        }
        return names
    }

    /// The Dictionary's matching form (AppBackend.normalized): collapsed whitespace, lowercased.
    static func key(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping.lowercased()
    }
    private static func capitals(_ text: String) -> Int { text.unicodeScalars.filter { CharacterSet.uppercaseLetters.contains($0) }.count }

    /// Words that name a part of a project rather than the project.
    static let technicalWords: Set<String> = [
        "app", "apps", "web", "www", "site", "website", "src", "source", "test", "tests", "testing", "demo", "example",
        "examples", "sample", "samples", "doc", "docs", "lib", "libs", "core", "api", "server", "client", "frontend",
        "backend", "main", "master", "dev", "build", "dist", "tmp", "temp", "scratch", "project", "projects", "untitled",
        "new", "old", "backup", "copy", "workspace", "monorepo", "code", "repo", "repos", "package", "packages", "mobile",
        "desktop", "ios", "android", "macos", "cli", "tool", "tools", "script", "scripts", "config", "configs",
        "dotfiles", "playground", "sandbox", "extension", "extensions", "plugin", "plugins", "my", "the", "a", "and", "of", "for", "github", "git", "node", "npm",
    ]

    /// The name as a person would say it, or nil when it isn't one: kebab-case and snake_case become words,
    /// capitals stay as written, and technical or version-like names are dropped.
    static func spokenName(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("@"), let slash = text.firstIndex(of: "/") { text = String(text[text.index(after: slash)...]) }
        for suffix in [".xcodeproj", ".app", ".git", ".swift", ".js", ".ts"] where text.lowercased().hasSuffix(suffix) && text.count > suffix.count {
            text = String(text.dropLast(suffix.count))
        }
        text = text.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, words.count <= 3 else { return nil }
        let name = words.joined(separator: " ").precomposedStringWithCanonicalMapping
        let allowed = CharacterSet.letters.union(.decimalDigits).union(CharacterSet(charactersIn: " .&+'"))
        // Closures, not `CharacterSet.letters.contains` passed as a function: optimized builds miscompiled that
        // form, so every name was refused and the Dictionary found no projects in the released app.
        guard name.count <= 32, name.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              name.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else { return nil }
        guard !words.contains(where: isHashLike), !words.allSatisfy(isNoise) else { return nil }
        return name
    }

    private static func isNoise(_ word: String) -> Bool {
        let lower = word.lowercased()
        return technicalWords.contains(lower) || lower.range(of: #"^v?\d+(\.\d+)*[a-z]?$"#, options: .regularExpression) != nil
    }

    /// Commit-hash and generated-id fragments, as in worktree folders ("t3-02d201d1").
    private static func isHashLike(_ word: String) -> Bool {
        word.count >= 6 && word.range(of: #"^[0-9a-f]+$"#, options: [.regularExpression, .caseInsensitive]) != nil
            && word.contains(where: \.isNumber) && word.contains(where: \.isLetter)
    }

    /// A Markdown file's first heading when it reads as a short proper name: "# Volplane — project and agent guide"
    /// gives "Volplane", a sentence or a badge gives nothing.
    static func headingName(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline).prefix(40) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("# ") else { continue }
            var heading = String(trimmed.dropFirst(2)).trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespaces))
            heading = heading.replacingOccurrences(of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            guard !heading.contains("<"), !heading.contains("![") else { return nil }
            for separator in [" — ", " – ", " - ", ": ", " | ", " · ", " ("] {
                if let range = heading.range(of: separator) { heading = String(heading[..<range.lowerBound]) }
            }
            guard let first = heading.unicodeScalars.first, CharacterSet.uppercaseLetters.union(.decimalDigits).contains(first),
                  heading.split(separator: " ").count <= 3 else { return nil }
            return heading
        }
        return nil
    }

    /// `Package(name: "Sayzen", …)` in a Package.swift.
    static func swiftPackageName(_ text: String) -> String? {
        guard let range = text.range(of: #"Package\s*\(\s*name\s*:\s*"[^"\n]+""#, options: .regularExpression) else { return nil }
        let match = text[range]
        guard let open = match.firstIndex(of: "\"") else { return nil }
        return String(match[match.index(after: open)...].dropLast())
    }

    /// `name = "…"` inside one of `tables` of a TOML manifest (Cargo.toml's [package], pyproject's [project]).
    static func tomlName(_ text: String, tables: Set<String>) -> String? {
        var inside = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inside = tables.contains(line.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))); continue }
            guard inside, let equals = line.firstIndex(of: "="), line[..<equals].trimmingCharacters(in: .whitespaces) == "name" else { continue }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard let quote = value.first, quote == "\"" || quote == "'", let end = value.dropFirst().firstIndex(of: quote) else { return nil }
            return String(value[value.index(after: value.startIndex)..<end])
        }
        return nil
    }

    // MARK: Projects the agents know

    /// Every project Claude Code, Codex and T3 Code (which runs both) have worked in, from their own records:
    /// Claude Code's sessions, Codex's trusted projects and recent sessions, and T3 Code's worktrees, each worktree
    /// folded into its main repository. Nothing in a guarded folder is touched; such paths are kept as written.
    static func agentProjects(home: URL, codexHome: URL? = nil, temporaryRoots: [URL]? = nil) -> [Known] {
        let homes = homeForms(home)
        let guarded: @Sendable (String) -> Bool = { isGuarded($0, homes: homes) }
        var candidates = (try? AgentProjectCatalog.claudeCandidates(baseDirectory: home)) ?? []
        let workspaceRoots = AgentProjectWorkspaceRoots.local()
        let codexConfig = codexHome?.appendingPathComponent("config.toml") ?? workspaceRoots.configurationURL(homeDirectory: home)
        if let url = codexConfig, let handle = FileHandle(forReadingAtPath: url.path) {
            defer { try? handle.close() }
            let text = String(decoding: (try? handle.read(upToCount: AgentProjectWorkspaceRoots.configurationPrefixBytes)) ?? Data(), as: UTF8.self)
            candidates += codexTrustedProjects(in: text).map { .init(path: $0, lastUsedMs: 0) }
        }
        if let codexFolder = codexConfig?.deletingLastPathComponent() {
            candidates += codexSessionProjects(in: codexFolder.appendingPathComponent("sessions", isDirectory: true))
        }
        candidates += t3Worktrees(in: home.appendingPathComponent(".t3/worktrees", isDirectory: true))

        // A removed worktree no longer leads to its repository, but its folder still names the project.
        var known: [Known] = [], kept: [AgentProjectCatalog.Candidate] = []
        for candidate in candidates {
            if let repository = claudeWorktreeRepository(candidate.path) {
                kept.append(.init(path: repository, lastUsedMs: candidate.lastUsedMs))
            } else if let name = worktreeProjectName(candidate.path, homes: homes), !FileManager.default.fileExists(atPath: candidate.path) {
                if let index = known.firstIndex(where: { $0.name == name }) { known[index].lastUsedMs = max(known[index].lastUsedMs, candidate.lastUsedMs) }
                else { known.append(.init(path: "", lastUsedMs: candidate.lastUsedMs, name: name)) }
            } else { kept.append(candidate) }
        }
        // Codex's and Claude's chats without a project live in dated folders ("2026-07-09/can"): not projects. Nor are
        // the folders Sayzen makes for T3 Code tasks without one.
        let documents = home.appendingPathComponent("Documents", isDirectory: true)
        let projectless = [documents.appendingPathComponent("Codex"), documents.appendingPathComponent("Claude"), documents.appendingPathComponent("T3 Code"),
                           workspaceRoots.root(agent: "codex", homeDirectory: home, defaultRoot: documents.appendingPathComponent("Codex"))]
        let policy = AgentProjectCatalog.Policy(homeDirectory: home, temporaryRoots: temporaryRoots, additionalExcludedRoots: projectless)
        let entries = (try? AgentProjectCatalog.entries(candidates: kept, policy: policy, fileSystem: guardedFileSystem(guarded), limit: 1_000)) ?? []
        return known + entries.map { .init(path: $0.path, lastUsedMs: $0.lastUsedMs) }
    }

    /// The local file system, except that a guarded path is never touched: it reads as an existing, empty folder,
    /// so the catalog keeps it as written.
    static func guardedFileSystem(_ guarded: @escaping @Sendable (String) -> Bool) -> AgentProjectCatalog.FileSystem {
        let local = AgentProjectCatalog.FileSystem.local
        return AgentProjectCatalog.FileSystem(
            children: { guarded($0.path) ? [] : try local.children($0) },
            isDirectory: { !guarded($0.path) && local.isDirectory($0) },
            isRegularFile: { !guarded($0.path) && local.isRegularFile($0) },
            modificationMilliseconds: { guarded($0.path) ? nil : local.modificationMilliseconds($0) },
            readPrefix: { url, maximum in
                guard !guarded(url.path) else { throw CocoaError(.fileReadNoPermission) }
                return try local.readPrefix(url, maximum)
            },
            canonicalDirectory: { guarded($0.path) ? $0.standardizedFileURL : local.canonicalDirectory($0) },
            isDirectoryEntry: { !guarded($0.path) && (local.isDirectoryEntry?($0) ?? local.isDirectory($0)) })
    }

    /// The repository a Claude Code worktree (`<repository>/.claude/worktrees/<name>`) belongs to, from its path.
    static func claudeWorktreeRepository(_ path: String) -> String? {
        guard let range = path.range(of: "/.claude/worktrees/") else { return nil }
        let repository = String(path[..<range.lowerBound])
        return repository.isEmpty ? nil : repository
    }

    /// The project a T3 Code worktree (`~/.t3/worktrees/<project>/<id>`) or a Codex worktree
    /// (`~/.codex/worktrees/<id>/<project>`) is for, from its path.
    static func worktreeProjectName(_ path: String, homes: [String]) -> String? {
        for home in homes {
            for (prefix, index) in [("/.t3/worktrees/", 0), ("/.codex/worktrees/", 1)] where path.hasPrefix(home + prefix) {
                let parts = path.dropFirst(home.count + prefix.count).split(separator: "/")
                return parts.count > index ? String(parts[index]) : nil
            }
        }
        return nil
    }

    /// T3 Code's worktrees: one folder per project, holding one folder per worktree.
    static func t3Worktrees(in folder: URL, limit: Int = 200) -> [AgentProjectCatalog.Candidate] {
        let manager = FileManager.default
        var result: [AgentProjectCatalog.Candidate] = []
        for project in ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() where !skips(project) {
            let projectPath = folder.appendingPathComponent(project).path
            guard isLocal(projectPath, type: S_IFDIR) else { continue }
            for worktree in ((try? manager.contentsOfDirectory(atPath: projectPath)) ?? []).sorted() where !worktree.hasPrefix(".") {
                let path = (projectPath as NSString).appendingPathComponent(worktree)
                guard result.count < limit, isLocal(path, type: S_IFDIR) else { continue }
                result.append(.init(path: path, lastUsedMs: lastModifiedMs(path, children: [])))
            }
        }
        return result
    }

    /// The working folders of Codex's most recent sessions (`sessions/<year>/<month>/<day>/rollout-….jsonl`), newest
    /// first. Only the start of each file is read: a session's first line names its folder.
    static func codexSessionProjects(in sessions: URL, files limit: Int = 300, prefixBytes: Int = 65_536) -> [AgentProjectCatalog.Candidate] {
        func entries(_ path: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { !$0.hasPrefix(".") }.sorted(by: >)
                .map { (path as NSString).appendingPathComponent($0) }
        }
        var files: [String] = []
        search: for year in entries(sessions.path) where isLocal(year, type: S_IFDIR) {
            for month in entries(year) where isLocal(month, type: S_IFDIR) {
                for day in entries(month) where isLocal(day, type: S_IFDIR) {
                    files += entries(day).filter { $0.hasSuffix(".jsonl") && isLocal($0, type: S_IFREG) }
                    if files.count >= limit { break search }
                }
            }
        }
        var seen = Set<String>(), result: [AgentProjectCatalog.Candidate] = []
        for file in files.prefix(limit) {
            guard let handle = FileHandle(forReadingAtPath: file) else { continue }
            let prefix = (try? handle.read(upToCount: prefixBytes)) ?? Data()
            try? handle.close()
            guard let cwd = AgentProjectCatalog.claudeWorkingDirectory(in: prefix), seen.insert(cwd).inserted else { continue }
            result.append(.init(path: cwd, lastUsedMs: lastModifiedMs(file, children: [])))
        }
        return result
    }

    /// The paths of Codex's `[projects."/path"]` tables.
    static func codexTrustedProjects(in text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[projects."), line.hasSuffix("]") else { return nil }
            let value = line.dropFirst("[projects.".count).dropLast()
            guard let quote = value.first, quote == "\"" || quote == "'", value.last == quote, value.count > 2 else { return nil }
            let path = String(value.dropFirst().dropLast())
            return path.hasPrefix("/") ? path : nil
        }
    }
}
