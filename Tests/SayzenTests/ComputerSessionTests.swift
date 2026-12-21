import ApplicationServices
import XCTest
@testable import Sayzen

/// The real turn, approvals and cancellation gates, with a private fake window.
/// No system permissions, real controls, screen, microphone or service calls.
actor SampleComputerDriver: ComputerOperating {
    private var window = ComputerWindow(title: "Draft", frame: .init(x: 1, y: 2, width: 640, height: 480), safeForCapture: true)
    private(set) var edits = 0
    private(set) var reads = 0
    func rename(_ title: String) { window = .init(title: title, frame: window.frame, safeForCapture: true) }
    func identify() -> ComputerWindow { window }
    func checkWindow() -> ComputerWindow { window }
    func observe(query: String) -> ComputerSnapshot {
        reads += 1
        return .init(text: "c1 AXTextArea private-data", window: window, highlight: nil)
    }
    func atPointer(_ point: CGPoint) -> ComputerSnapshot { observe(query: "pointer") }
    func drawing(_ marks: [ScreenDrawing.Mark], number: Int?) throws -> ScreenDrawing {
        let items = try marks.enumerated().map { index, mark in
            guard mark.id == "c1" || mark.id == "c2" else { throw ComputerDriverError.stale }
            return ScreenDrawing.Item(kind: mark.kind, label: mark.label,
                                      rect: CGRect(x: mark.id == "c1" ? 45 : 360, y: 50, width: 100, height: 40),
                                      number: number ?? index + 1, control: ComputerAX(AXUIElementCreateApplication(42)))
        }
        return ScreenDrawing(items: items, sketch: false)
    }
    func revisit(_ target: DrawingReference.Target) throws -> ComputerSnapshot {
        reads += 1
        let id = target.rect.minX == 360 ? "c2" : "c1"
        return .init(text: id + " AXButton", window: window, highlight: nil, calloutID: id)
    }
    func prepare(action: String, id: String, value: String, query: String) throws -> ComputerPlan {
        guard id == "c1" else { throw ComputerDriverError.stale }
        return .init(action: action, detail: "Insert “" + value + "” into Draft")
    }
    func perform(_ plan: ComputerPlan) -> ComputerSnapshot {
        edits += 1
        return .init(text: "Read back change", window: window, highlight: nil,
                     fontSize: plan.action == "format_all" ? 20 : nil, changeVerified: plan.action != "press")
    }
}

@MainActor final class SampleComputerSession {
    let driver = SampleComputerDriver()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let mcp: MCPRuntime
    let session: ComputerSession
    var app = ComputerTarget(pid: 42, name: "Editor", bundle: "example.editor", background: false)
    var cards: [[String: Any]] = []
    var closed: [String] = []
    var automatic: String? = "allow_once"
    var captures = 0
    var sends = 0
    var access = true
    var screen = true
    var watcher: ((Int) -> Void)?
    let picture = CommandImageContext(data: Data(repeating: 97, count: 150_000), mediaType: "image/jpeg",
                                      thumbnail: "data:image/jpeg;base64,YQ==", identity: "sample", source: .screen)

    init() {
        mcp = MCPRuntime(directory: directory, approvalTimeout: 2)
        session = ComputerSession(runtime: mcp)
        session.enabled = true
        session.permitted = { [weak self] in self?.access == true }
        session.screenAllowed = { [weak self] in self?.screen == true }
        session.attended = { _ in true }
        session.observeInput = false
        session.resolve = { [weak self] _, _ in
            guard let self else { throw CancellationError() }
            return self.app
        }
        session.makeDriver = { [driver] _, _ in driver }
        session.capture = { [weak self] _, _, _, permit in
            guard let self, permit.live else { throw CancellationError() }
            self.captures += 1
            return self.picture
        }
        mcp.approvesEverything = { true }
        mcp.eventSink = { [weak self] event, card in
            guard let self, let id = card["requestId"] as? String else { return }
            if event == "command-tool-approval-closed" { self.closed.append(id); return }
            guard event == "command-tool-approval-requested" else { return }
            self.cards.append(card)
            self.watcher?(self.cards.count)
            if let decision = self.automatic {
                Task { @MainActor in
                    do { try await self.answer(id, decision) }
                    catch { XCTFail("Approval could not be answered") }
                }
            }
        }
    }

    func answer(_ id: String, _ decision: String) async throws {
        _ = try await mcp.invoke("respond_mcp_tool_approval", args: ["requestId": id, "decision": decision])
    }

    func turn(_ conversation: UUID = UUID(), operation: UUID = UUID(), speech: String = "") -> ComputerTurn {
        ComputerTurn(session: session, operation: operation, conversation: conversation,
                     focus: session.focus(app.pid), provider: "Fixture", speech: speech) { [weak self] picture, query in
            guard let self else { throw CancellationError() }
            XCTAssertEqual(picture.data, self.picture.data)
            XCTAssertEqual(query, "Where is Zoom?")
            self.sends += 1
            return "Visual result"
        }!
    }

    func close() {
        session.cancel()
        mcp.shutdown()
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor final class ComputerSessionTests: XCTestCase {
    private let observe = ["action": "observe"]
    private let change = ["action": "type", "id": "c1", "value": "Tea\u{202E}time"]
    private let vision = ["action": "vision", "query": "Where is Zoom?"]

    func testExplicitReadAndExactChangeEvenWithBulkApproval() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let turn = fixture.turn()
        let response = await turn.route(ComputerTool.name, observe)
        XCTAssertTrue(response?.contains("private-data") == true)
        let result = await turn.route(ComputerTool.name, change)
        XCTAssertTrue(result?.contains("Read back change") == true)
        XCTAssertEqual(fixture.cards.count, 2)
        let edit = try XCTUnwrap(fixture.cards.last)
        XCTAssertEqual(edit["allowsAlwaysAllow"] as? Bool, false)
        XCTAssertEqual(edit["arguments"] as? [String: String], change)
        let subject = try XCTUnwrap(edit["subject"] as? [String: String])
        XCTAssertEqual(subject["kind"], "computer")
        for part in ["example.editor", "Draft", change["value"]!] { XCTAssertTrue(subject["detail"]?.contains(part) == true) }
        let edits = await fixture.driver.edits
        XCTAssertEqual(edits, 1)
        turn.finish()
        XCTAssertNil(fixture.session.snapshot)
    }

    func testDisabledRevokedAndUnattendedStayOutsideTheToolCatalog() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let tools = try await fixture.mcp.toolDefinitions()
        XCTAssertFalse(tools.contains { $0["name"] as? String == ComputerTool.name })
        for mode in ["pulse", "schedule", "permission", "off", "re-enabled"] {
            let turn = fixture.turn()
            fixture.access = mode != "permission"
            if mode == "off" || mode == "re-enabled" {
                fixture.session.enabled = false
                XCTAssertNil(fixture.session.focus(42))
                if mode == "re-enabled" { fixture.session.enabled = true }
            } else if mode != "permission" { fixture.mcp.unattendedOperations.insert(turn.operation) }
            let result = await turn.route(ComputerTool.name, observe)
            XCTAssertTrue(result?.hasPrefix("Error:") == true)
            fixture.session.enabled = true
            do {
                _ = try await fixture.mcp.callTool(name: ComputerTool.name, arguments: observe, operationID: turn.operation)
                XCTFail("An ordinary tool call reached computer use")
            } catch MCPRuntimeError.unavailable {}
        }
        XCTAssertTrue(fixture.cards.isEmpty)
        let reads = await fixture.driver.reads
        XCTAssertEqual(reads, 0)
    }

    func testStoppingApprovalClosesItAndLateGrantCannotRun() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let turn = fixture.turn()
        _ = await turn.route(ComputerTool.name, observe)
        fixture.automatic = nil
        let pending = Task { await turn.route(ComputerTool.name, change) }
        for _ in 0..<100 where fixture.cards.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let id = try XCTUnwrap(fixture.cards.last?["requestId"] as? String)
        XCTAssertTrue(fixture.mcp.isComputerApproval(id))
        XCTAssertNil(fixture.mcp.computerApprovalID(for: UUID()))
        XCTAssertEqual(fixture.session.snapshot?["requestId"] as? String, id)
        XCTAssertEqual(fixture.session.snapshot?["phase"] as? String, "waiting")
        do { try await fixture.answer(id, "always_allow"); XCTFail("Persistent grant accepted") }
        catch MCPRuntimeError.unavailable {}
        fixture.session.cancel()
        let result = await pending.value
        XCTAssertTrue(result?.hasPrefix("Error:") == true)
        XCTAssertEqual(fixture.closed, [try XCTUnwrap(fixture.cards.first?["requestId"] as? String), id])
        XCTAssertNil(fixture.session.snapshot)
        XCTAssertNil(fixture.mcp.computerApprovalID(for: turn.operation))
        do { try await fixture.answer(id, "allow_once"); XCTFail("Stale grant accepted") }
        catch MCPRuntimeError.unavailable {}
        let edits = await fixture.driver.edits
        XCTAssertEqual(edits, 0)
    }

    func testRevocationBetweenQuestionAndApprovalPreventsExecution() async {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let turn = fixture.turn()
        _ = await turn.route(ComputerTool.name, observe)
        fixture.watcher = { [weak fixture] count in if count == 2 { fixture?.access = false } }
        let denied = await turn.route(ComputerTool.name, change)
        XCTAssertTrue(denied?.hasPrefix("Error:") == true)
        let edits = await fixture.driver.edits
        XCTAssertEqual(edits, 0)
        fixture.access = true
        let retry = await fixture.turn().route(ComputerTool.name, observe)
        XCTAssertTrue(retry?.contains("AXTextArea") == true)
    }

    func testOnlyAnApprovedReadPinsTheWindowAndADeclinedEditKeepsIt() async {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let conversation = UUID()
        fixture.app = .init(pid: 41, name: "First", bundle: "example.first", background: true)
        fixture.automatic = "deny"
        let first = fixture.turn(conversation)
        let denied = await first.route(ComputerTool.name, ["action": "observe", "app": "First", "background": true])
        XCTAssertTrue(denied?.hasPrefix("Error:") == true)
        first.finish()
        XCTAssertEqual(fixture.session.followUpHint(conversation), "")
        fixture.automatic = "allow_once"
        fixture.app = .init(pid: 42, name: "Second", bundle: "example.second", background: false)
        await fixture.driver.rename("Second draft")
        let second = fixture.turn(conversation)
        let result = await second.route(ComputerTool.name, observe)
        XCTAssertTrue(result?.contains("AXTextArea") == true)
        fixture.automatic = "deny"
        let declined = await second.route(ComputerTool.name, change)
        XCTAssertTrue(declined?.hasPrefix("Error:") == true)
        second.finish()
        fixture.automatic = "allow_once"
        await fixture.driver.rename("Third draft")
        let switched = await fixture.turn(conversation).route(ComputerTool.name, observe)
        XCTAssertTrue(switched?.hasPrefix("Error:") == true)
        XCTAssertEqual(fixture.cards.count, 3)
        let reads = await fixture.driver.reads
        XCTAssertEqual(reads, 1)
    }

    func testCorrectionAfterAppOrWindowSwitchNeedsNewConversation() async {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let conversation = UUID()
        let first = fixture.turn(conversation)
        _ = await first.route(ComputerTool.name, observe)
        first.finish()
        let original = fixture.app
        fixture.app = .init(pid: 77, name: "Another", bundle: "example.other", background: false)
        let wrongApp = await fixture.turn(conversation).route(ComputerTool.name, observe)
        XCTAssertTrue(wrongApp?.hasPrefix("Error:") == true)
        fixture.app = original
        let held = UUID()
        fixture.session.continueFrom(conversation, in: held)
        await fixture.driver.rename("Other draft")
        let wrongWindow = await fixture.turn(held).route(ComputerTool.name, observe)
        XCTAssertTrue(wrongWindow?.hasPrefix("Error:") == true)
        XCTAssertEqual(fixture.cards.count, 1)
        let fresh = await fixture.turn().route(ComputerTool.name, observe)
        XCTAssertTrue(fresh?.contains("AXTextArea") == true)
    }

    func testFreshHeldCommandDoesNotInheritIdleVoiceWindowOrHints() async {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let voice = UUID(), fresh = UUID(), correction = UUID()
        let work = fixture.turn(voice)
        _ = await work.route(ComputerTool.name, observe)
        fixture.session.recordFormatting(voice, action: "format_all")
        func source(thinking: Bool = false, followUp: Bool = false) -> UUID? {
            fixture.session.commandSource(listening: voice, thinking: thinking, followUp: followUp)
        }
        XCTAssertEqual(source(), voice, "interrupting an active operation")
        work.finish()
        XCTAssertEqual(source(thinking: true), voice)
        XCTAssertEqual(source(followUp: true), voice)
        XCTAssertNil(source())
        if let id = source(followUp: true) { fixture.session.continueFrom(id, in: correction) }
        if let id = source() { fixture.session.continueFrom(id, in: fresh) }
        XCTAssertTrue(fixture.session.followUpHint(correction).contains("format_all"))
        XCTAssertEqual(fixture.session.followUpHint(fresh), "")
        await fixture.driver.rename("Document B")
        let blocked = await fixture.turn(correction).route(ComputerTool.name, observe)
        XCTAssertTrue(blocked?.hasPrefix("Error:") == true)
        XCTAssertEqual(fixture.cards.count, 1)
        let held = fixture.turn(fresh)
        let read = await held.route(ComputerTool.name, observe)
        XCTAssertTrue(read?.contains("AXTextArea") == true)
        XCTAssertEqual(fixture.cards.count, 2)
        held.finish()
        let resumed = await fixture.turn(voice).route(ComputerTool.name, observe)
        XCTAssertTrue(resumed?.hasPrefix("Error:") == true)
    }

    func testOnlyLiveCommandAndVoiceConversationKeepWindowAnchors() async {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let command = UUID(), voice = UUID()
        let turn = fixture.turn(command)
        _ = await turn.route(ComputerTool.name, observe)
        turn.finish()
        fixture.session.continueFrom(command, in: voice)
        let other = ComputerWindow(title: "Other", frame: .zero, safeForCapture: false)
        func acceptsOther(_ id: UUID) -> Bool {
            fixture.session.matchesPrevious(id, app: fixture.app, window: other)
        }
        fixture.session.retain(command: command.uuidString, voice: voice)
        XCTAssertFalse(acceptsOther(command))
        XCTAssertFalse(acceptsOther(voice))
        fixture.session.retain(command: nil, voice: voice)
        XCTAssertTrue(acceptsOther(command))
        XCTAssertFalse(acceptsOther(voice))
        fixture.session.retain(command: nil, voice: nil)
        XCTAssertTrue(acceptsOther(voice))
    }

    func testConcurrentTurnMixedToolsAndModeSwitchAreRefused() async {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let current = fixture.turn()
        _ = await current.route(ComputerTool.name, observe)
        let other = await fixture.turn().route(ComputerTool.name, observe)
        XCTAssertTrue(other?.hasPrefix("Error:") == true)
        XCTAssertTrue(fixture.session.active === current)
        let switched = await current.route(ComputerTool.name, ["action": "observe", "background": true, "app": "Editor"])
        XCTAssertTrue(switched?.hasPrefix("Error:") == true)
        XCTAssertEqual(fixture.cards.count, 1)
        let reading = fixture.turn()
        _ = await reading.route(ComputerTool.name, observe)
        let task = await reading.route(AssistantTasks.name, ["prompt": "private-data"])
        XCTAssertTrue(task?.hasPrefix("Error:") == true)
        let end = await reading.route("end_conversation", [:])
        XCTAssertTrue(end?.hasPrefix("Error:") == true)
        XCTAssertNil(fixture.session.active)
        XCTAssertEqual(reading.interruption, ComputerError.mixed.localizedDescription)
        let dedicated = fixture.turn()
        let ordinary = await dedicated.route(AssistantTasks.name, ["op": "start"])
        XCTAssertNil(ordinary)
        let mixed = await dedicated.route(ComputerTool.name, observe)
        XCTAssertTrue(mixed?.hasPrefix("Error:") == true)
    }

    func testVisionAsksBeforeCaptureAndBeforeSendingActualImage() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let turn = fixture.turn()
        _ = await turn.route(ComputerTool.name, observe)
        fixture.watcher = { [weak fixture] count in
            XCTAssertEqual(fixture?.sends, 0)
            XCTAssertEqual(fixture?.captures, count == 2 ? 0 : 1)
            XCTAssertEqual(fixture?.closed.count, count - 1)
        }
        let result = await turn.route(ComputerTool.name, vision)
        XCTAssertTrue(result?.contains("Visual result") == true)
        XCTAssertLessThan(result?.utf8.count ?? .max, 128_000)
        XCTAssertEqual(fixture.sends, 1)
        XCTAssertEqual(fixture.cards.count, 3)
        XCTAssertEqual(fixture.closed, fixture.cards.compactMap { $0["requestId"] as? String })
        let preview = try XCTUnwrap(fixture.cards.last?["preview"] as? [String: String])
        XCTAssertEqual(preview["identity"], "sample")
        XCTAssertEqual(preview["thumbnailDataUri"], "data:image/jpeg;base64," + fixture.picture.data.base64EncodedString())
        let blocks = ScreenContext.content("Where is Zoom?", picture: fixture.picture)
        let image = try XCTUnwrap(blocks.first?["source"] as? [String: String])
        XCTAssertEqual(image["data"].flatMap { Data(base64Encoded: $0) }, fixture.picture.data)
    }

    func testDeniedOrRevokedPictureNeverSent() async {
        for gate in ["missing", "capture", "send", "revoked"] {
            let fixture = SampleComputerSession()
            defer { fixture.close() }
            let turn = fixture.turn()
            _ = await turn.route(ComputerTool.name, observe)
            fixture.screen = gate != "missing"
            fixture.watcher = { [weak fixture] count in
                if (gate == "capture" && count == 2) || (gate == "send" && count == 3) { fixture?.automatic = "deny" }
                if gate == "revoked" && count == 3 { fixture?.screen = false }
            }
            let result = await turn.route(ComputerTool.name, vision)
            XCTAssertTrue(result?.hasPrefix("Error:") == true, gate)
            XCTAssertEqual(fixture.sends, 0, gate)
            XCTAssertEqual(fixture.captures, ["send", "revoked"].contains(gate) ? 1 : 0, gate)
        }
    }

    func testScreenPermissionLossDuringVisionDiscardsResultAndStopsWork() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let session = fixture.session
        let turn = try XCTUnwrap(ComputerTurn(session: session, operation: UUID(), conversation: UUID(),
                                             focus: session.focus(fixture.app.pid), provider: "Fixture") { _, _ in
            fixture.screen = false
            return "No longer authorized"
        })
        _ = await turn.route(ComputerTool.name, observe)
        let result = await turn.route(ComputerTool.name, vision)
        XCTAssertEqual(result, "Error: " + ComputerError.image.localizedDescription)
        XCTAssertNil(session.snapshot)
        XCTAssertNil(session.active)
    }

    func testNativeVerificationIsVisibleBeforeTheReplyAndUnconfirmedInputCannotClaimSuccess() async {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let turn = fixture.turn()
        _ = await turn.route(ComputerTool.name, observe)
        XCTAssertEqual(fixture.session.snapshot?["phase"] as? String, "observing")
        _ = await turn.route(ComputerTool.name, ["action": "format_all", "id": "c1", "value": "20"])
        XCTAssertEqual(fixture.session.snapshot?["phase"] as? String, "verified")
        XCTAssertEqual(fixture.session.snapshot?["points"] as? Int, 20)
        _ = await turn.route(ComputerTool.name, ["action": "press", "id": "c1"])
        XCTAssertNil(fixture.session.snapshot?["points"])
        XCTAssertEqual(turn.answer("Done."), ComputerDriverError.unverified.localizedDescription)
        _ = await turn.route(ComputerTool.name, ["action": "verify"])
        XCTAssertEqual(turn.answer("The sidebar is visible."), "The sidebar is visible.")
    }

    func testWindowDetailsInProviderErrorsStayOutOfHistoryAndSpeech() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let turn = fixture.turn()
        let response = try await turn.run {
            _ = await turn.route(ComputerTool.name, self.observe)
            throw NSError(domain: "provider", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid request: private-data"])
        }
        XCTAssertEqual(response, MenuStrings(language: "en")["computer.reply_failed"])
    }

    func testFinalProviderFailureCannotHideALandedChangeOrEncourageADuplicate() async throws {
        let words = MenuStrings(language: "en")
        for (action, expected) in [
            (["action": "format_all", "id": "c1", "value": "20"], words["computer.verified_size", values: ["size": "20"]]),
            (change, words["computer.last_verified"]),
            (["action": "press", "id": "c1"], words["computer_driver.unverified"])
        ] {
            let fixture = SampleComputerSession()
            defer { fixture.close() }
            let turn = fixture.turn()
            let response = try await turn.run {
                _ = await turn.route(ComputerTool.name, self.observe)
                _ = await turn.route(ComputerTool.name, action)
                throw URLError(.timedOut)
            }
            XCTAssertEqual(response, expected)
            let edits = await fixture.driver.edits
            XCTAssertEqual(edits, 1)
        }
    }

    func testRevocationRetiresTheProviderCarryingPrivateToolResults() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let turn = fixture.turn()
        var waiting = false
        var postedAgain = false
        let owner = Task {
            try await turn.run {
                let response = await turn.route(ComputerTool.name, self.observe)
                XCTAssertTrue(response?.contains("private-data") == true)
                waiting = true
                try await Task.sleep(for: .seconds(2))
                postedAgain = true
                return "Incorrect success"
            }
        }
        for _ in 0..<100 where !waiting { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(waiting)
        fixture.session.invalidate()
        let result = try await owner.value
        XCTAssertFalse(postedAgain)
        XCTAssertEqual(result, ComputerError.interrupted.localizedDescription)
        XCTAssertNil(fixture.session.snapshot)
        XCTAssertNil(fixture.session.active)
    }

    func testBackgroundReceiptStaysPinnedAndDeclineWinsOverModelProse() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let app = ComputerTarget(pid: 73, name: "Editor", bundle: "example.editor", background: true)
        fixture.app = app
        let turn = fixture.turn()
        let read = await turn.route(ComputerTool.name, ["action": "observe", "background": true, "app": "Editor"])
        XCTAssertTrue(read?.contains("private-data") == true)
        XCTAssertEqual(fixture.session.snapshot?["background"] as? Bool, true)
        fixture.automatic = "deny"
        let result = await turn.route(ComputerTool.name, ["action": "replace", "id": "c1", "query": "old", "value": "new"])
        XCTAssertTrue(result?.hasPrefix("Error:") == true)
        XCTAssertEqual(turn.answer("I changed the text."), MenuStrings(language: "en")["computer.declined"])
        let edits = await fixture.driver.edits
        XCTAssertEqual(edits, 0)
        XCTAssertNil(fixture.session.snapshot)
    }

    func testWindowMustStillMatchAfterApprovingAccess() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let turn = fixture.turn()
        fixture.automatic = nil
        let pending = Task { await turn.route(ComputerTool.name, observe) }
        for _ in 0..<100 where fixture.cards.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let id = try XCTUnwrap(fixture.cards.first?["requestId"] as? String)
        await fixture.driver.rename("Another document")
        try await fixture.answer(id, "allow_once")
        let response = await pending.value
        XCTAssertTrue(response?.hasPrefix("Error:") == true)
        let reads = await fixture.driver.reads
        XCTAssertEqual(reads, 0)
    }

    func testForegroundMissingOriginalWindowRefIsNotRetargeted() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let focus = fixture.session.focus(42, window: Task { nil })
        let turn = try XCTUnwrap(ComputerTurn(session: fixture.session, operation: UUID(), conversation: UUID(),
                                              focus: focus, provider: "Fixture") { _, _ in "" })
        let response = await turn.route(ComputerTool.name, observe)
        XCTAssertTrue(response?.hasPrefix("Error:") == true)
        XCTAssertTrue(fixture.cards.isEmpty)
    }

    func testFreshVoiceWhilePracticeHintIsClosingRemainsBoundToSample() {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let sample = ComputerPractice(pid: 42, filename: "Practice.rtf")
        fixture.session.practice = nil
        let focus = fixture.session.focus(42, sample: sample)
        XCTAssertEqual(focus?.practice?.filename, "Practice.rtf")
        XCTAssertFalse(sample.matchesTitle("Another.rtf"))
        XCTAssertFalse(sample.matchesTitle("Copy of Practice.rtf"))
        XCTAssertTrue(sample.matchesTitle("Practice"))
        XCTAssertTrue(sample.matchesTitle("Practice.rtf"))
    }

    func testClosingHintDuringSpeechDoesNotRemoveSampleConstraint() async {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        fixture.session.practice = ComputerPractice(pid: 42, filename: "Practice.rtf")
        let turn = fixture.turn()
        fixture.session.practice = nil
        let result = await turn.route(ComputerTool.name, observe)
        XCTAssertTrue(result?.hasPrefix("Error:") == true)
        XCTAssertTrue(fixture.cards.isEmpty)
    }
}
