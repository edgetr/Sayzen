import AppKit

/// Practice stays with the document so the next thing to say is still visible after Settings
/// is covered. It advances on verified native actions, never on the model claiming success.
struct ComputerPractice {
    let pid: pid_t
    let filename: String
    var step = "show"
    private(set) var reference: ComputerAX?

    init(pid: pid_t, filename: String) {
        self.pid = pid
        self.filename = filename
    }

    func matches(_ app: ComputerTarget, _ window: ComputerWindow) -> Bool {
        app.pid == pid && !app.background && matchesTitle(window.title) && reference == window.identity
    }

    func matchesTitle(_ title: String) -> Bool {
        title == filename || title == (filename as NSString).deletingPathExtension
    }

    /// Read only window identity, never the document contents. If another TextEdit document
    /// takes over after opening the sample, don't even read its title.
    private func focusedSample(expectedURL: URL? = nil) async -> ComputerAX? {
        guard !Task.isCancelled, AXIsProcessTrusted(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        let root = ComputerAX(AXUIElementCreateApplication(pid))
        guard let app = try? root.attributes(["AXFocusedWindow", "AXMainWindow"]),
              let window = ComputerAX(app["AXFocusedWindow"]), window.belongs(to: pid),
              ComputerAX(app["AXMainWindow"]) == window, reference == nil || reference == window,
              let fields = try? window.attributes(["AXTitle", "AXRole", "AXSubrole", "AXMinimized", "AXSheets"]),
              fields["AXRole"] as? String == "AXWindow", fields["AXSubrole"] as? String == "AXStandardWindow",
              fields["AXMinimized"] as? Bool != true, (fields["AXSheets"] as? [AnyObject] ?? []).isEmpty,
              matchesTitle(fields["AXTitle"] as? String ?? "") else { return nil }
        if let expectedURL, let document = try? window.attributes(["AXDocument"])["AXDocument"] {
            let url = (document as? URL) ?? (document as? String).flatMap(URL.init(string:))
            guard let url, url.isFileURL,
                  url.standardizedFileURL.resolvingSymlinksInPath() == expectedURL.standardizedFileURL.resolvingSymlinksInPath() else { return nil }
        }
        return window
    }

    func visible() async -> Bool {
        guard let reference else { return false }
        return await focusedSample() == reference
    }

    mutating func advance(_ result: ComputerSnapshot) -> Bool {
        if result.pointsAtFontSize { step = "change" }
        if let size = result.fontSize { step = "correct"; return size == 16 }
        return false
    }

    @MainActor static func shortcut(_ raw: [String: Any]?) -> String {
        guard let raw, let binding = NativeHotkeyBinding(dictionary: raw) else { return "" }
        let display = NativeHotkeys.bindingDisplay(raw)
        let keys = (display[1] as? [String] ?? []) + [display[0] as? String ?? ""]
        return MenuStrings(language: "en")[binding.isDoubleTap ? "computer.twice" : "computer.press", values: ["keys": keys.joined(separator: " ")]]
    }

    @MainActor static func open(configuration: NSWorkspace.OpenConfiguration = .init()) async throws -> ComputerPractice {
        let words = MenuStrings(language: "en")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // Remove only an empty directory on preparation failure. Once handed to TextEdit
        // the file belongs to the person, even if the app takes too long to present it.
        defer { _ = rmdir(directory.path) }
        let filename = words["computer.sample_name"] + " " + String(UUID().uuidString.prefix(6)) + ".rtf"
        let url = directory.appendingPathComponent(filename)
        let contents = NSAttributedString(string: words["computer.sample_text"], attributes: [.font: NSFont.systemFont(ofSize: 13)])
        let data = try contents.data(from: NSRange(location: 0, length: contents.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        try data.write(to: url, options: .withoutOverwriting)
        let editor = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        configuration.addsToRecentItems = false
        configuration.allowsRunningApplicationSubstitution = false
        let app = try await NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: configuration)
        guard app.bundleIdentifier == "com.apple.TextEdit" else { throw ComputerError.target }
        var sample = ComputerPractice(pid: app.processIdentifier, filename: filename)
        // The app can have a focused AX window before Launch Services has finished
        // registering it as a regular app. Wait for the same identity the driver requires.
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            guard !app.isTerminated else { throw ComputerError.changed }
            if let running = NSRunningApplication(processIdentifier: sample.pid),
               running == app, running.activationPolicy == .regular, !running.isHidden,
               let window = await sample.focusedSample(expectedURL: url) {
                sample.reference = window
                return sample
            }
            try await Task.sleep(for: .milliseconds(120))
        }
        throw ComputerError.changed
    }
}

extension WebCoordinator {
    func configureComputer() {
        model.computer = computer
        model.onComputerStop = { [weak self] in
            guard let self else { return }
            self.stopComputer()
            if self.conversation?.phase == .paused { self.conversation?.dismiss() }
        }
        computer.changed = { [weak self] in self?.scheduleSynchronization() }
        computer.guide.color = { [weak self] in
            self.flatMap { NSColor(cgColor: $0.annotateInkColor) } ?? .controlAccentColor
        }
        computer.attended = { [weak self] turn in self?.computerAttended(turn) == true }
        computer.didObserve = { [weak self] app, result in
            guard let self, var sample = self.practice, sample.matches(app, result.window) else { return }
            if sample.advance(result) { self.closePractice() }
            else { self.practice = sample; self.scheduleSynchronization() }
        }
    }

    var practiceSnapshot: [String: Any]? {
        guard let practice else { return nil }
        let binding = (backend.settings["hotkeys"] as? [String: Any])?["persistent_command"] as? [String: Any]
        return ["step": practice.step, "shortcut": hotkeys.isAvailable(.persistentCommand) ? ComputerPractice.shortcut(binding) : ""]
    }

    func closePractice() {
        practiceExpiry?.cancel()
        practiceExpiry = nil
        practice = nil
        scheduleSynchronization()
    }

    private func requirePracticeReady() throws {
        guard computer.enabled, model.allowsSystemIntegration, model.providerHasKey(model.assistantModel().provider) else {
            throw ComputerError.unavailable
        }
        guard AXIsProcessTrusted() else { throw ComputerError.access }
        guard !model.phase.isBusy, conversation?.isActive != true, !annotateOnScreen,
              !listeningConditions.screenLocked, !listeningConditions.screensAsleep,
              computer.active == nil, !mcp.hasPendingApproval(outside: []), agents.permissionSummary == nil else {
            throw ComputerError.blocked
        }
    }

    private func openPractice() async throws {
        guard !openingPractice else { throw ComputerError.blocked }
        try requirePracticeReady()
        let previousTurn = model.currentTurnID
        openingPractice = true
        defer { openingPractice = false }
        loadBackgroundSurfaces()
        closePractice()
        let sample = try await ComputerPractice.open()
        guard computer.enabled, !Task.isCancelled, !shuttingDown else { return }
        // A finished Command can still be on screen, with its previous document pinned
        // for corrections. Start practice fresh, without dismissing work begun during launch.
        try requirePracticeReady()
        guard model.currentTurnID == previousTurn else { throw ComputerError.blocked }
        if model.mode == .assistant && (model.phase == .answer || model.phase == .error) { model.cancel() }
        if conversation?.phase == .ended { conversation?.dismiss() }
        practice = sample
        scheduleSynchronization()
        practiceExpiry = Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(120)
            while ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                guard await sample.visible() else { break }
            }
            guard !Task.isCancelled, self?.practice?.filename == sample.filename else { return }
            self?.closePractice()
        }
    }

    func stopComputer() {
        let turn = computer.active?.operation
        computer.clearDrawings()
        computer.cancel()
        if let turn {
            if conversation?.currentTurn == turn { conversation?.dismiss() }
            if model.currentTurnID == turn.uuidString { model.cancel() }
        }
        closePractice()
    }

    static let computerMainCommands = ["computer_status", "computer_set_enabled", "computer_try"]
    static let computerIslandCommands = ["computer_stop", "computer_practice_start", "computer_practice_close"]

    func invokeComputer(_ name: String, _ args: [String: Any], surface: WebSurface) async throws -> Any {
        if Self.computerIslandCommands.contains(name) {
            guard surface === command else { throw LocalCommandError(message: ComputerError.blocked.localizedDescription, code: "forbidden") }
            switch name {
            case "computer_stop": stopComputer()
            case "computer_practice_close": closePractice()
            default:
                guard let sample = practice, computer.enabled, !model.phase.isBusy, conversation?.isActive != true else { return false }
                let visible = await sample.visible()
                guard practice?.filename == sample.filename, !Task.isCancelled, !shuttingDown else { return false }
                guard visible, computer.enabled, NSWorkspace.shared.frontmostApplication?.processIdentifier == sample.pid else {
                    closePractice()
                    return false
                }
                startConversation()
                return conversation?.isListening == true
            }
            return true
        }
        guard surface === main else { throw LocalCommandError(message: ComputerError.blocked.localizedDescription, code: "forbidden") }
        if name == "computer_set_enabled" {
            guard let flag = args["enabled"], CFGetTypeID(flag as CFTypeRef) == CFBooleanGetTypeID(),
                  let enabled = flag as? Bool else { throw ComputerError.invalid }
            if !enabled { stopComputer() }
            try backend.setComputerEnabled(enabled, screenAllowed: computer.screenAllowed())
        } else if name == "computer_try" { try await openPractice() }
        return ["enabled": computer.enabled, "accessibility": AXIsProcessTrusted(), "screen": CGPreflightScreenCaptureAccess(),
                "ready": model.providerHasKey(model.assistantModel().provider)]
    }
}
