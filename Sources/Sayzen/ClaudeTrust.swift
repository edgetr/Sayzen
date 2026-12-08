import Foundation

/// Whether a repository's own Claude Code settings may apply to a task Sayzen runs there.
///
/// Claude Code asks before it trusts a folder, but only in an interactive session: run headless (`-p`, as Sayzen runs
/// it) it skips that question, and a repository's `.claude/settings.json` (hooks that run commands at once, allow
/// rules that let commands past every approval) would apply to Sayzen's task in a repository the person never
/// trusted. So a task loads only the person's own settings, unless Claude Code itself has recorded that the person
/// trusted the checkout, or a folder above it, in its `.claude.json` (`projects[path].hasTrustDialogAccepted`).
enum ClaudeTrust {
    static let personOnly = "user"
    static let all = "user,project,local"

    /// The `--setting-sources` for a task in the person's checkout at `project`.
    static func settingSources(project: String, home: URL, environment: [String: String]) -> String {
        isTrusted(path: project, home: home, environment: environment) ? all : personOnly
    }

    /// Claude Code keeps its record in `$CLAUDE_CONFIG_DIR/.claude.json`, or `~/.claude.json` by default.
    static func recordFile(home: URL, environment: [String: String]) -> URL {
        if let directory = environment["CLAUDE_CONFIG_DIR"], !directory.isEmpty {
            return URL(fileURLWithPath: (directory as NSString).expandingTildeInPath, isDirectory: true).appendingPathComponent(".claude.json")
        }
        return home.appendingPathComponent(".claude.json")
    }

    static func isTrusted(path: String, home: URL, environment: [String: String]) -> Bool {
        let file = recordFile(home: home, environment: environment)
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 64 << 20,
              let data = try? Data(contentsOf: file),
              let projects = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["projects"] as? [String: Any] else { return false }
        // The path as given and with its links resolved: Claude Code records the folder it was started in.
        let given = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        for start in Set([given.path, given.resolvingSymlinksInPath().path]) {
            var current = URL(fileURLWithPath: start, isDirectory: true)
            while true {
                if (projects[current.path] as? [String: Any])?["hasTrustDialogAccepted"] as? Bool == true { return true }
                let parent = current.deletingLastPathComponent()
                if parent.path == current.path { break }
                current = parent
            }
        }
        return false
    }
}
