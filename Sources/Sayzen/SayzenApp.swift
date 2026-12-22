import AppKit
import AVFoundation
import ApplicationServices
import Carbon

enum LaunchMode: Equatable {
    case app
    case mcp(URL)
    #if SAYZEN_DIAGNOSTICS
    case promptCacheDiagnostic(URL)
    #endif

    static func parse(_ arguments: [String]) -> LaunchMode {
        if arguments.count >= 2, arguments[1] == NotesAgentAccess.argument {
            var socket = NotesAgentAccess.defaultSocket
            if let index = arguments.firstIndex(of: "--socket"), arguments.indices.contains(index + 1) { socket = URL(fileURLWithPath: arguments[index + 1]) }
            return .mcp(socket)
        }
        #if SAYZEN_DIAGNOSTICS
        if let index = arguments.firstIndex(of: "--verify-prompt-cache"), arguments.indices.contains(index + 1) {
            return .promptCacheDiagnostic(URL(fileURLWithPath: arguments[index + 1]))
        }
        #endif
        return .app
    }
}

@main struct SayzenApp {
    @MainActor static func main() {
        #if DEBUG && SAYZEN_MEET_LAB
        if CommandLine.arguments.dropFirst().first == "--meet-lab" {
            Task { @MainActor in exit(await MeetLab.run()) }
            dispatchMain()
        }
        #endif
        let mode = LaunchMode.parse(ProcessInfo.processInfo.arguments)
        // The notes MCP server never starts the app or opens windows.
        if case .mcp(let socket) = mode { exit(NotesMCPServer.run(socket: socket)) }
        let application = NSApplication.shared
        #if SAYZEN_DIAGNOSTICS
        if case .promptCacheDiagnostic(let report) = mode {
            application.setActivationPolicy(.prohibited)
            Task { @MainActor in
                let status = await PromptCacheDiagnostic.run(report: report)
                fflush(stdout)
                exit(status)
            }
            application.run()
            return
        }
        #endif
        // Sayzen's windows are single pages; the Window menu offers no tabs.
        NSWindow.allowsAutomaticWindowTabbing = false
        let delegate = SayzenDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
        withExtendedLifetime(delegate) { }
    }
}

@MainActor final class SayzenDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var responsiveness: NSObjectProtocol?
    private var coordinator: WebCoordinator!
    private var statusItem: NSStatusItem?
    private var microphoneMenu: NSMenu?
    private var trayMenu: NSMenu?
    private var annotateItem: NSMenuItem?
    private var dictateItem: NSMenuItem?
    private var talkItem: NSMenuItem?
    private var recentMenu: NSMenu?
    private var lastAppliedDockVisibility: Bool?
    /// Closing the main window takes Sayzen out of the Dock; it keeps working from the menu bar.
    private var mainWindowOpen = true
    private var updater: AppUpdater?
    func applicationDidFinishLaunching(_ notification: Notification) {
        // A voice app reacts to a key press at any moment: keep App Nap from delaying its timers and
        // windows while it sits in the background. The Mac can still sleep.
        responsiveness = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                               reason: "Sayzen listens for dictation shortcuts")
        // Earlier builds sent provider and Google requests through the shared session, which kept their answers in
        // the app's cache folder. Nothing private goes through it now; what it saved before is removed.
        URLCache.shared.removeAllCachedResponses()
        // Updates only in the packaged app; a build run from the command line has no bundle to replace.
        if Bundle.main.bundleURL.pathExtension == "app" { updater = AppUpdater(); IconRefresh.afterUpdate() }
        let model = AppModel()
        coordinator = WebCoordinator(model: model)
        installMenus()
        coordinator.onApplicationPreferences = { [weak self] in self?.applyApplicationPreferences($0) }
        coordinator.onMainWindowVisibility = { [weak self] open in
            guard let self else { return }
            self.mainWindowOpen = open; self.applyApplicationPreferences(self.coordinator.backend.settings)
        }
        coordinator.checkForUpdates = { [weak self] in self?.updater?.checkNow() }
        coordinator.installUpdate = { [weak self] in self?.updater?.install() }
        updater?.showWindow = { [weak coordinator] in coordinator?.showMain() }
        coordinator.updateStatus = { [weak self] in (self?.updater?.availability.status ?? .none).payload }
        updater?.availability.onChange = { [weak coordinator] status in coordinator?.main.emit("update-status-changed", status.payload) }
        applyApplicationPreferences(coordinator.backend.settings)
        coordinator.showMain()
        // First launch explains each permission before the person chooses it in onboarding.
    }
    func applicationDidBecomeActive(_ notification: Notification) { coordinator?.backend.followLoginItem() }
    func applicationDidHide(_ notification: Notification) { coordinator?.applicationHidden() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { coordinator?.showMain(); return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { coordinator?.shutdown() }
    /// The words on every native menu item, by key, so a change of interface language relabels them in place.
    private var menuStrings = MenuStrings(language: "en")
    private var labelled: [(item: NSMenuItem, key: String)] = []
    @discardableResult private func item(_ menu: NSMenu, _ key: String, _ action: Selector?, _ keyEquivalent: String = "",
                                         modifiers: NSEvent.ModifierFlags = .command, own: Bool = false) -> NSMenuItem {
        let item = menu.addItem(withTitle: menuStrings[key], action: action, keyEquivalent: keyEquivalent)
        item.keyEquivalentModifierMask = modifiers
        if own { item.target = self }
        labelled.append((item, key))
        return item
    }
    private func submenu(_ bar: NSMenu, _ key: String?) -> NSMenu {
        let holder = NSMenuItem(), menu = NSMenu(title: key.map { menuStrings[$0] } ?? "Sayzen")
        holder.submenu = menu; bar.addItem(holder)
        if let key { labelled.append((holder, key)) }
        return menu
    }
    /// Relabels the menus when the interface language changes.
    private func localizeMenus(_ settings: [String: Any]) {
        let language = MenuStrings.language(setting: settings["ui_language"] as? String)
        guard language != menuStrings.language else { return }
        menuStrings = MenuStrings(language: language)
        for (item, key) in labelled {
            item.title = menuStrings[key]
            item.submenu?.title = menuStrings[key]
        }
    }

    private func installMenus() {
        menuStrings = MenuStrings(language: MenuStrings.language(setting: coordinator.backend.settings["ui_language"] as? String))
        let menu = NSMenu()
        let app = submenu(menu, nil)
        item(app, "about", #selector(about), own: true)
        item(app, "updates", #selector(checkForUpdates), own: true)
        app.addItem(.separator())
        item(app, "settings", #selector(settings), ",", own: true)
        app.addItem(.separator())
        let services = NSMenu(title: menuStrings["services"])
        item(app, "services", nil).submenu = services
        NSApplication.shared.servicesMenu = services
        app.addItem(.separator())
        item(app, "hide", #selector(NSApplication.hide(_:)), "h")
        item(app, "hide_others", #selector(NSApplication.hideOtherApplications(_:)), "h", modifiers: [.command, .option])
        item(app, "show_all", #selector(NSApplication.unhideAllApplications(_:)))
        app.addItem(.separator())
        item(app, "quit", #selector(NSApplication.terminate(_:)), "q")

        let file = submenu(menu, "file")
        item(file, "close_window", #selector(NSWindow.performClose(_:)), "w")
        let closeAll = item(file, "close_all", #selector(closeAllWindows), "w", modifiers: [.command, .option], own: true)
        closeAll.isAlternate = true

        let edit = submenu(menu, "edit")
        item(edit, "undo", Selector(("undo:")), "z")
        item(edit, "redo", Selector(("redo:")), "z", modifiers: [.command, .shift])
        edit.addItem(.separator())
        item(edit, "cut", #selector(NSText.cut(_:)), "x")
        item(edit, "copy", #selector(NSText.copy(_:)), "c")
        item(edit, "paste", #selector(NSText.paste(_:)), "v")
        item(edit, "paste_plain", #selector(NSTextView.pasteAsPlainText(_:)), "v", modifiers: [.command, .option, .shift])
        item(edit, "delete", #selector(NSText.delete(_:)))
        item(edit, "select_all", #selector(NSText.selectAll(_:)), "a")

        // Each screen of the main window, in the sidebar's order and with its numbers (`navGroups` in
        // web/src/app/navigation.tsx; keep the two the same); Settings is ⌘, in the Sayzen menu.
        let view = submenu(menu, "view")
        for (index, screen) in ["home", "notes", "agents", "dictionary", "snippets", "formatting", "commands", "history", "insights"].enumerated() {
            let entry = item(view, "screens.\(screen)", #selector(openScreen(_:)), "\(index + 1)", own: true)
            entry.representedObject = screen
        }
        view.addItem(.separator())
        item(view, "full_screen", #selector(NSWindow.toggleFullScreen(_:)), "f", modifiers: [.command, .control])

        let window = submenu(menu, "window")
        item(window, "minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        item(window, "zoom", #selector(NSWindow.performZoom(_:)))
        window.addItem(.separator())
        item(window, "main_window", #selector(open), "0", own: true)
        window.addItem(.separator())
        item(window, "front", #selector(NSApplication.arrangeInFront(_:)))

        let help = submenu(menu, "help")
        item(help, "help_docs", #selector(openHelp), own: true)
        item(help, "whats_new", #selector(openWhatsNew), own: true)
        NSApplication.shared.mainMenu = menu; NSApplication.shared.windowsMenu = window; NSApplication.shared.helpMenu = help

        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let trayImage = Bundle.main.url(forResource: "TrayIcon", withExtension: "png").flatMap(NSImage.init(contentsOf:))
        trayImage?.size = NSSize(width: 22, height: 22); trayImage?.isTemplate = true
        status.button?.image = trayImage
        status.button?.toolTip = "Sayzen"
        let tray = NSMenu()
        // Sayzen lives here while its window is closed: dictate, talk to it, or have it look around now. Dictating from
        // here records until the same item (or the dictation key) stops it.
        let dictation = item(tray, "tray.dictate", #selector(dictate), own: true)
        dictation.identifier = NSUserInterfaceItemIdentifier("dictate"); dictateItem = dictation
        let talk = item(tray, "tray.talk", #selector(talk), own: true)
        talk.identifier = NSUserInterfaceItemIdentifier("talk"); talkItem = talk
        item(tray, "tray.pulse_now", #selector(pulseNow), own: true).identifier = NSUserInterfaceItemIdentifier("pulse_now")
        // Annotate: record the screen while drawing on it and talking; while it records, the same item stops it.
        let annotate = item(tray, "tray.annotate", #selector(annotate), own: true)
        annotate.identifier = NSUserInterfaceItemIdentifier("annotate"); annotateItem = annotate
        tray.delegate = self; trayMenu = tray
        tray.addItem(.separator())
        // The newest dictations, listed when the submenu opens; choosing one copies it.
        let recent = item(tray, "tray.recent", nil)
        recent.identifier = NSUserInterfaceItemIdentifier("recent")
        let recentList = NSMenu(title: menuStrings["tray.recent"]); recentList.delegate = self
        recent.submenu = recentList; recentMenu = recentList
        let microphone = item(tray, "tray.microphone", nil)
        microphone.identifier = NSUserInterfaceItemIdentifier("mic_submenu")
        let inputs = NSMenu(title: menuStrings["tray.microphone"]); inputs.delegate = self
        microphone.submenu = inputs; microphoneMenu = inputs
        // The inputs are listed when the menu opens (menuNeedsUpdate). Listing them here would start Core Audio on the
        // main thread before the window shows.
        rebuildMicrophoneMenu(inputs, listingDevices: false)
        tray.addItem(.separator())
        item(tray, "tray.show", #selector(open), own: true).identifier = NSUserInterfaceItemIdentifier("show")
        item(tray, "settings", #selector(settings), own: true).identifier = NSUserInterfaceItemIdentifier("settings")
        tray.addItem(.separator())
        item(tray, "updates", #selector(checkForUpdates), own: true).identifier = NSUserInterfaceItemIdentifier("updates")
        tray.addItem(.separator())
        item(tray, "tray.quit", #selector(NSApplication.terminate(_:))).identifier = NSUserInterfaceItemIdentifier("quit")
        status.menu = tray; statusItem = status
    }
    @objc private func checkForUpdates() { updater?.checkNow() }
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === microphoneMenu { rebuildMicrophoneMenu(menu) }
        if menu === trayMenu {
            annotateItem?.title = menuStrings[coordinator.annotateRecording ? "tray.annotate_stop" : "tray.annotate"]
            // Don't let a Stop item turn into Start if a reply finishes while the menu is open.
            let controlling = coordinator.computer.active != nil
            let listening = coordinator.conversation?.isActive == true
            talkItem?.title = menuStrings[controlling ? "tray.computer_stop" : listening ? "tray.talk_stop" : "tray.talk"]
            talkItem?.action = controlling ? #selector(stopComputer) : listening ? #selector(stopListening) : #selector(talk)
            let dictating = coordinator.model.voiceSession.capturing && coordinator.model.mode == .dictation
            dictateItem?.title = menuStrings[dictating ? "tray.dictate_stop" : "tray.dictate"]
        }
        if menu === recentMenu { rebuildRecentMenu(menu) }
    }
    private func rebuildRecentMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let recent = RecentDictations.items(coordinator.model.history)
        if recent.isEmpty { menu.addItem(withTitle: menuStrings["tray.recent_none"], action: nil, keyEquivalent: "").isEnabled = false }
        for entry in recent {
            let item = menu.addItem(withTitle: entry.title, action: #selector(copyRecent(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = entry.text
            item.identifier = NSUserInterfaceItemIdentifier("recent::" + entry.id.uuidString)
        }
        menu.addItem(.separator())
        let history = menu.addItem(withTitle: menuStrings["tray.history"], action: #selector(openHistory), keyEquivalent: "")
        history.target = self; history.identifier = NSUserInterfaceItemIdentifier("history")
    }
    @objc private func copyRecent(_ item: NSMenuItem) {
        guard let text = item.representedObject as? String else { return }
        coordinator.model.copyText(text)
        coordinator.toast.present(ToastNotice(kind: "copied", id: "copied"))
    }
    @objc private func openHistory() { coordinator.openScreen("history") }
    private func rebuildMicrophoneMenu(_ menu: NSMenu, listingDevices: Bool = true) {
        menu.removeAllItems()
        let settings = coordinator.backend.settings
        let selection = MicrophoneSelection.from(settings: settings)
        let automatic = selection == .system
        let selected: String? = { if case .device(let uid) = selection { return uid }; return nil }()
        let systemName = listingDevices ? MicrophoneDevices.systemInputName() : nil
        let defaultInput = menu.addItem(withTitle: systemName.map { menuStrings["tray.system_default_named", values: ["name": $0]] } ?? menuStrings["tray.system_default"], action: #selector(selectMicrophone(_:)), keyEquivalent: "")
        defaultInput.identifier = NSUserInterfaceItemIdentifier("mic::system")
        defaultInput.target = self; defaultInput.representedObject = ["id": "", "name": "System Default"]
        defaultInput.state = automatic ? .on : .off
        for device in listingDevices ? MicrophoneDevices.list(includeVirtual: settings["show_virtual_microphones"] as? Bool ?? false) : [] {
            guard let id = device["id"] as? String, let name = device["name"] as? String else { continue }
            let item = menu.addItem(withTitle: name, action: #selector(selectMicrophone(_:)), keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier("mic::" + id)
            item.target = self; item.representedObject = ["id": id, "name": name]
            item.state = !automatic && selected == id ? .on : .off
        }
    }
    @objc private func selectMicrophone(_ item: NSMenuItem) {
        guard let device = item.representedObject as? [String: String], let id = device["id"] else { return }
        let intent: [String: Any] = id.isEmpty ? ["type": "select_system_microphone"] : ["type": "select_static_microphone", "reference": id, "name": device["name"] ?? ""]
        Task {
            do { _ = try await coordinator.backend.invoke("update_settings_intent", ["intent": intent]) }
            catch { NSApplication.shared.presentError(error) }
        }
    }
    private func applyApplicationPreferences(_ settings: [String: Any]) {
        localizeMenus(settings)
        statusItem?.isVisible = settings["show_in_topbar"] as? Bool ?? true
        let showInDock = settings["show_in_dock"] as? Bool != false && mainWindowOpen
        guard lastAppliedDockVisibility != showInDock else { return }
        // Out of the Dock, ⌘H can't bring windows back, so they don't hide; back in it, they hide as usual again.
        NSApplication.shared.windows.forEach { $0.canHide = showInDock }
        var process = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: UInt32(kCurrentProcess))
        TransformProcessType(&process, showInDock ? ProcessApplicationTransformState(kProcessTransformToForegroundApplication) : ProcessApplicationTransformState(kProcessTransformToUIElementApplication))
        lastAppliedDockVisibility = showInDock
    }
    @objc private func open() { coordinator.showMain() }
    @objc private func talk() { coordinator.toggleConversation() }
    @objc private func stopComputer() { coordinator.stopComputer() }
    @objc private func stopListening() {
        if coordinator.conversation?.isActive == true { coordinator.toggleConversation() }
    }
    @objc private func pulseNow() { coordinator.pulseNowFromMenu() }
    @objc private func annotate() { coordinator.toggleAnnotate() }
    @objc private func closeAllWindows() { NSApplication.shared.windows.filter(\.canBecomeMain).forEach { $0.performClose(nil) } }
    @objc private func settings() { coordinator.openSettings() }
    @objc private func openScreen(_ item: NSMenuItem) { if let screen = item.representedObject as? String { coordinator.openScreen(screen) } }
    @objc private func openHelp() { NSWorkspace.shared.open(URL(string: "https://sayzen-app.vercel.app/docs")!) }
    @objc private func openWhatsNew() { NSWorkspace.shared.open(URL(string: "https://github.com/edgetr/Sayzen/releases")!) }
    @objc private func dictate() { coordinator.toggleDictationFromMenu() }
    @objc private func command() { coordinator.model.toggleRecording(mode: .assistant) }
    @objc private func about() { NSApplication.shared.orderFrontStandardAboutPanel(nil) }
}
