import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

enum NativeHotkeySlot: String, CaseIterable {
    case pushToTalk = "push_to_talk", persistent, command, persistentCommand = "persistent_command", pasteLast = "paste_last", annotate
    var persistent: Bool { self == .persistent || self == .persistentCommand }
    /// A key that does something at once instead of recording: typing the last dictation again, or starting and
    /// stopping Annotate.
    var isAction: Bool { self == .pasteLast || self == .annotate }
    var mode: VoiceMode { self == .command || self == .persistentCommand ? .assistant : .dictation }
}

struct NativeHotkeyBinding: Equatable {
    static let genericMask: UInt64 = 0x9E0000
    static let deviceMask: UInt64 = 0x207F
    let keycode: Int
    let isModifier: Bool
    let flags: UInt64
    let deviceFlags: UInt64
    let activation: String
    var isDoubleTap: Bool { activation == "double_tap_hold" || activation == "double_tap_toggle" }
    var genericPrimary: Bool { deviceFlags & 0x4000 != 0 }

    init?(dictionary: [String: Any]) {
        guard let keycode = dictionary["primary_keycode"] as? Int, (0...65_535).contains(keycode) else { return nil }
        self.keycode = keycode
        isModifier = dictionary["primary_is_modifier"] as? Bool ?? dictionary["is_modifier"] as? Bool ?? false
        flags = UInt64(max(0, (dictionary["required_flags"] as? NSNumber)?.int64Value ?? 0)) & Self.genericMask
        deviceFlags = UInt64(max(0, ((dictionary["required_device_flags"] ?? dictionary["device_flags"]) as? NSNumber)?.int64Value ?? 0))
        let value = dictionary["activation"] as? String ?? "press"
        activation = ["double_tap_hold", "double_tap_toggle"].contains(value) ? value : "press"
    }
    var dictionary: [String: Any] {
        ["primary_keycode": keycode, "primary_is_modifier": isModifier, "required_flags": flags,
         "required_device_flags": deviceFlags, "activation": activation]
    }
    func matchesPrimary(_ code: Int) -> Bool {
        code == keycode || (isModifier && genericPrimary && Self.modifierFlag(code) != 0 && Self.modifierFlag(code) == Self.modifierFlag(keycode))
    }
    func matchesFlags(_ actual: UInt64) -> Bool {
        let primary = isModifier ? Self.modifierFlag(keycode) : 0
        let wanted = flags & ~primary
        let current = actual & Self.genericMask & ~primary
        let requiredDevices = deviceFlags & Self.deviceMask
        return wanted == current && (actual & requiredDevices) == requiredDevices
    }
    func overlaps(_ other: Self) -> Bool {
        let samePrimary = matchesPrimary(other.keycode) || other.matchesPrimary(keycode)
        let left = deviceFlags & Self.deviceMask, right = other.deviceFlags & Self.deviceMask
        return samePrimary && isModifier == other.isModifier && flags == other.flags && (left == 0 || right == 0 || left == right)
    }
    static func modifierFlag(_ code: Int) -> UInt64 {
        switch code {
        case 56, 60: return 0x20000
        case 59, 62: return 0x40000
        case 58, 61: return 0x80000
        case 55, 54: return 0x100000
        case 63: return 0x800000
        case 57: return 0x10000
        default: return 0
        }
    }
    static func deviceFlag(_ code: Int) -> UInt64 {
        switch code {
        case 59: return 0x1
        case 56: return 0x2
        case 60: return 0x4
        case 55: return 0x8
        case 54: return 0x10
        case 58: return 0x20
        case 61: return 0x40
        case 62: return 0x2000
        default: return 0
        }
    }
}

struct NativeHotkeyEvent {
    enum Kind { case down, up, flagsChanged, tick }
    let kind: Kind
    let keycode: Int
    let flags: UInt64
    let time: TimeInterval
    var isRepeat = false
    var allowsSessionKeys = true
}

enum NativeHotkeyAction: Equatable {
    case start(VoiceMode, Bool), startBlocked(VoiceMode), promoteToPersistent(VoiceMode), replaceWithPersistent(VoiceMode)
    case stop, cancelRecording, paste, cancel, captured(NativeHotkeyBinding), captureCancelled, pasteLast, annotate
}

struct NativeHotkeyResult {
    var actions: [NativeHotkeyAction] = []
    var suppress = false
}

/// Pure key-state machine. Event timestamps make double taps deterministic;
/// no AppKit event, permission, microphone, or timer is needed by its tests.
struct NativeHotkeyReducer {
    private(set) var bindings: [NativeHotkeySlot: NativeHotkeyBinding] = [:]
    private(set) var collisions: [String] = []
    private(set) var capturing = false
    private var held = Set<Int>()
    private var suppressed = Set<Int>()
    private var holdOwner: (slot: NativeHotkeySlot, key: Int, pressedAt: TimeInterval)?
    private var holdReleasedAt: TimeInterval?
    private var downTimes: [NativeHotkeySlot: TimeInterval] = [:]
    private var firstReleases: [NativeHotkeySlot: TimeInterval] = [:]
    private var doubleTriggered = Set<NativeHotkeySlot>()
    private var captureCandidate: NativeHotkeyBinding?
    private var sessionActive = false
    private var computerActive = false
    private var secondEscapeUntil: TimeInterval?
    private var canStartHold = true
    private var recording = false
    private var enterToPaste = true
    // integer milliseconds: a first hold <=250ms, then a gap <=450ms.
    let firstTapMaximumDuration: TimeInterval = 0.25
    let doubleTapInterval: TimeInterval = 0.45
    /// Hands-free by chord (fn + Space) only counts when the second key follows the dictation key at once. Space
    /// pressed later in a held dictation is a stray key, not a request to keep listening, and is swallowed.
    let chordWindow: TimeInterval = 0.6

    mutating func configure(_ settings: [String: Any]) {
        resetKeys(); bindings.removeAll(); collisions.removeAll()
        let values = settings["hotkeys"] as? [String: Any] ?? settings
        if let enabled = values["enter_to_paste"] as? Bool { enterToPaste = enabled }
        for slot in NativeHotkeySlot.allCases {
            guard let raw = values[slot.rawValue] as? [String: Any], let binding = NativeHotkeyBinding(dictionary: raw) else { continue }
            let conflict = bindings.first { existing in
                guard existing.value.overlaps(binding) else { return false }
                return !Self.canShare(existing.key, existing.value, slot, binding)
            }
            if let conflict { collisions.append("\(conflict.key.rawValue):\(slot.rawValue)") }
            else { bindings[slot] = binding }
        }
    }
    mutating func setSession(active: Bool, recording: Bool, enterToPaste: Bool, canStartHold: Bool? = nil, computerActive: Bool = false) {
        self.computerActive = computerActive
        sessionActive = active; self.recording = recording; self.enterToPaste = enterToPaste
        self.canStartHold = canStartHold ?? !active
    }
    mutating func setCapturing(_ enabled: Bool) {
        resetKeys(); capturing = enabled
    }
    mutating func resetKeys() {
        held.removeAll(); suppressed.removeAll(); holdOwner = nil; holdReleasedAt = nil
        downTimes.removeAll(); firstReleases.removeAll(); doubleTriggered.removeAll()
        captureCandidate = nil
    }
    mutating func interrupt() -> [NativeHotkeyAction] {
        let needsStop = holdOwner != nil
        resetKeys()
        return needsStop ? [.stop] : []
    }

    mutating func handle(_ event: NativeHotkeyEvent) -> NativeHotkeyResult {
        let expired = expireHoldGrace(at: event.time)
        if event.kind == .tick {
            return .init(actions: expired)
        }
        let wasDown = held.contains(event.keycode)
        let down: Bool
        if event.kind == .flagsChanged {
            let device = NativeHotkeyBinding.deviceFlag(event.keycode)
            if device != 0 { down = event.flags & device != 0 }
            else { down = event.flags & NativeHotkeyBinding.modifierFlag(event.keycode) != 0 }
        } else { down = event.kind == .down }
        if event.isRepeat || down == wasDown {
            return .init(actions: expired, suppress: suppressed.contains(event.keycode))
        }
        if down { held.insert(event.keycode) } else { held.remove(event.keycode) }
        // The system Force Quit chord must remain available.
        if event.keycode == 53, event.flags & 0x180000 == 0x180000 { return .init(actions: expired) }
        if capturing { return capture(event, down: down) }
        var result = NativeHotkeyResult(actions: expired, suppress: suppressed.contains(event.keycode))
        if !down { suppressed.remove(event.keycode) }
        if let owner = holdOwner, holdReleasedAt == nil,
           (!held.contains(owner.key) || bindings[owner.slot]?.matchesFlags(event.flags) != true) {
            if !held.contains(owner.key), event.time - owner.pressedAt <= firstTapMaximumDuration,
               pairedPersistentBinding(for: owner.slot) != nil {
                // Shared-key Holding -> HoldingGrace keeps the same capture
                // alive until the second press or the 450ms release deadline.
                holdReleasedAt = event.time
            } else { holdOwner = nil; result.actions.append(.stop) }
        }
        // Stop on the first Escape. Keep the second half of the gesture out of the
        // application underneath, even if the island has already closed.
        if down, let until = secondEscapeUntil {
            secondEscapeUntil = nil
            if event.keycode == 53, event.flags & NativeHotkeyBinding.genericMask == 0, event.time <= until {
                suppressed.insert(53)
                result.suppress = true
                return result
            }
        }
        if down && event.allowsSessionKeys && event.keycode == 53 && sessionActive && event.flags & NativeHotkeyBinding.genericMask == 0 {
            if computerActive { secondEscapeUntil = event.time + 0.55 }
            suppressed.insert(event.keycode); result.suppress = true; result.actions.append(.cancel)
            firstReleases.removeAll(); holdReleasedAt = nil; holdOwner = nil; return result
        }
        if down && event.allowsSessionKeys && [36, 76].contains(event.keycode) && sessionActive && (recording || enterToPaste) && event.flags & NativeHotkeyBinding.genericMask == 0 {
            suppressed.insert(event.keycode); result.suppress = true; result.actions.append(recording ? .stop : .paste); return result
        }
        let matching = NativeHotkeySlot.allCases.filter { slot in
            guard let binding = bindings[slot] else { return false }
            return binding.matchesPrimary(event.keycode) && binding.matchesFlags(event.flags)
        }
        // A key typed moments after pressing a held modifier (⌥Q for @, ⌘C) is a shortcut or a character, not a
        // request to speak: the capture is dropped and the key goes through. Later in a hold, keys change nothing.
        if down, event.kind == .down, matching.isEmpty, let owner = holdOwner, holdReleasedAt == nil,
           bindings[owner.slot]?.isModifier == true, event.time - owner.pressedAt <= chordWindow {
            holdOwner = nil
            result.actions.append(.cancelRecording)
            return result
        }
        if down {
            // An intervening key cannot complete another key's double tap.
            firstReleases = firstReleases.filter { matching.contains($0.key) }
            for slot in matching where bindings[slot]?.isDoubleTap == true {
                suppressed.insert(event.keycode); result.suppress = true
                if let first = firstReleases.removeValue(forKey: slot), event.time - first <= doubleTapInterval, event.time >= first {
                    doubleTriggered.insert(slot)
                    activate(slot, key: event.keycode, time: event.time, result: &result)
                    return result
                }
                downTimes[slot] = event.time
            }
            guard let slot = matching.first(where: { bindings[$0]?.isDoubleTap == false }) else { return result }
            suppressed.insert(event.keycode); result.suppress = true
            activate(slot, key: event.keycode, time: event.time, result: &result)
        } else {
            for slot in matching where bindings[slot]?.isDoubleTap == true {
                if doubleTriggered.remove(slot) != nil { downTimes.removeValue(forKey: slot); continue }
                if let start = downTimes.removeValue(forKey: slot), event.time - start <= firstTapMaximumDuration {
                    firstReleases[slot] = event.time
                }
            }
        }
        return result
    }

    private func pairedPersistentBinding(for slot: NativeHotkeySlot) -> NativeHotkeySlot? {
        guard let binding = bindings[slot] else { return nil }
        return NativeHotkeySlot.allCases.first { other in
            other.persistent && bindings[other]?.isDoubleTap == true && bindings[other]?.overlaps(binding) == true
        }
    }
    /// When the wait after a hold's release runs out (a second tap in that time makes it hands-free); nil with none
    /// under way. The only thing a `tick` does is end that wait, so one is needed only then.
    var holdGraceDeadline: TimeInterval? { holdReleasedAt.map { $0 + doubleTapInterval } }
    private mutating func expireHoldGrace(at time: TimeInterval) -> [NativeHotkeyAction] {
        guard let released = holdReleasedAt, time - released > doubleTapInterval else { return [] }
        holdOwner = nil; holdReleasedAt = nil
        // This is a cancel, distinct from a release.
        return [.cancelRecording]
    }
    private mutating func activate(_ slot: NativeHotkeySlot, key: Int, time: TimeInterval, result: inout NativeHotkeyResult) {
        if slot == .annotate {
            // Starts Annotate, and stops it while it records (a session of its own): the coordinator decides which,
            // and ignores it during a dictation or a question.
            if !recording { result.actions.append(.annotate) }
            return
        }
        if slot.isAction {
            // Only between recordings; during one the key is swallowed and does nothing.
            if !recording && !sessionActive { result.actions.append(.pasteLast) }
            return
        }
        if slot.persistent {
            if let owner = holdOwner, owner.slot.mode == slot.mode, holdReleasedAt == nil, bindings[slot]?.isDoubleTap == false,
               time - owner.pressedAt > chordWindow {
                return
            }
            if let owner = holdOwner, owner.slot.mode == slot.mode {
                holdOwner = nil; holdReleasedAt = nil
                result.actions.append(.promoteToPersistent(slot.mode))
            } else if let owner = holdOwner, holdReleasedAt != nil, pairedPersistentBinding(for: owner.slot) == slot {
                // The shared-key caller cancels the other mode before a fresh
                // persistent start. It never transcribes that first capture.
                holdOwner = nil; holdReleasedAt = nil
                result.actions.append(.replaceWithPersistent(slot.mode))
            } else { result.actions.append(recording && !result.actions.contains(.cancelRecording) ? .stop : .start(slot.mode, true)) }
        } else if !recording || result.actions.contains(.cancelRecording) {
            // Native expiry precedes this same input's ordinary start path.
            // The ordered cancel callback clears capture before the start;
            // setSession may still describe the capture being discarded.
            if !canStartHold && !result.actions.contains(.cancelRecording) { result.actions.append(.startBlocked(slot.mode)) }
            else if holdOwner == nil { holdOwner = (slot, key, time); result.actions.append(.start(slot.mode, false)) }
        }
    }
    private mutating func capture(_ event: NativeHotkeyEvent, down: Bool) -> NativeHotkeyResult {
        // cancels on a nonrepeat Escape key-down, before binding capture.
        if down && event.keycode == 53 {
            capturing = false; captureCandidate = nil
            suppressed.insert(event.keycode)
            return .init(actions: [.captureCancelled], suppress: true)
        }
        let modifier = NativeHotkeyBinding.modifierFlag(event.keycode)
        if down {
            let binding = NativeHotkeyBinding(dictionary: [
                "primary_keycode": event.keycode, "primary_is_modifier": modifier != 0,
                "required_flags": event.flags & NativeHotkeyBinding.genericMask & ~modifier,
                "required_device_flags": event.flags & NativeHotkeyBinding.deviceMask & ~NativeHotkeyBinding.deviceFlag(event.keycode), "activation": "press"
            ])!
            suppressed.insert(event.keycode)
            if modifier != 0 { captureCandidate = binding; return .init(suppress: true) }
            captureCandidate = nil; return .init(actions: [.captured(binding)], suppress: true)
        }
        let suppress = suppressed.remove(event.keycode) != nil
        if let candidate = captureCandidate, candidate.matchesPrimary(event.keycode) {
            captureCandidate = nil; return .init(actions: [.captured(candidate)], suppress: suppress)
        }
        return .init(suppress: suppress)
    }
    private static func canShare(_ a: NativeHotkeySlot, _ left: NativeHotkeyBinding, _ b: NativeHotkeySlot, _ right: NativeHotkeyBinding) -> Bool {
        (!a.persistent && !left.isDoubleTap && b.persistent && right.isDoubleTap) ||
        (!b.persistent && !right.isDoubleTap && a.persistent && left.isDoubleTap)
    }
}

@MainActor final class NativeHotkeys {
    var onStart: ((VoiceMode, Bool) -> Void)?
    var onStartBlocked: ((VoiceMode) -> Void)?
    var onPromoteToPersistent: ((VoiceMode) -> Void)?
    var onReplaceWithPersistent: ((VoiceMode) -> Void)?
    var onStop: (() -> Void)?
    var onCancelRecording: (() -> Void)?
    var onPaste: (() -> Void)?
    var onPasteLast: (() -> Void)?
    var onAnnotate: (() -> Void)?
    var onCancel: (() -> Void)?
    /// Whether Esc (53) or Return (36, 76) belongs to the current session rather than the app in front.
    var shouldHandleSessionKeys: ((Int) -> Bool)?
    var onCaptured: (([String: Any]) -> Void)?
    var onCaptureCancelled: (() -> Void)?
    private(set) var failure: String?
    func isAvailable(_ slot: NativeHotkeySlot) -> Bool {
        guard let binding = reducer.bindings[slot] else { return false }
        return isListening || (carbonHandler != nil && carbonEvents.values.contains {
            $0.code == binding.keycode && $0.flags == binding.flags
        })
    }
    var hasDictationShortcut: Bool { reducer.bindings[.pushToTalk] != nil || reducer.bindings[.persistent] != nil }
    var isGlobalAvailable: Bool {
        tap != nil || reducer.bindings.values.allSatisfy { binding in
            carbonEvents.values.contains { $0.code == binding.keycode && $0.flags == binding.flags }
        }
    }
    private var reducer = NativeHotkeyReducer()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var timer: DispatchSourceTimer?
    private var localMonitor: Any?
    private var carbonHandler: EventHandlerRef?
    private var carbonKeys: [EventHotKeyRef] = []
    private var carbonEvents: [UInt32: (code: Int, flags: UInt64)] = [:]
    private var session = (active: false, recording: false, enter: true)
    private var configured = false
    private var actionGeneration = UUID()
    var onAccessChanged: ((Bool) -> Void)?
    private var lastPermission = false
    private var observer: NSObjectProtocol?
    private let carbonSignature: OSType = 0x535A484B

    func configure(_ settings: [String: Any]) {
        actionGeneration = UUID()
        let interrupted = reducer.interrupt()
        reducer.configure(settings); configured = true
        failure = reducer.collisions.isEmpty ? nil : "Some shortcuts conflict. Reassign them in Hotkeys settings."
        ensureInstalled(); installTimer()
        if tap == nil { reinstallCarbon() }
        deliver(interrupted)
        if observer == nil {
            observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.ensureInstalled() }
            }
        }
    }
    func startCapture() {
        actionGeneration = UUID(); configured = true
        let interrupted = reducer.interrupt()
        reducer.setCapturing(true); ensureInstalled(); installTimer()
        reinstallCarbon(); updateLocalCapture(); deliver(interrupted)
    }
    func stopCapture() { actionGeneration = UUID(); reducer.setCapturing(false); reinstallCarbon(); updateLocalCapture() }
    func setSession(active: Bool, recording: Bool, enterToPaste: Bool, canStartHold: Bool? = nil, computerActive: Bool = false) {
        reducer.setSession(active: active, recording: recording, enterToPaste: enterToPaste, canStartHold: canStartHold, computerActive: computerActive)
        let changed = session.active != active || session.recording != recording || session.enter != enterToPaste
        session = (active, recording, enterToPaste)
        if changed && tap == nil { reinstallCarbon() }
    }
    func shutdown() {
        actionGeneration = UUID()
        configured = false; timer?.cancel(); timer = nil; holdGrace?.cancel(); holdGrace = nil
        removeTap(); removeCarbon()
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }; localMonitor = nil
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }; observer = nil
        reducer.resetKeys()
    }

    /// Whether the global key listener (needed for Fn and side-specific keys) is running.
    var isListening: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }
    /// Checks Accessibility now instead of on the next periodic check, and starts the listener if it is allowed.
    func refreshListener() { ensureInstalled() }

    /// Every 1.5 s: is the key listener still allowed and running? (It used to tick fifty times a second for the
    /// app's whole life, only to end a wait that lasts under half a second; `scheduleHoldGrace` does that now.)
    private func installTimer() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.ensureInstalled() }
        self.timer = timer; timer.resume()
    }
    private var holdGrace: DispatchWorkItem?
    /// After a key event: if a hold was just released, one tick is sent when its wait for a second tap runs out.
    private func scheduleHoldGrace() {
        holdGrace?.cancel(); holdGrace = nil
        guard let deadline = reducer.holdGraceDeadline else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.holdGrace = nil
            let event = NativeHotkeyEvent(kind: .tick, keycode: 0, flags: 0, time: ProcessInfo.processInfo.systemUptime)
            self.deliver(self.reducer.handle(event).actions)
            self.scheduleHoldGrace()
        }
        holdGrace = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime) + 0.005, execute: work)
    }
    private func ensureInstalled() {
        guard configured else { return }
        let allowed = AXIsProcessTrusted()
        let changed = lastPermission != allowed
        defer { if changed { onAccessChanged?(allowed) } }
        if !allowed {
            if tap != nil { removeTap() }
            if carbonHandler == nil || lastPermission != allowed { reinstallCarbon() }
            if !isGlobalAvailable { failure = MenuStrings(language: "en")["guide.shortcut"] }
            lastPermission = allowed; updateLocalCapture(); return
        }
        lastPermission = allowed
        if let tap {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .otherMouseDown, .otherMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            return MainActor.assumeIsolated {
                Unmanaged<NativeHotkeys>.fromOpaque(info).takeUnretainedValue().receive(type: type, event: event)
            }
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        if let tap {
            source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
            CGEvent.tapEnable(tap: tap, enable: true)
            removeCarbon(); updateLocalCapture()
            if reducer.collisions.isEmpty { failure = nil }
        } else {
            failure = MenuStrings(language: "en")["guide.listener"]
            reinstallCarbon(); updateLocalCapture()
        }
    }
    private func receive(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            actionGeneration = UUID(); deliver(reducer.interrupt())
            if let tap, AXIsProcessTrusted() { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let kind: NativeHotkeyEvent.Kind, code: Int
        switch type {
        case .keyDown: kind = .down; code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        case .keyUp: kind = .up; code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        case .flagsChanged: kind = .flagsChanged; code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        case .otherMouseDown: kind = .down; code = 1000 + Int(event.getIntegerValueField(.mouseEventButtonNumber))
        case .otherMouseUp: kind = .up; code = 1000 + Int(event.getIntegerValueField(.mouseEventButtonNumber))
        default: return Unmanaged.passUnretained(event)
        }
        let input = NativeHotkeyEvent(kind: kind, keycode: code, flags: event.flags.rawValue, time: ProcessInfo.processInfo.systemUptime,
                                      isRepeat: type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                                      allowsSessionKeys: shouldHandleSessionKeys?(code) ?? true)
        let result = reducer.handle(input); deliver(result.actions); scheduleHoldGrace()
        return result.suppress ? nil : Unmanaged.passUnretained(event)
    }
    private func deliver(_ actions: [NativeHotkeyAction]) {
        guard !actions.isEmpty else { return }
        let generation = actionGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.configured, self.actionGeneration == generation else { return }
            for action in actions {
                switch action {
                case .start(let mode, let persistent): self.onStart?(mode, persistent)
                case .startBlocked(let mode): self.onStartBlocked?(mode)
                case .promoteToPersistent(let mode): self.onPromoteToPersistent?(mode)
                case .replaceWithPersistent(let mode): self.onReplaceWithPersistent?(mode)
                case .stop: self.onStop?()
                case .cancelRecording: self.onCancelRecording?()
                case .paste: self.onPaste?()
                case .pasteLast: self.onPasteLast?()
                case .annotate: self.onAnnotate?()
                case .cancel: self.onCancel?()
                case .captureCancelled: self.onCaptureCancelled?()
                case .captured(let binding):
                    let display = Self.bindingDisplay(binding.dictionary)
                    self.onCaptured?(["binding": binding.dictionary, "display_primary": display[0], "display_modifiers": display[1]])
                }
            }
        }
    }
    private func removeTap() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        tap = nil; deliver(reducer.interrupt())
    }
    private func updateLocalCapture() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }; localMonitor = nil
        guard tap == nil, reducer.capturing else { return }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged, .otherMouseDown, .otherMouseUp]) { [weak self] event in
            guard let self, let cg = event.cgEvent else { return event }
            let type: CGEventType
            switch event.type {
            case .keyDown: type = .keyDown
            case .keyUp: type = .keyUp
            case .flagsChanged: type = .flagsChanged
            case .otherMouseDown: type = .otherMouseDown
            default: type = .otherMouseUp
            }
            return self.receive(type: type, event: cg) == nil ? nil : event
        }
    }
    private func removeCarbon() {
        carbonKeys.forEach { UnregisterEventHotKey($0) }; carbonKeys.removeAll(); carbonEvents.removeAll()
        if let carbonHandler { RemoveEventHandler(carbonHandler) }; carbonHandler = nil
    }
    private func reinstallCarbon() {
        removeCarbon()
        guard tap == nil, !reducer.capturing, configured else { return }
        var events = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            return MainActor.assumeIsolated {
                let owner = Unmanaged<NativeHotkeys>.fromOpaque(context).takeUnretainedValue()
                var id = EventHotKeyID()
                let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard result == noErr, let binding = owner.carbonEvents[id.id] else { return OSStatus(eventNotHandledErr) }
                let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
                owner.deliver(owner.reducer.handle(.init(kind: down ? .down : .up, keycode: binding.code, flags: binding.flags, time: ProcessInfo.processInfo.systemUptime,
                                                        allowsSessionKeys: owner.shouldHandleSessionKeys?(binding.code) ?? true)).actions)
                owner.scheduleHoldGrace()
                return noErr
            }
        }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &carbonHandler)
        var registered = Set<String>()
        for slot in NativeHotkeySlot.allCases {
            guard let binding = reducer.bindings[slot], !binding.isModifier, binding.keycode < 128,
                  binding.flags != 0, binding.flags & 0x800000 == 0, binding.deviceFlags & NativeHotkeyBinding.deviceMask == 0 else { continue }
            let identity = "\(binding.keycode):\(binding.flags)"
            guard registered.insert(identity).inserted else { continue }
            registerCarbon(code: binding.keycode, flags: binding.flags)
        }
        // Carbon reserves a shortcut before its callback and cannot pass a key
        // through when the focused window changes. Contextual Enter/Escape
        // handling therefore requires the event tap rather than a reservation.
    }
    private func registerCarbon(code: Int, flags: UInt64) {
        var modifiers: UInt32 = 0
        if flags & 0x20000 != 0 { modifiers |= UInt32(shiftKey) }
        if flags & 0x40000 != 0 { modifiers |= UInt32(controlKey) }
        if flags & 0x80000 != 0 { modifiers |= UInt32(optionKey) }
        if flags & 0x100000 != 0 { modifiers |= UInt32(cmdKey) }
        let id = UInt32(carbonEvents.count + 1)
        var reference: EventHotKeyRef?
        let result = RegisterEventHotKey(UInt32(code), modifiers, EventHotKeyID(signature: carbonSignature, id: id), GetApplicationEventTarget(), 0, &reference)
        if result == noErr, let reference { carbonKeys.append(reference); carbonEvents[id] = (code, flags) }
        else { failure = "A shortcut is already in use. Choose another combination in Hotkeys settings." }
    }
    static func bindingDisplay(_ raw: [String: Any]) -> [Any] {
        guard let binding = NativeHotkeyBinding(dictionary: raw) else { return ["", [String]()] }
        var modifiers: [String] = []
        for (flag, label) in [(UInt64(0x40000), "⌃"), (0x80000, "⌥"), (0x20000, "⇧"), (0x100000, "⌘"), (0x800000, "Fn")] where binding.flags & flag != 0 {
            let rightMask: UInt64 = flag == 0x40000 ? 0x2000 : flag == 0x80000 ? 0x40 : flag == 0x20000 ? 0x4 : flag == 0x100000 ? 0x10 : 0
            let leftMask: UInt64 = flag == 0x40000 ? 0x1 : flag == 0x80000 ? 0x20 : flag == 0x20000 ? 0x2 : flag == 0x100000 ? 0x8 : 0
            modifiers.append(rightMask != 0 && binding.deviceFlags & rightMask != 0 && binding.deviceFlags & leftMask == 0 ? "Right \(label)" : label)
        }
        let names: [Int: String] = [36: "Return", 48: "Tab", 49: "Spacebar", 51: "Delete", 53: "Esc", 54: "Right ⌘", 55: "⌘", 56: "⇧", 57: "Caps Lock", 58: "⌥", 59: "⌃", 60: "Right ⇧", 61: "Right ⌥", 62: "Right ⌃", 63: "Fn", 76: "Enter", 123: "←", 124: "→", 125: "↓", 126: "↑", 114: "Help", 115: "Home", 116: "Page Up", 117: "Forward Delete", 119: "End", 121: "Page Down", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20"]
        let label = binding.keycode >= 1000 ? "Mouse \(binding.keycode - 999)" : names[binding.keycode] ?? layoutLabel(binding.keycode) ?? "Key \(binding.keycode)"
        return [label, modifiers]
    }
    private static func layoutLabel(_ code: Int) -> String? {
        guard code < 128, let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var deadKey: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 8)
        let result = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKey, 8, &length, &characters)
        guard result == noErr, length > 0 else { return nil }
        let label = String(utf16CodeUnits: characters, count: Int(length))
        guard !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return label.uppercased(with: .current)
    }
    static func bindingAdvisory(_ raw: [String: Any]) -> [String: Any]? {
        guard let binding = NativeHotkeyBinding(dictionary: raw) else { return nil }
        if binding.isModifier && binding.flags == 0 && binding.keycode != 63 { return ["kind": "bare_modifier"] }
        if !binding.isModifier && binding.flags == 0 { return ["kind": "os_shortcut", "shortcut": "Unmodified \(bindingDisplay(raw)[0])"] }
        if binding.keycode == 49 && binding.flags == 0x100000 { return ["kind": "os_shortcut", "shortcut": "⌘ Space"] }
        if binding.keycode == 48 && binding.flags == 0x100000 { return ["kind": "os_shortcut", "shortcut": "⌘ Tab"] }
        return nil
    }
}
