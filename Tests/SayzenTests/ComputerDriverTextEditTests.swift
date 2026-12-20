import AppKit
import XCTest
@testable import Sayzen

/// Opt-in, attended and local. Start with TextEdit closed and another app in front. This opens one disposable
/// rich text file behind it. Keep the pointer still for the short measurement. SAYZEN_TEXTEDIT_REAL selects
/// text only. SAYZEN_TEXTEDIT_REPLACE_REAL also edits the sample and leaves it open to discard afterward.
/// SAYZEN_TEXTEDIT_WORK_REAL also opens the test's own foreground editor and types into it
/// locally during the background edit. No mode sends global keys, captures pictures or requests permission.
@MainActor final class ComputerDriverTextEditTests: XCTestCase {
    func testBackgroundSelectionCancellationAndOptionalReplacement() async throws {
        let working = ProcessInfo.processInfo.environment["SAYZEN_TEXTEDIT_WORK_REAL"] == "1"
        let edit = working || ProcessInfo.processInfo.environment["SAYZEN_TEXTEDIT_REPLACE_REAL"] == "1"
        let switching = ProcessInfo.processInfo.environment["SAYZEN_TEXTEDIT_SWITCH_REAL"] == "1"
        guard edit || switching || ProcessInfo.processInfo.environment["SAYZEN_TEXTEDIT_REAL"] == "1" else {
            throw XCTSkip("Set SAYZEN_TEXTEDIT_REAL=1 for selection or SAYZEN_TEXTEDIT_REPLACE_REAL=1 to edit the disposable sample.")
        }
        guard AXIsProcessTrusted() else { throw XCTSkip("Accessibility is not already available.") }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty else {
            throw XCTSkip("Close TextEdit first and leave another app in front.")
        }
        let scratch = working ? ForegroundEditor() : nil
        defer { scratch?.close() }
        try await scratch?.open()
        guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              !working || front == getpid() else { throw XCTSkip("The test editor couldn't take focus.") }

        let name = "Sayzen-Practice-\(UUID().uuidString)"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let file = folder.appendingPathComponent(name + ".rtf")
        var attemptedEdit = false
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            if !attemptedEdit {
                try? FileManager.default.removeItem(at: file)
                _ = rmdir(folder.path) // Only the empty test directory.
            }
        }
        let sentence = "A sample for Sayzen."
        let sample = NSAttributedString(string: sentence, attributes: [.font: NSFont.systemFont(ofSize: 12)])
        let data = try sample.data(from: NSRange(location: 0, length: sample.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        try data.write(to: file, options: .withoutOverwriting)

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["-ApplePersistenceIgnoreState", "YES"]
        configuration.allowsRunningApplicationSubstitution = false
        let app = try await NSWorkspace.shared.open([file], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                                    configuration: configuration)
        let pid = app.processIdentifier
        guard app.bundleIdentifier == "com.apple.TextEdit", pid != front else { throw XCTSkip("The disposable app didn't open separately.") }
        let driver = ComputerDriver(pid: pid, background: true, live: { true })
        var identified: ComputerWindow?
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(100))
            if let window = try? await driver.identify() { identified = window; break }
        }
        guard let identified, identified.title == name || identified.title == file.lastPathComponent else {
            throw XCTSkip("The disposable window wasn't the main window. Nothing was inspected.")
        }
        // Close only this dedicated process if it still has just the disposable document. Don't close an
        // existing instance, another person's window or any other app, even on a failed assertion.
        defer {
            let root = ComputerAX(AXUIElementCreateApplication(pid))
            if !attemptedEdit, !app.isTerminated, let attrs = try? root.attributes(["AXWindows"]),
               let windows = attrs["AXWindows"] as? [AnyObject], windows.count == 1,
               let only = ComputerAX(windows[0]), only == identified.identity,
               let title = try? only.attributes(["AXTitle"])["AXTitle"] as? String, title == identified.title {
                app.terminate()
            }
        }
        let observation = try await driver.observe(query: "AXTextArea")
        XCTAssertNil(observation.changeVerified)
        let row = try XCTUnwrap(observation.text.components(separatedBy: "\n").first { $0.contains(" AXTextArea ") && $0.contains("select_all") })
        let id = try XCTUnwrap(row.split(separator: " ").first.map(String.init))
        let cancelled = try await driver.prepare(action: "select_all", id: id)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await driver.perform(cancelled)
        }
        do { _ = try await task.value; XCTFail("A cancelled action ran.") }
        catch is CancellationError {}
        do { _ = try await driver.prepare(action: "select_all", id: id); XCTFail("A stale ID worked.") }
        catch ComputerDriverError.stale {}

        let fresh = try await driver.observe(query: "AXTextArea")
        let target = try XCTUnwrap(fresh.text.components(separatedBy: "\n").first { $0.contains(" AXTextArea ") && $0.contains("select_all") })
        let freshID = try XCTUnwrap(target.split(separator: " ").first.map(String.init))
        let plan = try await driver.prepare(action: "select_all", id: freshID)
        let pointer = NSEvent.mouseLocation
        let start = ContinuousClock.now
        let result = try await driver.perform(plan)
        let elapsed = start.duration(to: .now)
        XCTAssertEqual(result.changeVerified, true)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
        XCTAssertEqual(NSEvent.mouseLocation, pointer)
        XCTAssertTrue(result.text.contains("selection=0..<\(sentence.utf16.count)"))
        print("TextEdit background selection and AX readback took \(elapsed)")
        let selected = try await driver.observe(query: "selection")
        XCTAssertEqual(selected.text, "AXTextArea selected=\(sentence.debugDescription) (read only)")
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
        XCTAssertEqual(NSEvent.mouseLocation, pointer)
        do { _ = try await driver.perform(plan); XCTFail("The same plan ran twice.") }
        catch ComputerDriverError.stale {}

        if switching {
            try await switchDocument(app: app, first: file, driver: driver, original: identified, data: data, front: front)
            return
        }
        guard edit else { return }
        if working { try await cancelPendingEdit(pid: pid, driver: driver, title: identified.title, front: front) }
        let observed = try await driver.observe(query: "AXTextArea")
        let document = try XCTUnwrap(observed.text.components(separatedBy: "\n").first { $0.contains(" AXTextArea ") && $0.contains("replace") })
        guard document.contains("value=\(sentence.debugDescription)"), NSWorkspace.shared.frontmostApplication?.processIdentifier == front else {
            throw XCTSkip("The disposable sample or foreground app changed before the edit.")
        }
        let documentID = try XCTUnwrap(document.split(separator: " ").first.map(String.init))
        let change = try await driver.prepare(action: "replace", id: documentID, value: "practice note", query: "sample")
        XCTAssertTrue(change.detail.contains("Characters 3 to 8"))
        XCTAssertTrue(change.detail.contains("practice note"))
        // Closing an edited RTF can raise a save sheet in front of the other app. Even a failed AX write may
        // have reached TextEdit. Leave this disposable document open from this point onward.
        attemptedEdit = true
        let editPointer = NSEvent.mouseLocation
        let input = scratch?.startTyping()
        defer { input?.cancel() }
        let editStart = ContinuousClock.now
        let edited = try await driver.perform(change)
        let editTime = editStart.duration(to: .now)
        XCTAssertEqual(edited.changeVerified, true)
        let readback = try await driver.observe(query: "AXTextArea")
        XCTAssertTrue(readback.text.contains("value=\"A practice note for Sayzen.\""))
        XCTAssertEqual(readback.window.identity, identified.identity)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
        XCTAssertEqual(NSEvent.mouseLocation, editPointer)
        print("TextEdit background replacement and AX readback took \(editTime)")
        let updatedRow = try XCTUnwrap(readback.text.components(separatedBy: "\n").first { $0.contains(" AXTextArea ") && $0.contains("append") })
        guard readback.text.contains("value=\"A practice note for Sayzen.\""), readback.window.identity == identified.identity,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == front else { throw ComputerDriverError.stale }
        let updatedID = try XCTUnwrap(updatedRow.split(separator: " ").first.map(String.init))
        let addition = "\nBring a coat."
        let append = try await driver.prepare(action: "append", id: updatedID, value: addition)
        XCTAssertTrue(append.detail.contains(addition.debugDescription))
        let appendStarted = ContinuousClock.now
        let added = try await driver.perform(append)
        let appendTime = appendStarted.duration(to: .now)
        XCTAssertEqual(added.changeVerified, true)
        let last = try await driver.observe(query: "AXTextArea")
        XCTAssertTrue(last.text.contains("value=" + ("A practice note for Sayzen." + addition).debugDescription))
        XCTAssertEqual(last.window.identity, identified.identity)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
        XCTAssertEqual(NSEvent.mouseLocation, editPointer)
        print("TextEdit background append and AX readback took \(appendTime)")
        if let scratch {
            input?.cancel()
            XCTAssertTrue(scratch.keptFocusAndInput)
            XCTAssertGreaterThan(scratch.characters, 0)
            print("Foreground editor accepted \(scratch.characters) characters during the two background edits and checks.")
        }
    }

    /// Route an actual window observation and then stop with a write awaiting approval.
    /// Only the test's own TextEdit process can be resolved. There is no model or network.
    private func cancelPendingEdit(pid: pid_t, driver: ComputerDriver, title: String, front: pid_t) async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        let session = fixture.session
        session.observeInput = true
        session.permitted = { AXIsProcessTrusted() }
        session.resolve = { request, captured in
            let target = try ComputerTarget.resolve(request, foreground: captured)
            guard target.pid == pid, target.background else { throw ComputerError.changed }
            return target
        }
        session.makeDriver = { _, _ in driver }
        fixture.automatic = nil
        let turn = try XCTUnwrap(ComputerTurn(session: session, operation: UUID(), conversation: UUID(),
                                             focus: session.focus(front), provider: "Offline test",
                                             vision: { _, _ in throw ComputerError.image }))
        let read = Task { await turn.route(ComputerTool.name, ["action": "observe", "background": true,
                                                               "app": "com.apple.TextEdit", "query": "AXTextArea"]) }
        for _ in 0..<100 where fixture.cards.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let card = try XCTUnwrap(fixture.cards.first)
        let subject = try XCTUnwrap(card["subject"] as? [String: Any])
        guard (subject["detail"] as? String)?.contains(title.debugDescription) == true else { throw ComputerError.changed }
        try await fixture.answer(try XCTUnwrap(card["requestId"] as? String), "allow_once")
        let result = await read.value
        let row = try XCTUnwrap(result?.components(separatedBy: "\n").first { $0.contains(" AXTextArea ") && $0.contains("replace") })
        let id = try XCTUnwrap(row.split(separator: " ").first.map(String.init))
        let pending = Task { await turn.route(ComputerTool.name, ["action": "replace", "query": "sample", "id": id, "value": "cancelled"]) }
        for _ in 0..<100 where fixture.cards.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let request = try XCTUnwrap(fixture.mcp.computerApprovalID(for: turn.operation))
        let start = ContinuousClock.now
        session.cancel()
        XCTAssertNil(fixture.mcp.computerApprovalID(for: turn.operation))
        let stopped = await pending.value
        XCTAssertTrue(stopped?.hasPrefix("Error:") == true)
        print("TextEdit pending edit cancellation took \(start.duration(to: .now))")
        do { try await fixture.answer(request, "allow_once"); XCTFail("A late click authorized the cancelled edit.") }
        catch MCPRuntimeError.unavailable {}
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
    }

    /// Two files with the same name and identical text in the same process. The AX
    /// window identity must still prevent a previously prepared action from running.
    private func switchDocument(app: NSRunningApplication, first: URL, driver: ComputerDriver,
                                original: ComputerWindow, data: Data, front: pid_t) async throws {
        let pid = app.processIdentifier
        let pending = try await driver.observe(query: "AXTextArea")
        let row = try XCTUnwrap(pending.text.components(separatedBy: "\n").first { $0.contains(" AXTextArea ") && $0.contains("select_all") })
        let id = try XCTUnwrap(row.split(separator: " ").first.map(String.init))
        let action = try await driver.prepare(action: "select_all", id: id)
        let folder = first.deletingLastPathComponent().appendingPathComponent("Second", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let second = folder.appendingPathComponent(first.lastPathComponent)
        try data.write(to: second, options: .withoutOverwriting)
        defer {
            try? FileManager.default.removeItem(at: second)
            _ = rmdir(folder.path)
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.allowsRunningApplicationSubstitution = false
        let opened = try await NSWorkspace.shared.open([second], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                                       configuration: config)
        guard opened.processIdentifier == pid else { throw XCTSkip("The second sample opened in another process.") }
        let root = ComputerAX(AXUIElementCreateApplication(pid))
        var fresh = ComputerDriver(pid: pid, background: true, live: { true })
        var other: ComputerWindow?
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(100))
            fresh = ComputerDriver(pid: pid, background: true, live: { true })
            if let window = try? await fresh.identify(), window.identity != original.identity { other = window; break }
        }
        guard let other, let identity = other.identity, other.title == original.title,
              let raw = try identity.attributes(["AXDocument"])["AXDocument"],
              let url = (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:)),
              url.resolvingSymlinksInPath() == second.resolvingSymlinksInPath() else {
            throw XCTSkip("A second, same-title window wasn't available.")
        }
        defer {
            if let list = try? root.attributes(["AXWindows"])["AXWindows"] as? [AnyObject], list.count == 2,
               list.allSatisfy({ item in
                   guard let window = ComputerAX(item), window == original.identity || window == identity else { return false }
                   return (try? window.attributes(["AXTitle"])["AXTitle"] as? String) == original.title
               }) { app.terminate() }
        }
        let before = try await fresh.observe(query: "AXTextArea")
        do { _ = try await driver.perform(action); XCTFail("An old action reached a different document.") }
        catch ComputerDriverError.window {}
        let after = try await fresh.observe(query: "AXTextArea")
        XCTAssertEqual(before.text.components(separatedBy: "selection=").last, after.text.components(separatedBy: "selection=").last)
        XCTAssertEqual(after.window.identity, identity)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
    }

}

/// A disposable first responder in the test process. Send input only to this text
/// view, never to whatever application happens to be in front. Skip if focus is denied.
@MainActor private final class ForegroundEditor {
    private let app = NSApplication.shared
    private let previousPolicy = NSApplication.shared.activationPolicy()
    private let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 460, height: 160),
                                  styleMask: [.titled], backing: .buffered, defer: false)
    private let editor = NSTextView()
    private var expected = ""
    private var lostFocus = false
    var characters: Int { expected.count }
    private var focused: Bool {
        app.isActive && window.isKeyWindow && window.firstResponder === editor &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
    }
    var keptFocusAndInput: Bool { !lostFocus && focused && editor.string == expected }

    func open() async throws {
        app.setActivationPolicy(.regular)
        if !app.isRunning { app.finishLaunching() }
        window.title = "Sayzen foreground input check"
        window.isReleasedWhenClosed = false
        window.contentView = editor
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate()
        window.makeFirstResponder(editor)
        for _ in 0..<30 {
            // XCTest is running the main queue without NSApplication.run().
            while let event = app.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { app.sendEvent(event) }
            if focused { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw XCTSkip("The test window did not gain keyboard focus.")
    }

    func startTyping() -> Task<Void, Never> {
        Task {
            for character in "Shopping list: apples, milk and coffee." {
                guard !Task.isCancelled else { return }
                guard keptFocusAndInput else { lostFocus = true; return }
                editor.insertText(String(character), replacementRange: editor.selectedRange())
                expected.append(character)
                do { try await Task.sleep(for: .milliseconds(12)) } catch { return }
            }
        }
    }

    func close() {
        window.close()
        app.setActivationPolicy(previousPolicy)
    }
}

/// Opt-in local foreground walkthrough. This intentionally brings a new TextEdit instance
/// forward and leaves the edited sample there. It never grants permissions or contacts a model.
@MainActor final class ComputerForegroundTextEditTests: XCTestCase {
    func testGuideFormatCorrectAndVerifySample() async throws {
        guard ProcessInfo.processInfo.environment["SAYZEN_TEXTEDIT_FOREGROUND_REAL"] == "1" else {
            throw XCTSkip("Set SAYZEN_TEXTEDIT_FOREGROUND_REAL=1 to open and format a disposable foreground document.")
        }
        guard AXIsProcessTrusted(), NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty else {
            throw XCTSkip("Accessibility must already be available and TextEdit must be closed.")
        }
        _ = NSApplication.shared
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["-ApplePersistenceIgnoreState", "YES"]
        var practice = try await ComputerPractice.open(configuration: configuration)
        let target = ComputerTarget(pid: practice.pid, name: "TextEdit", bundle: "com.apple.TextEdit", background: false)
        let permit = ComputerPermit(), guide = ComputerGuide()
        defer { guide.hide(); permit.revoke() }
        func id(_ result: ComputerSnapshot, containing role: String, allowing action: String) throws -> String {
            let rows = result.text.components(separatedBy: "\n").filter { $0.contains(" " + role + " ") && $0.contains(action) }
            guard rows.count == 1 else { throw ComputerDriverError.unsupported }
            return try XCTUnwrap(rows[0].split(separator: " ").first.map(String.init))
        }
        let pointer = NSEvent.mouseLocation
        let started = ContinuousClock.now
        let driver = ComputerDriver(pid: practice.pid, background: false, live: { permit.live })
        let window = try await driver.identify()
        guard practice.matches(target, window) else { throw ComputerDriverError.window }
        let controls = try await driver.observe(query: "font size")
        let box = try id(controls, containing: "AXComboBox", allowing: "point")
        let point = try await driver.prepare(action: "point", id: box)
        let marked = try await driver.perform(point)
        XCTAssertNil(marked.changeVerified)
        let frame = try XCTUnwrap(marked.highlight)
        XCTAssertFalse(frame.isEmpty)
        XCTAssertTrue(window.frame.contains(frame))
        XCTAssertNotNil(marked.highlightReference)
        try guide.show(marked, pid: practice.pid)
        print("TextEdit observation and highlight took \(started.duration(to: .now))")
        XCTAssertFalse(practice.advance(marked))
        XCTAssertEqual(practice.step, "change")
        try await Task.sleep(for: .milliseconds(750))
        guide.hide()
        let original = MenuStrings(language: "en")["computer.sample_text"]
        let exerciseInput = ProcessInfo.processInfo.environment["SAYZEN_TEXTEDIT_INPUT_REAL"] == "1"
        if exerciseInput {
            let scene = try await driver.observe(query: "AXTextArea")
            guard await practice.visible(), scene.text.contains("value=" + original.debugDescription) else { throw ComputerDriverError.window }
            let field = try id(scene, containing: "AXTextArea", allowing: "shortcut")
            let action = try await driver.prepare(action: "shortcut", id: field, value: "command+a")
            let start = ContinuousClock.now
            let selected = try await driver.perform(action)
            XCTAssertEqual(selected.changeVerified, true)
            print("TextEdit Select All shortcut and readback took \(start.duration(to: .now))")
        }
        for size in [20, 16] {
            // Real corrections make a new driver and observe again. Never act on another
            // document even if it has the same title or is another copy of the sample.
            let current = ComputerDriver(pid: practice.pid, background: false, live: { permit.live })
            guard await practice.visible(), try await current.identify() == window else { throw ComputerDriverError.window }
            let observed = try await current.observe(query: "AXTextArea")
            guard observed.text.contains("value=" + original.debugDescription) else { throw ComputerDriverError.stale }
            let field = try id(observed, containing: "AXTextArea", allowing: "format_all")
            let plan = try await current.prepare(action: "format_all", id: field, value: String(size))
            guard plan.detail.contains(original.debugDescription), plan.detail.contains(String(size)) else { throw ComputerDriverError.stale }
            let start = ContinuousClock.now
            let changed = try await current.perform(plan)
            XCTAssertEqual(changed.changeVerified, true)
            XCTAssertEqual(changed.fontSize, size)
            XCTAssertEqual(changed.window.identity, window.identity)
            XCTAssertEqual(practice.advance(changed), size == 16)
            XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, practice.pid)
            XCTAssertEqual(NSEvent.mouseLocation, pointer)
            print("TextEdit format and attributed readback at \(size) pt took \(start.duration(to: .now))")
        }
        if ProcessInfo.processInfo.environment["SAYZEN_TEXTEDIT_PICTURE_REAL"] == "1" {
            guard CGPreflightScreenCaptureAccess(), await practice.visible() else {
                throw XCTSkip("The sample needs to be visible and Screen Recording already available.")
            }
            let checked = try await driver.checkWindow()
            XCTAssertEqual(checked.identity, window.identity)
            let started = ContinuousClock.now
            let picture = try await ComputerPicture.capture(pid: practice.pid, window: checked, driver: driver, permit: permit)
            XCTAssertEqual(picture.mediaType, "image/jpeg")
            XCTAssertNotNil(NSImage(data: picture.data))
            print("TextEdit window capture and identity checks took \(started.duration(to: .now))")
        }
        guard exerciseInput else { return }
        // Move a full selection out of the way using a verified append, then exercise insertion
        // at the caret. Add enough content to get a real vertical scrollbar in the sample.
        let rows = String(repeating: "\nCheck the tide", count: 100)
        for (action, input) in [("append", "\nChecklist"), ("type", rows)] {
            let scene = try await driver.observe(query: "AXTextArea")
            let expected = original + (action == "type" ? "\nChecklist" : "")
            guard await practice.visible(), scene.text.contains("value=" + expected.debugDescription) else { throw ComputerDriverError.window }
            let field = try id(scene, containing: "AXTextArea", allowing: action)
            let plan = try await driver.prepare(action: action, id: field, value: input)
            let start = ContinuousClock.now
            let edited = try await driver.perform(plan)
            XCTAssertEqual(edited.changeVerified, true)
            print("TextEdit \(action) and readback took \(start.duration(to: .now))")
        }
        let scroll = try await driver.observe(query: "AXScrollArea")
        let area = try id(scroll, containing: "AXScrollArea", allowing: "directions=")
        let direction = scroll.text.contains("directions=up") ? "up" : "down"
        let plan = try await driver.prepare(action: "scroll", id: area, value: direction)
        let start = ContinuousClock.now
        let moved = try await driver.perform(plan)
        XCTAssertEqual(moved.changeVerified, true)
        XCTAssertEqual(moved.window.identity, window.identity)
        XCTAssertEqual(NSEvent.mouseLocation, pointer)
        print("TextEdit scroll and readback took \(start.duration(to: .now))")

        // An overflowing document can change its AX frame on every point of a size change.
        // Use the original text-area reference to check every character independently.
        let expected = original + "\nChecklist" + rows
        let range = NSRange(location: 0, length: expected.utf16.count)
        let document = try await driver.observe(query: "AXTextArea")
        let node = try id(document, containing: "AXTextArea", allowing: "point")
        let locate = try await driver.prepare(action: "point", id: node)
        let result = try await driver.perform(locate)
        let reference = try XCTUnwrap(result.highlightReference)
        let initial = try reference.fontSizes(in: range, expected: expected)
        guard initial.allSatisfy({ $0 == 16 }), initial.count == range.length else { throw ComputerDriverError.font_unverified }
        for size in [20, 16] {
            guard await practice.visible(), try await driver.identify() == window else { throw ComputerDriverError.window }
            let current = try await driver.observe(query: "AXTextArea")
            let area = try id(current, containing: "AXTextArea", allowing: "format_all")
            let resize = try await driver.prepare(action: "format_all", id: area, value: String(size))
            let start = ContinuousClock.now
            let changed = try await driver.perform(resize)
            XCTAssertEqual(changed.fontSize, size)
            let verified = try reference.fontSizes(in: range, expected: expected)
            XCTAssertEqual(verified.count, range.length)
            XCTAssertTrue(verified.allSatisfy { $0 == Double(size) })
            print("TextEdit overflowing document at \(size) pt and independent readback took \(start.duration(to: .now))")
        }
    }
}
