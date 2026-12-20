import AppKit
import AVFoundation
import Carbon

enum CaptureError: LocalizedError {
    case microphoneDenied, cannotRecord, emptyRecording
    var errorDescription: String? {
        switch self {
        case .microphoneDenied: return "Allow microphone access in System Settings → Privacy & Security → Microphone, then try again."
        case .cannotRecord: return "The microphone could not start. Check your input device and try again."
        case .emptyRecording: return "The recording was empty. Try speaking a little longer."
        }
    }
}

/// Whether a focused element takes typed text. Dictation is pasted only into such an element; anywhere else it goes
/// to the clipboard. Pure, so the rule is testable without a live interface.
enum TextInputDetection {
    struct Traits: Equatable {
        var role: String?
        var subrole: String?
        /// The element's value can be set (an editable field rather than static text).
        var valueSettable = false
        /// The element reports an insertion point or selection.
        var hasSelectedTextRange = false
        /// Inside web `contenteditable` content (WebKit and Chromium expose `AXEditableAncestor`).
        var hasEditableAncestor = false
    }
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    /// Controls that never take typed text. Anything else that isn't clearly a text box (a web area, a group, an app
    /// that doesn't describe its interface) is unknown rather than "not text".
    static let nonTextRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXSlider",
        "AXList", "AXTable", "AXOutline", "AXBrowser", "AXImage", "AXStaticText", "AXMenu", "AXMenuBar", "AXMenuItem", "AXTabGroup",
        "AXToolbar", "AXDisclosureTriangle", "AXIncrementor", "AXColorWell", "AXLink"]
    enum Verdict: Equatable { case text, notText, unknown }
    static func isSecure(_ traits: Traits) -> Bool { traits.role == "AXSecureTextField" || traits.subrole == "AXSecureTextField" }
    static func verdict(_ traits: Traits) -> Verdict {
        // Never paste dictation into a password field.
        if isSecure(traits) { return .notText }
        if let role = traits.role, textRoles.contains(role) { return .text }
        if traits.hasSelectedTextRange && (traits.valueSettable || traits.hasEditableAncestor) { return .text }
        if let role = traits.role, nonTextRoles.contains(role) { return .notText }
        return .unknown
    }
    static func acceptsText(_ traits: Traits) -> Bool { verdict(traits) == .text }
}

@MainActor enum DesktopInsertion {
    struct Target {
        let application: NSRunningApplication
        let focusedElement: AXUIElement?
        let selection: String
        let browserURL: URL?
        /// The focused element was a text box when the target was captured (see `TextInputDetection`).
        var acceptsText = false
        var secureField = false
        var focusedWindow: ComputerAX?
    }
    /// Electron and Chromium apps build their accessibility tree only when an assistive app asks for it, and until then
    /// their text boxes look like plain web areas. Asking costs nothing elsewhere: other apps ignore the attribute.
    private static var askedForAccessibility: Set<pid_t> = []
    static func requestAccessibility(_ application: NSRunningApplication) {
        guard askedForAccessibility.insert(application.processIdentifier).inserted else { return }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(application.processIdentifier), "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }
    /// Where the text should go now, judged at the end of the recording from whatever is focused then: by now an app
    /// that was asked for its accessibility tree at the start has built it.
    static func insertionVerdict(for target: Target, requireFrontmost: Bool = true) -> TextInputDetection.Verdict {
        guard AXIsProcessTrusted(), !target.application.isTerminated else { return .notText }
        if requireFrontmost, NSWorkspace.shared.frontmostApplication?.processIdentifier != target.application.processIdentifier { return .notText }
        if target.acceptsText { return .text }
        guard let focus = currentFocus(of: target.application) else { return .unknown }
        return TextInputDetection.verdict(traits(of: focus))
    }
    static func focusIsSecure(for target: Target) -> Bool {
        currentFocus(of: target.application).map { TextInputDetection.isSecure(traits(of: $0)) } ?? false
    }
    private static func currentFocus(of application: NSRunningApplication) -> AXUIElement? {
        var raw: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(application.processIdentifier), kAXFocusedUIElementAttribute as CFString, &raw)
        return raw.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    /// A computer-use request may concern a different window. The foreground selection stays
    /// local until the person has chosen which window to share.
    static func captureTarget(readSelection: Bool = true) -> Target? {
        guard let application = NSWorkspace.shared.frontmostApplication, application.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        guard AXIsProcessTrusted() else { return Target(application: application, focusedElement: nil, selection: "", browserURL: nil) }
        requestAccessibility(application)
        let app = AXUIElementCreateApplication(application.processIdentifier)
        var rawFocus: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &rawFocus)
        let focus: AXUIElement? = rawFocus.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        var selection: CFTypeRef?
        let field = focus.map { traits(of: $0) }
        let secure = field.map(TextInputDetection.isSecure) ?? false
        if readSelection, !secure, let focus { AXUIElementCopyAttributeValue(focus, kAXSelectedTextAttribute as CFString, &selection) }
        var rawWindow: CFTypeRef?, rawDocument: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &rawWindow)
        if !secure, let rawWindow, CFGetTypeID(rawWindow) == AXUIElementGetTypeID() {
            AXUIElementCopyAttributeValue(rawWindow as! AXUIElement, kAXDocumentAttribute as CFString, &rawDocument)
        }
        let browserURL = secure ? nil : webURL(rawDocument) ?? focusedWebURL(focus)
        return Target(application: application, focusedElement: focus, selection: selection as? String ?? "", browserURL: browserURL,
                      acceptsText: field.map(TextInputDetection.acceptsText) ?? false, secureField: secure, focusedWindow: readSelection ? nil : ComputerAX(rawWindow))
    }
    static func traits(of element: AXUIElement) -> TextInputDetection.Traits {
        func copy(_ attribute: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
        }
        var settable = DarwinBoolean(false)
        let valueSettable = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
        return .init(role: copy(kAXRoleAttribute) as? String, subrole: copy(kAXSubroleAttribute) as? String, valueSettable: valueSettable,
                     hasSelectedTextRange: copy(kAXSelectedTextRangeAttribute) != nil, hasEditableAncestor: copy("AXEditableAncestor") != nil)
    }
    private static func webURL(_ value: CFTypeRef?) -> URL? {
        let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
        return url.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") && $0.host != nil ? $0 : nil }
    }
    private static func focusedWebURL(_ focus: AXUIElement?) -> URL? {
        // Browsers may expose the page URL on AXWebArea instead of AXWindow's
        // AXDocument. Walk only the focused ancestry; do not scan other tabs.
        var current = focus, visited: [AXUIElement] = []
        for _ in 0..<16 {
            guard let element = current, !visited.contains(where: { CFEqual($0, element) }) else { break }
            visited.append(element)
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            if role as? String == "AXWebArea" {
                var value: CFTypeRef?
                AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &value)
                if let url = webURL(value) { return url }
                AXUIElementCopyAttributeValue(element, kAXDocumentAttribute as CFString, &value)
                if let url = webURL(value) { return url }
            }
            var parent: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent)
            current = parent.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        }
        return nil
    }
    static func paste(_ text: String, target: Target, retainClipboard: Bool) async -> Bool {
        guard AXIsProcessTrusted(), !target.application.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.application.processIdentifier else { return false }
        // A text box captured at the start must still be the one focused, so the text never lands in another field.
        // When the start couldn't tell (an app that described its interface only later), the app's current focus is used.
        if target.acceptsText, let original = target.focusedElement {
            let app = AXUIElementCreateApplication(target.application.processIdentifier)
            var current: CFTypeRef?
            AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &current)
            guard let current, CFEqual(original, current) else { return false }
        }
        let clipboard = ClipboardLease(inserting: text, transient: !retainClipboard)
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            await clipboard.restoreAfterPaste(retain: retainClipboard); return false
        }
        down.flags = .maskCommand; up.flags = .maskCommand
        down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
        // The text is on its way into the app. What was on the clipboard comes back a moment later by itself:
        // waiting for that here kept every dictation "working" for 0.4 s after its words had landed, and a key
        // pressed in that time was refused.
        clipboard.scheduleRestore(retain: retainClipboard)
        return true
    }
}

@MainActor struct ClipboardLease {
    private typealias Contents = [[NSPasteboard.PasteboardType: Data]]
    private struct Chain {
        let identity: UUID
        var baseline: Contents
        var latestLease: UUID
        var latestSequence: Int
        var retainedSequence = -1
        var ownedChange: Int
    }
    private static var chains: [String: Chain] = [:]
    private let pasteboard: NSPasteboard
    private let identity: UUID
    private let chainID: UUID
    private let sequence: Int
    private let inserted: Contents

    /// The nspasteboard.org markers clipboard managers (and Sayzen's own clipboard history) skip: this text is on the
    /// clipboard only for the paste and leaves it again a moment later.
    static let passingMarkers = ["org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"].map { NSPasteboard.PasteboardType($0) }

    /// `transient`: the text only passes through (the person doesn't keep dictations on the clipboard).
    init(inserting text: String, pasteboard: NSPasteboard = .general, transient: Bool = false) {
        self.pasteboard = pasteboard
        identity = UUID()
        let key = pasteboard.name.rawValue
        // Carry the earliest real clipboard through overlapping app writes. A
        // user's intervening copy starts a new chain with that copy as baseline.
        var chain: Chain
        if let existing = Self.chains[key], existing.ownedChange == pasteboard.changeCount {
            chain = existing; chain.latestSequence += 1
        } else {
            chain = Chain(identity: UUID(), baseline: Self.snapshot(pasteboard), latestLease: identity, latestSequence: 0, ownedChange: pasteboard.changeCount)
        }
        chainID = chain.identity; sequence = chain.latestSequence
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if transient { for marker in Self.passingMarkers { item.setData(Data(), forType: marker) } }
        pasteboard.clearContents(); pasteboard.writeObjects([item])
        inserted = Self.snapshot(pasteboard)
        chain.latestLease = identity; chain.ownedChange = pasteboard.changeCount
        Self.chains[key] = chain
    }
    func restoreAfterPaste(retain: Bool) async { await scheduleRestore(retain: retain).value }

    /// Puts back what was on the clipboard once the paste has had time to read it (0.4 s), unless the text is kept
    /// there or something else was copied meanwhile. Returns at once; the task is there for a caller that waits.
    @discardableResult func scheduleRestore(retain: Bool) -> Task<Void, Never> {
        let key = pasteboard.name.rawValue
        // An intentional retained copy becomes the baseline for a later
        // non-retained paste, even while both grace periods overlap.
        if retain, var chain = Self.chains[key], chain.identity == chainID,
           chain.ownedChange == pasteboard.changeCount, sequence >= chain.retainedSequence {
            chain.baseline = inserted; chain.retainedSequence = sequence
            Self.chains[key] = chain
        }
        // Cancellation after posting Cmd-V must not shorten the grace period.
        let restoration = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard let chain = Self.chains[key], chain.identity == chainID, chain.latestLease == identity else { return }
            defer { Self.chains.removeValue(forKey: key) }
            guard !retain, pasteboard.changeCount == chain.ownedChange else { return }
            pasteboard.clearContents()
            let items = chain.baseline.map { data -> NSPasteboardItem in
                let item = NSPasteboardItem(); for (type, value) in data { item.setData(value, forType: type) }; return item
            }
            if !items.isEmpty { pasteboard.writeObjects(items) }
        }
        return restoration
    }
    private static func snapshot(_ pasteboard: NSPasteboard) -> Contents {
        (pasteboard.pasteboardItems ?? []).map { item in
            var data: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types { data[type] = item.data(forType: type) }
            return data
        }
    }
}
