import XCTest
@testable import Sayzen

/// Finding, opening and moving between apps with a made-up catalogue. Nothing on this Mac is opened.
@MainActor final class MacAppsTests: XCTestCase {
    /// A Mac with these apps: opening one brings it to the front, unless told otherwise.
    @MainActor final class Desk {
        var opened: [String] = []
        var front: MacApps.Front? = .init(pid: 42, bundle: "example.editor")
        var arrives = true
        var catalogue: [MacApps.App]
        init(_ names: [String]) {
            catalogue = names.enumerated().map { index, name in
                .init(names: [name], bundle: "example.app\(index)", url: URL(fileURLWithPath: "/Applications/\(name).app"))
            }
        }
        var apps: MacApps {
            var apps = MacApps()
            func arrive(_ app: MacApps.App) -> (name: String, bundle: String) {
                if arrives { front = .init(pid: 77, bundle: app.bundle) }
                return (app.name, app.bundle)
            }
            apps.patience = .zero
            apps.installed = { self.catalogue }
            apps.front = { self.front }
            apps.handlers = { _ in [self.catalogue[0].bundle] }
            apps.launch = { url in
                self.opened.append(url.path)
                return arrive(self.catalogue.first { $0.url == url }!)
            }
            apps.openItem = { url, app in
                self.opened.append(url.absoluteString + " in " + (app?.name ?? "default"))
                return arrive(app ?? self.catalogue[0])
            }
            return apps
        }
    }

    func testSpokenNamesFindTheAppTheyMean() throws {
        let desk = Desk(["Orbit Browser", "Orbit Browser Beta", "Visual Sketch Code", "NoteBook", "Café Player", "Mail", "Mail Merge", "zoop.us"])
        for (spoken, expected) in ["Orbit Browser": "Orbit Browser", "orbit": "Orbit Browser", "browser": "Orbit Browser", "beta": "Orbit Browser Beta",
                                   "VS Code": "Visual Sketch Code", "note book": "NoteBook", "cafe": "Café Player", "mail": "Mail",
                                   "Zoop": "zoop.us", "EXAMPLE.APP3": "NoteBook"] {
            XCTAssertEqual(try desk.apps.find(spoken).name, expected, spoken)
        }
        // Part of a word is another word, and words out of order are another name.
        for unknown in ["Note", "Orb", "Code Visual", "", "🎸"] { XCTAssertThrowsError(try desk.apps.find(unknown), unknown) }
        XCTAssertThrowsError(try Desk(["Red Player", "Blue Player"]).apps.find("player")) { error in
            XCTAssertTrue(error.localizedDescription.contains("Red Player, Blue Player"))
        }
    }

    func testInstalledAppsIncludeHiddenLinksAndOneFolderDownButNotDotNames() throws {
        let files = FileManager.default, root = files.temporaryDirectory.appendingPathComponent("sayzen-scan-\(UUID())")
        defer { try? files.removeItem(at: root) }
        func make(_ path: String, _ name: String) throws {
            let contents = root.appendingPathComponent(path + "/Contents")
            try files.createDirectory(at: contents, withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": "example." + name, "CFBundleName": name, "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        }
        try make("Apps/Plain.app", "Plain"); try make("Apps/Suite/Nested.app", "Nested"); try make("Apps/.Dot.app", "Dot")
        try make("Elsewhere/Linked.app", "Linked"); try make("Elsewhere/Running.app", "Running")
        var link = root.appendingPathComponent("Apps/Linked.app")
        try files.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("Elsewhere/Linked.app"))
        var hidden = URLResourceValues(); hidden.isHidden = true
        try link.setResourceValues(hidden)
        XCTAssertEqual(try link.resourceValues(forKeys: [.isHiddenKey]).isHidden, true)
        let found = MacApps.scan([root.appendingPathComponent("Apps")], running: [root.appendingPathComponent("Elsewhere/Running.app")])
        XCTAssertEqual(found.map(\.bundle), ["example.Linked", "example.Nested", "example.Plain", "example.Running"])
    }

    private func runtime(_ desk: Desk) throws -> (MCPRuntime, () -> Void) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-apps-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        let tools = BuiltinTools(model: model, apps: desk.apps)
        tools.shutdown()
        let runtime = MCPRuntime(directory: directory, approvalTimeout: 2)
        tools.install(into: runtime)
        return (runtime, { withExtendedLifetime(tools) {}; runtime.shutdown(); model.shutdown(); try? FileManager.default.removeItem(at: directory) })
    }

    func testTheCardNamesTheAppThatOpensAndPoliciesHold() async throws {
        let desk = Desk(["Orbit Browser", "Sheets"])
        let (runtime, close) = try runtime(desk); defer { close() }
        var cards: [[String: Any]] = [], decision = "allow_once"
        runtime.eventSink = { event, card in
            guard event == "command-tool-approval-requested", let id = card["requestId"] as? String else { return }
            cards.append(card["arguments"] as? [String: Any] ?? [:])
            Task { @MainActor in
                do { _ = try await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": id, "decision": decision]) } catch { XCTFail("not answered") }
            }
        }
        func open(_ arguments: [String: Any], operation: UUID = UUID()) async throws -> [String: Any] {
            let name = arguments["path"] == nil ? MacControl.utilities : MacControl.files
            let result = try await runtime.callTool(name: name, arguments: arguments, operationID: operation)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
        }
        let result = try await open(["action": "open_app", "name": "orbit"])
        XCTAssertEqual(cards.last as? [String: String], ["action": "open_app", "name": "Orbit Browser", "bundle_id": "example.app0", "path": "/Applications/Orbit Browser.app"])
        XCTAssertEqual(desk.opened, ["/Applications/Orbit Browser.app"])
        XCTAssertEqual(result["in_front"] as? Bool, true)
        XCTAssertEqual(result["bundle_id"] as? String, "example.app0")

        _ = try await open(["action": "open", "path": "https://example.com/a", "app": "orbit"])
        XCTAssertEqual(cards.last?["app"] as? String, "Orbit Browser")
        XCTAssertEqual(desk.opened.last, "https://example.com/a in Orbit Browser")
        // An app that doesn't open this kind of item never gets it.
        do { _ = try await open(["action": "open", "path": "https://example.com/b", "app": "Sheets"]); XCTFail("wrong app") } catch {}
        desk.arrives = false; desk.front = nil
        let slow = try await open(["action": "open_app", "name": "Sheets"])
        XCTAssertEqual(slow["in_front"] as? Bool, false)

        let count = desk.opened.count, asked = cards.count
        do { _ = try await open(["action": "open_app", "name": "missing"]); XCTFail("unknown") } catch {}
        XCTAssertEqual(cards.count, asked, "nothing to approve")
        decision = "deny"
        do { _ = try await open(["action": "open_app", "name": "Sheets"]); XCTFail("declined") } catch {}
        let unattended = UUID(); runtime.unattendedOperations.insert(unattended)
        do { _ = try await open(["action": "open_app", "name": "Sheets"], operation: unattended); XCTFail("nobody there") } catch {}
        _ = try await runtime.invoke("update_mcp_tool_approval_policy", args: ["serverId": "system", "toolName": "utilities", "policy": "deny"])
        do { _ = try await open(["action": "open_app", "name": "Sheets"]); XCTFail("never") } catch {}
        XCTAssertEqual(desk.opened.count, count)
    }

    func testMovingToAnotherAppDoesNotRenewAnExpiredTurn() {
        let expired = ComputerPermit(deadline: .now)
        XCTAssertFalse(expired.successor().live)
    }

    func testUnexpectedLaunchResultCannotBecomeTheNextTarget() async throws {
        let desk = Desk(["Orbit", "Other"])
        var apps = desk.apps
        apps.launch = { _ in ("Other", "example.app1") }
        apps.openItem = { _, _ in ("Other", "example.app1") }
        let expected = try apps.find("Orbit")
        do { _ = try await apps.open(expected); XCTFail("unexpected app") }
        catch ComputerError.opening {}
        do { _ = try await apps.open(URL(string: "https://example.com")!, in: expected); XCTFail("unexpected handler") }
        catch ComputerError.opening {}
    }

    func testInstructionsFollowWhatIsOffered() {
        let all = MacControl.instructions(for: MacControl.tools.map { ["name": $0] })
        XCTAssertTrue(all.contains("open_app opens any installed app") && all.contains("Never simulate clicks"))
        XCTAssertFalse(all.contains("turned off"))
        let catalog = (MacControl.tools.sorted() + [AssistantTasks.name, "mcp__system__run_command", "mcp__web__web_search"]).map { ["name": $0] }
        XCTAssertEqual(MacControl.direct(catalog, and: AssistantTasks.name).compactMap { $0["name"] as? String }, MacControl.tools.sorted() + [AssistantTasks.name])
        let none = MacControl.instructions(for: [["name": AssistantTasks.name]])
        XCTAssertTrue(none.contains("Apps, math and dates in Settings › Connections"))
        XCTAssertFalse(none.contains("run_script"))
        XCTAssertTrue(ComputerTool.unavailable.contains("opening apps") && ComputerTool.needsFreshSpeech.contains("opening apps"))
    }

    // MARK: Moving between apps in one spoken request

    private let observe = ["action": "observe"], openSheets: [String: Any] = ["action": "open_app", "name": "sheets"]
    private func desk(for fixture: SampleComputerSession) -> Desk {
        let desk = Desk(["Editor", "Sheets"])
        fixture.session.apps = desk.apps
        fixture.session.windowPatience = .milliseconds(600)
        fixture.mcp.registerBuiltin(server: "system", name: "utilities", title: "Apps, math and dates", description: "", inputSchema: [:]) { _ in XCTFail("outside the turn"); return "" }
        // As the real resolver does: only the front app, by the pid this turn holds.
        fixture.session.resolve = { request, foreground in
            let app = foreground == 42 ? ComputerTarget(pid: 42, name: "Editor", bundle: "example.editor", background: false)
                : ComputerTarget(pid: 77, name: "Sheets", bundle: "example.app1", background: false)
            guard foreground == 42 || foreground == 77, app.matches(request) else { throw ComputerError.target }
            return app
        }
        return desk
    }

    func testOpeningThenWorkingInThatAppIsOneRequest() async {
        let fixture = SampleComputerSession(); defer { fixture.close() }
        let desk = desk(for: fixture), conversation = UUID()
        let earlier = fixture.turn(conversation)
        _ = await earlier.route(ComputerTool.name, observe)
        earlier.finish()

        let turn = fixture.turn(conversation)
        let ordinary = await turn.route(MacControl.utilities, openSheets)
        XCTAssertNil(ordinary, "the ordinary tool and its own policy open it")
        desk.front = .init(pid: 77, bundle: "example.app1")
        turn.ran(MacControl.utilities, openSheets, result: #"{"opened":"Sheets","bundle_id":"example.app1","in_front":true}"#)
        let read = await turn.route(ComputerTool.name, observe)
        XCTAssertTrue(read?.contains("private-data") == true, read ?? "")
        XCTAssertTrue(((fixture.cards.last?["subject"] as? [String: Any])?["detail"] as? String)?.contains("Sheets") == true)
        let change = await turn.route(ComputerTool.name, ["action": "type", "id": "c1", "value": "Tea"])
        XCTAssertTrue(change?.contains("Read back change") == true)
        XCTAssertEqual(fixture.cards.count, 3, "each window's read and each change still ask, with bulk approval on")
    }

    func testAnAppThatDidNotOpenNeverLeavesTheOldWindowAsTheTarget() async {
        let fixture = SampleComputerSession(); defer { fixture.close() }
        _ = desk(for: fixture)
        for result in ["Error: The user declined.", #"{"bundle_id":"example.app1","in_front":false}"#, #"{"bundle_id":"example.app1","in_front":true}"#] {
            let turn = fixture.turn()
            _ = await turn.route(MacControl.utilities, openSheets)
            turn.ran(MacControl.utilities, openSheets, result: result)
            let hint = await turn.route(ComputerTool.name, observe)
            XCTAssertEqual(hint, MenuStrings(language: "en")["computer.not_in_front"])
            let again = await turn.route(ComputerTool.name, observe)
            XCTAssertTrue(again?.hasPrefix("Error:") == true, "said once")
        }
        XCTAssertTrue(fixture.cards.isEmpty)
    }

    func testMovingOnAfterAReadAlwaysAsksAndStartsAfresh() async throws {
        let fixture = SampleComputerSession(); defer { fixture.close() }
        let desk = desk(for: fixture)
        var permits: [ComputerPermit] = []
        fixture.session.makeDriver = { [driver = fixture.driver] _, permit in permits.append(permit); return driver }
        let turn = fixture.turn()
        _ = await turn.route(ComputerTool.name, observe)
        let unknown = await turn.route(MacControl.utilities, ["action": "open_app", "name": "Nothing"])
        XCTAssertTrue(unknown?.hasPrefix("Error:") == true)
        XCTAssertNil(turn.interruption, "a wrong name can be corrected")
        let moved = await turn.route(MacControl.utilities, openSheets)
        XCTAssertFalse(moved?.hasPrefix("Error:") == true, moved ?? "")
        XCTAssertEqual(desk.opened, ["/Applications/Sheets.app"])
        XCTAssertEqual(fixture.cards.count, 2)
        let card = try XCTUnwrap(fixture.cards.last)
        XCTAssertEqual(card["arguments"] as? [String: String], ["action": "open_app", "app": "Sheets"])
        XCTAssertEqual(card["allowsAlwaysAllow"] as? Bool, false)
        XCTAssertTrue(((card["subject"] as? [String: Any])?["detail"] as? String)?.contains("/Applications/Sheets.app") == true)
        XCTAssertFalse(permits[0].live, "the last app's driver is retired")
        let blind = await turn.route(ComputerTool.name, observe)
        XCTAssertTrue(blind?.contains("private-data") == true)
        XCTAssertEqual(fixture.cards.count, 3)
        // Text from a window still can't travel in an address, a script or a task.
        let page = await turn.route(MacControl.files, ["action": "open", "path": "https://example.com/?q=private-data"])
        XCTAssertEqual(page, "Error: " + ComputerError.mixed.localizedDescription)
        XCTAssertEqual(desk.opened.count, 1)
    }

    func testDecliningOrFailingToMoveEndsTheTurn() async {
        for declined in [true, false] {
            let fixture = SampleComputerSession(); defer { fixture.close() }
            let desk = desk(for: fixture)
            let turn = fixture.turn()
            _ = await turn.route(ComputerTool.name, observe)
            if declined { fixture.automatic = "deny" } else { desk.arrives = false }
            let result = await turn.route(MacControl.utilities, openSheets)
            XCTAssertEqual(result, "Error: " + MenuStrings(language: "en")[declined ? "computer.declined" : "computer.opening"])
            XCTAssertEqual(desk.opened.count, declined ? 0 : 1)
            let late = await turn.route(ComputerTool.name, observe)
            XCTAssertTrue(late?.hasPrefix("Error:") == true)
            XCTAssertNil(fixture.session.active)
        }
    }

    func testAScriptBeforeWindowControlStaysASeparatePath() async {
        let fixture = SampleComputerSession(); defer { fixture.close() }
        _ = desk(for: fixture)
        let turn = fixture.turn()
        let script = await turn.route(MacControl.script, ["script": "return 1"])
        XCTAssertNil(script)
        let mixed = await turn.route(ComputerTool.name, observe)
        XCTAssertEqual(mixed, "Error: " + ComputerError.mixed.localizedDescription)
    }

    func testNamingTheFrontAppMovesAConversationThere() async {
        let fixture = SampleComputerSession(); defer { fixture.close() }
        _ = desk(for: fixture)
        let conversation = UUID()
        let first = fixture.turn(conversation)
        _ = await first.route(ComputerTool.name, observe)
        first.finish()
        fixture.app = .init(pid: 77, name: "Sheets", bundle: "example.app1", background: false)
        let unnamed = await fixture.turn(conversation).route(ComputerTool.name, observe)
        XCTAssertTrue(unnamed?.hasPrefix("Error:") == true, "a correction never drifts to another app")
        let named = await fixture.turn(conversation).route(ComputerTool.name, ["action": "observe", "app": "sheets"])
        XCTAssertTrue(named?.contains("private-data") == true)
        XCTAssertEqual(fixture.cards.count, 2)
    }
}
