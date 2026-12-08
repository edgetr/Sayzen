import Foundation
import XCTest
@testable import Sayzen

final class AgentProjectCatalogTests: XCTestCase {
    private let policy = AgentProjectCatalog.Policy(homeDirectory: URL(fileURLWithPath: "/Users/fixture"), temporaryRoots: [], excludedRoots: [])

    func testClaudeUsesEachProjectsNewestSessionWithoutFallingBackOrFollowingLinks() throws {
        var fixture = CatalogFixture(
            directories: ["/Owned/.claude/projects", "/Owned/.claude/projects/one", "/Owned/.claude/projects/two", "/Owned/.claude/projects/link"],
            children: ["/Owned/.claude/projects": ["one", "two", "link", "not-a-directory"],
                       "/Owned/.claude/projects/one": ["old.jsonl", "new.jsonl", "ignore.JSONL"],
                       "/Owned/.claude/projects/two": ["old.jsonl", "new.jsonl"],
                       "/Owned/.claude/projects/link": ["a.jsonl"]],
            files: ["/Owned/.claude/projects/one/old.jsonl": "{\"cwd\":\"/Old\"}", "/Owned/.claude/projects/one/new.jsonl": "{\"cwd\":\"/Newest\"}",
                    "/Owned/.claude/projects/one/ignore.JSONL": "{\"cwd\":\"/Ignored\"}",
                    "/Owned/.claude/projects/two/old.jsonl": "{\"cwd\":\"/DoNotFallback\"}", "/Owned/.claude/projects/two/new.jsonl": "{\"message\":\"no cwd\"}",
                    "/Owned/.claude/projects/link/a.jsonl": "{\"cwd\":\"/Hidden\"}"],
            times: ["/Owned/.claude/projects/one/old.jsonl": 10, "/Owned/.claude/projects/one/new.jsonl": 20, "/Owned/.claude/projects/one/ignore.JSONL": 100,
                    "/Owned/.claude/projects/two/old.jsonl": 30, "/Owned/.claude/projects/two/new.jsonl": 40, "/Owned/.claude/projects/link/a.jsonl": 50])
        fixture.nonDirectoryEntries.insert("/Owned/.claude/projects/link")
        XCTAssertEqual(try AgentProjectCatalog.claudeCandidates(baseDirectory: URL(fileURLWithPath: "/Owned"), fileSystem: fixture.fileSystem), [.init(path: "/Newest", lastUsedMs: 20)])
        // Only a bounded prefix of a session file is read.
        let valid = "not a full JSON record: \"cwd\" : \"/Escaped\\u0020Project\\/sub\", broken remainder"
        XCTAssertEqual(AgentProjectCatalog.claudeWorkingDirectory(in: Data(valid.utf8)), "/Escaped Project/sub")
        XCTAssertNil(AgentProjectCatalog.claudeWorkingDirectory(in: Data((String(repeating: "x", count: AgentProjectCatalog.claudePrefixBytes) + valid).utf8)))
    }

    func testCodexRowsKeepValidCandidatesAndTheirTimes() throws {
        let response = try JSONSerialization.jsonObject(with: Data("""
        {"data":[{"environments":[{"cwd":"/Fixture"},null],"createdAt":1},42,null,{"cwd":"/Direct","environments":[null],"updatedAt":2},{"cwd":"/Bad","updatedAt":true}]}
        """.utf8))
        XCTAssertEqual(AgentProjectCatalog.codexCandidates(response), [.init(path: "/Fixture", lastUsedMs: 1000), .init(path: "/Direct", lastUsedMs: 2000), .init(path: "/Bad", lastUsedMs: 0)])
    }

    func testExcludedRootsAreComponentAwareAndHonorCanonicalAliases() {
        let fixture = CatalogFixture(directories: ["/Workspace/Allowed", "/tmp/A", "/tmpSibling/A", "/System/A", "/Users/fixture", "/Users", "/Users/fixture/Project", "/Workspaces/Own"], aliases: ["/Workspace/TempAlias": "/tmp/A"])
        let native = AgentProjectCatalog.Policy(homeDirectory: URL(fileURLWithPath: "/Users/fixture"), temporaryRoots: [URL(fileURLWithPath: "/tmp")], additionalExcludedRoots: [URL(fileURLWithPath: "/Workspaces/Own")])
        for path in ["/", "/tmp/A", "/Workspace/TempAlias", "/System/A", "/Users/fixture", "/Users", "/Workspaces/Own", "relative", "/NoDirectory"] { XCTAssertFalse(native.allows(path, fileSystem: fixture.fileSystem), path) }
        for path in ["/Workspace/Allowed", "/tmpSibling/A", "/Users/fixture/Project"] { XCTAssertTrue(native.allows(path, fileSystem: fixture.fileSystem), path) }
    }

    func testWorktreesCountAsTheirRepositoryWithoutReplacingItsRecency() throws {
        let fixture = CatalogFixture(directories: ["/Repo", "/Repo/.git", "/Repo/sub", "/Repo/.git/worktrees/w", "/Checkouts/w", "/Checkouts/w/sub", "/Checkouts/r", "/Checkouts/r/sub", "/Broken", "/Broken/sub"],
                                     files: ["/Checkouts/w/.git": "gitdir: /Repo/.git/worktrees/missing-entry\n", "/Checkouts/r/.git": "gitdir: ../../Repo/.git/worktrees/w\n",
                                             "/Broken/.git": "gitdir: /Elsewhere/not-worktree\n"])
        let input: [AgentProjectCatalog.Candidate] = [.init(path: "/Repo", lastUsedMs: 1), .init(path: "/Repo/sub", lastUsedMs: 2), .init(path: "/Checkouts/w/sub", lastUsedMs: 90), .init(path: "/Checkouts/r/sub", lastUsedMs: 100), .init(path: "/Broken/sub", lastUsedMs: 3)]
        let result = try AgentProjectCatalog.entries(candidates: input, policy: policy, fileSystem: fixture.fileSystem)
        XCTAssertEqual(result.map(\.path), ["/Broken/sub", "/Repo/sub", "/Repo"], "a malformed .git file is an ordinary folder")
        XCTAssertEqual(try AgentProjectCatalog.entries(candidates: Array(input[2...3]), policy: policy, fileSystem: fixture.fileSystem), [.init(path: "/Repo", name: "Repo", lastUsedMs: 100)])
    }

    func testNewestFirstCappedAtThirtyAndMissingDirectoriesOmitted() throws {
        let paths = (0..<40).map { "/Work/P\($0)" }
        let input = paths.enumerated().map { AgentProjectCatalog.Candidate(path: $0.element, lastUsedMs: Int64($0.offset)) } + [.init(path: "/Missing", lastUsedMs: 999)]
        let result = try AgentProjectCatalog.entries(candidates: input, policy: policy, fileSystem: CatalogFixture(directories: Set(paths)).fileSystem)
        XCTAssertEqual(result.map(\.path), (10..<40).reversed().map { "/Work/P\($0)" })
    }
}

private struct CatalogFixture: Sendable {
    var directories: Set<String> = []
    var children: [String: [String]] = [:]
    var files: [String: String] = [:]
    var times: [String: Int64] = [:]
    var aliases: [String: String] = [:]
    var nonDirectoryEntries: Set<String> = []
    var fileSystem: AgentProjectCatalog.FileSystem {
        let fixture = self
        return .init(children: { url in (fixture.children[url.path] ?? []).map { url.appendingPathComponent($0) } },
                     isDirectory: { fixture.directories.contains($0.path) },
                     isRegularFile: { fixture.files[$0.path] != nil },
                     modificationMilliseconds: { fixture.times[$0.path] },
                     readPrefix: { url, cap in
                         guard let value = fixture.files[url.path] else { throw CocoaError(.fileNoSuchFile) }
                         return Data(value.utf8.prefix(cap))
                     },
                     canonicalDirectory: { url in
                         let path = url.standardizedFileURL.path, resolved = fixture.aliases[path] ?? path
                         return fixture.directories.contains(resolved) ? URL(fileURLWithPath: resolved) : nil
                     },
                     isDirectoryEntry: { fixture.directories.contains($0.path) && !fixture.nonDirectoryEntries.contains($0.path) })
    }
}
