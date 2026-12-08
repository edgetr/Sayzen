import Foundation

/// Agent tasks in git projects work on their own branch, in their own worktree beside the person's checkout, so
/// several can run in one repository, the person's uncommitted work is never touched, and "undo that" is throwing the
/// worktree away. When a task finishes, its work leaves the worktree by the project's rule (a pull request by default)
/// and the worktree is removed, so finished tasks leave no copies of the project behind.
enum GitWorkspace {
    /// What happens to a finished task's work.
    enum FinishRule: String, CaseIterable, Sendable {
        /// Push the branch and open a pull request against the branch the task started from.
        case pullRequest = "pr"
        /// Push the branch only.
        case push
        /// Push straight onto the branch the task started from (fast-forward only).
        case main
        /// Keep the branch on this Mac; push nothing.
        case local
    }

    struct Worktree: Equatable, Sendable {
        var repository: String
        var path: String
        var branch: String
        /// The branch the task started from, which a pull request targets.
        var base: String
        /// Whether the person's checkout had uncommitted changes, which the worktree doesn't include.
        var checkoutWasDirty: Bool
        /// The commit the task started from: its work is counted from here, whatever happens to the base branch.
        var baseCommit: String? = nil
        /// The project's folder inside the repository ("services/api"), where the agent works.
        var subpath: String = ""
        var workingFolder: String { subpath.isEmpty ? path : (path as NSString).appendingPathComponent(subpath) }
    }

    struct Outcome: Equatable, Sendable {
        enum State: String, Sendable { case pullRequest = "pr_opened", pushed, merged, kept, noChanges = "no_changes", failed }
        var state: State
        var url: String?
        var detail: String
        /// The worktree stays though delivery didn't fail: the task made files Git ignores (a build, a generated
        /// file, a local setting), which no commit holds and removing the worktree would delete.
        var keepsWorktree = false
    }

    /// `~/.sayzen/worktrees`: hidden, so project scanners and the agents' own project lists skip it.
    nonisolated(unsafe) static var rootOverride: URL?
    static var root: URL { rootOverride ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".sayzen/worktrees", isDirectory: true) }

    /// Whether `path` is one of Sayzen's own task worktrees: a folder exactly two below `root` (`<repository>/<task>`),
    /// with its links followed. Only such a folder is ever committed to, restored or removed: tasks.json names the
    /// path, and nothing else may be made to name the person's checkout or any other folder.
    static func owns(_ path: String) -> Bool {
        let parts = (path as NSString).pathComponents
        guard path.hasPrefix("/"), !parts.contains(".."), !parts.contains(".") else { return false }
        let base = RiskyCommand.resolved(root.path)
        let real = RiskyCommand.resolved(path)
        return real.hasPrefix(base + "/") && real.dropFirst(base.count + 1).split(separator: "/").count == 2
    }

    /// What every git command of Sayzen's own runs with. No hooks: a relative core.hooksPath (husky's `.husky`, a
    /// project's `.githooks`) is a folder of the task's worktree, which the agent may have written, and Sayzen's
    /// commit and push would run it as the person, outside any sandbox; the pull request's checks still run. No
    /// file-system monitor, a program the repository's settings can name.
    static let ownSettings = [("core.hooksPath", "/dev/null"), ("core.fsmonitor", "false")]

    /// The same settings for a program that runs git itself (gh), through git's environment.
    static var ownSettingsEnvironment: [String: String] {
        var environment = ["GIT_CONFIG_COUNT": String(ownSettings.count)]
        for (index, setting) in ownSettings.enumerated() { environment["GIT_CONFIG_KEY_\(index)"] = setting.0; environment["GIT_CONFIG_VALUE_\(index)"] = setting.1 }
        return environment
    }

    static func git(_ arguments: [String], in directory: String, timeout: TimeInterval = 60) async throws -> LocalProcess.Result {
        try await LocalProcess.run("/usr/bin/git", ownSettings.flatMap { ["-c", $0.0 + "=" + $0.1] } + ["-C", directory] + arguments, timeout: timeout)
    }

    private static func output(_ arguments: [String], in directory: String) async throws -> String? {
        let result = try await git(arguments, in: directory)
        guard result.status == 0 else { return nil }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A git repository with no commit yet: there is nothing to branch from, so a task can't get a worktree of it.
    static func hasNoCommit(containing folder: String) async -> Bool {
        guard let top = try? await output(["rev-parse", "--show-toplevel"], in: folder), !top.isEmpty else { return false }
        return (try? await output(["rev-parse", "--verify", "HEAD"], in: top)) == nil
    }

    /// The branch a worktree has checked out, read from its HEAD (no git process: it is asked mid-approval).
    static func currentBranch(at path: String) -> String? {
        let dotGit = path + "/.git"
        var gitDirectory = dotGit, isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory) else { return nil }
        if !isDirectory.boolValue {
            guard let link = try? String(contentsOfFile: dotGit, encoding: .utf8), link.hasPrefix("gitdir: ") else { return nil }
            let target = link.dropFirst(8).trimmingCharacters(in: .whitespacesAndNewlines)
            gitDirectory = target.hasPrefix("/") ? target : (path as NSString).appendingPathComponent(target)
        }
        guard let head = try? String(contentsOfFile: gitDirectory + "/HEAD", encoding: .utf8), head.hasPrefix("ref: refs/heads/") else { return nil }
        return head.dropFirst(16).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The nearest folder at or above `path` that holds a `.git` (a repository or a worktree), without running git.
    static func repositoryRoot(near path: String) -> String? {
        // The real path, as git names it (/private/var, not /var).
        let expanded = (path as NSString).expandingTildeInPath
        var folder = ProjectNameScanner.realPath(expanded) ?? (expanded as NSString).standardizingPath
        let home = ProjectNameScanner.realPath(NSHomeDirectory()) ?? NSHomeDirectory()
        while folder != "/" && folder != home && !folder.isEmpty {
            if FileManager.default.fileExists(atPath: folder + "/.git") { return folder }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// The top of the repository `folder` is in, if it is one (and not inside one of Sayzen's own worktrees).
    static func repository(containing folder: String) async -> String? {
        guard let top = try? await output(["rev-parse", "--show-toplevel"], in: folder), !top.isEmpty else { return nil }
        guard !top.hasPrefix(root.path) else { return nil }
        // A home folder kept in git (dotfiles) is not the project the person named.
        guard top != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path, top != ProjectNameScanner.realPath(NSHomeDirectory()) else { return nil }
        // A repository with no commit yet has nothing to branch from.
        guard (try? await output(["rev-parse", "--verify", "HEAD"], in: top)) != nil else { return nil }
        return top
    }

    static func branchName(title: String, id: String) -> String {
        let words = title.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.prefix(6)
        let slug = words.joined(separator: "-")
        return "sayzen/" + (slug.isEmpty ? "task" : String(slug.prefix(48))) + "-" + String(id.lowercased().filter(\.isHexDigit).prefix(6))
    }

    /// Makes the task's branch and worktree from what the checkout has committed now.
    static func create(repository: String, taskID: String, title: String, project: String? = nil) async throws -> Worktree {
        let name = (repository as NSString).lastPathComponent
        let branch = branchName(title: title, id: taskID)
        let path = root.appendingPathComponent(name, isDirectory: true).appendingPathComponent(String(taskID.lowercased().prefix(8)), isDirectory: true).path
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let current = (try await output(["symbolic-ref", "--quiet", "--short", "HEAD"], in: repository)).flatMap { $0.isEmpty ? nil : $0 }
        let base = current ?? "main"
        // The commit is the base branch's own (not HEAD, which can move if the person switches branch meanwhile), so
        // the branch named as the base and the commits the task starts from always agree.
        guard let commit = try await output(["rev-parse", "--verify", current.map { "refs/heads/" + $0 + "^{commit}" } ?? "HEAD^{commit}"], in: repository) else {
            throw LocalCommandError(message: "The project's current commit could not be read.", kind: "agent", code: "worktree")
        }
        let dirty = !((try await output(["status", "--porcelain"], in: repository)) ?? "").isEmpty
        var subpath = ""
        if let project, let real = ProjectNameScanner.realPath(project), real.hasPrefix(repository + "/") { subpath = String(real.dropFirst(repository.count + 1)) }
        let made = try await git(["worktree", "add", "-b", branch, path, commit], in: repository, timeout: 120)
        guard made.status == 0 else { throw LocalCommandError(message: "A worktree for this task could not be made: " + made.errors.trimmingCharacters(in: .whitespacesAndNewlines), kind: "agent", code: "worktree") }
        return Worktree(repository: repository, path: path, branch: branch, base: base, checkoutWasDirty: dirty, baseCommit: commit, subpath: subpath)
    }

    /// Brings a finished task's worktree back for a follow-up, on the same branch. `orFromBase`: with no branch left
    /// (a task that changed nothing), the worktree is made again at the commit the task started from.
    static func restore(_ worktree: Worktree, orFromBase: Bool = false) async throws {
        guard owns(worktree.path) else { throw LocalCommandError(message: "The task's worktree could not be restored.", kind: "agent", code: "worktree") }
        guard !FileManager.default.fileExists(atPath: worktree.path) else { return }
        try FileManager.default.createDirectory(atPath: (worktree.path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        _ = try? await git(["worktree", "prune"], in: worktree.repository)
        var made = try await git(["worktree", "add", worktree.path, worktree.branch], in: worktree.repository, timeout: 120)
        if made.status != 0 {
            // The local branch was removed after its push: take it back from the remote.
            made = try await git(["worktree", "add", "-b", worktree.branch, worktree.path, "origin/" + worktree.branch], in: worktree.repository, timeout: 120)
        }
        if made.status != 0, orFromBase, let base = worktree.baseCommit {
            made = try await git(["worktree", "add", "-b", worktree.branch, worktree.path, base], in: worktree.repository, timeout: 120)
        }
        guard made.status == 0 else { throw LocalCommandError(message: "The task's worktree could not be restored.", kind: "agent", code: "worktree") }
    }

    /// The task's work leaves the worktree by `rule`; then the worktree is removed (the branch too when it holds
    /// nothing new).
    /// `stillWanted` is asked before anything leaves the Mac (each push, the pull request): false (the task was
    /// discarded meanwhile) stops there, with the work kept for the discard to remove.
    static func finish(_ worktree: Worktree, title: String, summary: String, rule: FinishRule,
                       stillWanted: @escaping @MainActor () -> Bool = { true }) async -> Outcome {
        var outcome = await deliver(worktree, title: title, summary: summary, rule: rule, stillWanted: stillWanted)
        // Anything that went wrong keeps the worktree and its branch as they are: the work stays where it was.
        guard outcome.state != .failed else { return outcome }
        // A fresh worktree holds only what is committed, so every file Git ignores in it now is one the task made.
        let ignored = await ignoredFiles(worktree.path)
        if !ignored.isEmpty {
            let named = ignored.prefix(3).joined(separator: ", ") + (ignored.count > 3 ? " and \(ignored.count - 3) more" : "")
            if outcome.state == .noChanges {
                outcome = Outcome(state: .kept, detail: "Nothing was committed: the task only made files Git ignores (\(named)), so its worktree is kept at \(worktree.path).")
            } else {
                outcome.detail += " Files Git ignores (\(named)) stay in its worktree at \(worktree.path)."
            }
            outcome.keepsWorktree = true
            return outcome
        }
        await remove(worktree, keepBranch: outcome.state != .noChanges)
        return outcome
    }

    /// What Git ignores in the worktree (an ignored folder once, not each file in it); none when it can't be read.
    private static func ignoredFiles(_ path: String) async -> [String] {
        guard let status = try? await output(["status", "--porcelain", "--ignored"], in: path) else { return [] }
        return status.split(whereSeparator: \.isNewline).compactMap { line in line.hasPrefix("!! ") ? String(line.dropFirst(3)) : nil }
    }

    private static func deliver(_ worktree: Worktree, title: String, summary: String, rule: FinishRule, stillWanted: @escaping @MainActor () -> Bool) async -> Outcome {
        let discarded = Outcome(state: .kept, detail: "Stopped before it was delivered: the work stays on branch \(worktree.branch).")
        do {
            guard owns(worktree.path) else { return Outcome(state: .failed, detail: "That folder isn't one of Sayzen's worktrees, so it is left as it is.") }
            guard FileManager.default.fileExists(atPath: worktree.path) else { return Outcome(state: .failed, detail: "The task's worktree is missing; its branch \(worktree.branch) is kept.") }
            // Delivered only from the task's own branch: on another branch, or detached, the work isn't where it is
            // pushed from and would be lost with the worktree.
            guard currentBranch(at: worktree.path) == worktree.branch else {
                return Outcome(state: .failed, detail: "The worktree isn't on the task's branch \(worktree.branch) any more, so it is kept as it is.")
            }
            guard let status = try await output(["status", "--porcelain"], in: worktree.path) else { return Outcome(state: .failed, detail: "The worktree could not be read; it is kept.") }
            if !status.isEmpty {
                let staged = try await git(["add", "-A"], in: worktree.path, timeout: 120)
                guard staged.status == 0 else { return Outcome(state: .failed, detail: "The changes could not be staged, so the worktree is kept: " + staged.errors.prefix(300)) }
                // Only keeping what's there: no hook runs (`ownSettings`), and the pull request's checks still will.
                let committed = try await git(["commit", "--no-verify", "-m", title, "-m", "Made with Sayzen."], in: worktree.path, timeout: 120)
                guard committed.status == 0 else { return Outcome(state: .failed, detail: "The changes could not be committed, so the worktree is kept: " + committed.errors.prefix(300)) }
                // Only a worktree with nothing left outside its commits is ever removed.
                guard (try await output(["status", "--porcelain"], in: worktree.path))?.isEmpty == true else {
                    return Outcome(state: .failed, detail: "Some changes couldn't be committed, so the worktree is kept.")
                }
            }
            guard let counted = try await output(["rev-list", "--count", (worktree.baseCommit ?? worktree.base) + "..HEAD"], in: worktree.path), let ahead = Int(counted) else {
                return Outcome(state: .failed, detail: "The task's commits could not be counted, so its worktree is kept.")
            }
            guard ahead > 0 else { return Outcome(state: .noChanges, detail: "No changes were made.") }
            let remote = (try await output(["remote"], in: worktree.repository)).map { $0.split(whereSeparator: \.isNewline).map(String.init) } ?? []
            guard rule != .local, remote.contains("origin") else { return Outcome(state: .kept, detail: "The work is on branch \(worktree.branch).") }
            guard await stillWanted() else { return discarded }
            // No hooks run (`ownSettings`), Git LFS's pre-push among them: the large files go first, by themselves.
            if let unsent = try await sendLargeFiles(worktree) { return unsent }
            if rule == .main {
                let pushed = try await git(["push", "--no-verify", "origin", "HEAD:" + worktree.base], in: worktree.path, timeout: 180)
                if pushed.status == 0 { return Outcome(state: .merged, detail: "Pushed to \(worktree.base).") }
                // The base moved on meanwhile: a pull request instead of overwriting anything.
            }
            guard await stillWanted() else { return discarded }
            let pushed = try await git(["push", "--no-verify", "-u", "origin", worktree.branch], in: worktree.path, timeout: 180)
            guard pushed.status == 0 else { return Outcome(state: .kept, detail: "The branch \(worktree.branch) could not be pushed: " + pushed.errors.prefix(300)) }
            guard rule == .pullRequest || rule == .main else { return Outcome(state: .pushed, detail: "Pushed \(worktree.branch).") }
            guard let gh = LoginShellPath.resolve("gh", in: LoginShellPath.current)?.path else {
                return Outcome(state: .pushed, detail: "Pushed \(worktree.branch); install the GitHub CLI (gh) to open pull requests.")
            }
            guard await stillWanted() else { return discarded }
            let body = summary.prefix(4_000) + "\n\nMade with Sayzen."
            let opened = try await LocalProcess.run(gh, ["pr", "create", "--head", worktree.branch, "--base", worktree.base, "--title", title, "--body", String(body)],
                                                   directory: worktree.path, timeout: 120, extraEnvironment: ownSettingsEnvironment)
            let url = opened.output.split(whereSeparator: \.isNewline).last.map(String.init)?.trimmingCharacters(in: .whitespaces)
            guard opened.status == 0, let url, url.hasPrefix("https://") else {
                return Outcome(state: .pushed, detail: "Pushed \(worktree.branch); the pull request could not be opened: " + opened.errors.prefix(300))
            }
            return Outcome(state: .pullRequest, url: url, detail: "Opened a pull request.")
        } catch {
            return Outcome(state: .failed, detail: error.localizedDescription)
        }
    }

    /// Removes the worktree. Without `keepBranch` the branch goes too (discarding the task's work). Only a folder of
    /// Sayzen's own (`owns`) is removed, and only a branch it named for a task.
    static func remove(_ worktree: Worktree, keepBranch: Bool) async {
        guard owns(worktree.path) else { return }
        _ = try? await git(["worktree", "remove", "--force", worktree.path], in: worktree.repository)
        if FileManager.default.fileExists(atPath: worktree.path) { try? FileManager.default.removeItem(atPath: worktree.path) }
        _ = try? await git(["worktree", "prune"], in: worktree.repository)
        if !keepBranch, worktree.branch.hasPrefix("sayzen/") { _ = try? await git(["branch", "-D", worktree.branch], in: worktree.repository) }
    }

    /// Discards a task's work entirely: its worktree, its branch (on origin too, when it was pushed), and its pull
    /// request if one was opened. False when the branch on origin is still there.
    @discardableResult
    static func discard(_ worktree: Worktree, pullRequest: String?) async -> Bool {
        await remove(worktree, keepBranch: false)
        if let pullRequest, let gh = LoginShellPath.resolve("gh", in: LoginShellPath.current)?.path {
            // Without --delete-branch: gh would switch the person's checkout off the branch if they had it checked out.
            // The branch is deleted below, on origin, and locally by remove (which leaves a checked-out branch alone).
            _ = try? await LocalProcess.run(gh, ["pr", "close", pullRequest], directory: worktree.repository, timeout: 60, extraEnvironment: ownSettingsEnvironment)
        }
        // Only a branch Sayzen named for a task is ever deleted from origin.
        guard worktree.branch.hasPrefix("sayzen/"), (try? await output(["remote"], in: worktree.repository))?.split(whereSeparator: { $0.isNewline }).contains("origin") == true else { return true }
        guard let found = try? await git(["ls-remote", "--exit-code", "--heads", "origin", worktree.branch], in: worktree.repository, timeout: 60) else { return false }
        if found.status == 2 { return true }
        guard found.status == 0 else { return false }
        let deleted = try? await git(["push", "--no-verify", "origin", "--delete", worktree.branch], in: worktree.repository, timeout: 60)
        return deleted?.status == 0
    }

    /// Sends the Git LFS files the task changed to origin, as LFS's own pre-push hook would have: nil once they are
    /// there (or when it changed none, or the project doesn't use LFS), otherwise why the branch wasn't pushed.
    private static func sendLargeFiles(_ worktree: Worktree) async throws -> Outcome? {
        guard let changed = try? await output(["lfs", "ls-files", "--name-only", worktree.baseCommit ?? worktree.base, "HEAD"], in: worktree.path),
              !changed.isEmpty else { return nil }
        let sent = try await git(["lfs", "push", "origin", worktree.branch], in: worktree.path, timeout: 600)
        return sent.status == 0 ? nil : Outcome(state: .kept, detail: "The large files (Git LFS) of \(worktree.branch) could not be pushed, so neither was the branch: " + sent.errors.prefix(300))
    }

    /// Worktrees Sayzen made that no task owns any more (a task deleted from the list, Sayzen quit mid-task), removed
    /// so they don't pile up. Work still in one is committed to its branch first; one whose work can't be kept that way
    /// stays where it is.
    static func sweep(keeping live: Set<String>) async {
        guard let repositories = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for repository in repositories {
            // A folder reached through a link put here is not Sayzen's, wherever it is.
            for folder in (try? FileManager.default.contentsOfDirectory(at: repository, includingPropertiesForKeys: nil)) ?? [] where !live.contains(folder.path) && owns(folder.path) {
                guard let common = try? await output(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: folder.path) else {
                    // No longer a worktree (its repository went): only an empty folder is removed.
                    if (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? FileManager.default.removeItem(at: folder) }
                    continue
                }
                guard await commitLeftovers(in: folder.path) else { continue }
                let main = (common as NSString).deletingLastPathComponent
                _ = try? await git(["worktree", "remove", "--force", folder.path], in: main)
                _ = try? await git(["worktree", "prune"], in: main)
                if FileManager.default.fileExists(atPath: folder.path) { try? FileManager.default.removeItem(at: folder) }
            }
        }
    }

    /// Commits what is uncommitted in a worktree to its branch: true once nothing is left outside a branch.
    private static func commitLeftovers(in path: String) async -> Bool {
        // A detached HEAD keeps its commits only in the worktree: a branch for them first, carrying any changes along.
        if (try? await output(["symbolic-ref", "--quiet", "HEAD"], in: path)) == nil {
            guard let rescued = try? await git(["switch", "-c", "sayzen/rescued-" + (path as NSString).lastPathComponent], in: path), rescued.status == 0 else { return false }
        }
        guard let status = try? await output(["status", "--porcelain"], in: path) else { return false }
        if status.isEmpty { return true }
        guard let staged = try? await git(["add", "-A"], in: path, timeout: 120), staged.status == 0,
              let committed = try? await git(["commit", "--no-verify", "-m", "Work left by a Sayzen task", "-m", "Made with Sayzen."], in: path, timeout: 120),
              committed.status == 0 else { return false }
        return (try? await output(["status", "--porcelain"], in: path)) == ""
    }
}

/// The few things that ask even when everything else is approved: they can't be undone from a worktree.
enum RiskyCommand {
    static let mainBranches: Set<String> = ["main", "master", "trunk", "develop"]

    /// `folder` is the task's own folder (none for Sayzen's own commands); `workingFolder` where the command runs,
    /// when the agent says (otherwise the task's folder); `onTaskBranch` when that folder is a task's worktree, on
    /// the task's own branch.
    static func reason(_ command: String, insideFolder folder: String? = nil, workingFolder: String? = nil, onTaskBranch: Bool = false, depth: Int = 0, fed: Bool = false, moved: Bool = false) -> String? {
        // A backslash at the end of a line continues the command on the next; other newlines separate commands.
        let joined = command.replacingOccurrences(of: "\\\r\n", with: " ").replacingOccurrences(of: "\\\n", with: " ")
        let text = " " + joined + " "
        let lower = text.lowercased()
        // Cut into commands where the shell would: not inside quotes or after a backslash, so find's \( … \) group and
        // its -delete stay one command. Braces stay in their words: find's {} and the paths after it belong together.
        // Each command's words as the shell reads them: "Shared Assets/cache" is one path.
        let segments = commands(text).map { words($0).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "`")) } }
        // Paths compared as the file system has them: symbolic links followed (through the nearest folder that
        // exists, so build/* resolves build), the rest as written.
        let real = { (path: String) in resolved(path) }
        let folder = folder.map(real)
        let inside = { (path: String) in folder.map { (path + "/").hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") } ?? false }
        let base = workingFolder.map(real) ?? folder
        // Moved elsewhere here, or by the command around this one (cd … && sh -c '…').
        let moves = moved || lower.range(of: #"(^|[\s;&|(])(cd|pushd)\s"#, options: .regularExpression) != nil
        // "Push this branch" is the task's own branch only run in its worktree: not after moving, switching branch,
        // or pointing git at another checkout.
        // Anywhere in the command, quoted ones included (sh -c 'git switch main' && git push).
        let switchesBranch = segments.contains { words in words.contains { ["checkout", "switch"].contains($0.lowercased()) } && words.contains { isGit($0) } }
            || lower.contains("git") && lower.range(of: #"\b(checkout|switch)\b"#, options: .regularExpression) != nil
            // Renaming the branch (git branch -m main) changes what "this branch" is too.
            || lower.range(of: #"\bbranch\s+(-[a-z]*m[a-z]*|--move)\b"#, options: .regularExpression) != nil
        let inTaskFolder = onTaskBranch && !moves && !switchesBranch && base.map(inside) == true
        // A quoted word that is itself a command (sh -c '…', AppleScript's do shell script "…") is checked as one.
        // Inside xargs or parallel, its paths come from them (xargs -I % sh -c 'rm "%"').
        if depth < 2 {
            for words in segments {
                let fedHere = fed || words.contains { ["xargs", "parallel"].contains(($0 as NSString).lastPathComponent.lowercased()) }
                for word in words where word.contains(where: { $0.isWhitespace }) {
                    if let nested = reason(word, insideFolder: folder, workingFolder: workingFolder, onTaskBranch: onTaskBranch && !switchesBranch,
                                           depth: depth + 1, fed: fedHere, moved: moves) { return nested }
                }
            }
        }
        for words in segments {
            guard let git = words.firstIndex(where: { isGit($0) }), let push = words[(git + 1)...].firstIndex(where: { $0.lowercased() == "push" }) else { continue }
            // Branches handed in by xargs or parallel aren't written here: they could be main.
            if fed || words[..<git].contains(where: { ["xargs", "parallel"].contains(($0 as NSString).lastPathComponent.lowercased()) }) { return "push to the main branch" }
            let elsewhere = words[(git + 1)..<push].contains { option in option == "-C" || ["--git-dir", "--work-tree"].contains { option == $0 || option.hasPrefix($0 + "=") } }
            if let reason = pushReason(Array(words[(push + 1)...]), branchKnown: inTaskFolder && !elsewhere) { return reason }
        }
        // Every delete (rm, or find with -delete), each checked: inside the task's own folder it is the task's business.
        var deletes: [[String]] = []
        let isDelete = { (word: String) in ["rm", "rmdir", "unlink", "srm", "shred"].contains((word as NSString).lastPathComponent.lowercased()) }
        for words in segments {
            // git clean (forced) and git reset --hard delete what isn't committed: the repository it runs in, or the
            // paths named. Pointed elsewhere with -C, --git-dir or --work-tree, that can't be told.
            if let git = words.firstIndex(where: { isGit($0) }), let verb = gitSubcommand(words, after: git), ["clean", "reset"].contains(words[verb].lowercased()) {
                let rest = words[(verb + 1)...]
                let elsewhere = words[(git + 1)..<verb].contains { option in option == "-C" || ["--git-dir", "--work-tree"].contains { option == $0 || option.hasPrefix($0 + "=") } }
                let destroys = words[verb].lowercased() == "clean"
                    ? !rest.contains { $0 == "-n" || $0 == "--dry-run" } : rest.contains("--hard")
                if destroys {
                    // clean works from the folder it runs in; reset --hard resets the whole repository that folder is in.
                    let paths = rest.filter { !$0.hasPrefix("-") && $0 != "--" && words[verb].lowercased() == "clean" }
                    // A repository this can't place (one kept in the home folder, say) asks.
                    let whole = words[verb].lowercased() == "reset" ? (base.flatMap { GitWorkspace.repositoryRoot(near: $0) }.map { [$0] } ?? []) : nil
                    deletes.append(elsewhere ? [] : whole ?? (paths.isEmpty ? ["."] : Array(paths)))
                }
                continue
            }
            let find = words.firstIndex(where: { ($0 as NSString).lastPathComponent.lowercased() == "find" })
            // find … -delete, or find … -exec rm {} +: what goes is whatever lies under find's folders.
            let exec = find.flatMap { find in words[(find + 1)...].indices.first { ["-exec", "-execdir", "-ok", "-okdir"].contains(words[$0].lowercased()) && words[($0 + 1)...].contains(where: isDelete) } }
            if let find, exec != nil || words[(find + 1)...].contains(where: { $0.lowercased() == "-delete" }) {
                var targets = findFolders(Array(words[(find + 1)...]))
                // Paths written into the rm itself go too, besides what find hands it.
                if let exec, let rm = words[(exec + 1)...].firstIndex(where: isDelete), !targets.isEmpty {
                    targets += words[(rm + 1)...].filter { !$0.hasPrefix("-") && !$0.isEmpty && !["{}", "+", ";"].contains($0) }
                }
                deletes.append(targets)
            } else if let at = words.firstIndex(where: isDelete) {
                var targets: [String] = [], options = true
                for word in words[(at + 1)...] {
                    if options, word == "--" { options = false } else if options, word.hasPrefix("-") { continue } else { targets.append(word) }
                }
                // Fed by xargs (or parallel), or a placeholder or an empty word: the paths come from elsewhere.
                let fromXargs = fed || words[..<at].contains { ["xargs", "parallel"].contains(($0 as NSString).lastPathComponent.lowercased()) }
                deletes.append(fromXargs || targets.contains { $0.isEmpty || $0 == "{}" } ? [] : targets)
            }
        }
        if !deletes.isEmpty {
            guard let base else { return "delete files" }
            // Run from somewhere else, or after moving elsewhere, relative paths aren't the task's.
            if !inside(base) || moves { return "delete outside the task's folder" }
            // Substitutions and variables can name anything: they aren't classified as safe.
            if lower.contains("$") || lower.contains("`") { return "delete outside the task's folder" }
            for targets in deletes {
                // Nothing named (xargs rm -rf) reads its paths from elsewhere.
                let outside = targets.isEmpty || targets.contains { target in
                    let path = (target as NSString).expandingTildeInPath
                    // {a,/b} becomes several paths in the shell, which this can't follow: it asks.
                    // ** (zsh's recursive wildcard) is beyond glob(3), so what it reaches can't be checked.
                    if target.contains("..") || target.contains("{") || target.contains("**") { return true }
                    // A wildcard is expanded as the shell would, and each match checked (a match can be a link
                    // that leads outside); too many to check asks.
                    guard let matches = expanded(path.hasPrefix("/") ? path : base + "/" + path) else { return true }
                    return matches.contains { !inside(real($0)) }
                }
                if outside { return "delete outside the task's folder" }
            }
        }
        return nil
    }

    private static func isGit(_ word: String) -> Bool { (word as NSString).lastPathComponent.lowercased() == "git" }

    /// A command's words as the shell splits them: at spaces outside quotes, with quotes removed and a backslash
    /// keeping the next character. A quoted empty word is kept (it is an argument).
    static func words(_ command: String) -> [String] {
        var result: [String] = [], current = "", started = false, single = false, double = false, escaped = false
        for character in command {
            if escaped { current.append(character); escaped = false; started = true; continue }
            if character == "\\" && !single { escaped = true; started = true; continue }
            if character == "'" && !double { single.toggle(); started = true; continue }
            if character == "\"" && !single { double.toggle(); started = true; continue }
            if character.isWhitespace && !single && !double {
                if started { result.append(current) }
                current = ""; started = false; continue
            }
            current.append(character); started = true
        }
        if started { result.append(current) }
        return result
    }

    /// The text cut at ; & | newlines and parentheses that separate commands: not quoted, not escaped.
    static func commands(_ text: String) -> [String] {
        var parts: [String] = [], current = "", single = false, double = false, escaped = false
        for character in text {
            if escaped { current.append(character); escaped = false; continue }
            if character == "\\" && !single { current.append(character); escaped = true; continue }
            if character == "'" && !double { single.toggle() } else if character == "\"" && !single { double.toggle() }
            if !single && !double && ";&|\n()".contains(character) {
                if !current.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(current) }
                current = ""
            } else { current.append(character) }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(current) }
        return parts
    }

    /// Where git's subcommand is, past its own options (and the values -C, -c, --git-dir and --work-tree take).
    private static func gitSubcommand(_ words: [String], after git: Int) -> Int? {
        var index = git + 1
        while index < words.count {
            let word = words[index]
            if ["-C", "-c", "--git-dir", "--work-tree", "--namespace"].contains(word) { index += 2; continue }
            if word.hasPrefix("-") { index += 1; continue }
            return index
        }
        return nil
    }

    /// Folders and files inside a task where what is written changes what runs later without an approval: Git's
    /// hooks and configuration (`.git`), and the coding agents' own project settings, which the next agent process
    /// loads: Claude Code's `.claude/` (`settings.json` and `settings.local.json` with their allow rules and hooks,
    /// its commands and agents), its `.mcp.json` servers, and Codex's `.codex/` (`config.toml`). Compared without
    /// case, as the Mac's file system usually does.
    static let runsLater: Set<String> = [".git", ".claude", ".codex", ".mcp.json"]

    /// Whether a path goes through one of the `runsLater` folders or files.
    static func reachesWhatRunsLater(_ path: String) -> Bool {
        path.split(separator: "/").contains { runsLater.contains($0.lowercased()) }
    }

    /// Whether any of these files (deleted by a patch) lies outside the task's folder or in one of the `runsLater`
    /// folders (taking a deny rule away widens what runs); with no folder, any does.
    static func deletesOutside(_ paths: [String], folder: String?) -> Bool {
        guard !paths.isEmpty else { return false }
        guard let folder else { return true }
        let root = resolved(folder)
        return paths.contains { path in
            let named = path.hasPrefix("/") ? path : root + "/" + path
            let target = resolved(named)
            return path.contains("..") || !(target + "/").hasPrefix(root.hasSuffix("/") ? root : root + "/")
                || reachesWhatRunsLater(named) || reachesWhatRunsLater(target)
        }
    }

    /// Whether a file edit reaches past its task: any of these files outside the task's folder, or inside a `.git`
    /// folder or an agent's own settings (`runsLater`), where hooks, configuration and allow rules run later as the
    /// person (Sayzen's own push and the task's next agent process among them). The path is checked as named and
    /// where it lands, since the agent reads its settings through the name. With no file named or no folder, it does.
    static func changesOutside(_ paths: [String], folder: String?) -> Bool {
        guard !paths.isEmpty, let folder else { return true }
        let root = resolved(folder)
        return paths.contains { path in
            let written = path.hasPrefix("~") ? (path as NSString).expandingTildeInPath : path
            let named = written.hasPrefix("/") ? written : root + "/" + written
            // Where the write lands: through a link, the link's target, even one that doesn't exist yet.
            guard let target = writeTarget(named) else { return true }
            return written.contains("..") || !(target + "/").hasPrefix(root.hasSuffix("/") ? root : root + "/")
                || reachesWhatRunsLater(named) || reachesWhatRunsLater(target)
        }
    }

    /// The files of an edit that a link inside the task's folder sends somewhere else, each with where it really
    /// writes: the island shows that beside the path the agent named.
    static func linkedTargets(_ paths: [String], folder: String?) -> [[String: String]] {
        guard let folder else { return [] }
        let root = resolved(folder)
        let prefixes = Set([(folder as NSString).standardizingPath, root]).map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        return paths.compactMap { path in
            let written = path.hasPrefix("~") ? (path as NSString).expandingTildeInPath : path
            let absolute = ((written.hasPrefix("/") ? written : root + "/" + written) as NSString).standardizingPath
            guard let prefix = prefixes.first(where: { absolute.hasPrefix($0) }), let target = writeTarget(absolute) else { return nil }
            return target == root + "/" + absolute.dropFirst(prefix.count) ? nil : ["path": path, "target": target]
        }
    }

    /// Where writing to `path` lands: every symbolic link on the way followed, the last one too, even when what it
    /// points to doesn't exist yet (writing through it creates that). `..` goes up from where the links led, as the
    /// file system does. Nil past 32 links, or for a link that can't be read.
    static func writeTarget(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var pending = Array((path as NSString).pathComponents.dropFirst().reversed()), current = "/", links = 0
        while let name = pending.popLast() {
            if name == "." || name == "/" { continue }
            if name == ".." { current = (current as NSString).deletingLastPathComponent; continue }
            let next = (current as NSString).appendingPathComponent(name)
            var info = stat()
            guard lstat(next, &info) == 0, info.st_mode & S_IFMT == S_IFLNK else { current = next; continue }
            links += 1
            guard links <= 32, let link = try? FileManager.default.destinationOfSymbolicLink(atPath: next) else { return nil }
            if link.hasPrefix("/") { current = "/" }
            pending += (link as NSString).pathComponents.reversed()
        }
        // Spelled as the file system has it, like the task's folder.
        return resolved(current)
    }

    /// The paths a shell wildcard matches (the path itself when it has none, or when nothing matches, as the shell
    /// passes it on); nil past 10,000 matches.
    static func expanded(_ path: String) -> [String]? {
        guard path.contains(where: { "*?[".contains($0) }) else { return [path] }
        var found = glob_t()
        defer { globfree(&found) }
        guard Darwin.glob(path, 0, nil, &found) == 0 else { return [path] }
        guard found.gl_pathc <= 10_000 else { return nil }
        return (0..<Int(found.gl_pathc)).compactMap { found.gl_pathv[$0].map { String(cString: $0) } }
    }

    /// A path with its symbolic links followed: the nearest folder of it that exists is resolved, and what doesn't
    /// exist yet (a file to be deleted, a wildcard) is appended as written.
    static func resolved(_ path: String) -> String {
        var existing = (path as NSString).standardizingPath, rest: [String] = []
        while ProjectNameScanner.realPath(existing) == nil, existing != "/", !existing.isEmpty {
            rest.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        let base = ProjectNameScanner.realPath(existing) ?? existing
        return rest.isEmpty ? base : (base as NSString).appendingPathComponent(rest.joined(separator: "/"))
    }

    /// The folders a find searches: after its options (-H, -L, -P, -E, -X, -d, -s, -x, -f path), before its first
    /// expression; none means the current folder. Empty when they can't be told (an option this doesn't know).
    private static func findFolders(_ words: [String]) -> [String] {
        var folders: [String] = [], index = 0
        while index < words.count, words[index].hasPrefix("-"), !["-delete", "-exec", "-execdir", "-ok", "-okdir"].contains(words[index].lowercased()) {
            let option = words[index]
            if option == "-f", index + 1 < words.count { folders.append(words[index + 1]); index += 2; continue }
            // -L follows links found below the folders, to anywhere: what it reaches can't be told.
            guard option.dropFirst().allSatisfy({ "HPEXdsx".contains($0) }) else { return [] }
            index += 1
        }
        if index < words.count { folders += words[index...].prefix { !$0.hasPrefix("-") && $0 != "!" && $0 != "(" && !$0.isEmpty } }
        if words.contains(where: { $0.lowercased() == "-follow" }) { return [] }
        return folders.isEmpty ? ["."] : folders
    }

    /// What a `git push` with these arguments would do that can't be undone: overwrite history, or reach a main branch.
    /// `branchKnown`: pushing "this branch" is the task's own branch (in a task's worktree, with no branch switch).
    private static func pushReason(_ arguments: [String], branchKnown: Bool) -> String? {
        var positional: [String] = [], skipNext = false, all = false, repositoryGiven = false
        for word in arguments {
            if skipNext { skipNext = false; continue }
            let lower = word.lowercased()
            if lower == "--" { continue }
            if lower.hasPrefix("--") {
                if ["--force", "--mirror", "--delete", "--prune"].contains(lower) || lower.hasPrefix("--force-with-lease") || lower.hasPrefix("--force-if-includes") { return "force-push" }
                if lower == "--all" || lower == "--branches" { all = true }
                if lower.hasPrefix("--repo") { repositoryGiven = true }
                if ["--push-option", "--repo", "--receive-pack", "--exec"].contains(lower) { skipNext = true }
                continue
            }
            if word.hasPrefix("-"), word.count > 1 {
                // Short flags, alone or together: -f force, -d delete; -o takes a value.
                if word.dropFirst().contains(where: { $0 == "f" || $0 == "d" }) { return "force-push" }
                if word.hasSuffix("o") { skipNext = true }
                continue
            }
            positional.append(word)
        }
        if all { return "push to the main branch" }
        // A destination the shell works out ($(git branch --show-current), $BRANCH) can be main.
        if positional.contains(where: { $0.contains("$") || $0.contains("`") }) { return "push to the main branch" }
        // The first plain argument names the remote, unless --repo did.
        let refspecs = repositoryGiven ? positional[...] : positional.dropFirst()
        if refspecs.contains(where: { $0.hasPrefix("+") || $0.hasPrefix(":") }) { return "force-push" }
        for refspec in refspecs {
            let destination = String(refspec.split(separator: ":", omittingEmptySubsequences: false).last ?? "")
            var name = destination.lowercased()
            for prefix in ["refs/heads/", "heads/"] where name.hasPrefix(prefix) { name.removeFirst(prefix.count) }
            // A pattern (refs/heads/*) can reach main as well as any name.
            if mainBranches.contains(name) || name.contains("*") { return "push to the main branch" }
            // "This branch" (HEAD, @) when the branch isn't known to be the task's own.
            if !branchKnown, refspec == destination, ["head", "@"].contains(name) { return "push to the main branch" }
        }
        // No branch named pushes the current one, which outside a task's worktree may well be main.
        if refspecs.isEmpty, !branchKnown { return "push to the main branch" }
        return nil
    }
}
