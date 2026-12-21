import AppKit
import Foundation

/// Where notifications sit: the bottom-right corner of the screen in use, above the Dock.
enum ToastPlacement {
    static let contentWidth: CGFloat = 520
    static let outerPadding: CGFloat = 16
    static let edgeMargin: CGFloat = 16
    static let initialHeight: CGFloat = 120
    static func frame(visibleFrame: NSRect, height: CGFloat) -> NSRect {
        let width = max(1, min(contentWidth + 2 * outerPadding, visibleFrame.width - 2 * edgeMargin))
        let constrainedHeight = max(1, min(height.isFinite ? height : initialHeight, 600))
        return NSRect(x: visibleFrame.maxX - edgeMargin - width,
                      y: visibleFrame.minY + edgeMargin,
                      width: width, height: constrainedHeight)
    }
}

/// One notification. `kind` selects the page's wording (i18n overlay.json, "toast" section) and `data` fills it in,
/// so the text follows the interface language. Actions come back to native through `toast_action`.
struct ToastNotice {
    let id: String
    let kind: String
    let variant: String
    let data: [String: Any]
    let actions: [String]
    let durationMs: Int
    init(kind: String, variant: String = "info", data: [String: Any] = [:], actions: [String] = [], durationMs: Int = 5_000, id: String = UUID().uuidString) {
        self.id = id; self.kind = kind; self.variant = variant; self.data = data; self.actions = actions; self.durationMs = durationMs
    }
    var payload: [String: Any] { ["id": id, "kind": kind, "variant": variant, "data": data, "actions": actions, "durationMs": durationMs] }
    /// What the notification says and offers. Two with the same signature look identical on screen.
    var signature: String {
        let content: [String: Any] = ["kind": kind, "variant": variant, "data": data, "actions": actions]
        let json = (try? JSONSerialization.data(withJSONObject: content, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
        return json ?? "\(kind)|\(variant)|\(actions)|\(data)"
    }
    func with(id: String) -> ToastNotice { ToastNotice(kind: kind, variant: variant, data: data, actions: actions, durationMs: durationMs, id: id) }
    /// The notice to show given those on screen: one identical to a notification already showing takes its id, so
    /// that notification is refreshed (its timer restarts) instead of a copy stacking under it.
    func coalesced(with shown: [ToastNotice]) -> ToastNotice {
        guard !shown.contains(where: { $0.id == id }), let same = shown.first(where: { $0.signature == signature }) else { return self }
        return with(id: same.id)
    }

    /// Dictation outcomes the pill cannot show. Commands show their own outcome in the island, and a too-short press
    /// is usually an accidental tap, so neither becomes a notification. Text that went to the clipboard instead of a
    /// text box is announced for both dictation and the assistant's Paste, since the island has closed by then.
    /// Microphone problems get their own wording: macOS refused access, the input did not start, or it started too slowly.
    /// Problems with the microphone itself (`MicrophoneWatch`) are told for Commands too, since the island can't say
    /// them: it stopped partway, it sent only silence, the lid is closed on the built-in one, a headset is at call quality.
    /// The 10-minute limit is announced a minute ahead, and what happened at the stop replaces the outcome notice
    /// (same id), so one notification says it.
    static func recording(event: String, payload: Any, mode: VoiceMode, microphoneDenied: Bool = false) -> ToastNotice? {
        let value = payload as? [String: Any] ?? [:]
        let code = value["code"] as? String
        switch event {
        case "microphone-disconnected":
            return microphone("microphone_disconnected", actions: ["open_settings"], data: ["screen": "settings/dictation"])
        case "microphone-lid-closed":
            return microphone("microphone_lid_closed", actions: ["open_settings"], data: ["screen": "settings/dictation"])
        case "transcription-no-speech" where value["reason"] as? String == "lid_closed":
            return microphone("microphone_lid_closed", actions: ["open_settings"], data: ["screen": "settings/dictation"])
        case "transcription-no-speech" where value["reason"] as? String == "silent_input":
            return microphone("microphone_silent", actions: ["open_settings"], data: ["screen": "settings/dictation"])
        case "microphone-bluetooth-quality":
            return ToastNotice(kind: "microphone_bluetooth", data: ["name": value["name"] as? String ?? "", "screen": "settings/dictation"],
                               actions: ["open_settings", "dismiss"], durationMs: 12_000, id: "microphone-bluetooth")
        case "recording-duration-warning":
            return ToastNotice(kind: "recording_limit_soon", data: ["minutes": minutes(value["limit_ms"])], durationMs: 12_000, id: "recording-limit")
        case "recording-duration-limit-reached" where mode == .dictation:
            return limitReached(value)
        case "transcription-no-speech" where mode == .dictation:
            return ToastNotice(kind: "no_speech", id: outcomeID)
        case "transcription-error" where mode == .dictation && code == "capture_start_failed" && microphoneDenied:
            return microphone("microphone_denied", actions: ["open_system_settings"], data: ["url": microphonePrivacyURL])
        case "transcription-error" where mode == .dictation && code == "capture_start_failed":
            return microphone("microphone_failed", actions: ["open_settings"], data: ["screen": "settings/dictation"])
        case "transcription-error" where mode == .dictation && code == CaptureStartupWatchdog.errorCode:
            return microphone("microphone_timeout", actions: ["open_settings"], data: ["screen": "settings/dictation"])
        case "transcription-error" where mode == .dictation && value["code"] as? String != "too_short":
            return ToastNotice(kind: "dictation_failed", variant: "error", data: ["message": value["message"] as? String ?? ""], durationMs: 8_000, id: outcomeID)
        case "text-copied":
            return ToastNotice(kind: "copied", id: "copied")
        case "recording-start-blocked" where value["reason"] as? String == "processing_in_progress":
            return ToastNotice(kind: "still_working", id: "still-working")
        default: return nil
        }
    }
    /// A dictation's no-speech or failure notice. The 10-minute stop's notice takes the same id, so it replaces it.
    static let outcomeID = "dictation-outcome"
    private static func minutes(_ milliseconds: Any?) -> String {
        String(max(1, ((milliseconds as? Int) ?? RecordingDurationPolicy.limitMilliseconds) / 60_000))
    }
    /// What happened when a dictation reached the limit: typed in, on the clipboard (replacing "Copied"), not
    /// transcribed with the recording kept in History, not transcribed, or no speech in it.
    private static func limitReached(_ value: [String: Any]) -> ToastNotice? {
        let data: [String: Any] = ["minutes": minutes(value["limit_ms"]), "screen": "history"]
        switch value["outcome"] as? String {
        case "success" where value["pasted"] as? Bool == true:
            return ToastNotice(kind: "recording_limit_typed", data: data, durationMs: 8_000, id: "recording-limit")
        case "success":
            return ToastNotice(kind: "recording_limit_copied", data: data, durationMs: 8_000, id: "copied")
        case "failed_audio_saved":
            return ToastNotice(kind: "recording_limit_saved", variant: "error", data: data, actions: ["open_history", "dismiss"], durationMs: 12_000, id: outcomeID)
        case "failed_no_history":
            return ToastNotice(kind: "recording_limit_failed", variant: "error", data: data, durationMs: 10_000, id: outcomeID)
        case "no_speech":
            return ToastNotice(kind: "recording_limit_no_speech", data: data, durationMs: 8_000, id: outcomeID)
        default: return nil
        }
    }
    /// A conversation's microphone didn't open: denied, or it failed.
    static func conversationMicrophone(denied: Bool) -> ToastNotice {
        denied ? microphone("microphone_denied", actions: ["open_system_settings"], data: ["url": microphonePrivacyURL])
               : microphone("microphone_failed", actions: ["open_settings"], data: ["screen": "settings/dictation"])
    }
    static let microphonePrivacyURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
    private static func microphone(_ kind: String, actions: [String], data: [String: Any]) -> ToastNotice {
        ToastNotice(kind: kind, variant: "error", data: data, actions: actions + ["dismiss"], durationMs: 10_000, id: "microphone")
    }
    /// A shortcut was pressed but no transcription model can run yet: none is downloaded, or the selected one is still
    /// downloading or loading.
    static func model(missing: Bool) -> ToastNotice {
        missing
            ? ToastNotice(kind: "model_missing", variant: "error", data: ["screen": "settings/dictation"], actions: ["open_settings", "dismiss"], durationMs: 10_000, id: "model")
            : ToastNotice(kind: "model_loading", id: "model")
    }
    /// The shortcut listener cannot run without Accessibility, so a shortcut press never reaches Sayzen.
    static var shortcutsOff: ToastNotice {
        ToastNotice(kind: "shortcuts_off", actions: ["open_system_settings", "dismiss"], durationMs: 12_000, id: "shortcuts-off")
    }
    /// A word the person corrected in dictated text went into the Dictionary; Undo takes it out again.
    /// `spelling` is "yes" when only its capitals changed, so the wording doesn't repeat the word.
    static func learned(_ payload: Any) -> ToastNotice? {
        guard let value = payload as? [String: Any], let id = value["learnedId"] as? String, let word = value["word"] as? String else { return nil }
        return ToastNotice(kind: "learned", data: ["learnedId": id, "word": word, "heard": value["heard"] as? String ?? "", "spelling": value["spelling"] as? String ?? "no"],
                           actions: ["undo"], durationMs: 8_000, id: "learned-" + id)
    }
}

private final class NotificationWebPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The notification window (app/toast.html). Native decides what to show; the page stacks, times and animates the
/// notifications, reports its height, and asks to be hidden when the last one is gone.
@MainActor final class ToastSurface: NSObject {
    let surface: WebSurface
    let panel: NSPanel
    var screenProvider: (() -> NSScreen?)?
    var themeProvider: (() -> [String: Any])?
    var onAction: ((ToastNotice, String) -> Void)?
    private var measuredHeight: CGFloat = ToastPlacement.initialHeight
    private var pending: [ToastNotice] = []
    private var shown: [String: ToastNotice] = [:]
    private var screenObserver: NSObjectProtocol?

    init(root: URL, assets: LocalAssetRegistry, loadNow: Bool = true) {
        surface = WebSurface(label: "toast", page: "app/toast.html", root: root, assets: assets, loadNow: loadNow)
        panel = NotificationWebPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior.formUnion([.canJoinAllSpaces, .fullScreenAuxiliary])
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false; panel.worksWhenModal = true; panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true; panel.isMovableByWindowBackground = false
        panel.contentView = surface.view
        super.init()
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if self?.panel.isVisible == true { self?.position() } }
        }
        position()
    }
    func attach(to coordinator: WebCoordinator) { surface.coordinator = coordinator }
    /// Shows a notification, or queues it until the page is ready. A notice with the same id, or one identical to a
    /// notification already showing, replaces it rather than stacking a copy.
    func present(_ notice: ToastNotice) {
        guard surface.isReady else {
            pending.removeAll { $0.id == notice.id || $0.signature == notice.signature }
            if pending.count >= 16 { pending.removeFirst() }
            pending.append(notice); return
        }
        let notice = notice.coalesced(with: Array(shown.values))
        shown[notice.id] = notice
        if shown.count > 32, let oldest = shown.keys.first(where: { $0 != notice.id }) { shown.removeValue(forKey: oldest) }
        if !panel.isVisible { position(); panel.orderFrontRegardless() }
        surface.emit("toast-show", notice.payload)
    }
    func dismissShortcutReminder() {
        let id = ToastNotice.shortcutsOff.id
        pending.removeAll { $0.id == id }
        if shown.removeValue(forKey: id) != nil { surface.emit("toast-dismiss", id) }
    }
    /// Commands from the toast page only.
    func invoke(_ name: String, args: [String: Any]) throws -> Any? {
        switch name {
        case "mark_toast_webview_ready":
            surface.isReady = true; updateTheme()
            let queued = pending; pending.removeAll()
            queued.forEach(present)
            return nil
        case "resize_toast_overlay":
            if let height = args["height"] as? Double, height.isFinite { measuredHeight = CGFloat(height); position() }
            // Clicks reach the notifications only while some are shown; otherwise the corner stays usable.
            panel.ignoresMouseEvents = measuredHeight <= 1
            return nil
        case "hide_toast_overlay": hide(); return nil
        case "toast_action":
            guard let id = args["id"] as? String, let action = args["action"] as? String, let notice = shown[id] else { return nil }
            guard notice.actions.contains(action) else { throw LocalCommandError(message: "This notification has no such action.", code: "forbidden") }
            shown.removeValue(forKey: id)
            onAction?(notice, action); return nil
        case "toast_dismissed":
            if let id = args["id"] as? String { shown.removeValue(forKey: id) }; return nil
        default: throw LocalCommandError(message: "The notification window cannot do that.", code: "forbidden")
        }
    }
    func hide() { panel.orderOut(nil); panel.ignoresMouseEvents = true }
    func updateTheme() {
        guard surface.isLoaded else { return }
        surface.emit("toast-theme", themeProvider?() ?? ["theme": "dark", "accent": "graphite"])
    }
    func settingsChanged(_ settings: [String: Any]) {
        updateTheme()
        if surface.isLoaded { surface.emit("settings-changed", settings) }
    }
    private func position() {
        guard let screen = screenProvider?() ?? NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main else { return }
        panel.setFrame(ToastPlacement.frame(visibleFrame: screen.visibleFrame, height: measuredHeight), display: true)
    }
    func shutdown() {
        hide(); pending.removeAll(); shown.removeAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }; screenObserver = nil
        surface.view.configuration.userContentController.removeScriptMessageHandler(forName: "sayzen")
    }
}
