import Foundation
import XCTest
@testable import Sayzen

/// Which kind of place a dictation goes to (app or website), the rules the person sets per place, and older rules' migration.
@MainActor final class FormattingCatalogTests: XCTestCase {
    private func backend(_ directory: URL? = nil) -> AppBackend {
        let directory = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-formatting-catalog-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false))
    }
    private func app(_ bundleID: String, _ label: String) -> [String: Any] {
        ["kind": "app", "identity": ["platform": "macos", "kind": "bundle_id", "value": bundleID], "label": label]
    }
    private func expect(_ code: String, _ backend: AppBackend, _ command: String, _ args: [String: Any]) async {
        do { _ = try await backend.invoke(command, args); XCTFail("Expected \(code) from \(command)") }
        catch { XCTAssertEqual((error as? LocalCommandError)?.code, code) }
    }

    // MARK: Catalog

    func testAppsAndWebsitesMapToTheirKindAndPathsMatchOnlyThemselves() {
        for (bundleID, category) in [("com.apple.mail", FormattingCategory.email), ("com.tinyspeck.slackmacgap", .messages),
                                     ("com.mitchellh.ghostty", .code), ("notion.id", .notes)] {
            XCTAssertEqual(FormattingCatalog.entry(bundleID: bundleID)?.category, category, bundleID)
        }
        XCTAssertNil(FormattingCatalog.entry(bundleID: "com.apple.Safari"), "a browser is nothing in particular; its pages decide")
        for (host, path, category) in [("mail.google.com", "/mail/u/0/", FormattingCategory.email), ("mail.google.com", "/chat/u/0/", .messages),
                                       ("claude.ai", "/code/session_1", .code), ("docs.google.com", "/document/d/abc/edit", .notes)] {
            XCTAssertEqual(FormattingCatalog.entry(host: host, path: path)?.category, category, host + path)
        }
        XCTAssertNil(FormattingCatalog.entry(host: "claude.ai", path: "/new"), "only claude.ai/code is a coding place")
        XCTAssertNil(FormattingCatalog.entry(host: "claude.ai", path: "/codex"), "a path matches itself and what is under it, not a longer word")
        XCTAssertEqual(FormattingCatalog.bundleIDs.count, Set(FormattingCatalog.bundleIDs).count)
    }

    /// Only the host (with an explicit port) and the path are kept from a page's address: never its query, fragment or login.
    func testASitesIdentityKeepsNoOtherPartOfTheAddress() {
        for (input, expected) in [("https://WWW.Example.test/path?private=query#fragment", "example.test"), ("http://localhost:3000/editor", "localhost:3000"),
                                  ("https://user:password@example.test:8443/private", "example.test:8443")] {
            XCTAssertEqual(FormattingSiteIdentity.host(from: URL(string: input)), expected)
        }
        XCTAssertNil(FormattingSiteIdentity.host(from: URL(string: "file:///tmp/fixture.txt")))
        XCTAssertNil(FormattingSiteIdentity.host(from: URL(string: "https://[::1]:3000/")), "the site picker does not accept IPv6 identities")
        XCTAssertEqual(FormattingSiteIdentity.path(from: URL(string: "https://Claude.ai/Code/session?private=1#x")), "/code/session")
    }

    func testAPortSpecificRuleMatchesItsCapturedPageAndRecentPlace() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-formatting-port-\(UUID())")
        let backend = backend(directory)
        let draft: [String: Any] = ["name": "Local editor", "target": ["kind": "site", "host": "localhost:3000", "label": "Local editor"], "category": NSNull(), "custom": true,
                                    "mode": "raw", "style": "lowercase", "custom_prompt": "", "enabled": true]
        _ = try await backend.invoke("add_formatting_rule", ["draft": draft])
        let identity = try XCTUnwrap(FormattingSiteIdentity.host(from: URL(string: "http://localhost:3000/editor?private=query")))
        XCTAssertFalse(backend.resolvedFormatting(appBundleID: nil, websiteHost: identity).useAI)
        XCTAssertTrue(backend.resolvedFormatting(appBundleID: nil, websiteHost: "localhost:3001").useAI)
        XCTAssertTrue(backend.recordFormattingUse(appBundleID: nil, appName: nil, websiteHost: identity))
        let places = try await backend.invoke("get_formatting_place_options", [:])
        XCTAssertEqual(((places as? [String: Any])?["sites"] as? [[String: Any]])?.first?["host"] as? String, "localhost:3000")
        XCTAssertFalse(AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false)).resolvedFormatting(appBundleID: nil, websiteHost: identity).useAI)
    }

    func testEachKindWorksOutOfTheBoxAndAWebsiteReadsLikeItsApp() {
        let backend = backend()
        let mail = backend.resolvedFormatting(appBundleID: "com.apple.mail")
        XCTAssertTrue(mail.useAI && mail.prompt.contains(FormattingCategory.email.instruction))
        XCTAssertEqual(backend.resolvedFormatting(appBundleID: "com.google.Chrome", websiteHost: "mail.google.com", websitePath: "/mail/u/0/").prompt, mail.prompt)
        XCTAssertEqual(backend.resolvedFormattingStyle(appBundleID: "com.tinyspeck.slackmacgap"), "casual")
        let other = backend.resolvedFormatting(appBundleID: "com.sayzen.unlisted")
        XCTAssertTrue(other.useAI)
        XCTAssertFalse(FormattingCategory.allCases.contains { other.prompt.contains($0.instruction) })
    }

    func testAKindRestylesItsAppsAndAnAppCanChangeKindOrHaveItsOwnLook() async throws {
        let backend = backend(), messagesID = FormattingRules.categoryID(.messages)
        // Restyle Messages: every chat app follows, websites too.
        var draft = try XCTUnwrap(backend.formattingRules.first { $0["id"] as? String == messagesID })
        draft["style"] = "lowercase"; draft["custom_prompt"] = "No emoji."
        _ = try await backend.invoke("edit_formatting_rule", ["id": messagesID, "draft": draft])
        XCTAssertEqual(backend.resolvedFormattingStyle(appBundleID: "net.whatsapp.WhatsApp"), "lowercase")
        XCTAssertTrue(backend.resolvedFormatting(appBundleID: nil, websiteHost: "web.whatsapp.com").prompt.hasSuffix("\nNo emoji."))
        // A kind can't be moved to another or added twice.
        var moved = draft; moved["target"] = ["kind": "category", "category": "email"]
        await expect("built_in", backend, "edit_formatting_rule", ["id": messagesID, "draft": moved])
        await expect("built_in", backend, "add_formatting_rule", ["draft": draft])
        // Slack is code here; its website follows the app, and other chat apps keep the Messages look.
        let slack: [String: Any] = ["name": "Slack", "target": app("com.tinyspeck.slackmacgap", "Slack"), "category": "code", "custom": false,
                                    "mode": "ai", "style": "formal", "custom_prompt": "", "enabled": true]
        _ = try await backend.invoke("add_formatting_rule", ["draft": slack])
        XCTAssertTrue(backend.resolvedFormatting(appBundleID: "com.apple.Safari", websiteHost: "app.slack.com", websitePath: "/client").prompt.contains(FormattingCategory.code.instruction))
        XCTAssertEqual(backend.resolvedFormattingStyle(appBundleID: "com.hnc.Discord"), "lowercase")
        // A rule's app can't be swapped, and an unknown kind is refused.
        let id = try XCTUnwrap(backend.formattingRules.first { $0["name"] as? String == "Slack" }?["id"] as? String)
        var swapped = slack; swapped["target"] = app("com.hnc.Discord", "Discord")
        await expect("invalid", backend, "edit_formatting_rule", ["id": id, "draft": swapped])
        var unknown = slack; unknown["category"] = "games"
        await expect("invalid", backend, "edit_formatting_rule", ["id": id, "draft": unknown])
        // Deleting the rule brings back the catalog's choice; turning a kind off sends its apps to Everywhere.
        _ = try await backend.invoke("delete_formatting_rule", ["id": id])
        XCTAssertEqual(backend.resolvedFormattingStyle(appBundleID: "com.tinyspeck.slackmacgap"), "lowercase")
        draft["enabled"] = false
        _ = try await backend.invoke("edit_formatting_rule", ["id": messagesID, "draft": draft])
        XCTAssertEqual(backend.resolvedFormatting(appBundleID: "com.tinyspeck.slackmacgap").prompt, backend.resolvedFormatting(appBundleID: nil).prompt)
    }

    // MARK: Migration

    func testOlderRulesMigrateWithoutLosingAnything() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-formatting-migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let old: [[String: Any]] = [
            ["id": "all-apps", "name": "All apps", "target": ["kind": "all_apps"], "mode": "ai", "style": "casual", "custom_prompt": "Be brief.", "enabled": true],
            ["id": "builtin-email", "name": "Email", "target": ["kind": "places", "scopes": [
                ["kind": "site", "host": "mail.google.com", "label": "Gmail"], ["kind": "site", "host": "webmail.example.com", "label": "Work mail"]]],
             "mode": "ai", "style": "lowercase", "custom_prompt": "Sign as Ege.", "enabled": true],
            ["id": "chats", "name": "Chats", "target": ["kind": "places", "scopes": [
                app("com.tinyspeck.slackmacgap", "Slack"), ["kind": "site", "host": "chat.example.com", "label": "chat.example.com"]]],
             "mode": "raw", "style": "lowercase", "custom_prompt": "", "enabled": true],
            ["id": "code", "name": "Code", "target": ["kind": "places", "scopes": [app("com.sayzen.editor", "Editor")]],
             "mode": "ai", "style": "formal", "custom_prompt": "Keep paths.", "enabled": false],
        ]
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 2, "completedOnboarding": true, "formattingRules": old] as [String: Any])
            .write(to: directory.appendingPathComponent("frontend-state.json"))
        let backend = backend(directory), rules = backend.formattingRules
        XCTAssertFalse(rules.contains { ($0["target"] as? [String: Any])?["kind"] as? String == "places" })
        XCTAssertEqual(rules.first?["custom_prompt"] as? String, "Be brief.", "Everywhere is kept")
        // The built-in email rule's own extra website stays email; a user rule keeps its look in each of its places.
        XCTAssertTrue(backend.resolvedFormatting(appBundleID: nil, websiteHost: "webmail.example.com").prompt.hasSuffix("\nSign as Ege."))
        XCTAssertFalse(backend.resolvedFormatting(appBundleID: "com.tinyspeck.slackmacgap").useAI)
        XCTAssertFalse(backend.resolvedFormatting(appBundleID: nil, websiteHost: "chat.example.com").useAI)
        // A rule that was off still doesn't apply, but its look is kept.
        let editor = try XCTUnwrap(rules.first { ($0["target"] as? [String: Any]).flatMap(FormattingRules.bundleID(of:)) == "com.sayzen.editor" })
        XCTAssertEqual(editor["custom_prompt"] as? String, "Keep paths.")
        XCTAssertEqual(backend.resolvedFormatting(appBundleID: "com.sayzen.editor").prompt, backend.resolvedFormatting(appBundleID: nil).prompt)
        // Migrating again changes nothing, and the result survives a save and reload.
        let again = FormattingRules.migrate(rules)
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: again, options: .sortedKeys), try JSONSerialization.data(withJSONObject: rules, options: .sortedKeys))
        var everywhere = try XCTUnwrap(rules.first); everywhere["style"] = "formal"
        _ = try await backend.invoke("edit_formatting_rule", ["id": "all-apps", "draft": everywhere])
        let reloaded = AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false))
        XCTAssertEqual(reloaded.formattingRules.count, rules.count)
        XCTAssertEqual(reloaded.resolvedFormattingStyle(appBundleID: "com.tinyspeck.slackmacgap"), "lowercase")
        XCTAssertEqual(FormattingRules.migrate([]).map { $0["id"] as? String }, ["all-apps"] + FormattingCategory.allCases.map(FormattingRules.categoryID),
                       "a fresh install starts with Everywhere and every kind")
    }

    /// Counting where a dictation went costs the key press nothing on disk; it is written at rest, at quit, or with
    /// the next full save, and is known in the meantime.
    func testCountingADictationsPlaceWritesNothingAtTheKeyPress() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-formatting-use-\(UUID())")
        let first = backend(directory)
        _ = try await first.invoke("update_settings_intent", ["intent": ["type": "set_accent", "accent": "clay"]])
        let state = directory.appendingPathComponent("frontend-state.json")
        let before = try Data(contentsOf: state)
        XCTAssertTrue(first.recordFormattingUse(appBundleID: "com.apple.Notes", appName: "Notes", websiteHost: nil))
        XCTAssertTrue(first.recordFormattingUse(appBundleID: "com.apple.Notes", appName: "Notes", websiteHost: "example.com"))
        XCTAssertEqual(try Data(contentsOf: state), before, "nothing was written yet")
        func uses(_ backend: AppBackend) async throws -> [Int] {
            let answer = try await backend.invoke("get_formatting_place_options", [:])
            let places = try XCTUnwrap(answer as? [String: Any])
            let apps = (places["apps"] as? [[String: Any]] ?? []).compactMap { $0["uses"] as? Int }
            let sites = (places["sites"] as? [[String: Any]] ?? []).compactMap { $0["uses"] as? Int }
            return apps + sites
        }
        let counted = try await uses(first)
        XCTAssertEqual(counted, [2, 1], "known at once")
        first.flushFormattingUse()
        XCTAssertNotEqual(try Data(contentsOf: state), before)
        let afterFlush = try await uses(backend(directory))
        XCTAssertEqual(afterFlush, [2, 1], "written at quit")
        // A full save carries a count still waiting, and keeps the setting it was for.
        let second = backend(directory)
        XCTAssertTrue(second.recordFormattingUse(appBundleID: "com.apple.Notes", appName: "Notes", websiteHost: nil))
        _ = try await second.invoke("update_settings_intent", ["intent": ["type": "set_accent", "accent": "rose"]])
        let third = backend(directory)
        let afterSave = try await uses(third)
        XCTAssertEqual(afterSave, [3, 1])
        XCTAssertEqual(third.settings["accent"] as? String, "rose")
    }
}
