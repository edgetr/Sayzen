import Foundation
import CoreFoundation
import Darwin

/// Project-catalog parsing and normalization, separated from agent IPC.
/// Call filesystem work on an owned worker task; this type never launches a CLI.
struct AgentProjectCatalog {
    static let claudePrefixBytes = 524_288
    static let claudeLineLimit = 10
    static let maximumEntries = 30
    static let codexThreadLimit = 50
    static let fullCacheLifetimeSeconds: Double = 300

    struct Candidate: Equatable, Sendable {
        var path: String
        var lastUsedMs: Int64
    }

    struct Entry: Equatable, Sendable {
        var path: String
        var name: String
        var lastUsedMs: Int64
        var object: [String: Any] { ["path": path, "name": name, "lastUsedMs": lastUsedMs] }
    }

    struct FileSystem: Sendable {
        var children: @Sendable (URL) throws -> [URL]
        var isDirectory: @Sendable (URL) -> Bool
        var isRegularFile: @Sendable (URL) -> Bool
        var modificationMilliseconds: @Sendable (URL) -> Int64?
        var readPrefix: @Sendable (URL, Int) throws -> Data
        var canonicalDirectory: @Sendable (URL) -> URL?
        var isDirectoryEntry: (@Sendable (URL) -> Bool)? = nil

        static let local = FileSystem(
            children: { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) },
            isDirectory: { itemType($0, followingLinks: true) == mode_t(S_IFDIR) },
            isRegularFile: { itemType($0, followingLinks: true) == mode_t(S_IFREG) },
            modificationMilliseconds: { url in
                guard let date = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date else { return nil }
                let milliseconds = floor(date.timeIntervalSince1970 * 1_000)
                guard milliseconds.isFinite, milliseconds >= 0, milliseconds < Double(Int64.max) else { return nil }
                return Int64(milliseconds)
            },
            readPrefix: { url, maximum in
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                return try handle.read(upToCount: maximum) ?? Data()
            },
            canonicalDirectory: { url in
                let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &directory), directory.boolValue else { return nil }
                return canonical
            },
            isDirectoryEntry: { itemType($0, followingLinks: false) == mode_t(S_IFDIR) })

        private static func itemType(_ url: URL, followingLinks: Bool) -> mode_t? {
            var info = stat()
            guard (followingLinks ? stat(url.path, &info) : lstat(url.path, &info)) == 0 else { return nil }
            return info.st_mode & mode_t(S_IFMT)
        }
    }

    struct Policy: Sendable {
        static let systemRootPaths = ["/System", "/Library", "/usr", "/bin", "/sbin", "/etc", "/private/etc", "/dev", "/cores", "/private/var/db", "/private/var/root"]
        static let temporaryRootPaths = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"]
        var homeDirectory: URL?
        var temporaryRoots: [URL]
        var excludedRoots: [URL]
        var additionalExcludedRoots: [URL]

        /// Explicit roots let fixtures remain inside their owned temporary tree.
        /// Additional roots belong to the caller's known projectless workspaces.
        init(homeDirectory: URL?, temporaryRoots: [URL]? = nil, excludedRoots: [URL]? = nil, additionalExcludedRoots: [URL] = []) {
            self.homeDirectory = homeDirectory
            self.temporaryRoots = temporaryRoots ?? ([FileManager.default.temporaryDirectory] + Self.temporaryRootPaths.map { URL(fileURLWithPath: $0) })
            self.excludedRoots = excludedRoots ?? Self.systemRootPaths.map { URL(fileURLWithPath: $0) }
            self.additionalExcludedRoots = additionalExcludedRoots
        }

        func allows(_ path: String, fileSystem: FileSystem = .local) -> Bool {
            guard path.hasPrefix("/"), !path.contains("\0"), path != "/" else { return false }
            let url = URL(fileURLWithPath: path)
            guard let canonical = fileSystem.canonicalDirectory(url) else { return false }
            let original = url.standardizedFileURL.path
            let resolved = canonical.standardizedFileURL.path
            if let homeDirectory {
                let home = homeDirectory.standardizedFileURL.path
                if Self.contains(home, within: original) || Self.contains(home, within: resolved) { return false }
            }
            for root in temporaryRoots + excludedRoots + additionalExcludedRoots {
                let lexical = root.standardizedFileURL.path
                if Self.contains(original, within: lexical) || Self.contains(resolved, within: lexical) { return false }
                if let alias = fileSystem.canonicalDirectory(root)?.standardizedFileURL.path,
                   Self.contains(original, within: alias) || Self.contains(resolved, within: alias) { return false }
            }
            return true
        }

        private static func contains(_ path: String, within root: String) -> Bool {
            path == root || (root == "/" ? path.hasPrefix("/") : path.hasPrefix(root + "/"))
        }
    }

    /// The caller supplies the discovered base; no environment/profile is read here.
    static func claudeCandidates(baseDirectory: URL?, fileSystem: FileSystem = .local) throws -> [Candidate] {
        guard let baseDirectory else { return [] }
        let projects = baseDirectory.appendingPathComponent(".claude", isDirectory: true).appendingPathComponent("projects", isDirectory: true)
        let folders = (try? fileSystem.children(projects)) ?? []
        var result: [Candidate] = []
        for folder in folders {
            try Task.checkCancellation()
            guard (fileSystem.isDirectoryEntry ?? fileSystem.isDirectory)(folder), let files = try? fileSystem.children(folder) else { continue }
            var latest: (URL, Int64)?
            for file in files {
                try Task.checkCancellation()
                guard file.pathExtension == "jsonl", let modified = fileSystem.modificationMilliseconds(file) else { continue }
                if latest == nil || modified > latest!.1 { latest = (file, modified) }
            }
            guard let (file, modified) = latest,
                  let prefix = try? fileSystem.readPrefix(file, claudePrefixBytes) else { continue }
            try Task.checkCancellation()
            guard let cwd = claudeWorkingDirectory(in: Data(prefix.prefix(claudePrefixBytes))) else { continue }
            result.append(Candidate(path: cwd, lastUsedMs: modified))
        }
        return result
    }

    static func claudeWorkingDirectory(in prefix: Data) -> String? {
        for line in prefix.prefix(claudePrefixBytes).split(separator: 10, omittingEmptySubsequences: false).prefix(claudeLineLimit) {
            let text = String(decoding: line, as: UTF8.self)
            guard let range = text.range(of: "\"cwd\"") else { continue }
            let tail = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard tail.first == ":" else { continue }
            let value = tail.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            guard let cwd = firstJSONString(value), !cwd.isEmpty else { continue }
            return cwd
        }
        return nil
    }

    private static func firstJSONString(_ text: String) -> String? {
        let bytes = Array(text.utf8)
        guard bytes.first == 34 else { return nil }
        var escaped = false
        for index in bytes.indices.dropFirst() {
            if escaped { escaped = false; continue }
            if bytes[index] == 92 { escaped = true; continue }
            if bytes[index] == 34 {
                return (try? JSONSerialization.jsonObject(with: Data(bytes[...index]), options: [.fragmentsAllowed])) as? String
            }
        }
        return nil
    }

    static func codexCandidates(_ result: Any) -> [Candidate] {
        guard let object = result as? [String: Any], let rows = object["data"] as? [Any] else { return [] }
        return rows.compactMap { value in
            guard let row = value as? [String: Any] else { return nil }
            let environments = row["environments"] as? [Any]
            let firstEnvironment = environments?.first as? [String: Any]
            guard let cwd = (row["cwd"] as? String) ?? (firstEnvironment?["cwd"] as? String) else { return nil }
            let timestamp = row["updatedAt"] ?? row["createdAt"]
            return Candidate(path: cwd, lastUsedMs: epochMilliseconds(timestamp))
        }
    }

    private static func epochMilliseconds(_ value: Any?) -> Int64 {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return 0 }
        let type = String(cString: number.objCType)
        guard !["f", "d"].contains(type), number.doubleValue >= 0,
              number.doubleValue < Double(Int64.max / 1_000) else { return 0 }
        return number.int64Value * 1_000
    }

    static func entries(candidates: [Candidate], policy: Policy, fileSystem: FileSystem = .local, limit: Int = maximumEntries) throws -> [Entry] {
        var primary: [String: Candidate] = [:]
        var worktreeRoots: [String: Candidate] = [:]
        for candidate in candidates {
            try Task.checkCancellation()
            guard policy.allows(candidate.path, fileSystem: fileSystem) else { continue }
            if let root = try mainRepository(for: candidate.path, fileSystem: fileSystem) {
                guard policy.allows(root, fileSystem: fileSystem), !isWorktreeStoragePath(root),
                      try mainRepository(for: root, fileSystem: fileSystem) == nil else { continue }
                merge(Candidate(path: root, lastUsedMs: candidate.lastUsedMs), into: &worktreeRoots)
            } else if !isWorktreeStoragePath(candidate.path) {
                merge(candidate, into: &primary)
            }
        }
        // A directly used repository takes priority over a supplementary worktree.
        for (path, candidate) in worktreeRoots where primary[path] == nil { primary[path] = candidate }
        return primary.values.sorted {
            $0.lastUsedMs == $1.lastUsedMs ? $0.path < $1.path : $0.lastUsedMs > $1.lastUsedMs
        }.compactMap { candidate in
            let name = URL(fileURLWithPath: candidate.path).lastPathComponent
            guard !name.isEmpty, name != "/" else { return nil }
            return Entry(path: candidate.path, name: name, lastUsedMs: candidate.lastUsedMs)
        }.prefix(limit).map { $0 }
    }

    private static func merge(_ candidate: Candidate, into rows: inout [String: Candidate]) {
        if candidate.lastUsedMs > (rows[candidate.path]?.lastUsedMs ?? Int64.min) { rows[candidate.path] = candidate }
    }

    static func isWorktreeStoragePath(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        return zip(components, components.dropFirst()).contains { $0.first == "." && $1 == "worktrees" }
    }

    private static func mainRepository(for path: String, fileSystem: FileSystem) throws -> String? {
        var folder = URL(fileURLWithPath: path).standardizedFileURL
        while folder.path != "/" {
            try Task.checkCancellation()
            let git = folder.appendingPathComponent(".git")
            if fileSystem.isDirectory(git) { return nil }
            if fileSystem.isRegularFile(git) {
                // The Git file is read as text; bound this small metadata
                // read locally so a malformed .git file cannot allocate without limit.
                guard let data = try? fileSystem.readPrefix(git, 65_536),
                      let text = String(data: data, encoding: .utf8),
                      let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
                let target = line.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !target.isEmpty else { return nil }
                let resolved: URL
                if target.hasPrefix("/") {
                    // An absolute gitdir target is taken as written; only a relative
                    // one is canonicalized and must be a directory.
                    resolved = URL(fileURLWithPath: target)
                } else {
                    guard let canonical = fileSystem.canonicalDirectory(folder.appendingPathComponent(target)) else { return nil }
                    resolved = canonical
                }
                let worktrees = resolved.deletingLastPathComponent()
                let commonGit = worktrees.deletingLastPathComponent()
                guard worktrees.lastPathComponent == "worktrees", commonGit.lastPathComponent == ".git" else { return nil }
                return commonGit.deletingLastPathComponent().path
            }
            folder.deleteLastPathComponent()
        }
        return nil
    }
}
