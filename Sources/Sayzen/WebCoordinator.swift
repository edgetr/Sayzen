import AppKit
import Combine
import Foundation
import AVFoundation

private final class VoiceWebPanel: NSPanel {
        override var isKeyWindow: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor final class WebCoordinator: NSObject, NSWindowDelegate {
    let model: AppModel
    let backend: AppBackend
    let mcp: MCPRuntime
    let computer: ComputerSession
    var practice: ComputerPractice? { get { computer.practice } set { computer.practice = newValue } }
    var practiceExpiry: Task<Void, Never>?
    var openingPractice = false
    let builtins: BuiltinTools
    let agents: AgentRuntime
    let hotkeys = NativeHotkeys()
    private let backgroundAudio = BackgroundAudio(queue: AudioGraphQueue.shared)
    private let microphoneMonitor = MicrophoneMonitor()
    /// Tells Settings when macOS's input changes or a microphone comes or goes. Recordings read the input as they start.
    private var microphoneChanges: MicrophoneChangeObserver?
    private let interactionSounds = InteractionSoundPlayer()
    private var interactionSoundPolicy = InteractionSoundPolicy()
    /// Sayzen's first use of Core Audio in a launch waits for the main page (`openCoreAudio`). It makes macOS
    /// reconfigure every audio device on the Mac, seconds of work with a Bluetooth headset connected; WebKit's GPU
    /// process, which draws every page, starts at the same moment and waits behind it, and WebKit kills one that hasn't
    /// answered in 3 s. The window then showed only its native glass, without a page, for half a minute.
    private(set) var coreAudioOpen = false
    /// Opens Core Audio anyway should the main page never finish loading.
    private var coreAudioFallback: Task<Void, Never>?
    private var launchCheckTask: Task<Void, Never>?
    private var presentationAnchors = RecordingPresentationAnchors()
    private(set) var shuttingDown = false
    private var microphoneMonitorTask: Task<Void, Never>?
    private var microphoneMonitorGeneration = UUID()
    /// Follows the Mac's light or dark mode, for the island, pill and toasts while the appearance is "System".
    private var systemAppearance: NSKeyValueObservation?
    private var persistentRecording = true
    /// The hands-free conversation, while it's on screen (AssistantConversation).
    private(set) var conversation: AssistantConversation?
    private let keepAwake = KeepAwake()
    /// "Hey Sayzen", armed by Settings › Assistant while agents work and after a conversation, or always.
    private let wakeWord = WakeWordListener()
    let listeningConditions = ListeningConditions()
    /// The microphone the conversation listens on, to notice another being chosen in Settings.
    private var conversationMicrophone: MicrophoneSelection?
    private var conversationEndedAt: Date?
    /// Sayzen's own work (schedules, the pulse) and Home's chat (WebCoordinator+Autonomy.swift).
    let autonomy: AssistantAutonomy
    /// Connection sign-ins (Settings › Connections), sealed with the API keys.
    let connectionVault: ConnectionVault
    /// Sayzen's optional account, for shared notes (WebCoordinator+Account.swift).
    let account: AccountController
    /// Sign-ins waiting on the browser, by connection.
    var connecting: [String: Task<Void, Never>] = [:]
    /// Google revocations under way: a new Google sign-in waits for them, so one can't revoke the other's grant.
    var googleRevocations: [UUID: Task<Void, Never>] = [:]
    let speech = SpeechOutput()
    let assistantTasks = AssistantTasks()
    var pendingTaskResults: [UUID: AssistantTasks.Report] = [:]
    var taskSummary: Task<Void, Never>?
    var lastTaskCompletion: Date?
    private var taskDispatchTurn: String?
    /// Home's typed conversation, kept until the person starts a new one.
    var homeChat: AssistantConversation?
    /// Conversations the island doesn't show (Home's chat, a schedule's run, the pulse), so their tools may run.
    var quietRuns: [UUID: AssistantConversation] = [:]
    /// Home chat turns, whose tool approvals the island shows.
    var attendedTurns = Set<UUID>()
    /// The person's notes, sealed like History (NotesStore.swift, WebCoordinator+Notes.swift).
    let notes: NotesStore
    /// Each note's live chat with Sayzen, by note id.
    var noteChats: [String: NoteChat] = [:]
    /// The task threads each note's chat started, by note id, so the note shows them.
    var noteTasks: [String: [UUID]] = [:]
    var noteChatEmits = Set<String>()
    /// Replies of note chats that used the person's own data (another note, mail, a connection): the note keeps only
    /// that such a reply was given (PersonalTools), and this shows the words until Sayzen quits. Note id → turn time → reply.
    var noteChatReplies: [String: [Int64: String]] = [:]
    /// Coding agents reading notes through `Sayzen mcp` (NotesAgentAccess.swift), while Settings › Agents allows it.
    let notesAccess: NotesAgentAccessController
    /// Meetings: noticing calls, recording them when the person chooses, and their notes (WebCoordinator+Meetings.swift).
    var meetings: MeetingController?
    /// Annotate: recording the screen while the person draws and talks, and its result (WebCoordinator+Annotate.swift).
    var annotate: AnnotateController?
    var homeEmitScheduled = false
    /// Keeps Home chat's host alive: a conversation holds its host weakly.
    var homeChatHost: QuietConversationHost?
    /// Sayzen's own notes that arrived while the Mac was locked or asleep: shown (and spoken) once it is back.
    var deferredNotes: [[String: Any]] = []
    /// Something Sayzen said on its own, to read aloud once the person isn't speaking.
    var deferredSpeech: (text: String, at: Date)?
    /// The spoken conversation's latest reply, read aloud once the person isn't in the middle of saying something.
    var pendingReplySpeech: (turn: UUID, text: String)?
    /// A voice turn was on screen at the last synchronization.
    var voiceTurnCoveredHome = false
    private var appliedHotkeySettings = ""
    var onApplicationPreferences: (([String: Any]) -> Void)?
    /// The main window opened or closed: Sayzen is in the Dock only while it is open.
    var onMainWindowVisibility: ((Bool) -> Void)?
    let mainWindow: NSWindow
    let main: WebSurface
    let overlay: WebSurface
    let command: WebSurface
    let assets = LocalAssetRegistry()
    let toast: ToastSurface
    private let speakingPanel: NSPanel
    private let voiceGlass: VoiceGlass
    /// Glass under the island on screens without a notch (IslandGlass).
    private let islandGlass: IslandGlass
    /// The sidebar's native glass behind the main window's page.
    private let windowGlass: WindowGlass
    /// System Settings' Liquid Glass slider, Reduce Transparency and Increase Contrast, which every page's glass follows.
    private let systemGlass = SystemGlassMonitor()
    private let commandPanel: NSPanel
    private var subscriptions = Set<AnyCancellable>()
    private var synchronizationScheduled = false
    private var lastProviderState = ""
    private var providerStateAt: TimeInterval = 0
    private var pendingCommandEvents: [(turn: String, event: String, payload: Any)] = []
    private let commandLeave = CommandLeaveAcknowledgement()
    let islandNotices = IslandNoticePresentation()
    private var presentedNoticeID: Double?
    private var pendingAgentNoticeTasks = Set<String>()
    private var commandLeaving: Bool { commandLeave.pendingID != nil }
    private var screenLease = OverlayScreenLease<NSScreen>()
    private(set) var unsupportedCommands = Set<String>()
    private var commandContentHeight = CommandPlacement.initialHeight

    init(model: AppModel) {
        self.model = model
        model.usesWebInterface = true
        model.requiresDictationCleanup = true
        backend = AppBackend(model: model)
        mcp = MCPRuntime(directory: model.storageDirectory)
        computer = ComputerSession(runtime: mcp)
        connectionVault = ConnectionVault(store: model.credentialStore)
        account = AccountController(configuration: AccountConfiguration.current(), store: model.credentialStore)
        builtins = BuiltinTools(model: model)
        agents = AgentRuntime(directory: model.storageDirectory.appendingPathComponent("Agents", isDirectory: true), executableOverrides: model.allowsSystemIntegration ? nil : [:])
        autonomy = AssistantAutonomy(directory: model.storageDirectory.appendingPathComponent("Assistant", isDirectory: true), key: { try model.credentialStore.historyKey(create: $0) })
        notes = NotesStore.live(directory: model.storageDirectory, credentials: model.credentialStore)
        notesAccess = NotesAgentAccessController(socket: NotesAgentAccess.socketURL(directory: model.storageDirectory), store: notes)
        let resources = Bundle.main.resourceURL?.appendingPathComponent("Web", isDirectory: true)
        let development = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Web", isDirectory: true)
        let root = resources.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? development
        // The pages are built from web/ into Resources/Web/app (cd web && npm run build).
        // The main window's page loads first; the pill, island and notification pages follow once it has loaded
        // (loadBackgroundSurfaces), so they don't compete with the window the person is waiting for.
        main = WebSurface(label: "main", page: "app/index.html", root: root, assets: assets)
        overlay = WebSurface(label: "overlay", page: "app/voice.html", root: root, assets: assets, loadNow: false)
        command = WebSurface(label: "command-modal", page: "app/island.html", root: root, assets: assets, loadNow: false)
        toast = ToastSurface(root: root, assets: assets, loadNow: false)
        mainWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        mainWindow.title = "Sayzen"; mainWindow.titleVisibility = .hidden
        mainWindow.titlebarAppearsTransparent = true
        // An empty unified toolbar places the window buttons as macOS places them over a sidebar: on the glass
        // column, with room around them, rather than squeezed into the corner. The page draws everything else; the
        // toolbar has no items and shows nothing.
        mainWindow.toolbar = NSToolbar(identifier: "sayzen.main")
        mainWindow.toolbarStyle = .unified
        mainWindow.minSize = NSSize(width: 1024, height: 700)
        mainWindow.isReleasedWhenClosed = false
        // Shown until the page paints: the paper colour the page last reported for this theme (it depends on the
        // accent), or the default Graphite paper before the first launch.
        windowGlass = WindowGlass(page: main.view)
        windowGlass.attach(to: mainWindow, paper: Self.paperColor)
        speakingPanel = Self.panel(); commandPanel = Self.panel()
        voiceGlass = VoiceGlass(page: overlay.view)
        islandGlass = IslandGlass(page: command.view)
        speakingPanel.contentView = voiceGlass.view; commandPanel.contentView = islandGlass.view
        super.init()
        main.coordinator = self; overlay.coordinator = self; command.coordinator = self
        DevBridgeServer.startIfRequested { [weak self] command, args in
            guard let self else { return nil }
            guard command != "computer_set_enabled", command != "computer_try" else {
                throw LocalCommandError(message: ComputerError.blocked.localizedDescription, code: "forbidden")
            }
            return try await self.invoke(command, args: args, surface: self.main)
        }
        toast.attach(to: self)
        toast.screenProvider = { [weak self] in self?.screen }
        toast.themeProvider = { [weak self] in
            guard let self else { return ["theme": "dark", "accent": "graphite"] }
            return ["theme": self.resolvedTheme, "accent": self.backend.settings["accent"] as? String ?? "graphite", "glass": self.systemGlass.current.payload]
        }
        systemGlass.onChange = { [weak self] _ in
            guard let self else { return }
            if self.main.isLoaded { self.main.emit("system-glass-changed", self.systemGlassPayload) }
            self.toast.updateTheme(); self.scheduleSynchronization()
        }
        systemAppearance = NSApplication.shared.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.backend.settings["appearance"] as? String == "auto" else { return }
                self.toast.updateTheme(); self.scheduleSynchronization()
            }
        }
        toast.onAction = { [weak self] toast, action in self?.toastAction(toast, action) }
        mainWindow.delegate = self
        backend.applicationIcon = { [weak self] in self?.assets.applicationIcon(bundleIdentifier: $0) }
        configureComputer()
        builtins.install(into: mcp)
        mcp.eventSink = { [weak self] event, payload in
            guard let self else { return }
            var shown = payload
            if event == "command-tool-approval-requested", let request = payload["requestId"] as? String {
                if let owner = self.mcp.approvalOwner(request), let item = self.assistantTasks.items.first(where: { $0.operation == owner }) {
                    shown["assistantTaskId"] = item.id.uuidString
                }
                // Return and Esc answer only the held-key question's own approval; every other one is clicked.
                shown["answersByKey"] = self.approvalAnswersByKey(request)
            }
            if (payload["subject"] as? [String: Any])?["kind"] as? String == "computer" || event == "command-tool-approval-closed" {
                self.command.emit(event, shown)
                self.scheduleSynchronization()
            } else { self.emit(event, shown) }
            // Let a held Command own its release as soon as this operation's
            // approval exists, before a coalesced model snapshot can run.
            if event == "command-tool-approval-requested" { self.synchronizeHotkeys(); if self.homeChatAwaitsApproval { self.homeChanged() } }
        }
        installAgentTools()
        agents.eventSink = { [weak self] event, payload in
            self?.emit(event, event == "agents-changed" ? payload["agents"] ?? payload : payload)
            // Task status drives the minimized island.
            if event == "agent-task-updated" || event == "agent-permissions-changed" { self?.scheduleSynchronization() }
        }
        agents.completionSink = { [weak self] in self?.agentCompleted($0) }
        startAutonomy()
        configureAssistantTasks()
        startNotes()
        startNotesAccess()
        startMeetings()
        startAnnotate()
        startConnections()
        startAccount()
        agents.preferredAgent = { [weak self] in self?.backend.settings["default_agent"] as? String }
        agents.approvesEverything = { [weak self] in self?.backend.settings["approve_everything"] as? Bool == true }
        agents.usesWorktrees = { [weak self] in self?.backend.settings["agent_worktrees"] as? Bool ?? true }
        agents.finishRule = { [weak self] repository in
            let rules = self?.backend.settings["agent_finish_rules"] as? [String: String] ?? [:]
            return GitWorkspace.FinishRule(rawValue: rules[repository] ?? self?.backend.settings["agent_finish_default"] as? String ?? "pr") ?? .pullRequest
        }
        mcp.approvesEverything = { [weak self] in self?.backend.settings["approve_everything"] as? Bool == true }
        wakeWord.transcribeSamples = { [weak self] samples in try await self?.model.conversationTranscript(samples: samples) ?? "" }
        wakeWord.onWake = { [weak self] rest in
            // Heard while Sayzen spoke, or soon after (the words are transcribed late): Sayzen's own voice, not a call.
            guard let self, self.wantsWakeWord, Date().timeIntervalSince(self.speech.speakingUntil) > 8 else { return }
            self.startConversation(initial: rest)
        }
        listeningConditions.onChange = { [weak self] in self?.scheduleSynchronization() }
        if model.allowsSystemIntegration { Task { [weak self] in await self?.agents.recoverWorktrees() } }
        // Recordings past Settings › Privacy › Keep recordings go now and every few hours.
        if model.allowsSystemIntegration {
            Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self, !self.shuttingDown else { return }
                    self.model.pruneRecordings()
                    try? await Task.sleep(for: .seconds(6 * 3_600))
                }
            }
        }
        islandNotices.payloadContext = { [weak self] in
            guard let self else { return [:] }; let (width, height) = self.geometry()
            return ["notchWidth": width, "notchHeight": height, "replyKey": AgentReplyKeyHint.make(settings: self.backend.settings) as Any? ?? NSNull()]
        }
        islandNotices.onShow = { [weak self] notice, height in
            guard let self, !self.shuttingDown, let id = notice["id"] as? Double else { return }
            if self.presentedNoticeID != id {
                self.presentedNoticeID = id; self.screenLease.preview(screen: self.screen, command: true)
                if let task = notice["taskId"] as? String { self.pendingAgentNoticeTasks.remove(task) }
            }
            self.commandLeave.invalidate()
            self.command.evaluate("window.SayzenOverlayAdapter?.suspendForNotice(\(WebSurface.json(id)))")
            self.positionCommand(height: height); self.commandPanel.orderFrontRegardless()
        }
        islandNotices.onHide = { [weak self] id in
            guard let self else { return }
            if self.presentedNoticeID == id { self.presentedNoticeID = nil }
            self.command.evaluate("window.SayzenOverlayAdapter?.endNotice(\(WebSurface.json(id)))")
            if !self.wantsCommandResponse && !self.showsAgentsMinimized {
                self.commandPanel.orderOut(nil); self.islandGlass.hide(); self.screenLease.commandLeft(operationBusy: self.model.phase.isBusy)
            }
            self.scheduleSynchronization()
        }
        islandNotices.eventSink = { [weak self] event, payload in
            guard let self else { return }
            if event == "island-notice-continue", let id = payload["id"] as? Double {
                self.command.evaluate("window.SayzenOverlayAdapter?.endNotice(\(WebSurface.json(id)))")
            }
            self.command.emit(event, payload)
        }
        model.continueAgentTask = { [weak self] arguments, session in
            guard let self else { throw CancellationError() }
            // A spoken reply to an agent gets the same confirmation card as any other handoff when the agent's
            // settings ask before starting, so a misheard reply never reaches it unseen.
            if try self.agents.requiresApproval(arguments: arguments) {
                let visible = arguments.filter { !$0.key.hasPrefix("_") }
                let text = try await self.mcp.callTool(name: AgentToolDefinition.name, arguments: visible, operationID: UUID(uuidString: self.model.currentTurnID))
                guard let value = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
                    throw LocalCommandError(message: "The agent did not accept the reply.", kind: "agent", code: "agent")
                }
                return value
            }
            return try await self.agents.runTask(arguments: arguments, sessionID: UUID(uuidString: session))
        }
        model.availableTools = { [weak self] catalog in
            guard let self else { return [] }
            let definitions = try await self.mcp.toolDefinitions(catalog)
            return self.backend.settings["beta_features_enabled"] as? Bool == true ? definitions : definitions.filter { $0["name"] as? String != AgentToolDefinition.name }
        }
        model.executeTool = { [weak self] name, arguments in
            guard let self else { throw CancellationError() }; try Task.checkCancellation()
            // Capture approval ownership before any catalog suspension. A
            // later voice turn must never acquire this request's approvals.
            let turn = self.model.currentTurnID, conversation = self.model.currentConversationID
            // Keys starting with "_" are Sayzen's own; one the model made up is dropped, as on every other path.
            let arguments = arguments.filter { !$0.key.hasPrefix("_") }
            if name == VoiceAction.name, let id = UUID(uuidString: turn) {
                return try await self.voiceAction(arguments, operation: id, handsFree: false)
            }
            if name == AssistantTasks.name, ["start", "update"].contains(arguments["op"] as? String ?? "") { self.taskDispatchTurn = turn }
            if name == AgentToolDefinition.name {
                try await self.agents.refreshProjectCatalogIfNeeded(arguments: arguments)
                try Task.checkCancellation()
            }
            guard !self.shuttingDown, self.model.currentTurnID == turn,
                  self.model.currentConversationID == conversation else { throw CancellationError() }
            return try await self.mcp.callTool(name: name, arguments: arguments, operationID: UUID(uuidString: turn))
        }
        model.onToolEvent = { [weak self] in self?.toolEvent($0) }
        model.onImageAccepted = { [weak self] in self?.emit("command-clipboard-image-accepted", $0) }
        // The overlays follow native snapshots; the main window receives the recording lifecycle once, directly.
        // Dictation outcomes that no overlay shows become notifications.
        model.onRecordingEvent = { [weak self] event in
            guard let self, !self.shuttingDown else { return }
            if event.name == "command-response-discarded" { self.emit(event.name, event.payload) }
            else { self.main.emit(event.name, event.payload) }
            let microphoneDenied = self.model.allowsSystemIntegration && [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .audio))
            if let notice = ToastNotice.recording(event: event.name, payload: event.payload, mode: self.model.mode, microphoneDenied: microphoneDenied) { self.toast.present(notice) }
            if let cue = self.interactionSoundPolicy.cue(for: event, enabled: self.model.preferences.interactionSounds), self.model.allowsSystemIntegration {
                let shownAt = event.shortPressSound.flatMap { timing in
                    self.presentationAnchors.shownAt(timing.mode == .assistant ? .command : .speaking, turnID: timing.turnID.uuidString)
                }
                let delay = self.interactionSoundPolicy.delayMilliseconds(for: event, surfaceShownAt: shownAt, now: .now)
                self.interactionSounds.play(cue, afterMilliseconds: delay)
            }
        }
        // Dictating into Sayzen's own window: the page types it into its focused field.
        model.deliverDictationInApp = { [weak self] text in
            guard let self, !self.shuttingDown, NSApp.isActive, self.mainWindow.isKeyWindow, self.main.isReady else { return false }
            self.main.emit("dictation-text", ["text": text]); return true
        }
        model.pendingApprovalCanRefine = { [weak self] owner in
            guard let self, !self.shuttingDown, self.command.isReady,
                  self.commandPanel.isVisible, !self.commandLeaving else { return false }
            return self.mcp.hasPendingApproval(operationID: owner) || self.computer.active?.operation == owner
        }
        model.interruptPendingApproval = { [weak self] owner in
            _ = self?.mcp.cancelPendingApprovals(operationID: owner)
        }
        model.onCommandTranscriptPresentation = { [weak self] in
            guard let self, !self.shuttingDown, self.surfaceVisibility.commandEnabled else { return }
            self.commandLeave.invalidate()
            if !self.commandPanel.isVisible {
                self.positionCommand(height: self.commandContentHeight)
            }
            self.commandPanel.orderFrontRegardless()
            let presentedAt = ContinuousClock.Instant.now
            // This explicit show also satisfies the initial per-turn request;
            // a later coalesced synchronization must not present it again.
            self.presentationAnchors.presented(.command, turnID: self.model.surfaceTurnID, at: presentedAt)
            self.model.recordingSurfacePresented(.command, at: presentedAt)
        }
        model.toolMetadata = { [weak self] in self?.mcp.toolMetadata(name: $0) ?? [:] }
        model.resolveMicrophone = { [weak self] in self?.backend.microphoneSelection ?? .system }
        model.resolveFormattingStyle = { [weak self] target in
            self?.backend.resolvedFormattingStyle(appBundleID: target?.application.bundleIdentifier, websiteHost: FormattingSiteIdentity.host(from: target?.browserURL),
                                                  websitePath: FormattingSiteIdentity.path(from: target?.browserURL)) ?? "formal"
        }
        model.resolveFormatting = { [weak self] target in
            let host = FormattingSiteIdentity.host(from: target?.browserURL), path = FormattingSiteIdentity.path(from: target?.browserURL)
            self?.backend.recordFormattingUse(appBundleID: target?.application.bundleIdentifier, appName: target?.application.localizedName, websiteHost: host)
            return self?.backend.resolvedFormatting(appBundleID: target?.application.bundleIdentifier, websiteHost: host, websitePath: path) ?? (false, "")
        }
        model.resolveCleanupLook = { [weak self] target in
            self?.backend.resolvedCleanupLook(appBundleID: target?.application.bundleIdentifier, websiteHost: FormattingSiteIdentity.host(from: target?.browserURL),
                                              websitePath: FormattingSiteIdentity.path(from: target?.browserURL))
        }
        backend.onEvent = { [weak self] event, payload in
            guard let self else { return }
            if event == "correction-learning:learned", let notice = ToastNotice.learned(payload) { self.toast.present(notice) }
            self.emit(event, payload)
        }
        backend.onSettingsChanged = { [weak self] in self?.applySettings($0) }
        // Project names for the Dictionary: the installed app scans the home folder; tests never do.
        if model.allowsSystemIntegration { backend.startProjectNameSchedule() }
        // The PATH the person's terminal has, read once in the background, for finding Claude Code, Codex and MCP tools.
        if model.allowsSystemIntegration { Task { await LoginShellPath.load() } }
        hotkeys.onAccessChanged = { [weak self] allowed in
            if allowed {
                ShortcutNotice.restored()
                self?.toast.dismissShortcutReminder()
            }
            self?.main.emit("mac-access-changed")
        }
        hotkeys.onStart = { [weak self] mode, persistent in
            guard let self else { return }
            // While annotating, the dictation key is the pen and the Commands keys rest.
            if self.annotate?.takesKey(.start(mode, persistent)) == true { return }
            // The hands-free key holds a conversation; held, the same key asks one question.
            if mode == .assistant && persistent { self.toggleConversation(); return }
            self.startRecording(mode: mode, persistent: persistent)
        }
        hotkeys.onStop = { [weak self] in
            guard let self, self.annotate?.takesKey(.stop) != true else { return }
            self.model.finishShortcut()
        }
        hotkeys.onCancelRecording = { [weak self] in
            guard let self, self.annotate?.takesKey(.cancelRecording) != true else { return }
            self.model.cancelShortcutRecording()
        }
        hotkeys.onReplaceWithPersistent = { [weak self] mode in
            // While annotating, a second tap of the dictation key turns the pen on or off.
            guard let self, self.annotate?.takesKey(.replaceWithPersistent(mode)) != true else { return }
            if mode == .assistant { self.model.cancelShortcutRecording(); self.toggleConversation(); return }
            self.stopMicrophoneMonitor(); self.persistentRecording = true
            self.model.replaceShortcutRecording(mode: mode)
        }
        hotkeys.onStartBlocked = { [weak self] mode in
            guard let self else { return }
            // A shortcut pressed while the model downloads or loads would otherwise do nothing visible.
            if self.model.isModelPreparationOperation && self.model.phase == .preparing { self.toast.present(.model(missing: false)); return }
            self.model.reportRecordingStartBlocked(mode: mode)
        }
        hotkeys.onPromoteToPersistent = { [weak self] mode in
            // While annotating, fn + Space turns the pen on or off.
            guard let self, self.annotate?.takesKey(.promoteToPersistent(mode)) != true else { return }
            // Two taps of the Commands key: the question just started becomes a conversation.
            if mode == .assistant { self.model.cancelShortcutRecording(); self.toggleConversation(); return }
            guard self.model.mode == mode else { return }
            self.persistentRecording = true; self.scheduleSynchronization()
        }
        hotkeys.shouldHandleSessionKeys = { [weak self] keycode in self?.allowsSessionKey(keycode) ?? false }
        hotkeys.onPaste = { [weak self] in
            guard let self, self.allowsSessionKeys else { return }
            // Enter answers the held-key question's approval on screen (for example "Send to Codex"), naming it, once
            // it has been there long enough to read; pressed sooner, it does nothing.
            if self.islandConfirmation {
                if let request = self.islandKeys.confirms(at: ProcessInfo.processInfo.systemUptime) { self.command.emit("island-confirm", ["requestId": request]) }
                return
            }
            guard self.model.offersCommandPaste else { return }
            self.model.pasteAnswer()
        }
        hotkeys.onCancel = { [weak self] in
            guard let self, self.allowsSessionKey(53) else { return }
            if self.computer.active != nil { self.stopComputer(); return }
            if self.computer.guide.drawingVisible { self.model.escapeWithDrawing(); return }
            if self.practice != nil && !self.conversationOnScreen && self.model.phase == .idle { self.closePractice(); return }
            if self.islandConfirmation, let request = self.islandKeys.declines { self.command.emit("island-decline", ["requestId": request]) }
            // Esc while annotating discards the recording, keeping nothing; on a result, it closes it.
            else if self.annotateOnScreen { self.annotate?.discard() }
            else if let id = self.islandNotices.currentID { _ = self.islandNotices.dismiss(id: id) }
            // A Commands answer shown over a paused conversation goes first: Esc acts on what is on screen.
            else if let conversation = self.conversation, !conversation.dismissed, self.model.phase == .idle { conversation.end() }
            else { self.model.cancel() }
        }
        hotkeys.onCaptured = { [weak self] in self?.emit("hotkey-captured", $0) }
        hotkeys.onCaptureCancelled = { [weak self] in self?.emit("hotkey-capture-cancelled") }
        microphoneMonitor.onLevel = { [weak self] in self?.main.emit("amplitude-update", $0 * 100) }
        model.onInsertion = { [weak self] text, target in self?.backend.observeInsertion(text, target: target) }
        model.onOperationBegan = { [weak self] in
            guard let self else { return }
            self.backend.correctionLearning.cancelObservation()
            self.islandNotices.setAvailability(voiceBusy: true, surfaceReady: self.command.isReady)
            self.pendingCommandEvents.removeAll()
            self.stopMicrophoneMonitor()
        }
        model.objectWillChange.sink { [weak self] in self?.scheduleSynchronization() }.store(in: &subscriptions)
        model.$history.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.main.emit("history-updated") }
        }.store(in: &subscriptions)
        // A Command starting or finishing work: History's open session asks again whether it is running (Stop).
        model.$phase.map(\.isBusy).removeDuplicates().dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { guard let self, self.model.mode == .assistant else { return }; self.main.emit("command-run-changed") }
        }.store(in: &subscriptions)
        let restoredWindow = mainWindow.setFrameUsingName("SayzenMainWindow")
        mainWindow.setFrameAutosaveName("SayzenMainWindow")
        if !restoredWindow {
            if let display = NSScreen.main { mainWindow.setFrame(display.visibleFrame, display: false) }
            else { mainWindow.center() }
        }
        applySettings(backend.settings)
        model.prepareAtStartup()
        // Should the main page be slow or fail to load, the other pages start anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.loadBackgroundSurfaces() }
        // Carbon can still handle registered key combinations without Accessibility.
        launchCheckTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, !self.shuttingDown, self.model.allowsSystemIntegration, self.backend.completedOnboarding,
                  self.hotkeys.hasDictationShortcut, !self.hotkeys.isAvailable(.pushToTalk), !self.hotkeys.isAvailable(.persistent),
                  !AXIsProcessTrusted(), ShortcutNotice.take() else { return }
            self.toast.present(.shortcutsOff)
        }
        coreAudioFallback = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            self?.openCoreAudio()
        }
    }
    /// Starts what uses Core Audio on its own (`coreAudioOpen`): the microphone change listener, the meeting watcher,
    /// "Hey Sayzen" and the sound cues. Once, a moment after the main page has loaded, so WebKit's GPU process is up
    /// first. A recording the person starts before then opens the microphone at once, as always.
    func openCoreAudio() {
        guard !coreAudioOpen, !shuttingDown else { return }
        coreAudioOpen = true
        coreAudioFallback?.cancel(); coreAudioFallback = nil
        guard model.allowsSystemIntegration else { return }
        microphoneChanges = MicrophoneChangeObserver { [weak self] in
            guard let self else { return }
            self.emit("microphones-changed")
            // Listening goes on with the microphone that is current now, not one that was unplugged.
            self.wakeWord.reopen(selection: self.backend.microphoneSelection)
            if let conversation = self.conversation, conversation.isListening {
                conversation.pause(); conversation.resume(selection: self.backend.microphoneSelection)
            }
        }
        if AudioProcesses.available { meetings?.start() }
        // The three sound cues are decoded now, off the key press. No clip is played here.
        if model.preferences.interactionSounds { interactionSounds.prewarm() }
        scheduleSynchronization()
    }
    private static func panel() -> NSPanel {
        let panel = VoiceWebPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior.formUnion([.canJoinAllSpaces, .fullScreenAuxiliary])
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false; panel.worksWhenModal = true; panel.isReleasedWhenClosed = false
        return panel
    }
    func shutdown() {
        guard !shuttingDown else { return }
        shuttingDown = true
        computer.cancel(); closePractice()
        commandLeave.invalidate()
        islandNotices.invalidate(); agents.shutdown(); autonomy.shutdown(); speech.stop()
        coreAudioFallback?.cancel(); coreAudioFallback = nil
        launchCheckTask?.cancel(); launchCheckTask = nil
        // Cancel first so the final native transition cannot enqueue a cue after
        // stopAll. All outputs owned by this coordinator then close together.
        model.shutdown(); interactionSounds.stopAll(); backend.flushFormattingUse()
        backend.correctionLearning.shutdown(); toast.shutdown(); backgroundAudio.restore(); stopMicrophoneMonitor(); microphoneChanges?.invalidate(); hotkeys.shutdown(); mcp.shutdown(); builtins.shutdown()
        notesAccess.apply(enabled: false)
        meetings?.shutdown()
        annotate?.close()
        account.relay.closeAll(reason: "Sayzen quit.")
    }
    private var allowsSessionKeys: Bool { islandConfirmation || islandNotices.isPresenting || model.voiceSession.capturing || annotateOnScreen || !mainWindow.isKeyWindow }
    private var conversationTakesEscape: Bool { conversationOnScreen && !model.phase.isBusy }
    /// Over Sayzen's own window, Return stays with its fields, but Esc still closes an answer the island shows: the
    /// island is on top, and the window has nothing waiting on that key.
    private func allowsSessionKey(_ keycode: Int) -> Bool {
        allowsSessionKeys || (keycode == 53 && (computer.active != nil || practice != nil || Self.islandTakesEscape(mode: model.mode, phase: model.phase) || conversationTakesEscape))
    }
    static func islandTakesEscape(mode: VoiceMode, phase: VoicePhase) -> Bool { mode == .assistant && (phase == .answer || phase == .error) }
    /// The approval the island shows whose Enter and Esc it takes (IslandConfirmation): only the held-key question's own.
    var islandKeys = IslandConfirmation()
    var islandConfirmation: Bool { islandKeys.armed }
    /// The approval was asked by the Commands question under way, and that question's island is on screen.
    func approvalAnswersByKey(_ request: String?) -> Bool {
        if let request, mcp.isComputerApproval(request) { return false }
        return IslandConfirmation.answersByKey(owner: request.flatMap { mcp.approvalOwner($0) }, commandTurn: UUID(uuidString: model.currentTurnID),
            commandOnScreen: model.mode == .assistant && model.phase != .idle && commandPanel.isVisible && !commandLeaving)
    }
    /// The minimised marker's size as the island page draws it, for noticing the pointer over it.
    private var markerSize: NSSize?
    /// How far below the panel's top the marker starts: the menu bar's gap above a glass island, 0 under a notch.
    private var markerTop: CGFloat = 0
    /// The pointer rests on the minimised marker, so the island shows the working agents' cards.
    private var markerExpanded = false
    private var markerHover: Timer?
    private var markerLeftAt: Date?
    /// Set by the app delegate: opens Sparkle's update check (Settings → About, the menu-bar menu).
    var checkForUpdates: (() -> Void)?
    /// Set by the app delegate: the sidebar's Update, which restarts into the update (downloading it first if needed).
    var installUpdate: (() -> Void)?
    /// Set by the app delegate: whether an update is waiting (`{available, version}`), for the sidebar's Update button.
    var updateStatus: (() -> [String: Any])?
    private func applySettings(_ settings: [String: Any]) {
        computer.enabled = settings["computer_enabled"] as? Bool == true
        let serialized = WebSurface.json(settings["hotkeys"] ?? [:])
        if serialized != appliedHotkeySettings { appliedHotkeySettings = serialized; hotkeys.configure(settings) }
        onApplicationPreferences?(settings)
        // Home shows the pulse's interval; turning speech off quiets Sayzen at once.
        homeChanged()
        if settings["speak_replies"] as? Bool != true { speech.stop(); deferredSpeech = nil; pendingReplySpeech = nil }
        applyNotesAccess(settings)
        let appearance = settings["appearance"] as? String ?? "dark"
        NSApplication.shared.appearance = appearance == "auto" ? nil : NSAppearance(named: appearance == "light" ? .aqua : .darkAqua)
        toast.settingsChanged(settings)
        if microphoneMonitorTask != nil { stopMicrophoneMonitor() }
        scheduleSynchronization()
    }
    private func stopMicrophoneMonitor() {
        microphoneMonitorGeneration = UUID(); microphoneMonitorTask?.cancel(); microphoneMonitorTask = nil
        microphoneMonitor.cleanup()
    }
    private func startMicrophoneMonitor() throws {
        stopMicrophoneMonitor()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw CaptureError.microphoneDenied }
        guard !model.voiceSession.active && (!model.phase.isBusy || model.isModelPreparationOperation) else { throw LocalCommandError(message: "Finish the recording before testing the microphone.") }
        microphoneMonitor.selection = backend.microphoneSelection
        let generation = microphoneMonitorGeneration
        microphoneMonitorTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.microphoneMonitor.start() }
            catch {
                guard self.microphoneMonitorGeneration == generation else { return }
                self.stopMicrophoneMonitor(); self.emit("mic-monitor-error", ["message": error.localizedDescription])
            }
        }
    }
    private func toolEvent(_ event: [String: Any]) {
        let name = event["name"] as? String ?? "", id = event["id"] as? String ?? UUID().uuidString
        let status = event["status"] as? String ?? "running"
        mcp.currentToolCallID = id
        var payload = mcp.toolMetadata(name: name)
        payload["id"] = id; payload["arguments"] = event["input"] ?? [:]
        payload["status"] = status == "completed" ? "success" : status == "error" ? "failed" : "running"
        let result = event["result"] as? String ?? ""
        payload["payload"] = ToolCardPayload.make(serverID: payload["serverId"] as? String ?? "", toolName: payload["toolName"] as? String ?? name, result: result, isError: status == "error")
        if let duration = event["durationMs"] { payload["durationMs"] = duration }
        if status == "running" { emit("command-tool-call", payload); emit("command-tool-call-started", payload) }
        else { emit(status == "completed" ? "command-tool-call-finished" : "command-tool-call-failed", payload) }
    }
    private func installAgentTools() {
        mcp.registerBuiltin(server: BuiltinServer.sayzen, name: "agent_task", title: "Agent task", description: AgentToolDefinition.description, inputSchema: AgentToolDefinition.schema, listedInSettings: false,
            approvalContext: { [weak self] arguments in
                guard let self, self.backend.settings["beta_features_enabled"] as? Bool == true else { throw LocalCommandError(message: "Enable beta features in Settings to use agents.", kind: "agent", code: "unsupported") }
                let conversationID = (arguments["_conversation"] as? String).flatMap(UUID.init(uuidString:))
                // Looking at or stopping tasks never asks; discarding one (its branch and pull request go too) asks
                // like any tool, unless the person approves everything.
                if AgentRuntime.lookupOps.contains(arguments["op"] as? String ?? "") {
                    var request = arguments.filter { !$0.key.hasPrefix("_") }
                    // A discard is approved for one task, named on the card: the one meant when it was asked for.
                    if request["op"] as? String == "discard" {
                        let target = try self.agents.discardTarget(request)
                        request["task_id"] = target.id; request["title"] = target.title
                    }
                    return MCPBuiltinApprovalContext(isPreauthorized: arguments["op"] as? String != "discard", arguments: request, authorizedHandler: { [weak self] _ in
                        guard let self else { throw CancellationError() }
                        return WebSurface.json(try await self.agents.runTask(arguments: request, sessionID: conversationID))
                    })
                }
                // From a conversation: the task carries what was said in it, and belongs to it.
                if let conversationID {
                    let preview = try self.agents.prepareTask(arguments: arguments)
                    var captured = arguments.filter { !$0.key.hasPrefix("_") }
                    captured["_prepared"] = preview
                    // The words of the conversation that asked, never another one's.
                    let attachment = AgentTaskAttachment(nil, userWords: self.conversationAsking(conversationID)?.currentSaid ?? "")
                    let requires = try self.agents.requiresApproval(arguments: arguments)
                    return MCPBuiltinApprovalContext(agentPreview: attachment.preview(adding: preview), removeContext: { attachment.remove($0) }, isPreauthorized: !requires,
                        validate: { try Task.checkCancellation() }, authorizedHandler: { [weak self] _ in
                            guard let self else { throw CancellationError() }
                            return WebSurface.json(try await self.agents.runTask(arguments: attachment.applying(to: captured), sessionID: conversationID))
                        })
                }
                let preview = try self.agents.prepareTask(arguments: arguments)
                return try self.model.agentTaskApprovalContext(arguments: arguments, preview: preview,
                    requiresApproval: self.agents.requiresApproval(arguments: arguments)) { [weak self] captured, session in
                        guard let self else { throw CancellationError() }
                        return try await self.agents.runTask(arguments: captured, sessionID: session)
                    }
            }, handler: { [weak self] arguments in
                guard let self else { throw CancellationError() }
                return WebSurface.json(try await self.agents.runTask(arguments: arguments, sessionID: UUID(uuidString: self.model.currentConversationID)))
            })
    }
    /// The menu bar's Start Dictating: a hands-free dictation started as the key starts one (a conversation pauses,
    /// speech stops); while a dictation records, it stops it. Nothing while annotating, where the dictation key is the pen.
    func toggleDictationFromMenu() {
        if model.voiceSession.capturing && model.mode == .dictation { model.finishShortcut(); return }
        guard !annotateRecording else { return }
        startRecording(mode: .dictation, persistent: true)
    }
    private func startRecording(mode: VoiceMode, persistent: Bool, followUp: Bool = false) {
        let interrupted = computer.commandSource(listening: conversation?.isListening == true ? conversation?.id : nil,
                                                 thinking: conversation?.thinking == true, followUp: followUp)
        if mode == .dictation {
            computer.clearDrawings()
            if computer.active != nil || practice != nil { stopComputer() }
        }
        loadBackgroundSurfaces()
        // The person is about to speak: Sayzen stops talking.
        speech.stop()
        // Every recording needs a transcription model. Without one ready, say why instead of doing nothing.
        switch model.whisperReadinessForRecording() {
        // Still loading from this Mac: record now, the words are transcribed once it is ready.
        case .ready, .loading: break
        case .preparing: toast.present(.model(missing: false)); return
        case .missing: toast.present(.model(missing: true)); return
        }
        stopMicrophoneMonitor(); persistentRecording = persistent
        // Dictating or asking one question during a conversation: it stops hearing until that's done.
        conversation?.pauseForRecording { turn in _ = mcp.cancelPendingApprovals(operationID: turn) }
        var continues = followUp || (mode == .assistant && model.mode == .assistant && model.phase == .answer)
        if mode == .assistant, let id = islandNotices.currentID, let notice = islandNotices.continueCurrent(id: id) {
            model.prepareAgentContinuation(notice); continues = true; presentedNoticeID = nil
        }
        islandNotices.setAvailability(voiceBusy: true, surfaceReady: command.isReady)
        model.toggleRecording(mode: mode, followUp: continues, drawingSource: interrupted)
        if mode == .assistant, let interrupted, let current = UUID(uuidString: model.currentConversationID) {
            computer.continueFrom(interrupted, in: current)
        }
    }
    private func agentCompleted(_ completion: [String: Any]) {
        guard !shuttingDown else { return }
        model.receiveAgentResult(completion)
        var finished = completion
        finished["id"] = completion["taskId"]
        finished["status"] = completion["outcome"] as? String == "finished" ? "done" : "failed"
        finished["finalText"] = completion["answer"]
        assistantTasks.agentChanged(finished)
        if let id = completion["taskId"] as? String, assistantTasks.items.contains(where: { $0.agentID == id }) {
            scheduleSynchronization()
            return
        }
        guard surfaceVisibility.commandEnabled, completion["showNotices"] as? Bool != false, let id = completion["taskId"] as? String,
              let agent = completion["agent"] as? String, AgentKind.ids.contains(agent) else { return }
        // A matching completed background handoff replaces its sent card. A
        // different active conversation retains ownership until it is closed.
        if !model.phase.isBusy && model.agentHandoff?["taskId"] as? String == id { model.cancel() }
        var notice = completion
        let answer = completion["answer"] as? String ?? ""
        notice["line"] = answer.split(whereSeparator: \.isNewline).first.map(String.init) ?? (completion["outcome"] as? String == "error" ? "The agent could not finish this task." : "Task finished.")
        notice["taskTitle"] = completion["title"] ?? ""
        notice["agentName"] = AgentKind.name(agent)
        notice["appName"] = AgentKind.appName(agent)
        if let model = completion["model"] as? String, !model.isEmpty { notice["modelLabel"] = AgentModelLabel.display(model, agent: agent) }
        if let icon = agentIconURL(agent) { notice["iconUrl"] = icon }
        islandNotices.setAvailability(voiceBusy: model.phase != .idle, surfaceReady: surfaceVisibility.commandSurfaceReady(webviewReady: command.isReady))
        pendingAgentNoticeTasks.insert(id)
        if islandNotices.submit(notice) == nil { pendingAgentNoticeTasks.remove(id) }
        scheduleSynchronization()
    }
    /// Quits and opens Sayzen again once this process has exited.
    private func relaunch() {
        let reopen = Process()
        reopen.executableURL = URL(fileURLWithPath: "/bin/sh")
        reopen.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do sleep 0.1; done; /usr/bin/open \"$2\"",
                            "sh", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        do { try reopen.run() } catch { return }
        NSApplication.shared.terminate(nil)
    }
    func showMain() {
        onMainWindowVisibility?(true)
        mainWindow.deminiaturize(nil); mainWindow.makeKeyAndOrderFront(nil); NSApplication.shared.activate(ignoringOtherApps: true)
    }
    func applicationHidden() {
        stopMicrophoneMonitor()
        main.evaluate("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',code:'Escape',bubbles:true}))")
    }
    func openSettings() { openScreen("settings") }
    /// Shows the main window on a screen such as "settings" or "settings/ai" (web/src/app/navigation.tsx).
    func openScreen(_ screen: String) { showMain(); backend.requestOpenScreen(screen) }
    func surfaceLoaded(_ surface: WebSurface) {
        guard !shuttingDown else { return }
        // Give the main page a moment to render before the other pages start.
        if surface === main {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.loadBackgroundSurfaces() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.openCoreAudio() }
        }
        scheduleSynchronization()
    }
    /// Starts the pill, island and notification pages (once). They wait for the main page at launch. Starting a page
    /// costs the main thread about 30 ms, so each starts on its own turn and a click never waits for all three.
    func loadBackgroundSurfaces() {
        guard !shuttingDown else { return }
        overlay.load()
        DispatchQueue.main.async { [weak self] in
            self?.command.load()
            DispatchQueue.main.async { [weak self] in self?.toast.surface.load() }
        }
    }
    func emit(_ event: String, _ payload: Any = NSNull()) {
        if event == "agent-task-updated", let task = payload as? [String: Any] { assistantTasks.agentChanged(task) }
        for surface in [main, overlay] where surface.isLoaded { surface.emit(event, payload) }
        if (event.hasPrefix("command-tool-") || event == "command-clipboard-image-accepted") && !command.isReady {
            if pendingCommandEvents.count >= 512 { pendingCommandEvents.removeFirst() }
            pendingCommandEvents.append((model.currentTurnID, event, payload))
        } else if command.isReady { command.emit(event, payload) }
    }
    private func flushCommandEvents() {
        guard command.isReady else { return }
        let pending = pendingCommandEvents; pendingCommandEvents.removeAll()
        let actual = snapshot()
        var initial = actual
        if !pending.isEmpty && [.answer, .error].contains(model.phase) {
            initial["phase"] = "thinking"; initial["answer"] = ""; initial["error"] = ""
        }
        command.snapshot(initial)
        for value in pending where value.turn == model.currentTurnID { command.emit(value.event, value.payload) }
        if !pending.isEmpty { command.snapshot(actual) }
    }
    func scheduleSynchronization() {
        guard !shuttingDown, !synchronizationScheduled else { return }
        synchronizationScheduled = true
        DispatchQueue.main.async { [weak self] in self?.synchronizationScheduled = false; self?.synchronize() }
    }
    private var screen: NSScreen {
        screenLease.activeScreen ?? NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens[0]
    }
    /// The island is glass on a screen without a notch (an external display), and black where it grows from one.
    private var usesIslandGlass: Bool { VoiceGlass.isAvailable && islandScreen.auxiliaryTopLeftArea == nil }
    /// How far the menu bar reaches down, so a glass island hangs just below it.
    private var menuBarHeight: CGFloat { max(0, islandScreen.frame.maxY - islandScreen.visibleFrame.maxY) }
    /// The display the island is placed on (positionCommand): its notch, glass and menu bar are the ones that count.
    private var islandScreen: NSScreen { screenLease.commandScreen ?? screen }
    private func geometry() -> (CGFloat, CGFloat) {
        let display = islandScreen
        if let left = display.auxiliaryTopLeftArea, let right = display.auxiliaryTopRightArea {
            return (max(0, right.minX - left.maxX), display.safeAreaInsets.top)
        }
        return (188, 0)
    }
    private func snapshot() -> [String: Any] {
        let (width, height) = geometry()
        let source = model.sourceApplicationName.map { name -> [String: Any] in
            var value: [String: Any] = ["name": name]
            if let bundleID = model.sourceApplicationBundleID, let icon = assets.applicationIcon(bundleIdentifier: bundleID) { value["iconPath"] = icon }
            return value
        }
        return ["mode": model.mode == .assistant ? "command" : "dictation", "phase": model.phase.rawValue,
                "recording": model.phase == .listening, "amplitude": model.audioLevel, "waveform": model.audioWaveform,
                "voice": model.voiceSession.snapshot, "modelPreparing": model.isModelPreparationOperation,
                "transcript": model.transcript, "answer": model.answer, "error": model.errorMessage ?? "",
                "turnId": model.surfaceTurnID, "conversationId": model.currentConversationID, "selectedText": model.selectedTextContext.isEmpty ? NSNull() : model.selectedTextContext,
                "refinementInterrupted": model.isRefinementInterrupted,
                "recordingInIsland": model.recordingUsesCommandIsland,
                "clipboardImage": model.imageContextPayload, "source": source as Any? ?? NSNull(), "persistent": persistentRecording,
                "handoff": model.agentHandoff as Any? ?? NSNull(), "agentContinuation": model.isAgentContinuation,
                "offersPaste": model.offersCommandPaste, "agentsWorking": agents.workingTaskSummaries.map(withAgentIcon), "liveTranscript": model.liveTranscript,
                "theme": resolvedTheme, "accent": backend.settings["accent"] as? String ?? "graphite", "glass": VoiceGlass.isAvailable, "glassEpoch": voiceGlass.epoch,
                "islandGlass": usesIslandGlass, "islandGlassEpoch": islandGlass.epoch, "menuBarHeight": menuBarHeight, "glassLook": systemGlass.current.payload,
                "liveWords": backend.settings["live_words"] as? Bool ?? true,
                "agentPermission": agents.permissionSummary ?? NSNull(), "agentsExpanded": markerExpanded,
                "conversation": conversationSnapshot ?? NSNull(), "assistantTasks": islandTasks.map(\.payload), "awake": keepAwake.isHolding,
                "computer": computer.snapshot ?? NSNull(), "computerPractice": practiceSnapshot ?? NSNull(),
                "meeting": meetingSnapshot ?? NSNull(), "annotate": annotateSnapshot ?? NSNull(),
                "notchWidth": width, "notchHeight": height]
    }
    /// Light or dark as the person sees it: the setting, or the system's when it is set to follow.
    private var resolvedTheme: String {
        let requested = backend.settings["appearance"] as? String ?? "dark"
        if requested == "light" || requested == "dark" { return requested }
        return NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light"
    }
    /// The installed Claude or Codex app's own icon, read at runtime so Sayzen ships no one else's artwork.
    private func agentIconURL(_ agent: String) -> String? {
        for bundle in AgentKind.appBundles(agent) {
            if let key = assets.applicationIcon(bundleIdentifier: bundle), let url = LocalAssetRegistry.url(for: key) { return url.absoluteString }
        }
        return nil
    }
    private func withAgentIcon(_ summary: [String: Any]) -> [String: Any] {
        var value = summary
        if let agent = summary["agent"] as? String, let icon = agentIconURL(agent) { value["iconUrl"] = icon }
        return value
    }
    private func synchronize() {
        guard !shuttingDown else { return }
        // A locked or sleeping Mac is never listened to: the conversation stops hearing at once.
        islandNotices.holding = listeningConditions.screenLocked || listeningConditions.screensAsleep
        let continuing = model.mode == .assistant && (model.phase.isBusy || model.phase == .answer)
        computer.retain(command: continuing ? model.currentConversationID : nil,
                        voice: conversation?.isActive == true ? conversation?.id : nil)
        if listeningConditions.screenLocked || listeningConditions.screensAsleep {
            computer.clearDrawings()
            if computer.active != nil || practice != nil { stopComputer() }
            conversation?.stopListening(); speech.stop()
        }
        else { presentDeferredNotes() }
        // Paused for a held-key question, it listens again once that answer is dismissed, not while it is on screen.
        if let conversation, conversation.phase == .paused, model.phase == .idle, !model.voiceSession.capturing {
            conversation.resume(selection: backend.microphoneSelection)
        }
        if conversation?.dismissed == true { conversation = nil }
        speakDeferredIfFree()
        keepAwake.update((!agents.workingTaskSummaries.isEmpty || assistantTasks.active || meetingMarker) && backend.settings["keep_awake"] as? Bool != false)
        // What the person says to Sayzen during a meeting (dictation, Commands, a conversation) isn't the meeting's.
        meetings?.ownListening(model.voiceSession.capturing || conversation?.isListening == true)
        wakeWord.update(armed: wantsWakeWord, selection: backend.microphoneSelection)
        // Another microphone chosen in Settings mid-conversation: it listens on that one from now on.
        if let conversation, conversation.isListening, conversationMicrophone != backend.microphoneSelection {
            conversationMicrophone = backend.microphoneSelection
            conversation.pause(); conversation.resume(selection: backend.microphoneSelection)
        }
        model.keepsWhisperLoaded = conversation?.isActive == true || wakeWord.armed || meetingMarker || annotateRecording
        if model.phase == .answer, let task = model.agentHandoff?["taskId"] as? String, pendingAgentNoticeTasks.contains(task) { model.cancel() }
        if model.phase == .answer, taskDispatchTurn == model.currentTurnID { taskDispatchTurn = nil; model.cancel() }
        islandNotices.setAvailability(voiceBusy: model.phase != .idle, surfaceReady: surfaceVisibility.commandSurfaceReady(webviewReady: command.isReady))
        screenLease.beginIfNeeded(turn: model.currentTurnID, busy: model.phase.isBusy, command: model.mode == .assistant) {
            NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main
        }
        let snapshot = snapshot()
        // Begin leave before the idle snapshot: the adapter then retains this
        // native ID instead of starting a second independent close animation.
        let commandSnapshotIsActive = model.mode == .assistant && model.phase != .idle && !model.isModelPreparationOperation
        if wantsCommandPanel { commandLeave.invalidate() }
        else if !commandSnapshotIsActive && commandPanel.isVisible && !commandLeaving { beginCommandLeave() }
        synchronizeHotkeys()
        voiceGlass.setTheme(dark: resolvedTheme == "dark"); islandGlass.setTheme(dark: resolvedTheme == "dark")
        // Serialised once for both pages, and only if one of them takes it: this runs on every state change, some
        // twenty times a second while recording, and the snapshot carries the whole answer so far.
        let sendsToCommand = command.isLoaded && !(commandLeaving && commandSnapshotIsActive && !wantsCommandPanel)
        let serialized = overlay.isLoaded || sendsToCommand ? WebSurface.json(snapshot) : ""
        if overlay.isLoaded { overlay.snapshot(json: serialized) }
        // An active snapshot would cancel an in-flight leave. Resume snapshots
        // when presentation is wanted again, or after an idle snapshot.
        if sendsToCommand { command.snapshot(json: serialized) }
        if !wantsCommandPanel && commandPanel.isVisible && !commandLeaving { beginCommandLeave() }
        let isRecording = model.phase == .listening
        backgroundAudio.update(recording: isRecording, enabled: backend.settings["mute_background"] as? Bool ?? true)
        let phase = model.phase
        if surfaceVisibility.showsSpeaking(visualPhase: model.recordingVisualPhase, mode: model.mode, recordingInIsland: model.recordingUsesCommandIsland) {
            positionSpeaking(); speakingPanel.orderFrontRegardless()
            let presentedAt = ContinuousClock.Instant.now
            if presentationAnchors.presented(.speaking, turnID: model.surfaceTurnID, at: presentedAt) {
                model.recordingSurfacePresented(.speaking, at: presentedAt)
            }
        } else if speakingPanel.isVisible { speakingPanel.orderOut(nil); voiceGlass.hide() }
        if wantsCommandPanel {
            if !commandPanel.isVisible { positionCommand(height: commandContentHeight); commandPanel.orderFrontRegardless() }
            // Passive task-completion notices position the island without
            // setting the command recording visual clock.
            if wantsCommandResponse {
                let presentedAt = ContinuousClock.Instant.now
                if presentationAnchors.presented(.command, turnID: model.surfaceTurnID, at: presentedAt) {
                    model.recordingSurfacePresented(.command, at: presentedAt)
                }
            }
        }
        // The minimized marker is only an indicator: clicks pass through to the menu bar beneath it. Resting the pointer
        // on it opens the working agents' cards, which take the pointer until it leaves them.
        updateMarkerHover()
        commandPanel.ignoresMouseEvents = showsMarkerOnly && !markerExpanded
        // What Settings › AI shows. While a recording or an answer is under way this runs some twenty times a
        // second, and each time it looked at every speech model's files on disk and serialised the result to compare
        // it: once a second is plenty then. At rest, and while a model is being prepared (its progress), every time.
        let uptime = ProcessInfo.processInfo.systemUptime
        let hot = model.phase.isBusy && model.phase != .preparing && !model.isModelPreparationOperation
        if !hot || uptime - providerStateAt >= 1 {
            providerStateAt = uptime
            let provider = backend.providerSettings(), key = WebSurface.json(provider)
            if key != lastProviderState { lastProviderState = key; main.emit("sayzen-provider-settings-changed", provider) }
        }
        if phase == .idle { screenLease.finishIdle(commandVisible: commandPanel.isVisible || commandLeaving) }
        // A voice turn is over: a Home chat approval it covered (the island forgot it) is shown again.
        if phase == .idle, voiceTurnCoveredHome { showHomeApprovalAgain() }
        voiceTurnCoveredHome = phase != .idle
        if model.showSettings {
            model.showSettings = false
            openScreen(model.settingsTab == "AI Providers" ? "settings/ai" : "settings")
        }
    }
    private func synchronizeHotkeys() {
        guard !shuttingDown else { return }
        let settings = backend.settings["hotkeys"] as? [String: Any] ?? [:]
        // Enter and Esc stay with the island only while the card it shows is the held-key question's own.
        if !approvalAnswersByKey(islandKeys.request) { islandKeys.end() }
        hotkeys.setSession(active: model.interceptsSessionKeys || islandNotices.isPresenting || islandConfirmation || conversationOnScreen || annotateOnScreen || practice != nil || computer.active != nil,
            recording: model.voiceSession.capturing,
            enterToPaste: islandConfirmation || (model.offersCommandPaste && !islandNotices.isPresenting && (settings["enter_to_paste"] as? Bool ?? true)),
            canStartHold: !model.phase.isBusy || model.canRefineCommandApproval || computer.active != nil,
            computerActive: computer.active != nil)
    }
    private func positionSpeaking() {
        let frame = screen.visibleFrame
        let offset = CGFloat(backend.settings["floating_controls_vertical_offset"] as? Double ?? 0)
        let pill = SpeakingPlacement.frame(visibleFrame: frame, verticalOffset: offset)
        // Room above the pill for the words being said. The pill keeps its position at the bottom of this frame,
        // and the whole window lets clicks through to the apps beneath it.
        speakingPanel.ignoresMouseEvents = true
        speakingPanel.setFrame(NSRect(x: pill.midX - 320, y: pill.minY, width: 640, height: 168), display: true)
    }
    /// The system's glass settings as the main window's page receives them: whether native glass can sit behind it,
    /// and the look its own glass follows (SystemGlass.payload).
    private var systemGlassPayload: [String: Any] {
        ["native": WindowGlass.isAvailable, "look": systemGlass.current.payload]
    }
    /// The main window's colour before its page paints, following light or dark.
    static var paperColor: NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let saved = UserDefaults.standard.array(forKey: "main-window-paper.\(dark ? "dark" : "light")") as? [Int]
            let rgb = saved?.count == 3 ? saved! : dark ? [20, 20, 21] : [250, 250, 250]
            return NSColor(srgbRed: CGFloat(rgb[0]) / 255, green: CGFloat(rgb[1]) / 255, blue: CGFloat(rgb[2]) / 255, alpha: 1)
        }
    }
    private func positionCommand(height: CGFloat) {
        commandPanel.setFrame(CommandPlacement.frame(screenFrame: (screenLease.commandScreen ?? screen).frame, requestedHeight: height), display: true)
    }
    private var wantsCommandPanel: Bool {
        islandNotices.isPresenting || wantsCommandResponse || showsAgentsMinimized || agents.permissionSummary != nil || conversationOnScreen
            || homeChatAwaitsApproval || meetingCard || meetingMarker || annotateOnScreen || computer.active != nil || practice != nil
    }
    /// A conversation is listening, answering, or showing how it ended.
    private var conversationOnScreen: Bool { conversation.map { !$0.dismissed } ?? false }
    /// The Assistant's tasks the island shows (`AssistantTasks.shown`).
    private var islandTasks: [AssistantTasks.Item] { assistantTasks.shown(sessionOnScreen: conversation.map { !$0.dismissed && $0.kind == .voice } ?? false) }
    /// While Claude Code or Codex work in the background, the island stays at the notch as a small marker.
    private var showsAgentsMinimized: Bool {
        !agents.workingTaskSummaries.isEmpty || assistantTasks.active ||
            lastTaskCompletion.map { Date().timeIntervalSince($0) < 12 } == true || markerExpanded && !islandTasks.isEmpty
    }
    /// Only the marker is showing: nothing else wants the island.
    private var showsMarkerOnly: Bool {
        (showsAgentsMinimized || meetingMarker) && !wantsCommandResponse && !islandNotices.isPresenting && agents.permissionSummary == nil && !conversationOnScreen
            && !homeChatAwaitsApproval && !meetingCard && !annotateOnScreen && computer.active == nil && practice == nil
    }
    /// Watches the pointer while the marker shows. The marker lets clicks through to the menu bar, so it can't see
    /// the pointer itself; this looks where it is ten times a second and only while the marker is up.
    private func updateMarkerHover() {
        let hasDetails = !islandTasks.isEmpty || !agents.workingTaskSummaries.isEmpty || conversation?.reply.isEmpty == false || conversation?.failure != nil
            || meetingMarker
        guard hasDetails, (showsMarkerOnly || conversationOnScreen || !islandTasks.isEmpty && wantsCommandResponse), commandPanel.isVisible else {
            markerHover?.invalidate(); markerHover = nil; markerLeftAt = nil
            if markerExpanded { markerExpanded = false; scheduleSynchronization() }
            return
        }
        guard markerHover == nil else { return }
        markerHover = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkMarkerHover() }
        }
    }
    private func checkMarkerHover() {
        let pointer = NSEvent.mouseLocation
        if !markerExpanded {
            guard let size = markerSize, let screen = screenLease.commandScreen ?? commandPanel.screen else { return }
            let marker = NSRect(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - markerTop - size.height, width: size.width, height: size.height)
            if NSMouseInRect(pointer, marker.insetBy(dx: -4, dy: -4), false) {
                markerExpanded = true; markerLeftAt = nil; scheduleSynchronization()
            }
            return
        }
        // Leaving the cards folds them back after a moment, so a pointer passing over the edge doesn't flicker them.
        // The menu bar above a glass island isn't part of it: resting there doesn't keep the cards open.
        var cards = commandPanel.frame; cards.size.height = max(0, cards.height - markerTop)
        if NSMouseInRect(pointer, cards.insetBy(dx: -6, dy: -6), false) { markerLeftAt = nil; return }
        let left = markerLeftAt ?? Date()
        markerLeftAt = left
        if Date().timeIntervalSince(left) >= 0.25 { markerExpanded = false; markerLeftAt = nil; scheduleSynchronization() }
    }
    var surfaceVisibility: RecordingSurfaceVisibility {
        RecordingSurfaceVisibility(webInterface: model.usesWebInterface, nativePreferences: model.preferences)
    }
    private var wantsCommandResponse: Bool {
        surfaceVisibility.showsCommandResponse(mode: model.mode, phase: model.phase, modelPreparation: model.isModelPreparationOperation, recordingInIsland: model.recordingUsesCommandIsland)
    }
    private func beginCommandLeave() {
        guard commandPanel.isVisible, !commandLeaving else { return }
        let id = commandLeave.begin { [weak self] id in
            guard let self, !self.wantsCommandPanel else { return }
            self.commandPanel.orderOut(nil); self.islandGlass.hide()
            self.screenLease.commandLeft(operationBusy: self.model.phase.isBusy)
            // A failed/late page may never send its own ACK. Clear only this
            // matching adapter leave; its generation guard protects newer UI.
            self.command.evaluate("window.SayzenOverlayAdapter?.handleInvoke('command_island_left',{leaveId:\(WebSurface.json(id))})")
        }
        command.evaluate("window.SayzenOverlayAdapter?.leave(\(WebSurface.json(id)))")
    }
    /// What only the main window may ask for: settings, keys and providers, the speech models, History, the Dictionary,
    /// snippets, presets and formatting, and the agents' own settings. The pill and the island send none of these, so
    /// a page there has no way to change what the person set. The Windows engine keeps the same list.
    static let mainWindowCommands: Set<String> = Set([
        "update_settings_intent", "complete_onboarding", "reset_onboarding", "mark_onboarding_reached_tryit",
        "sayzen_save_provider_settings", "sayzen_save_key", "sayzen_remove_key", "sayzen_refresh_models",
        "sayzen_load_whisper", "sayzen_cancel_whisper_download", "sayzen_delete_whisper_model",
        "delete_history_session", "delete_all_history", "retranscribe_session", "download_audio",
        "save_dictionary_term", "update_dictionary_term", "delete_dictionary_term", "delete_all_dictionary_terms", "scan_project_terms",
        "accept_correction_suggestion", "dismiss_correction_suggestion", "add_snippet", "edit_snippet", "delete_snippet",
        "save_command_preset", "delete_command_preset", "set_active_command_preset",
        "add_formatting_rule", "edit_formatting_rule", "delete_formatting_rule", "import_wisprflow",
        "connect_agent", "disconnect_agent", "update_agent_config", "set_agent_task_run", "install_agent", "sign_in_agent",
        "pick_agent_project_folder", "delete_agent_task", "app_restart", "storage_reveal", "storage_start_over",
        // Only main-window screens send these. They read History, recordings and the clipboard, write to History and
        // a coding agent, open a folder, or start a typed question; the pill and the island have no use for them.
        "get_history", "get_session_detail", "search_transcripts", "get_audio_data", "get_dynamic_tag_previews",
        "reply_agent_task_from_history", "open_mcp_server_folder", "sayzen_ask_typed", "set_command_modal_highlighted_text",
        "get_licence_notice"
    ]).union(computerMainCommands)
    static func validateSettingsCommand(_ name: String, surface: WebSurface, main: WebSurface) throws {
        if mainWindowCommands.contains(name), surface !== main { throw LocalCommandError(message: "This is changed in the main window.", code: "forbidden") }
    }
    func invoke(_ name: String, args: [String: Any], surface: WebSurface) async throws -> Any? {
        guard !shuttingDown else { throw CancellationError() }
        if surface === toast.surface { return name == "get_settings" ? backend.settings : try toast.invoke(name, args: args) }
        // Settings (Approve everything among them) change only from the main window; no overlay page needs to.
        try Self.validateSettingsCommand(name, surface: surface, main: main)
        if Self.computerMainCommands.contains(name) || Self.computerIslandCommands.contains(name) {
            return try await invokeComputer(name, args, surface: surface)
        }
        let mcpCommands: Set<String> = ["list_mcp_servers", "get_mcp_config_path", "mcp_servers_root", "pick_mcp_servers_root", "save_mcp_server", "delete_mcp_server", "refresh_mcp_server_tools", "reload_mcp_config", "open_mcp_config_file", "open_mcp_server_folder", "import_mcp_config_folder", "update_mcp_tool_approval_policy", "update_mcp_tool_enabled", "update_mcp_tool_settings", "respond_mcp_tool_approval", "remove_agent_task_picture", "remove_agent_task_context", "probe_server_runtime", "scaffold_mcp_server"]
        if mcpCommands.contains(name) {
            // Approvals are answered only by the island that shows them, and tool configuration (which can start
            // programs) changes only from the main window; no other page can reach either.
            if Self.approvalCommands.contains(name), surface !== command { throw LocalCommandError(message: "Approvals are answered in the island.", code: "forbidden") }
            if Self.mcpConfigurationCommands.contains(name), surface !== main { throw LocalCommandError(message: "Tools are configured in the main window.", code: "forbidden") }
            let removed = name == "delete_mcp_server" ? args["id"] as? String : nil
            let result = try await mcp.invoke(name, args: args)
            // A server removed here takes its sign-in with it.
            if let removed { forgetSignIn(removed) }
            // Another approval was answered: one Home's chat still waits on comes back to the island.
            if name == "respond_mcp_tool_approval" { showHomeApprovalAgain() }
            return result
        }
        if Self.homeCommands.contains(name) { return try await invokeHome(name, args: args, surface: surface) }
        if Self.accountCommands.contains(name) { return try await invokeAccount(name, args: args, surface: surface) }
        if NotesCommands.names.contains(name) { return try await invokeNotes(name, args: args, surface: surface) }
        if Self.notesAccessCommands.contains(name) { return try await invokeNotesAccess(name, args: args, surface: surface) }
        if Self.meetingCommands.contains(name) { return try await invokeMeetings(name, args: args, surface: surface) }
        if Self.annotateCommands.contains(name) { return try await invokeAnnotate(name, args: args, surface: surface) }
        if Self.connectionCommands.contains(name) {
            // Connections sign in and add servers: like the rest of tool configuration, only from the main window.
            guard surface === main else { throw LocalCommandError(message: "Connections are set up in the main window.", code: "forbidden") }
            return try await invokeConnections(name, args: args)
        }
        let agentCommands: Set<String> = ["get_agents", "refresh_agents", "connect_agent", "disconnect_agent", "update_agent_config", "get_agent_projects", "pick_agent_project_folder", "get_agent_tasks", "get_agent_task_run_options", "set_agent_task_run", "reply_agent_task_from_history", "stop_agent_task", "delete_agent_task", "open_agent_task", "sign_in_agent", "install_agent"]
        if agentCommands.contains(name) {
            if name == "delete_agent_task", surface !== main { throw LocalCommandError(message: "Tasks are deleted in the main window.", code: "forbidden") }
            if name == "reply_agent_task_from_history" {
                guard let rawSession = args["sessionId"] as? String, let session = UUID(uuidString: rawSession),
                      let taskID = args["taskId"] as? String, let message = args["message"] as? String,
                      !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      model.ownsAgentTaskHistory(sessionID: session, taskID: taskID) else { throw LocalCommandError(message: "This task does not belong to the saved conversation.", kind: "agent", code: "unsupported") }
                let result = try await agents.runTask(arguments: ["op": "reply", "task_id": taskID, "task": message.trimmingCharacters(in: .whitespacesAndNewlines)], sessionID: session)
                try model.recordAgentHistoryReply(sessionID: session, taskID: taskID, message: message, value: result)
                main.emit("history-updated"); return nil
            }
            return try await agents.invoke(name, args: args)
        }
        switch name {
        case "get_provider_app_icon":
            guard let provider = args["provider"] as? String,
                  let bundleID = await ProviderAppIcon.bundleIdentifier(for: provider) else { return nil }
            return assets.applicationIcon(bundleIdentifier: bundleID)
        case "start_hotkey_capture": hotkeys.startCapture(); return nil
        case "stop_hotkey_capture": hotkeys.stopCapture(); return nil
        case "start_mic_monitor": try startMicrophoneMonitor(); return nil
        case "stop_mic_monitor": stopMicrophoneMonitor(); return nil
        case "voice_glass":
            // Only the pill's own page places the glass under it.
            guard surface === overlay else { throw LocalCommandError(message: "The glass belongs to the pill.", code: "forbidden") }
            voiceGlass.apply(args); return nil
        case "mark_overlay_webview_ready", "mark_command_modal_webview_ready":
            surface.isReady = true
            if surface === command {
                flushCommandEvents()
                if let active = computer.active { mcp.replayPendingApprovals(operationIDs: [active.operation]) }
            }
            scheduleSynchronization(); return nil
        case "queued_hotkey_start":
            if !model.phase.isBusy { startRecording(mode: args["commandMode"] as? Bool == true ? .assistant : .dictation, persistent: true, followUp: surface.label == "command-modal") }; return nil
        case "paste_command_offer": model.pasteAnswer(); return nil
        case "queued_hotkey_stop": model.finishShortcut(); return nil
        case "set_command_modal_highlighted_text": model.commandHighlightedText = String((args["text"] as? String ?? "").prefix(32_000)); return nil
        case "get_overlay_visual_state": return ["mode": model.mode == .assistant ? "command" : "dictation", "phase": model.recordingVisualPhase]
        case "resize_command_modal":
            if let id = args["noticeId"] as? Double, let height = args["height"] as? Double {
                _ = islandNotices.resize(id: id, height: height); return nil
            }
            if islandNotices.isPresenting { return nil }
            if let height = args["height"] as? Double {
                commandContentHeight = CommandPlacement.height(height)
                positionCommand(height: commandContentHeight)
            }; return nil
        case "island_glass":
            // Only the island's own page places the glass under it.
            guard surface === command else { throw LocalCommandError(message: "The glass belongs to the island.", code: "forbidden") }
            islandGlass.apply(args); return nil
        case "island_marker":
            guard surface === command, let width = args["width"] as? Double, let height = args["height"] as? Double,
                  width.isFinite, height.isFinite, width > 0, height > 0 else { return false }
            markerSize = NSSize(width: min(width, 1_000), height: min(height, 200))
            let top = (args["top"] as? NSNumber)?.doubleValue ?? 0
            markerTop = top.isFinite ? CGFloat(min(max(top, 0), 120)) : 0
            return nil
        case "reveal_in_finder":
            guard surface === command || surface === main, let path = args["path"] as? String else { return false }
            return FinderReveal.reveal(path)
        case "island_notice_ready":
            guard surface === command, let id = args["id"] as? Double, let height = args["height"] as? Double else { return false }
            return islandNotices.ready(id: id, height: height)
        case "open_home":
            // The island's Open Home, under one of Sayzen's own notes.
            guard surface === command || surface === main else { return nil }
            openScreen("home"); autonomy.markRead(); return nil
        case "island_notice_ended":
            if surface === command, let id = args["id"] as? Double { _ = islandNotices.ended(id: id) }; return nil
        // Engine and window commands of the main window.
        case "app_version": return SayzenVersion.current
        case "get_licence_notice":
            let document = args["document"] as? String
            let resourceRoot = Bundle.main.resourceURL
            let sourceRoot = Bundle.main.bundleURL.pathExtension == "app" ? nil : LicenceNotices.defaultSourceRoot
            let loaded = try await Task.detached(priority: .userInitiated) {
                try LicenceNotices.read(document, resourceRoot: resourceRoot, sourceRoot: sourceRoot)
            }.value
            return ["document": loaded.document.rawValue, "filename": loaded.filename, "text": loaded.text]
        case "app_restart": relaunch(); return nil
        case "window_start_drag":
            if let event = NSApplication.shared.currentEvent { window(for: surface).performDrag(with: event) }; return nil
        case "window_set_background":
            guard surface === main, let theme = args["theme"] as? String, theme == "light" || theme == "dark",
                  let rgb = args["rgb"] as? [Any], rgb.count == 3 else { return nil }
            let bytes = rgb.compactMap { ($0 as? NSNumber)?.intValue }.filter { (0...255).contains($0) }
            guard bytes.count == 3 else { return nil }
            UserDefaults.standard.set(bytes, forKey: "main-window-paper.\(theme)")
            windowGlass.setPaper(Self.paperColor); return nil
        case "get_system_glass": return systemGlassPayload
        case "window_glass":
            // Only the main window's page places the glass behind it.
            guard surface === main else { throw LocalCommandError(message: "The window's glass belongs to the main window.", code: "forbidden") }
            windowGlass.apply(args); return nil
        case "window_set_theme":
            let theme = args["theme"] as? String
            window(for: surface).appearance = theme == nil ? nil : NSAppearance(named: theme == "light" ? .aqua : .darkAqua); return nil
        case "dictation_unplaced":
            guard surface === main else { return nil }
            model.placeDictationInstead(String((args["text"] as? String ?? "").prefix(1_000_000)), concealed: args["secret"] as? Bool ?? false); return nil
        case "clipboard_write_text": model.copyText(String((args["text"] as? String ?? "").prefix(1_000_000))); return nil
        case "get_fn_key_usage":
            // What macOS does with a lone fn press, whether a shortcut uses fn, and whether the shortcut listener runs.
            if model.allowsSystemIntegration { hotkeys.refreshListener() }
            var usage = FnKeyUsage.payload(raw: model.allowsSystemIntegration ? FnKeyUsage.currentRawValue() : nil,
                                      hotkeys: backend.settings["hotkeys"] as? [String: Any] ?? [:], listenerReady: hotkeys.isListening)
            usage["accessibility"] = AXIsProcessTrusted()
            usage["input_monitoring"] = CGPreflightListenEventAccess()
            usage["push_to_talk_ready"] = hotkeys.isAvailable(.pushToTalk)
            usage["persistent_ready"] = hotkeys.isAvailable(.persistent)
            usage["command_ready"] = hotkeys.isAvailable(.command)
            usage["persistent_command_ready"] = hotkeys.isAvailable(.persistentCommand)
            return usage
        case "mark_onboarding_reached_tryit":
            _ = try await backend.invoke(name, args)
            hotkeys.refreshListener()
            return ["hotkey_listener_ready": hotkeys.isListening]
        case "check_for_updates_now":
            guard let checkForUpdates else { throw LocalCommandError(message: "Updates are checked only in the installed app.", kind: "unavailable", code: "updater_unavailable") }
            checkForUpdates(); return nil
        case "install_update":
            guard surface === main, let installUpdate else { throw LocalCommandError(message: "Updates are installed only in the installed app.", kind: "unavailable", code: "updater_unavailable") }
            installUpdate(); return nil
        case "get_update_status":
            // Outside the installed app there is no updater, so never an update.
            return updateStatus?() ?? UpdateAvailability.Status.none.payload
        case "respond_agent_permission":
            // Only the island, where the request is shown, can answer it.
            guard surface === command else { throw LocalCommandError(message: "Agent requests are answered in the island.", code: "forbidden") }
            try agents.respondToPermission(id: args["id"] as? String ?? "", decision: args["decision"] as? String ?? "")
            return nil
        case "set_island_confirmation":
            // The island names the approval it shows; native checks it is the held-key question's own.
            if surface === command {
                let request = args["active"] as? Bool == true ? args["requestId"] as? String : nil
                islandKeys.show(request, answersByKey: approvalAnswersByKey(request), at: ProcessInfo.processInfo.systemUptime)
                synchronizeHotkeys()
            }
            return nil
        case "command_island_left":
            if surface === command, let id = args["leaveId"] as? String { commandLeave.acknowledge(id) }
            return nil
        case "cancel_recording": model.cancelRecording(); return nil
        case "close_command_modal", "hide_command_modal":
            if let id = islandNotices.currentID { _ = islandNotices.leave(id: id); return nil }
            model.cancel(); return nil
        case "assistant_task_stop":
            guard surface === command, let raw = args["id"] as? String, let id = UUID(uuidString: raw) else { throw LocalCommandError(message: "Tasks are controlled from the island.", code: "forbidden") }
            _ = try await assistantTaskTool(["op": "stop", "task_id": id.uuidString]); return nil
        case "conversation_end":
            guard surface === command else { throw LocalCommandError(message: "The conversation is ended from the island.", code: "forbidden") }
            if conversation?.phase == .ended || conversation?.phase == .finishing { markerExpanded = false }
            conversation?.end(); scheduleSynchronization(); return nil
        case "conversation_close":
            guard surface === command else { throw LocalCommandError(message: "The conversation is closed from the island.", code: "forbidden") }
            conversation?.dismiss(); scheduleSynchronization(); return nil
        default:
            do { return try await backend.invoke(name, args) }
            catch {
                if error.localizedDescription.hasPrefix("Local command not yet implemented") { unsupportedCommands.insert(name) }
                throw error
            }
        }
    }
    static let approvalCommands: Set<String> = ["respond_mcp_tool_approval", "remove_agent_task_picture", "remove_agent_task_context"]
    static let mcpConfigurationCommands: Set<String> = ["pick_mcp_servers_root", "save_mcp_server", "delete_mcp_server", "refresh_mcp_server_tools", "reload_mcp_config", "import_mcp_config_folder", "update_mcp_tool_approval_policy", "update_mcp_tool_enabled", "update_mcp_tool_settings", "scaffold_mcp_server", "probe_server_runtime"]
    private func window(for surface: WebSurface) -> NSWindow {
        surface === main ? mainWindow : surface === overlay ? speakingPanel : commandPanel
    }
    private func toastAction(_ notice: ToastNotice, _ action: String) {
        switch (notice.kind, action) {
        case ("learned", "undo"):
            if let id = notice.data["learnedId"] as? String { backend.undoLearnedCorrection(id: id) }
        case (_, "open_settings"): openScreen(notice.data["screen"] as? String ?? "settings")
        case (_, "open_history"): openScreen("history")
        case ("shortcuts_off", "open_system_settings"):
            // After a signature change, opening the pane alone may leave this build
            // off the list. Request access only on the person's click.
            if AXIsProcessTrusted() { hotkeys.refreshListener() }
            else { model.requestAccessibility() }
        case (_, "open_system_settings"):
            if let value = notice.data["url"] as? String, let url = URL(string: value), url.scheme == "x-apple.systempreferences" { NSWorkspace.shared.open(url) }
        default: break
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        // Closed, not quit: Sayzen leaves the Dock and keeps listening, running schedules and tasks from the menu bar.
        if sender === mainWindow { applicationHidden(); onMainWindowVisibility?(false) }
        return false
    }
    func windowDidMiniaturize(_ notification: Notification) { applicationHidden() }
    /// Coming back to the window (from Finder, say) checks the Whisper models' files again, so a model removed or
    /// emptied outside Sayzen shows as missing at once. A changed state reaches the pages as provider settings.
    func windowDidBecomeKey(_ notification: Notification) {
        guard (notification.object as? NSWindow) === mainWindow, !shuttingDown else { return }
        model.verifyWhisperFiles(); scheduleSynchronization()
    }
}

// MARK: Hands-free conversations

extension WebCoordinator: ConversationHost {
    /// The hands-free key: starts a conversation, or ends the one that is listening.
    func toggleConversation() {
        if let conversation, conversation.isActive {
            conversation.isListening || conversation.phase == .paused ? conversation.stopListening() : conversation.dismiss()
            scheduleSynchronization(); return
        }
        startConversation()
    }

    /// Whether "Hey Sayzen" should be listened for now: as the setting says, never during a conversation or a
    /// recording, and never with the screen locked or asleep or the battery low.
    private var wantsWakeWord: Bool {
        guard model.allowsSystemIntegration, !shuttingDown, coreAudioOpen else { return false }
        let mode = backend.settings["wake_word"] as? String ?? "agents"
        // Not while Sayzen speaks: it would hear itself.
        // Nor during a call, recorded or not: the other side could say the name and be heard as the person.
        guard mode != "off", conversation?.isActive != true, !model.phase.isBusy, meetings?.isRecording != true, meetings?.callInProgress != true,
              annotate?.isRecording != true, !model.voiceSession.capturing, Date() > speech.speakingUntil,
              listeningConditions.allowsListening else { return false }
        let afterConversation = conversationEndedAt.map { Date().timeIntervalSince($0) < 600 } ?? false
        guard mode == "always" || showsAgentsMinimized || afterConversation else { return false }
        // Asked last: it loads the speech model when that isn't in memory, which only listening for the name
        // should do. Asked first, it reloaded a model released under memory pressure at once.
        return model.whisperReadinessForRecording() == .ready
    }

    /// A new conversation; `initial` is what was said after "Hey Sayzen", answered as its first thought.
    func startConversation(initial: String? = nil) {
        // Not while a held-key question is still being heard or answered: the island shows that, and the conversation
        // would listen behind it.
        guard conversation?.isActive != true, !model.phase.isBusy, !listeningConditions.screenLocked, !listeningConditions.screensAsleep else { return }
        wakeWord.update(armed: false, selection: backend.microphoneSelection)
        // The person is about to speak: Sayzen stops talking, or the conversation would ignore them until it ends.
        speech.stop()
        loadBackgroundSurfaces()
        switch model.whisperReadinessForRecording() {
        case .ready, .loading: break
        case .preparing: toast.present(.model(missing: false)); return
        case .missing: toast.present(.model(missing: true)); return
        }
        stopMicrophoneMonitor()
        // A correction spoken by switching to hands-free still belongs to the same document.
        let previousCommand = model.mode == .assistant && model.phase == .answer ? UUID(uuidString: model.currentConversationID) : nil
        if model.phase == .answer || model.phase == .error { model.cancel(continuingDrawing: previousCommand) }
        let timing = AssistantConversation.Timing(silence: .seconds(60 * max(1, backend.settings["assistant_silence_minutes"] as? Double ?? 2)))
        let started = AssistantConversation(host: self, timing: timing)
        if let previousCommand { computer.continueFrom(previousCommand, in: started.id) }
        // What the microphone hears while Sayzen speaks is Sayzen.
        started.ignoresSpeech = { [weak self] in (self?.speech.speakingUntil ?? .distantPast) > Date() }
        started.onSpokenStop = { [weak self, weak started] in
            guard let self, let started, self.conversation === started else { return }
            // A paused conversation can still be transcribing its last words. Its
            // Stop belongs to that turn, never to a newer held Command.
            if let owner = self.computer.active?.operation, owner == started.currentTurn { self.computer.cancel() }
            if started.isListening {
                self.computer.clearDrawings()
                self.speech.stop()
            }
            if self.pendingReplySpeech?.turn == started.currentTurn { self.pendingReplySpeech = nil }
        }
        started.onVoiceInterruption = { [weak self, weak started] in
            guard let self, let started, let owner = self.computer.interruptVoice(started) else { return }
            if self.pendingReplySpeech?.turn == owner { self.pendingReplySpeech = nil }
        }
        // Talk can start a moment before speech. Closing the hint or the document
        // during that gap must never redirect the practice request into a different window.
        let sample = practice
        started.computerFocus = { [weak self] in
            guard let self, self.computer.enabled else { return nil }
            return self.computer.focus(NSWorkspace.shared.frontmostApplication?.processIdentifier, sample: sample)
        }
        started.allowsSpeechInterruption = { [weak self] in
            guard let self else { return false }
            return MicrophoneDevices.canInterruptSpeech(selection: self.backend.microphoneSelection)
        }
        conversation = started; model.handsFreeConversation = started.id
        // A new conversation starts with a clean island: what earlier ones finished or stopped stays in History.
        assistantTasks.beginSession()
        homeChanged()
        started.pendingRequest = initial
        conversationMicrophone = backend.microphoneSelection
        scheduleSynchronization()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await started.start(selection: self.backend.microphoneSelection)
            }
            // Cancelled by what took the microphone over (a pause, a stop, Close): that owns the conversation now.
            catch is CancellationError {}
            catch {
                started.dismiss()
                self.toast.present(.conversationMicrophone(denied: (error as? CaptureError) == .microphoneDenied))
            }
        }
    }

    var conversationSnapshot: [String: Any]? {
        guard let conversation, !conversation.dismissed else { return nil }
        var value = conversation.snapshot
        // Each step named as the island words it: Sayzen's own tools by their server and name.
        value["steps"] = (value["steps"] as? [[String: Any]] ?? []).map { step in
            var item = step, metadata = mcp.toolMetadata(name: step["name"] as? String ?? "")
            item["serverId"] = metadata["serverId"]; item["toolName"] = metadata["toolName"]; item["title"] = metadata["toolTitle"]
            metadata.removeAll(); return item
        }
        return value
    }

    func conversationTranscribe(_ url: URL) async throws -> String { try await model.conversationTranscript(url) }
    func conversationTranscribe(samples: [Float]) async throws -> String { try await model.conversationTranscript(samples: samples) }

    func conversationRespond(system: String, systemContext: String, messages: [[String: Any]], tools: [[String: Any]],
                             onText: @escaping @MainActor (String) -> Void, onTool: @escaping @MainActor ([String: Any]) -> Void,
                             execute: @escaping @MainActor (String, [String: Any]) async -> String) async throws -> String {
        assistantTasks.expirePersonalResults()
        guard let voiceTurn = conversation?.voiceTurn else { throw CancellationError() }
        var offered = MacControl.direct(tools, and: AssistantTasks.name, AssistantConversation.endToolName)
        if conversation?.isListening == true { offered.append(VoiceAction.definition) }
        return try await model.conversationReply(system: system + "\n\n" + AssistantTasks.instructions + MacControl.instructions(for: offered),
            systemContext: systemContext, messages: messages, tools: offered,
            onText: onText, onTool: onTool, execute: execute, voiceTurn: voiceTurn)
    }

    /// Pictures aren't part of a conversation (no screen is captured, no copied picture is offered), so the agent
    /// tool offers none and the clipboard-picture tools aren't there.
    static let pictureTools: Set<String> = ["mcp__sayzen__analyze_image", "mcp__sayzen__use_clipboard_image"]
    func conversationTools() async -> [[String: Any]] {
        ((try? await model.availableTools?(.coordinator)) ?? []).filter { !Self.pictureTools.contains($0["name"] as? String ?? "") }.map { tool in
            guard tool["name"] as? String == AgentToolDefinition.name, var schema = tool["input_schema"] as? [String: Any],
                  var properties = schema["properties"] as? [String: Any] else { return tool }
            properties.removeValue(forKey: "attach_image"); schema["properties"] = properties
            var offered = tool; offered["input_schema"] = schema; return offered
        }
    }

    func conversationExecute(name: String, arguments: [String: Any], conversation: UUID, turn: UUID) async -> String {
        guard !Self.pictureTools.contains(name) else { return "Error: Pictures aren't available in a hands-free conversation." }
        var arguments = arguments.filter { !$0.key.hasPrefix("_") }
        if name == AgentToolDefinition.name {
            arguments.removeValue(forKey: "attach_image")
            arguments["_conversation"] = conversation.uuidString
            try? await agents.refreshProjectCatalogIfNeeded(arguments: arguments)
        }
        // Paused for a held-key question: its tools (and any approval they ask for) wait until it listens again,
        // so nothing is asked behind the question on screen.
        while let current = self.conversation, current.id == conversation, current.phase == .paused {
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return "Error: The conversation ended." }
        }
        guard let current = self.conversation, current.id == conversation, !current.dismissed else { return "Error: The conversation ended." }
        // Each answer is its own operation: limits like web searches per answer start again with every turn.
        do {
            if name == VoiceAction.name { return try await voiceAction(arguments, operation: turn, handsFree: true) }
            return try await mcp.callTool(name: name, arguments: arguments, operationID: turn)
        }
        catch { return "Error: " + error.localizedDescription }
    }

    func conversationContext(conversation: UUID) -> String {
        let formatter = DateFormatter(); formatter.dateStyle = .full; formatter.timeStyle = .short
        let tasks = agents.conversationDigest(session: conversation)
        return "Now: \(formatter.string(from: Date())).\n" + Browsers.context() + "\n"
            + "Sayzen task threads: " + assistantTasks.digest() + "\n"
            + (tasks.isEmpty ? "Agent tasks: none yet." : "Agent tasks (this conversation's, and any running): " + WebSurface.json(tasks))
    }

    func conversationRecord(conversation: UUID, said: String, reply: String, error: String?, audio: [Float], tools: [[String: Any]]) {
        let entries = tools.map { tool -> StoredToolEntry in
            let name = tool["name"] as? String ?? "", metadata = mcp.toolMetadata(name: name)
            var entry = StoredToolEntry(id: tool["id"] as? String ?? UUID().uuidString, name: name, arguments: StoredToolEntry.keptArguments(WebSurface.json(tool["input"] ?? [:]), name: name),
                                        result: StoredToolEntry.kept(tool["result"] as? String ?? "", name: name), status: tool["status"] as? String ?? "completed")
            entry.serverID = metadata["serverId"] as? String; entry.serverName = metadata["serverName"] as? String
            entry.toolName = metadata["toolName"] as? String; entry.title = metadata["toolTitle"] as? String
            return entry
        }
        model.appendConversationTurn(conversation: conversation, said: said, reply: reply, error: error, audio: audio, tools: entries)
        main.emit("history-updated")
        // A spoken conversation's replies are read aloud when Settings › Assistant says so; Home's chat is read on screen.
        if self.conversation?.id == conversation, error == nil, !reply.isEmpty, backend.settings["speak_replies"] as? Bool == true {
            if let turn = self.conversation?.currentTurn {
                pendingReplySpeech = (turn, reply)
                speakPendingReply()
            }
        }
    }

    func computerAttended(_ turn: UUID) -> Bool {
        guard !shuttingDown, model.allowsSystemIntegration, !listeningConditions.screenLocked, !listeningConditions.screensAsleep,
              command.isReady, commandPanel.isVisible, !commandLeaving, !annotateOnScreen, !meetingCard,
              !mcp.hasPendingApproval(outside: [turn]), agents.permissionSummary == nil else { return false }
        if conversation?.currentTurn == turn {
            return conversation?.isListening == true && conversation?.thinking == true && conversation?.hasPendingInput == false
        }
        return model.mode == .assistant && model.phase == .thinking && model.currentTurnID == turn.uuidString
    }

    func conversationChanged() {
        if let turn = computer.active?.operation, conversation?.currentTurn == turn, conversation?.isListening != true { computer.cancel() }
        if conversation?.isListening != true, conversation?.phase != .paused {
            pendingTaskResults.removeAll(); taskSummary?.cancel()
        }
        scheduleSynchronization(); homeChanged(); speakPendingReply()
    }
    func conversationEnded() {
        conversationEndedAt = Date()
        showHomeApprovalAgain(); homeChanged()
        scheduleSynchronization()
        // Ten minutes on, "Hey Sayzen" stops listening unless agents still work.
        Task { [weak self] in try? await Task.sleep(for: .seconds(601)); self?.scheduleSynchronization() }
    }
}
