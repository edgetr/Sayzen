import Foundation
import XCTest
import CryptoKit
@testable import Sayzen

/// Task worktrees against a real repository in a temporary folder, with a bare repository as its remote.
final class GitWorkspaceTests: XCTestCase {
    private var folder: URL!
    private var repository: String { folder.appendingPathComponent("Volplane").path }
    private var remote: String { folder.appendingPathComponent("remote.git").path }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-git-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folder = URL(fileURLWithPath: ProjectNameScanner.realPath(folder.path)!)
        GitWorkspace.rootOverride = folder.appendingPathComponent("worktrees")
        try await sh("git init -q -b main Volplane && cd Volplane && git config user.email t@example.com && git config user.name Test && echo one > a.txt && git add . && git commit -qm first")
        try await sh("git init -q --bare remote.git && cd Volplane && git remote add origin \(remote) && git push -q origin main")
    }
    override func tearDown() async throws {
        GitWorkspace.rootOverride = nil
        try? FileManager.default.removeItem(at: folder)
    }
    @discardableResult private func sh(_ command: String, in directory: String? = nil) async throws -> String {
        let result = try await LocalProcess.run("/bin/sh", ["-c", command], directory: directory ?? folder.path, timeout: 60)
        XCTAssertEqual(result.status, 0, "\(command): \(result.errors)")
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testATaskWorksOnItsOwnBranchAndItsWorkIsPushed() async throws {
        let repo = await GitWorkspace.repository(containing: repository + "/")
        XCTAssertEqual(repo, repository)
        try "uncommitted".write(toFile: repository + "/scratch.txt", atomically: true, encoding: .utf8)
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "ABCDEF12-0000", title: "Fix the login page")
        XCTAssertEqual(worktree.branch, "sayzen/fix-the-login-page-abcdef")
        XCTAssertEqual(worktree.base, "main")
        XCTAssertTrue(worktree.checkoutWasDirty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path + "/scratch.txt"), "the person's uncommitted work stays in their checkout")
        try "two".write(toFile: worktree.path + "/a.txt", atomically: true, encoding: .utf8)
        let outcome = await GitWorkspace.finish(worktree, title: "Fix the login page", summary: "Fixed it.", rule: .push)
        XCTAssertEqual(outcome.state, .pushed, outcome.detail)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path), "the worktree goes once its work has left it")
        let pushed = try await sh("git --git-dir=remote.git log --format=%s -1 \(worktree.branch)")
        XCTAssertEqual(pushed, "Fix the login page")
        let value1 = try await sh("git status --porcelain", in: repository)
        XCTAssertEqual(value1, "?? scratch.txt", "the checkout is as it was")
    }

    /// A project's own hooks folder (husky's `.husky`, a `.githooks`) is a folder of the task's worktree, which the
    /// agent may have written: none of Sayzen's own git runs a hook, from making the worktree to delivering, sweeping
    /// and discarding it, and the work still reaches the remote.
    func testSayzensOwnGitRunsNoHooksFromTheProject() async throws {
        let names = ["post-checkout", "post-index-change", "pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "reference-transaction", "pre-push"]
        try FileManager.default.createDirectory(atPath: repository + "/.githooks", withIntermediateDirectories: true)
        for name in names {
            let hook = repository + "/.githooks/" + name
            try "#!/bin/sh\n/usr/bin/touch '\(folder.path)/ran-\(name)'\n".write(toFile: hook, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        }
        try await sh("cd Volplane && git add .githooks && git commit -qm hooks && git push -q origin main && git config core.hooksPath .githooks")
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "ABCD0001", title: "Plant a hook")
        try "two".write(toFile: worktree.path + "/a.txt", atomically: true, encoding: .utf8)
        let outcome = await GitWorkspace.finish(worktree, title: "Plant a hook", summary: "", rule: .push)
        XCTAssertEqual(outcome.state, .pushed, outcome.detail)
        let pushed = try await sh("git --git-dir=remote.git log --format=%s -1 \(worktree.branch)")
        XCTAssertEqual(pushed, "Plant a hook")
        let left = try await GitWorkspace.create(repository: repository, taskID: "ABCD0002", title: "Left behind")
        try "three".write(toFile: left.path + "/a.txt", atomically: true, encoding: .utf8)
        await GitWorkspace.sweep(keeping: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: left.path))
        let discarded = await GitWorkspace.discard(worktree, pullRequest: nil)
        XCTAssertTrue(discarded, "its branch went from origin too")
        for name in names { XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path + "/ran-" + name), name) }
        // gh runs git itself: it gets the same settings through git's environment.
        let seen = try await LocalProcess.run("/usr/bin/git", ["-C", repository, "config", "--get", "core.hooksPath"], extraEnvironment: GitWorkspace.ownSettingsEnvironment)
        XCTAssertEqual(seen.output.trimmingCharacters(in: .whitespacesAndNewlines), "/dev/null")
        // The project's own git still runs them: the hooks are real.
        try await sh("cd Volplane && git commit -q --allow-empty -m mine")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path + "/ran-post-commit"))
    }

    /// No hooks means no Git LFS pre-push either: the large files a task changed are sent by delivery itself.
    func testGitLFSFilesStillReachTheRemote() async throws {
        guard (try? await LocalProcess.run("/usr/bin/git", ["lfs", "version"]))?.status == 0 else { throw XCTSkip("Git LFS isn't installed") }
        try await sh("cd Volplane && git lfs install --local >/dev/null && git lfs track '*.bin' >/dev/null && git add .gitattributes && git commit -qm lfs && git push -q origin main")
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "BCDE0001", title: "Add a model")
        let model = Data((0..<4096).map { UInt8($0 % 251) })
        try model.write(to: URL(fileURLWithPath: worktree.path + "/model.bin"))
        let outcome = await GitWorkspace.finish(worktree, title: "Add a model", summary: "", rule: .push)
        XCTAssertEqual(outcome.state, .pushed, outcome.detail)
        let oid = SHA256.hash(data: model).map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(remote)/lfs/objects/\(oid.prefix(2))/\(oid.dropFirst(2).prefix(2))/\(oid)"), "the file itself is on the remote")
    }

    /// tasks.json names each task's worktree: whatever it says, only a folder of Sayzen's own is committed to or
    /// removed, and only a branch Sayzen named is deleted.
    func testOnlySayzensOwnWorktreesAreEverCommittedToOrRemoved() async throws {
        let root = folder.appendingPathComponent("worktrees").path
        XCTAssertTrue(GitWorkspace.owns(root + "/Volplane/abcd0001"))
        for path in [root, root + "/Volplane", root + "/Volplane/abcd0001/sub", root + "/Volplane/../../Victim", repository, "Volplane/abcd0001"] {
            XCTAssertFalse(GitWorkspace.owns(path), path)
        }
        let victim = folder.appendingPathComponent("Victim").path
        try FileManager.default.createDirectory(atPath: victim, withIntermediateDirectories: true)
        try "keep".write(toFile: victim + "/keep.txt", atomically: true, encoding: .utf8)
        try await sh("git branch keep-me", in: repository)
        let foreign = GitWorkspace.Worktree(repository: repository, path: victim, branch: "keep-me", base: "main", checkoutWasDirty: false)
        await GitWorkspace.discard(foreign, pullRequest: nil)
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim + "/keep.txt"))
        let owned = GitWorkspace.Worktree(repository: repository, path: root + "/Volplane/abcd0001", branch: "keep-me", base: "main", checkoutWasDirty: false)
        await GitWorkspace.remove(owned, keepBranch: false)
        let kept = try await sh("git branch --list keep-me", in: repository)
        XCTAssertEqual(kept, "keep-me", "a branch Sayzen didn't name stays")
        // The person's checkout named as a worktree: nothing is committed there, and it stays.
        try "dirty".write(toFile: repository + "/a.txt", atomically: true, encoding: .utf8)
        let checkout = GitWorkspace.Worktree(repository: repository, path: repository, branch: "main", base: "main", checkoutWasDirty: false)
        let outcome = await GitWorkspace.finish(checkout, title: "Not mine", summary: "", rule: .local)
        XCTAssertEqual(outcome.state, .failed, outcome.detail)
        // A link put among the worktrees leads to the checkout: the sweep neither commits there nor removes it.
        try FileManager.default.createDirectory(atPath: root + "/Volplane", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root + "/Volplane/abcd0002", withDestinationPath: repository)
        await GitWorkspace.sweep(keeping: [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: repository + "/.git"))
        let status = try await sh("git status --porcelain", in: repository)
        XCTAssertEqual(status, "M a.txt", "the person's change is still theirs, uncommitted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim + "/keep.txt"))
    }

    func testNoChangesLeaveNothingBehind() async throws {
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "11112222", title: "Look around")
        let outcome = await GitWorkspace.finish(worktree, title: "Look around", summary: "", rule: .pullRequest)
        XCTAssertEqual(outcome.state, .noChanges)
        let branches = try await sh("git branch --list 'sayzen/*'", in: repository)
        XCTAssertEqual(branches, "")
        // Opened in its app later, it is made again where it started, so the session has its folder.
        try await GitWorkspace.restore(worktree, orFromBase: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree.path + "/a.txt"))
        await GitWorkspace.discard(worktree, pullRequest: nil)
    }

    /// Files the task made that Git ignores (a build, a local setting) are in no commit: the worktree that holds
    /// them is kept, and the outcome says so, rather than removed with them and "No changes" reported.
    func testFilesGitIgnoresKeepTheWorktree() async throws {
        try await sh("cd Volplane && echo 'out/' > .gitignore && git add .gitignore && git commit -qm ignore")
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "99990000", title: "Build it")
        try FileManager.default.createDirectory(atPath: worktree.path + "/out", withIntermediateDirectories: true)
        try "binary".write(toFile: worktree.path + "/out/app", atomically: true, encoding: .utf8)
        let outcome = await GitWorkspace.finish(worktree, title: "Build it", summary: "", rule: .local)
        XCTAssertEqual(outcome.state, .kept)
        XCTAssertTrue(outcome.keepsWorktree)
        XCTAssertTrue(outcome.detail.contains("out/"), outcome.detail)
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree.path + "/out/app"))

        // With a commit too, the work is delivered and the ignored files still stay.
        try "two".write(toFile: worktree.path + "/a.txt", atomically: true, encoding: .utf8)
        let delivered = await GitWorkspace.finish(worktree, title: "Build it", summary: "", rule: .local)
        XCTAssertEqual(delivered.state, .kept)
        XCTAssertTrue(delivered.keepsWorktree)
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree.path + "/out/app"))
        await GitWorkspace.discard(worktree, pullRequest: nil)
    }

    /// A run delivered with its worktree kept for ignored files isn't delivered again at the next launch; a
    /// follow-up's run (a new start time) is recovered as any other.
    func testADeliveredKeptWorktreeIsLeftAloneUntilAFollowUpRuns() {
        var row: [String: Any] = ["id": "t", "createdAtMs": 1000.0, "runStartedAtMs": 2000.0]
        XCTAssertFalse(AgentRuntime.deliveredAndKept(row))
        row["worktreeKeptForRun"] = 2000.0
        XCTAssertTrue(AgentRuntime.deliveredAndKept(row))
        // As read back from tasks.json.
        let stored = try! JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: row)) as! [String: Any]
        XCTAssertTrue(AgentRuntime.deliveredAndKept(stored))
        row["runStartedAtMs"] = 3000.0
        XCTAssertFalse(AgentRuntime.deliveredAndKept(row))
        row["worktreeKeptForRun"] = NSNull()
        XCTAssertFalse(AgentRuntime.deliveredAndKept(row))
    }

    func testADiscardDuringDeliveryStopsBeforeThePush() async throws {
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "66667777", title: "Discard me")
        try "two".write(toFile: worktree.path + "/a.txt", atomically: true, encoding: .utf8)
        let outcome = await GitWorkspace.finish(worktree, title: "Discard me", summary: "", rule: .main, stillWanted: { false })
        XCTAssertTrue(outcome.detail.hasPrefix("Stopped before it was delivered"), outcome.detail)
        let main = try await sh("git --git-dir=remote.git log --format=%s -1 main")
        XCTAssertEqual(main, "first", "nothing reached main")
    }

    func testPushingToMainFastForwardsTheBase() async throws {
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "33334444", title: "Update readme")
        try "readme".write(toFile: worktree.path + "/README.md", atomically: true, encoding: .utf8)
        let outcome = await GitWorkspace.finish(worktree, title: "Update readme", summary: "", rule: .main)
        XCTAssertEqual(outcome.state, .merged, outcome.detail)
        let value2 = try await sh("git --git-dir=remote.git log --format=%s -1 main")
        XCTAssertEqual(value2, "Update readme")
    }

    func testDiscardingRemovesTheWorktreeAndTheBranch() async throws {
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "55556666", title: "Rework everything")
        try "changed".write(toFile: worktree.path + "/a.txt", atomically: true, encoding: .utf8)
        // Pushed earlier (the push rule): discarding takes the branch off origin too.
        try await sh("git push -q origin HEAD:refs/heads/\(worktree.branch)", in: worktree.path)
        let clean = await GitWorkspace.discard(worktree, pullRequest: nil)
        XCTAssertTrue(clean)
        let remote = try await sh("git --git-dir=remote.git branch --list 'sayzen/*'")
        XCTAssertEqual(remote, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path))
        let value3 = try await sh("git branch --list 'sayzen/*'", in: repository)
        XCTAssertEqual(value3, "")
        let value4 = try await sh("cat a.txt", in: repository)
        XCTAssertEqual(value4, "one")
    }

    func testAFollowUpRestoresTheWorktreeOnTheSameBranch() async throws {
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "77778888", title: "Add tests")
        try "tests".write(toFile: worktree.path + "/t.txt", atomically: true, encoding: .utf8)
        _ = await GitWorkspace.finish(worktree, title: "Add tests", summary: "", rule: .local)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path))
        try await GitWorkspace.restore(worktree)
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree.path + "/t.txt"))
    }

    func testRiskyCommandsAreNamed() {
        XCTAssertEqual(RiskyCommand.reason("git push --force origin feature"), "force-push")
        XCTAssertEqual(RiskyCommand.reason("git push -f"), "force-push")
        XCTAssertEqual(RiskyCommand.reason("git push origin +feature"), "force-push")
        XCTAssertEqual(RiskyCommand.reason("git push origin main"), "push to the main branch")
        XCTAssertEqual(RiskyCommand.reason("git push origin HEAD:master"), "push to the main branch")
        XCTAssertNil(RiskyCommand.reason("git push -u origin sayzen/fix-login"))
        XCTAssertEqual(RiskyCommand.reason("rm -rf ~/Documents/old", insideFolder: "/w/task"), "delete outside the task's folder")
        XCTAssertEqual(RiskyCommand.reason("rm -r ../other", insideFolder: "/w/task"), "delete outside the task's folder")
        XCTAssertNil(RiskyCommand.reason("rm -rf build node_modules", insideFolder: "/w/task"))
        XCTAssertNil(RiskyCommand.reason("rm -rf /w/task/build", insideFolder: "/w/task"))
        XCTAssertNil(RiskyCommand.reason("rm notes.txt", insideFolder: "/w/task"))
        XCTAssertEqual(RiskyCommand.reason("rm -rf old-photos"), "delete files", "Sayzen's own commands have no task folder")
        XCTAssertNil(RiskyCommand.reason("ls -la && git status"))
    }

    func testPushesAreReadArgumentByArgument() {
        XCTAssertEqual(RiskyCommand.reason("git --no-pager push --force origin feature"), "force-push")
        XCTAssertEqual(RiskyCommand.reason("git push -uf origin feature"), "force-push")
        XCTAssertEqual(RiskyCommand.reason("git push origin --delete feature"), "force-push")
        XCTAssertEqual(RiskyCommand.reason("git -C repo push origin HEAD:refs/heads/main"), "push to the main branch")
        XCTAssertEqual(RiskyCommand.reason("git push --all origin"), "push to the main branch")
        XCTAssertEqual(RiskyCommand.reason("git push origin 'refs/heads/*:refs/heads/*'", insideFolder: "/w/task", onTaskBranch: true), "push to the main branch")
        XCTAssertEqual(RiskyCommand.reason(#"git push origin HEAD:"$(git branch --show-current)""#), "push to the main branch", "a destination the shell works out")
        XCTAssertEqual(RiskyCommand.reason(#"sh -c 'git switch main' && git push origin HEAD"#, insideFolder: "/w/task", onTaskBranch: true), "push to the main branch", "a switch inside quotes counts")
        XCTAssertEqual(RiskyCommand.reason("git branch -m main && git push -u origin HEAD", insideFolder: "/w/task", onTaskBranch: true), "push to the main branch", "so does a rename")
        XCTAssertEqual(RiskyCommand.reason("git for-each-ref --format='%(refname:short)' refs/heads | xargs -n1 git push origin", insideFolder: "/w/task", onTaskBranch: true), "push to the main branch", "branches from xargs")
        XCTAssertEqual(RiskyCommand.reason("git push"), "push to the main branch", "outside a task's branch, the current branch may be main")
        XCTAssertNil(RiskyCommand.reason("git push -u origin HEAD", insideFolder: "/w/task", onTaskBranch: true))
        XCTAssertEqual(RiskyCommand.reason("git checkout main && git push", insideFolder: "/w/task", onTaskBranch: true), "push to the main branch")
        XCTAssertEqual(RiskyCommand.reason("git -C /Users/me/project push", insideFolder: "/w/task", onTaskBranch: true), "push to the main branch", "another checkout's branch isn't the task's")
        XCTAssertEqual(RiskyCommand.reason("git push", insideFolder: "/w/task", workingFolder: "/Users/me/project", onTaskBranch: true), "push to the main branch")
    }
}

/// The review's cases: work is never thrown away when delivery can't finish, and moving bases don't fool the count.
final class GitWorkspaceSafetyTests: XCTestCase {
    private var folder: URL!
    private var repository: String { folder.appendingPathComponent("Volplane").path }
    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-git-safety-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folder = URL(fileURLWithPath: ProjectNameScanner.realPath(folder.path)!)
        GitWorkspace.rootOverride = folder.appendingPathComponent("worktrees")
        let made = try await LocalProcess.run("/bin/sh", ["-c", "git init -q -b main Volplane && cd Volplane && git config user.email t@example.com && git config user.name Test && mkdir -p services/api && echo one > services/api/a.txt && git add . && git commit -qm first"], directory: folder.path)
        XCTAssertEqual(made.status, 0, made.errors)
    }
    override func tearDown() async throws { GitWorkspace.rootOverride = nil; try? FileManager.default.removeItem(at: folder) }

    func testAMissingWorktreeKeepsItsBranch() async throws {
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "aaaa1111", title: "Work")
        try "two".write(toFile: worktree.path + "/services/api/a.txt", atomically: true, encoding: .utf8)
        _ = try await LocalProcess.run("/usr/bin/git", ["-C", worktree.path, "commit", "-qam", "agent work"])
        try FileManager.default.removeItem(atPath: worktree.path)
        let outcome = await GitWorkspace.finish(worktree, title: "Work", summary: "", rule: .local)
        XCTAssertEqual(outcome.state, .failed)
        let branch = try await LocalProcess.run("/usr/bin/git", ["-C", repository, "log", "--format=%s", "-1", worktree.branch])
        XCTAssertEqual(branch.output.trimmingCharacters(in: .whitespacesAndNewlines), "agent work", "the task's commits are still there")
    }

    func testWorkIsCountedFromWhereTheTaskStartedEvenIfTheBaseMoves() async throws {
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "bbbb2222", title: "Work")
        XCTAssertNotNil(worktree.baseCommit)
        try "two".write(toFile: worktree.path + "/services/api/a.txt", atomically: true, encoding: .utf8)
        _ = try await LocalProcess.run("/usr/bin/git", ["-C", repository, "branch", "-m", "main", "trunk"])
        let outcome = await GitWorkspace.finish(worktree, title: "Work", summary: "", rule: .local)
        XCTAssertEqual(outcome.state, .kept, outcome.detail)
    }

    func testATaskInASubfolderWorksThere() async throws {
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "cccc3333", title: "Api", project: repository + "/services/api")
        XCTAssertEqual(worktree.subpath, "services/api")
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree.workingFolder + "/a.txt"))
        XCTAssertEqual(GitWorkspace.currentBranch(at: worktree.path), worktree.branch)
        _ = try await LocalProcess.run("/usr/bin/git", ["-C", worktree.path, "switch", "-q", "-c", "elsewhere"])
        XCTAssertEqual(GitWorkspace.currentBranch(at: worktree.path), "elsewhere", "a switch made earlier is seen")
        await GitWorkspace.discard(worktree, pullRequest: nil)
    }

    func testTheGuardSeesMovesAndWorkingFolders() {
        XCTAssertEqual(RiskyCommand.reason("cd ~ && rm -rf Documents", insideFolder: "/w/task"), "delete outside the task's folder")
        XCTAssertEqual(RiskyCommand.reason("rm -rf build", insideFolder: "/w/task", workingFolder: "/Users/someone"), "delete outside the task's folder", "Codex's working folder is outside")
        XCTAssertNil(RiskyCommand.reason("rm -rf build", insideFolder: "/w/task", workingFolder: "/w/task/sub"))
        XCTAssertEqual(RiskyCommand.reason("do shell script \"rm -rf ~/Pictures\""), "delete files")
    }

    func testEveryDeleteIsCheckedNotJustTheFirst() {
        for command in ["rm -rf build; rm -rf ~/Documents", "/bin/rm -rf ~/Pictures", "sudo rm -r /etc/hosts.d", "rm --force --recursive ~/x",
                        "rm ~/notes.txt", "find . -name '*.o' | xargs rm -f", "find ~ -name cache -delete"] {
            XCTAssertEqual(RiskyCommand.reason(command, insideFolder: "/w/task"), "delete outside the task's folder", command)
        }
        XCTAssertNil(RiskyCommand.reason("rm -rf build dist; find . -name '*.pyc' -delete", insideFolder: "/w/task"))
        XCTAssertEqual(RiskyCommand.reason("find -H /Users/me/Downloads -name '*.tmp' -delete", insideFolder: "/w/task"), "delete outside the task's folder", "options before the folders")
        XCTAssertEqual(RiskyCommand.reason("find -f /Users/me -delete", insideFolder: "/w/task"), "delete outside the task's folder")
        XCTAssertNil(RiskyCommand.reason("find -H build -name '*.o' -delete", insideFolder: "/w/task"))
        XCTAssertEqual(RiskyCommand.reason("find /Users/you/Code/project -name '*.tmp' -exec rm -f '{}' +", insideFolder: "/w/task"), "delete outside the task's folder", "find -exec rm deletes under find's folders")
        XCTAssertNil(RiskyCommand.reason("find . -name '*.o' -exec rm {} \\;", insideFolder: "/w/task"))
        XCTAssertEqual(RiskyCommand.reason("ls | xargs -I{} rm -rf '{}'", insideFolder: "/w/task"), "delete outside the task's folder")
        XCTAssertEqual(RiskyCommand.reason("find ~/Downloads -name '*.tmp' -print0 | xargs -0 -I % rm -f %", insideFolder: "/w/task"), "delete outside the task's folder", "xargs supplies the paths")
        XCTAssertEqual(RiskyCommand.reason(#"find ~/Downloads -name '*.tmp' -print0 | xargs -0 -I % sh -c 'rm -f "%"'"#, insideFolder: "/w/task"), "delete outside the task's folder", "also through sh -c")
        XCTAssertEqual(RiskyCommand.reason("find . -name '*.tmp' -exec rm -f /Users/me/Downloads/old.tmp '{}' +", insideFolder: "/w/task"), "delete outside the task's folder", "paths written into the rm count too")
        XCTAssertEqual(RiskyCommand.reason("find . -name '*.tmp' -exec rm -f {} /Users/me/Downloads/old.tmp \\;", insideFolder: "/w/task"), "delete outside the task's folder", "after the {} too")
        XCTAssertEqual(RiskyCommand.reason("{ rm -rf ~/old; }", insideFolder: "/w/task"), "delete outside the task's folder")
        XCTAssertEqual(RiskyCommand.reason("rm -rf {build,/tmp/project-cache}", insideFolder: "/w/task"), "delete outside the task's folder", "a brace expansion can name anything")
        XCTAssertEqual(RiskyCommand.reason(#"find /Users/me/Downloads \( -name '*.tmp' -o -name '*.bak' \) -delete"#, insideFolder: "/w/task"), "delete outside the task's folder", "a grouped expression stays one command")
        XCTAssertNil(RiskyCommand.reason(#"find . \( -name '*.o' -o -name '*.a' \) -delete"#, insideFolder: "/w/task"))
        XCTAssertEqual(RiskyCommand.commands("echo 'a; b' && rm x"), ["echo 'a; b' ", " rm x"])
        XCTAssertEqual(RiskyCommand.reason("find ~/Downloads \\\n  -name '*.tmp' -delete", insideFolder: "/w/task"), "delete outside the task's folder", "a continued line is one command")
        XCTAssertEqual(RiskyCommand.reason("git \\\n  push --force origin main"), "force-push")
    }

    func testAWorktreeOffItsBranchIsKept() async throws {
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "8888BBBB", title: "Wandered")
        _ = try await LocalProcess.run("/usr/bin/git", ["-C", worktree.path, "switch", "-q", "--detach"])
        try "two".write(toFile: worktree.path + "/services/api/a.txt", atomically: true, encoding: .utf8)
        let outcome = await GitWorkspace.finish(worktree, title: "Wandered", summary: "", rule: .local)
        XCTAssertEqual(outcome.state, .failed, "work off the task's branch would be lost with the worktree")
        XCTAssertEqual(try String(contentsOfFile: worktree.path + "/services/api/a.txt", encoding: .utf8), "two")
    }

    func testDeletesFollowLinksAndGitCleanCounts() throws {
        // build is a link to a folder outside the task: build/* deletes out there.
        let task = folder.appendingPathComponent("task").path, shared = folder.appendingPathComponent("shared").path
        try FileManager.default.createDirectory(atPath: task, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: shared, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: task + "/build", withDestinationPath: shared)
        XCTAssertEqual(RiskyCommand.reason("rm -rf build/*", insideFolder: task), "delete outside the task's folder")
        XCTAssertNil(RiskyCommand.reason("rm -rf dist/*", insideFolder: task))
        // A quoted path with a space is one path, followed through its link.
        try FileManager.default.createSymbolicLink(atPath: task + "/Shared Assets", withDestinationPath: shared)
        XCTAssertEqual(RiskyCommand.reason(#"rm -rf "Shared Assets/cache""#, insideFolder: task), "delete outside the task's folder")
        XCTAssertEqual(RiskyCommand.reason(#"sh -c 'rm -rf ~/old'"#, insideFolder: task), "delete outside the task's folder", "a command inside quotes is checked too")
        XCTAssertEqual(RiskyCommand.reason(#"cd /Users/me/OtherProject && sh -c 'rm -rf build'"#, insideFolder: task), "delete outside the task's folder", "the cd around it counts")
        XCTAssertEqual(RiskyCommand.words(#"rm -rf "a b" c\ d '' e"#), ["rm", "-rf", "a b", "c d", "", "e"])
        XCTAssertEqual(RiskyCommand.reason("git clean -fd"), "delete files", "in the person's own checkout")
        XCTAssertEqual(RiskyCommand.reason("git reset --hard"), "delete files")
        XCTAssertNil(RiskyCommand.reason("git clean -n"))
        XCTAssertNil(RiskyCommand.reason("git clean -fdx", insideFolder: task))
        XCTAssertEqual(RiskyCommand.reason("git -C /Users/me/project clean -fd", insideFolder: task), "delete outside the task's folder")
        // A wildcard's matches are checked: packages/* includes a link that leads outside.
        try FileManager.default.createDirectory(atPath: task + "/packages/own/dist", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: task + "/packages/shared", withDestinationPath: shared)
        try FileManager.default.createDirectory(atPath: shared + "/dist", withIntermediateDirectories: true)
        XCTAssertEqual(RiskyCommand.reason("rm -rf packages/*/dist", insideFolder: task), "delete outside the task's folder")
        XCTAssertNil(RiskyCommand.reason("rm -rf packages/own/*", insideFolder: task))
        XCTAssertEqual(RiskyCommand.reason("find -L packages -name '*.txt' -delete", insideFolder: task), "delete outside the task's folder", "-L follows links anywhere")
        // reset --hard resets the whole repository, not just the subfolder it runs in.
        let api = repository + "/services/api"
        XCTAssertEqual(RiskyCommand.reason("git reset --hard", insideFolder: api), "delete outside the task's folder")
        XCTAssertNil(RiskyCommand.reason("git reset --hard", insideFolder: repository))
        XCTAssertEqual(RiskyCommand.reason("git reset --hard", insideFolder: task), "delete outside the task's folder", "a repository it can't place asks")
        XCTAssertEqual(RiskyCommand.reason("rm -rf **/dist/*", insideFolder: task), "delete outside the task's folder", "** is beyond glob")
    }

    func testTheSweepKeepsCommitsMadeOffABranch() async throws {
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "7777CCCC", title: "Detached")
        _ = try await LocalProcess.run("/usr/bin/git", ["-C", worktree.path, "switch", "-q", "--detach"])
        try "fix".write(toFile: worktree.path + "/services/api/a.txt", atomically: true, encoding: .utf8)
        _ = try await LocalProcess.run("/usr/bin/git", ["-C", worktree.path, "commit", "-qam", "detached fix"])
        // No task owns it any more: the sweep gives its commit a branch before the worktree goes.
        await GitWorkspace.sweep(keeping: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path))
        let rescued = try await LocalProcess.run("/usr/bin/git", ["-C", repository, "log", "--format=%s", "-1", "sayzen/rescued-" + (worktree.path as NSString).lastPathComponent])
        XCTAssertEqual(rescued.output.trimmingCharacters(in: .whitespacesAndNewlines), "detached fix")
    }

    func testWorkThatCannotBeStagedKeepsItsWorktree() async throws {
        let worktree = try await GitWorkspace.create(repository: repository, taskID: "9999AAAA", title: "Half done")
        try "two".write(toFile: worktree.path + "/services/api/a.txt", atomically: true, encoding: .utf8)
        // A held index lock (another git, a crash) makes staging fail.
        let gitDirectory = (try await LocalProcess.run("/usr/bin/git", ["-C", worktree.path, "rev-parse", "--absolute-git-dir"])).output.trimmingCharacters(in: .whitespacesAndNewlines)
        FileManager.default.createFile(atPath: gitDirectory + "/index.lock", contents: nil)
        let outcome = await GitWorkspace.finish(worktree, title: "Half done", summary: "", rule: .local)
        XCTAssertEqual(outcome.state, .failed, outcome.detail)
        XCTAssertEqual(try String(contentsOfFile: worktree.path + "/services/api/a.txt", encoding: .utf8), "two", "the work stays where it was")
    }

    func testARuleForAFolderBelongsToItsRepository() throws {
        try FileManager.default.createDirectory(atPath: repository + "/services/api", withIntermediateDirectories: true)
        XCTAssertEqual(GitWorkspace.repositoryRoot(near: repository + "/services/api"), repository)
        XCTAssertNil(GitWorkspace.repositoryRoot(near: folder.path))
    }
}
