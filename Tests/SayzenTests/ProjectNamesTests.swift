import Foundation
import XCTest
@testable import Sayzen

/// Project names for the Dictionary, found in the home folder and the agents' own records.
final class ProjectNamesTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home", isDirectory: true) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-projects-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func file(_ path: String, _ text: String = "") throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    @discardableResult
    private func folder(_ path: String, in base: URL? = nil) throws -> URL {
        let url = (base ?? home).appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }
    private func scan(known: [String] = [], limits: ProjectNameScanner.Limits = .init()) -> [String] {
        ProjectNameScanner(home: home, knownProjects: known.map { .init(path: home.appendingPathComponent($0).path, lastUsedMs: 0) }, limits: limits).scan().map(\.name)
    }

    func testProductNamesComeBeforeFolderNamesAndManifestsAreReadAsWritten() throws {
        // Volplane lives in ~/Glide: its package.json names the product under build.productName; the author is not a project.
        try file("Glide/package.json", #"{"name": "volplane", "author": {"name": "Ada Yılmaz"}, "build": {"productName": "Volplane"}}"#)
        try folder("Glide/.git")
        try file("Sayzen/Package.swift", "let package = Package(\n    name: \"Sayzen\",\n    platforms: [.macOS(.v14)])\n")
        try folder("FitLink/FitLink.xcodeproj")
        try file("Lumen/README.md", "<p align=center><img src=logo.png></p>\n\n# Lumen\n\nA reader.\n")
        try folder("Lumen/.git")
        try file("Developer/rust_tool/Cargo.toml", "[workspace]\nname = \"ignored\"\n[package]\nname = \"weather_station\"\n")
        try file("Developer/scoped/package.json", #"{"name": "@edgetr/tiny-queue"}"#)
        // Technical, version and generated names are no project.
        try file("Developer/web/package.json", #"{"name": "app"}"#)
        try file("Developer/2026-06-11/package.json", "{}")
        try file("Developer/t3-02d201d1/package.json", "{}")
        XCTAssertEqual(Set(scan()), ["Volplane", "Glide", "Sayzen", "FitLink", "Lumen", "weather station", "rust tool", "tiny queue", "scoped"])
        XCTAssertEqual(ProjectNameScanner.spokenName("@scope/My_Pkg"), "My Pkg")
        for name in ["web-app", "v1.2.3", "my-app", "   "] { XCTAssertNil(ProjectNameScanner.spokenName(name), name) }
        XCTAssertNil(ProjectNameScanner.headingName("# a lowercase sentence"))
    }

    func testSkipsHiddenDependencyAndLibraryFoldersAndLooksTwoLevelsIntoRoots() throws {
        try folder("Developer/edgetr/Orbit/.git")
        try folder("Developer/edgetr/deeper/Hidden/.git")
        try folder("Developer/.cache/Secret/.git")
        try file("Developer/node_modules/leftpad/package.json", #"{"name": "leftpad"}"#)
        try folder("Library/Thing/.git")
        try folder(".config/Dotty/.git")
        try folder("GitHub/Carvis/.git")
        try folder("Documents/Stray/.git")
        XCTAssertEqual(Set(scan()), ["Orbit", "Carvis"])
    }

    func testGuardedFoldersAreNeverOpenedAndKnownProjectsInThemAreNamedFromTheirPath() throws {
        // Opening Desktop, Documents or Downloads makes macOS ask for access, and the call waits for the answer.
        try file("Desktop/Velox/package.json", #"{"productName": "Velocity"}"#)
        try folder("Desktop/Pika/.git")
        try folder("Documents/Sage/.git")
        try folder("Downloads/dataset/.git")
        try folder("Sayzen/.git")
        let opened = Opened()
        var scanner = ProjectNameScanner(home: home, knownProjects: ["Desktop/Velox", "Documents/Sage"].map { .init(path: home.appendingPathComponent($0).path, lastUsedMs: 0) })
        scanner.listDirectory = { path in opened.add(path); return try? FileManager.default.contentsOfDirectory(atPath: path) }
        XCTAssertEqual(Set(scanner.scan().map(\.name)), ["Velox", "Sage", "Sayzen"])
        let guarded = ["Desktop", "Documents", "Downloads"].map { home.appendingPathComponent($0).path }
        XCTAssertFalse(opened.paths.contains { path in guarded.contains { path == $0 || path.hasPrefix($0 + "/") } }, "\(opened.paths)")
        XCTAssertTrue(ProjectNameScanner.isGuarded("/Users/a/Library/Mobile Documents/x", homes: ["/Users/a"]))
        XCTAssertFalse(ProjectNameScanner.isGuarded("/Users/a/Developer/Desktop", homes: ["/Users/a"]))
    }

    func testASlowFolderKeepsWhatWasAlreadyFound() throws {
        // A folder that takes longer than the whole scan's time used to leave the Dictionary with no project names.
        try folder("Sayzen/.git")
        try folder("Developer/Slow/.git")
        var limits = ProjectNameScanner.Limits(); limits.seconds = 0.2
        var scanner = ProjectNameScanner(home: home, knownProjects: [.init(path: home.appendingPathComponent("Sayzen").path, lastUsedMs: 2),
                                                                     .init(path: home.appendingPathComponent("Desktop/Velox").path, lastUsedMs: 1),
                                                                     .init(path: "", lastUsedMs: 0, name: "FitLink")], limits: limits)
        scanner.listDirectory = { path in
            if path.hasSuffix("/Developer") { Thread.sleep(forTimeInterval: 0.4) }
            return try? FileManager.default.contentsOfDirectory(atPath: path)
        }
        XCTAssertEqual(scanner.scan().map(\.name), ["Sayzen", "Velox", "FitLink"])
    }

    func testAgentRecordsOfClaudeCodeCodexAndT3CodeAllGiveProjects() throws {
        func session(_ cwd: String) -> String { #"{"type":"session_meta","payload":{"id":"x","cwd":"\#(cwd)"}}"# + "\n" }
        let path = { (relative: String) in self.home.appendingPathComponent(relative).path }
        for name in ["Sayzen", "Glide", "Kite", "Orbit"] { try folder("\(name)/.git") }
        try file("Glide/package.json", #"{"build": {"productName": "Volplane"}}"#)
        // Claude Code: a repository, a worktree of another, and a projectless chat.
        try file(".claude/projects/-a/1.jsonl", #"{"type":"user","cwd":"\#(path("Sayzen"))"}"# + "\n")
        try file(".claude/projects/-b/1.jsonl", #"{"type":"user","cwd":"\#(path("Kite/.claude/worktrees/brave-ritchie"))"}"# + "\n")
        try file(".claude/projects/-c/1.jsonl", #"{"type":"user","cwd":"\#(path("Documents/Claude/2026-07-09/can"))"}"# + "\n")
        // Codex: a trusted project on the Desktop, a session, and a dated projectless chat.
        try file(".codex/config.toml", "[projects.\"\(path("Desktop/Velox"))\"]\ntrust_level = \"trusted\"\n")
        try file(".codex/sessions/2026/10/24/rollout-2.jsonl", session(path("Glide")))
        try file(".codex/sessions/2026/10/23/rollout-1.jsonl", session(path("Documents/Codex/2026-07-30/don")))
        // T3 Code: a live worktree of Orbit.
        try file(".t3/worktrees/Orbit/t3-1a2b3c4d/.git", "gitdir: \(path("Orbit/.git/worktrees/t3-1a2b3c4d"))\n")
        try folder("Orbit/.git/worktrees/t3-1a2b3c4d")
        let known = ProjectNameScanner.agentProjects(home: home, codexHome: home.appendingPathComponent(".codex"), temporaryRoots: [])
        XCTAssertEqual(Set(ProjectNameScanner(home: home, knownProjects: known).scan().map(\.name)), ["Sayzen", "Volplane", "Glide", "Kite", "Velox", "Orbit"])
    }

    func testSymlinkLoopsAndLinksOutOfHomeAreNotFollowed() throws {
        let developer = try folder("Developer")
        try FileManager.default.createSymbolicLink(at: developer.appendingPathComponent("loop"), withDestinationURL: developer)
        try FileManager.default.createSymbolicLink(at: developer.appendingPathComponent("self"), withDestinationURL: home)
        let outside = try folder("outside/Secret", in: root)
        try folder(".git", in: outside)
        try FileManager.default.createSymbolicLink(at: developer.appendingPathComponent("Secret"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("Projects"), withDestinationURL: root.appendingPathComponent("outside"))
        try folder("Developer/Kite/.git")
        XCTAssertEqual(scan(known: ["Developer/Secret"]), ["Kite"])
    }

    func testKnownProjectsOpenTheirParentFolderAndTheCapStopsTheScan() throws {
        try folder("Work/Nexus/.git"); try folder("Work/Pika/.git"); try folder("Work/Screenshots")
        XCTAssertEqual(scan(), [])
        XCTAssertEqual(Set(scan(known: ["Work/Nexus"])), ["Nexus", "Pika"])
        for index in 0..<30 { try folder("Developer/Project\(Character(UnicodeScalar(65 + index)!))/.git") }
        var limits = ProjectNameScanner.Limits(); limits.projects = 10
        XCTAssertEqual(scan(limits: limits).count, 10)
    }
}

private final class Opened: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ path: String) { lock.lock(); list.append(path); lock.unlock() }
    var paths: [String] { lock.lock(); defer { lock.unlock() }; return list }
}

final class ProjectDictionaryTests: XCTestCase {
    @MainActor private func fixture(found: [String]) -> (AppModel, AppBackend, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-project-terms-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        let backend = AppBackend(model: model, migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent-wispr/flow.sqlite")))
        backend.findProjectNames = { found.enumerated().map { .init(name: $0.element, lastUsedMs: Int64(1_000 - $0.offset)) } }
        return (model, backend, directory)
    }
    @MainActor private func dictionary(_ backend: AppBackend) async throws -> [[String: Any]] {
        let value = try await backend.invoke("get_dictionary", [:])
        return try XCTUnwrap(value as? [[String: Any]])
    }
    private func words(_ terms: [[String: Any]], projects: Bool) -> [String] {
        terms.filter { ($0["source"] as? String == "projects") == projects }.compactMap { $0["word"] as? String }
    }

    @MainActor func testProjectNamesMergeAfterHandWrittenTermsWithoutDuplicatesAndKeepTheirIDs() async throws {
        let (_, backend, _) = fixture(found: ["Volplane", "Glide", "sayzen", "say zen", "Volplane", "Carvis"])
        _ = try await backend.invoke("save_dictionary_term", ["word": "Sayzen", "misspellings": ["say zen"]])
        let scanned = try await backend.invoke("scan_project_terms", [:])
        let result = try XCTUnwrap(scanned as? [String: Any])
        XCTAssertEqual(result["added"] as? Int, 3)
        let terms = try await dictionary(backend)
        XCTAssertEqual(terms.map { $0["word"] as? String }, ["Sayzen", "Volplane", "Glide", "Carvis"])
        XCTAssertEqual(words(terms, projects: false), ["Sayzen"])
        _ = try await backend.invoke("scan_project_terms", [:])
        let rescanned = try await dictionary(backend)
        XCTAssertEqual(rescanned.compactMap { $0["id"] as? String }, terms.compactMap { $0["id"] as? String })
    }

    @MainActor func testRemovedProjectNamesStayRemovedAcrossScansAndRelaunches() async throws {
        let (_, backend, directory) = fixture(found: ["Volplane", "Glide"])
        _ = try await backend.invoke("scan_project_terms", [:])
        let initial = try await dictionary(backend)
        let glide = try XCTUnwrap(initial.first { $0["word"] as? String == "Glide" })
        _ = try await backend.invoke("delete_dictionary_term", ["id": glide["id"] as Any])
        let reloaded = AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false), migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent-wispr/flow.sqlite")))
        reloaded.findProjectNames = { [.init(name: "Glide", lastUsedMs: 2), .init(name: "Volplane", lastUsedMs: 1), .init(name: "Kite", lastUsedMs: 0)] }
        _ = try await reloaded.invoke("scan_project_terms", [:])
        let afterRelaunch = try await dictionary(reloaded)
        XCTAssertEqual(words(afterRelaunch, projects: true), ["Volplane", "Kite"])
        // Deleting everything dismisses the project names too.
        _ = try await reloaded.invoke("delete_all_dictionary_terms", [:])
        _ = try await reloaded.invoke("scan_project_terms", [:])
        let cleared = try await dictionary(reloaded)
        XCTAssertTrue(cleared.isEmpty)
    }

    @MainActor func testHandWrittenWordsReplaceProjectNamesAndKeepTheirOwnLimit() async throws {
        let (_, backend, _) = fixture(found: ["Volplane", "Glide", "Kite"])
        _ = try await backend.invoke("scan_project_terms", [:])
        let savedValue = try await backend.invoke("save_dictionary_term", ["word": "volplane", "misspellings": ["vol plain"]])
        let saved = try XCTUnwrap(savedValue as? [String: Any])
        XCTAssertEqual(saved["outcome"] as? String, "updated", "writing a project's name by hand makes it the person's word")
        _ = try await backend.invoke("save_dictionary_term", ["word": "Kite Runner", "misspellings": ["kite"]])
        let terms = try await dictionary(backend)
        XCTAssertEqual(words(terms, projects: false), ["volplane", "Kite Runner"])
        XCTAssertEqual(words(terms, projects: true), ["Glide"])

        // Project names don't count toward the 100 hand-written words.
        let (_, full, _) = fixture(found: (0..<150).map { "Project\($0)" })
        for index in 0..<100 { _ = try await full.invoke("save_dictionary_term", ["word": "Word\(index)", "misspellings": []]) }
        _ = try await full.invoke("scan_project_terms", [:])
        do { _ = try await full.invoke("save_dictionary_term", ["word": "Word100", "misspellings": []]); XCTFail("Expected dictionary_full") }
        catch let error as LocalCommandError { XCTAssertEqual(error.code, "dictionary_full") }
        let fullTerms = try await dictionary(full)
        XCTAssertEqual(words(fullTerms, projects: true).count, 150)
    }

    @MainActor func testProjectNamesFollowHandWrittenWordsUntilTheSettingIsTurnedOff() async throws {
        let (model, backend, _) = fixture(found: ["FitLink", "Volplane"])
        _ = try await backend.invoke("save_dictionary_term", ["word": "Beşiktaş", "misspellings": []])
        _ = try await backend.invoke("scan_project_terms", [:])
        XCTAssertEqual(model.vocabulary.map(\.written), ["Beşiktaş", "FitLink", "Volplane"], "hand-written words come first")
        // Ordinary-looking names guide Whisper only; distinctive spellings are also rewritten after it.
        XCTAssertEqual(TextRules.apply("open fitlink and volplane", vocabulary: model.vocabulary, snippets: []), "open FitLink and volplane")
        _ = try await backend.invoke("update_settings_intent", ["intent": ["type": "set_boolean_preference", "key": "dictionary_from_projects", "enabled": false]])
        let remaining = try await dictionary(backend)
        XCTAssertEqual(words(remaining, projects: true), [])
        XCTAssertEqual(model.vocabulary.map(\.written), ["Beşiktaş"])
        do { _ = try await backend.invoke("scan_project_terms", [:]); XCTFail("Expected disabled") }
        catch let error as LocalCommandError { XCTAssertEqual(error.code, "disabled") }
    }
}
