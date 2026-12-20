import XCTest
@testable import Sayzen

/// The global shortcut reducer: holds, toggles, double taps, shared keys, shortcut capture and the session keys.
final class NativeHotkeyTests: XCTestCase {
    func testHoldStartsOnceAndStopsOnceOnModifierRelease() {
        var reducer = configured(["push_to_talk": binding(63, modifier: true)])
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 63, 0x800000, 0)).actions, [.start(.dictation, false)])
        XCTAssertTrue(reducer.handle(event(.flagsChanged, 63, 0x800000, 0.05)).actions.isEmpty)
        reducer.setSession(active: true, recording: true, enterToPaste: true)
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 63, 0, 0.4)).actions, [.stop])
        XCTAssertTrue(reducer.handle(event(.flagsChanged, 63, 0, 0.5)).actions.isEmpty)
        // A release after an answer stops; it never pastes.
        var answered = configured(["push_to_talk": binding(63, modifier: true)])
        _ = answered.handle(event(.flagsChanged, 63, 0x800000, 0))
        answered.setSession(active: true, recording: false, enterToPaste: true)
        XCTAssertEqual(answered.handle(event(.flagsChanged, 63, 0, 0.4)).actions, [.stop])
        // A tap interruption stops the owned hold without leaving the key stuck.
        var interrupted = configured(["push_to_talk": binding(63, modifier: true)])
        _ = interrupted.handle(event(.flagsChanged, 63, 0x800000, 0))
        XCTAssertEqual(interrupted.interrupt(), [.stop])
        XCTAssertTrue(interrupted.interrupt().isEmpty)
        XCTAssertEqual(interrupted.handle(event(.flagsChanged, 63, 0x800000, 1)).actions, [.start(.dictation, false)])
    }

    func testPersistentToggleAndRepeatSuppression() {
        var reducer = configured(["persistent_command": binding(49, flags: 0xC0000)])
        XCTAssertEqual(reducer.handle(event(.down, 49, 0xC0000, 0)).actions, [.start(.assistant, true)])
        var repeatEvent = event(.down, 49, 0xC0000, 0.1); repeatEvent.isRepeat = true
        XCTAssertTrue(reducer.handle(repeatEvent).actions.isEmpty)
        XCTAssertTrue(reducer.handle(event(.up, 49, 0xC0000, 0.2)).suppress)
        reducer.setSession(active: true, recording: true, enterToPaste: true)
        XCTAssertEqual(reducer.handle(event(.down, 49, 0xC0000, 0.6)).actions, [.stop])
    }

    @MainActor func testPasteLastActsOnceBetweenRecordingsAndSwallowsItsKey() {
        let defaults = AppBackend.defaultSettings["hotkeys"] as? [String: Any] ?? [:]
        var reducer = configured(["paste_last": defaults["paste_last"] as? [String: Any] ?? [:]])
        let pressed = reducer.handle(event(.down, 9, 0xC0000, 0))
        XCTAssertEqual(pressed.actions, [.pasteLast], "Control-Option-V by default")
        XCTAssertTrue(pressed.suppress)
        XCTAssertTrue(reducer.handle(event(.up, 9, 0xC0000, 0.1)).suppress)
        XCTAssertTrue(reducer.handle(event(.down, 9, 0, 0.2)).actions.isEmpty, "V alone is typing")
        _ = reducer.handle(event(.up, 9, 0, 0.3))
        reducer.setSession(active: true, recording: true, enterToPaste: true)
        XCTAssertTrue(reducer.handle(event(.down, 9, 0xC0000, 0.4)).actions.isEmpty, "nothing during a recording")
    }

    func testModifierSidesMatchAsConfigured() {
        var right = configured(["persistent": binding(49, flags: 0x80000, device: 0x40)])
        XCTAssertTrue(right.handle(event(.down, 49, 0x80020, 0)).actions.isEmpty, "left ⌥ is not right ⌥")
        _ = right.handle(event(.up, 49, 0x80020, 0.1))
        XCTAssertEqual(right.handle(event(.down, 49, 0x80040, 0.2)).actions, [.start(.dictation, true)])
        var generic = configured(["command": binding(58, modifier: true, device: 0x4000)])
        XCTAssertEqual(generic.handle(event(.flagsChanged, 61, 0x80040, 0)).actions, [.start(.assistant, false)], "a generic ⌥ takes either side")
    }

    func testDoubleTapNeedsTwoQuickCompleteTaps() {
        var hold = configured(["command": binding(63, modifier: true, activation: "double_tap_hold")])
        XCTAssertTrue(hold.handle(event(.flagsChanged, 63, 0x800000, 0)).actions.isEmpty)
        XCTAssertTrue(hold.handle(event(.flagsChanged, 63, 0, 0.08)).actions.isEmpty)
        XCTAssertEqual(hold.handle(event(.flagsChanged, 63, 0x800000, 0.2)).actions, [.start(.assistant, false)])
        XCTAssertEqual(hold.handle(event(.flagsChanged, 63, 0, 0.4)).actions, [.stop])
        // The second tap must come within 450 ms, after a first tap of at most 250 ms.
        for (firstHold, gap, starts) in [(0.25, 0.45, true), (0.25, 0.451, false), (0.251, 0.05, false)] {
            var reducer = configured(["persistent": binding(63, modifier: true, activation: "double_tap_toggle")])
            _ = reducer.handle(event(.flagsChanged, 63, 0x800000, 0))
            _ = reducer.handle(event(.flagsChanged, 63, 0, firstHold))
            XCTAssertEqual(reducer.handle(event(.flagsChanged, 63, 0x800000, firstHold + gap)).actions, starts ? [.start(.dictation, true)] : [], "\(firstHold) \(gap)")
        }
        // Another key between the taps cancels the pair.
        var interrupted = configured(["persistent": binding(63, modifier: true, activation: "double_tap_toggle")])
        _ = interrupted.handle(event(.flagsChanged, 63, 0x800000, 0))
        _ = interrupted.handle(event(.flagsChanged, 63, 0, 0.05))
        _ = interrupted.handle(event(.down, 0, 0, 0.1)); _ = interrupted.handle(event(.up, 0, 0, 0.12))
        XCTAssertTrue(interrupted.handle(event(.flagsChanged, 63, 0x800000, 0.2)).actions.isEmpty)
    }

    func testCaptureRecordsABindingAndEscapeCancelsIt() throws {
        var reducer = configured(["persistent": binding(49, flags: 0x40000)])
        reducer.setCapturing(true)
        XCTAssertTrue(reducer.handle(event(.flagsChanged, 59, 0x40001, 0)).actions.isEmpty)
        let result = reducer.handle(event(.down, 49, 0x40001, 0.1))
        guard case .captured(let captured)? = result.actions.first else { return XCTFail("Expected captured binding") }
        XCTAssertEqual(captured.keycode, 49); XCTAssertEqual(captured.flags, 0x40000); XCTAssertEqual(captured.deviceFlags, 1)
        XCTAssertTrue(result.suppress)
        _ = reducer.handle(event(.up, 49, 0x40001, 0.15)); _ = reducer.handle(event(.flagsChanged, 59, 0, 0.2))
        reducer.setCapturing(true)
        XCTAssertEqual(reducer.handle(event(.down, 53, 0, 0.3, allowsSessionKeys: false)).actions, [.captureCancelled])
        XCTAssertFalse(reducer.capturing)
        XCTAssertTrue(reducer.handle(event(.up, 53, 0, 0.4)).suppress, "its key-up is swallowed too")
        XCTAssertEqual(reducer.handle(event(.down, 49, 0x40000, 0.5)).actions, [.start(.dictation, true)])
    }

    func testTheForceQuitChordIsNeverSuppressed() {
        var capturing = NativeHotkeyReducer(); capturing.setCapturing(true)
        let duringCapture = capturing.handle(event(.down, 53, 0x180000, 0))
        XCTAssertFalse(duringCapture.suppress); XCTAssertTrue(duringCapture.actions.isEmpty); XCTAssertTrue(capturing.capturing)
        var recording = NativeHotkeyReducer()
        recording.setSession(active: true, recording: true, enterToPaste: true)
        XCTAssertFalse(recording.handle(event(.down, 53, 0x180000, 0)).suppress)
    }

    func testComputerStopConsumesBothEscapesEvenAfterSessionCloses() {
        var reducer = NativeHotkeyReducer()
        reducer.setSession(active: true, recording: false, enterToPaste: false, computerActive: true)
        let first = reducer.handle(event(.down, 53, 0, 0))
        XCTAssertTrue(first.suppress)
        XCTAssertEqual(first.actions, [.cancel])
        reducer.setSession(active: false, recording: false, enterToPaste: false)
        XCTAssertTrue(reducer.handle(event(.up, 53, 0, 0.05)).suppress)
        let second = reducer.handle(event(.down, 53, 0, 0.16, allowsSessionKeys: false))
        XCTAssertTrue(second.suppress)
        XCTAssertTrue(second.actions.isEmpty)
        XCTAssertTrue(reducer.handle(event(.up, 53, 0, 0.25)).suppress)
        XCTAssertFalse(reducer.handle(event(.down, 53, 0, 0.31)).suppress)
    }

    func testComputerStopNeverReservesEscapeIndefinitelyOrTakesReturn() {
        var reducer = NativeHotkeyReducer()
        reducer.setSession(active: true, recording: false, enterToPaste: false, computerActive: true)
        XCTAssertFalse(reducer.handle(event(.down, 36, 0, 1)).suppress)
        _ = reducer.handle(event(.up, 36, 0, 1.02))
        _ = reducer.handle(event(.down, 53, 0, 1.2))
        _ = reducer.handle(event(.up, 53, 0, 1.25))
        reducer.setSession(active: false, recording: false, enterToPaste: false)
        XCTAssertFalse(reducer.handle(event(.down, 53, 0, 2)).suppress)
    }

    func testEnterAndEscapeBelongToTheSessionOnly() {
        var reducer = NativeHotkeyReducer()
        XCTAssertFalse(reducer.handle(event(.down, 53, 0, 0)).suppress)
        _ = reducer.handle(event(.up, 53, 0, 0.01))
        reducer.setSession(active: true, recording: false, enterToPaste: false)
        XCTAssertTrue(reducer.handle(event(.down, 36, 0, 0.2)).actions.isEmpty)
        _ = reducer.handle(event(.up, 36, 0, 0.21))
        reducer.setSession(active: true, recording: false, enterToPaste: true)
        XCTAssertEqual(reducer.handle(event(.down, 36, 0, 0.3)).actions, [.paste])
        XCTAssertEqual(reducer.handle(event(.down, 53, 0, 0.4)).actions, [.cancel])
    }

    func testSayzensFocusedWindowKeepsItsKeysAndMatchedKeyUpsStaySuppressed() {
        var reducer = NativeHotkeyReducer()
        reducer.setSession(active: true, recording: false, enterToPaste: true)
        for (index, key) in [36, 76, 53].enumerated() {
            let time = Double(index)
            XCTAssertFalse(reducer.handle(event(.down, key, 0, time, allowsSessionKeys: false)).suppress)
            XCTAssertFalse(reducer.handle(event(.up, key, 0, time + 0.1, allowsSessionKeys: false)).suppress)
            // A key taken by the session keeps its key-up suppressed even if focus moves in between.
            XCTAssertTrue(reducer.handle(event(.down, key, 0, time + 0.2)).suppress)
            XCTAssertTrue(reducer.handle(event(.up, key, 0, time + 0.3, allowsSessionKeys: false)).suppress)
        }
        var bound = configured(["persistent_command": binding(49, flags: 0xC0000)])
        bound.setSession(active: true, recording: true, enterToPaste: true)
        XCTAssertTrue(bound.handle(event(.down, 36, 0, 0, allowsSessionKeys: false)).actions.isEmpty, "Return typed in Sayzen doesn't stop the recording")
        XCTAssertEqual(bound.handle(event(.down, 49, 0xC0000, 0.1, allowsSessionKeys: false)).actions, [.stop], "configured bindings still work there")
    }

    func testOneKeyForHoldAndDoubleTapStartsAtOnceAndPromotesOnTheSecondTap() {
        let colliding = configured(["push_to_talk": binding(63, modifier: true), "command": binding(63, modifier: true)])
        XCTAssertEqual(colliding.collisions.count, 1)
        XCTAssertNil(colliding.bindings[.command])
        var reducer = shared("persistent")
        XCTAssertTrue(reducer.collisions.isEmpty)
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 63, 0x800000, 0)).actions, [.start(.dictation, false)])
        _ = reducer.handle(event(.flagsChanged, 63, 0, 0.08))
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 63, 0x800000, 0.2)).actions, [.promoteToPersistent(.dictation)])
        var long = shared("persistent")
        _ = long.handle(event(.flagsChanged, 63, 0x800000, 0))
        XCTAssertTrue(long.handle(event(.tick, 0, 0, 0.2)).actions.isEmpty)
        XCTAssertEqual(long.handle(event(.flagsChanged, 63, 0, 0.3)).actions, [.stop], "a single long hold stops on release")
    }

    func testASharedShortTapCancelsAfterTheGraceWithoutTranscribing() {
        var reducer = shared("persistent")
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 63, 0x800000, 0)).actions, [.start(.dictation, false)])
        reducer.setSession(active: true, recording: true, enterToPaste: true)
        XCTAssertTrue(reducer.handle(event(.flagsChanged, 63, 0, 0.25)).actions.isEmpty)
        XCTAssertTrue(reducer.handle(event(.tick, 0, 0, 0.7)).actions.isEmpty)
        XCTAssertEqual(reducer.handle(event(.tick, 0, 0, 0.701)).actions, [.cancelRecording])
        XCTAssertTrue(reducer.handle(event(.tick, 0, 0, 0.8)).actions.isEmpty)
        // A second tap after the grace cancels first, then starts afresh.
        var late = shared("persistent_command")
        _ = late.handle(event(.flagsChanged, 63, 0x800000, 0))
        late.setSession(active: true, recording: true, enterToPaste: true, canStartHold: false)
        _ = late.handle(event(.flagsChanged, 63, 0, 0.05))
        XCTAssertEqual(late.handle(event(.flagsChanged, 63, 0x800000, 0.501)).actions, [.cancelRecording, .start(.dictation, false)])
    }

    func testASecondTapOfTheOtherModeReplacesTheCaptureInEitherDirection() {
        for (hold, persistent): (NativeHotkeySlot, NativeHotkeySlot) in [(.pushToTalk, .persistentCommand), (.command, .persistent)] {
            var reducer = configured([hold.rawValue: binding(63, modifier: true), persistent.rawValue: binding(63, modifier: true, activation: "double_tap_toggle")])
            XCTAssertEqual(reducer.handle(event(.flagsChanged, 63, 0x800000, 0)).actions, [.start(hold.mode, false)])
            reducer.setSession(active: true, recording: true, enterToPaste: true, canStartHold: false)
            _ = reducer.handle(event(.flagsChanged, 63, 0, 0.05))
            XCTAssertEqual(reducer.handle(event(.flagsChanged, 63, 0x800000, 0.4)).actions, [.replaceWithPersistent(persistent.mode)])
            let release = reducer.handle(event(.flagsChanged, 63, 0, 0.5))
            XCTAssertTrue(release.actions.isEmpty); XCTAssertTrue(release.suppress)
        }
        // During warmup a second tap of the same mode promotes, and its release cannot stop it.
        var warming = configured(["command": binding(61, modifier: true), "persistent_command": binding(61, modifier: true, activation: "double_tap_toggle")])
        _ = warming.handle(event(.flagsChanged, 61, 0x80040, 0))
        warming.setSession(active: true, recording: false, enterToPaste: false, canStartHold: false)
        _ = warming.handle(event(.flagsChanged, 61, 0, 0.05))
        XCTAssertEqual(warming.handle(event(.flagsChanged, 61, 0x80040, 0.4)).actions, [.promoteToPersistent(.assistant)])
        XCTAssertTrue(warming.handle(event(.flagsChanged, 61, 0, 0.6)).actions.isEmpty)
    }

    func testAnAnswerAllowsAHeldFollowUpButABusySessionIsBlocked() {
        var reducer = configured(["command": binding(61, modifier: true)])
        reducer.setSession(active: true, recording: false, enterToPaste: true, canStartHold: true)
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 61, 0x80040, 0)).actions, [.start(.assistant, false)])
        reducer.setSession(active: true, recording: true, enterToPaste: false, canStartHold: false)
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 61, 0, 0.4)).actions, [.stop])
        reducer.setSession(active: true, recording: false, enterToPaste: false, canStartHold: false)
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 61, 0x80040, 1)).actions, [.startBlocked(.assistant)])
        XCTAssertTrue(reducer.handle(event(.flagsChanged, 61, 0, 1.2)).actions.isEmpty)
    }

    func testDefaultFnSpacePromotesTheFnHoldOnlyWhenPressedTogether() {
        let defaults = ["push_to_talk": binding(63, modifier: true), "persistent": binding(49, flags: 0x800000)]
        var reducer = configured(defaults)
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 63, 0x800000, 0)).actions, [.start(.dictation, false)])
        XCTAssertEqual(reducer.handle(event(.down, 49, 0x800000, 0.08)).actions, [.promoteToPersistent(.dictation)])
        reducer.setSession(active: true, recording: true, enterToPaste: true)
        XCTAssertTrue(reducer.handle(event(.up, 49, 0x800000, 0.3)).actions.isEmpty)
        XCTAssertTrue(reducer.handle(event(.flagsChanged, 63, 0, 0.4)).actions.isEmpty, "letting go of fn doesn't stop hands-free")
        // Space well into a held dictation is swallowed: no hands-free, nothing typed, the hold carries on.
        var held = configured(defaults)
        _ = held.handle(event(.flagsChanged, 63, 0x800000, 0))
        held.setSession(active: true, recording: true, enterToPaste: true)
        let late = held.handle(event(.down, 49, 0x800000, 1.5))
        XCTAssertTrue(late.actions.isEmpty); XCTAssertTrue(late.suppress)
        _ = held.handle(event(.up, 49, 0x800000, 1.6))
        XCTAssertEqual(held.handle(event(.flagsChanged, 63, 0, 2)).actions, [.stop])
    }

    func testTypingWithTheHeldKeyIsAShortcutNotARecording() {
        // Right ⌥ + Q types @ on a Turkish keyboard: the capture is dropped and Q goes through.
        var reducer = configured(["command": binding(61, modifier: true, activation: "hold")])
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 61, 0x80040, 0)).actions, [.start(.assistant, false)])
        let typed = reducer.handle(event(.down, 12, 0x80040, 0.15))
        XCTAssertEqual(typed.actions, [.cancelRecording])
        XCTAssertFalse(typed.suppress)
        XCTAssertTrue(reducer.handle(event(.flagsChanged, 61, 0, 0.3)).actions.isEmpty, "letting go stops nothing")
        // Well into a hold, a stray key changes nothing.
        _ = reducer.handle(event(.flagsChanged, 61, 0x80040, 5))
        XCTAssertTrue(reducer.handle(event(.down, 12, 0x80040, 5 + reducer.chordWindow + 0.2)).actions.isEmpty)
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 61, 0, 7)).actions, [.stop])
    }

    func testDefaultCommandsHoldAndDoubleTapRightCommand() {
        var reducer = configured(["command": AppBackend.commandHold, "persistent_command": AppBackend.commandHandsFree])
        XCTAssertTrue(reducer.collisions.isEmpty)
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 54, 0x100010, 0)).actions, [.start(.assistant, false)])
        XCTAssertEqual(reducer.handle(event(.down, 8, 0x100010, 0.1)).actions, [.cancelRecording], "⌘C with the right ⌘ is a shortcut")
        _ = reducer.handle(event(.flagsChanged, 54, 0, 0.2))
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 54, 0x100010, 10)).actions, [.start(.assistant, false)])
        _ = reducer.handle(event(.flagsChanged, 54, 0, 10.08))
        XCTAssertEqual(reducer.handle(event(.flagsChanged, 54, 0x100010, 10.2)).actions, [.promoteToPersistent(.assistant)], "two taps go hands-free")
    }

    // MARK: Session keys from the real model

    /// A finished dictation never takes the next app's Return or Escape; a command arms paste only for a completed answer.
    @MainActor func testSessionKeysFollowTheRealModelsState() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-session-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        var reducer = NativeHotkeyReducer()
        func press(_ key: Int) -> NativeHotkeyResult {
            reducer.setSession(active: model.interceptsSessionKeys, recording: false, enterToPaste: model.offersCommandPaste)
            defer { _ = reducer.handle(NativeHotkeyEvent(kind: .up, keycode: key, flags: 0, time: 0.01)) }
            return reducer.handle(NativeHotkeyEvent(kind: .down, keycode: key, flags: 0, time: 0))
        }
        model.mode = .dictation; model.answer = "A completed transcription"
        for phase: VoicePhase in [.idle, .answer, .error] {
            model.phase = phase
            for key in [36, 76, 53] { XCTAssertFalse(press(key).suppress, "\(phase): key \(key)") }
        }
        model.mode = .assistant; model.answer = "Response"
        for phase: VoicePhase in [.thinking, .answer, .idle] {
            model.phase = phase
            XCTAssertEqual(press(36).actions, phase == .answer ? [.paste] : [])
        }
        model.phase = .answer; model.answer = ""
        XCTAssertFalse(model.offersCommandPaste)
        model.cancel()
    }

    private func configured(_ slots: [String: [String: Any]]) -> NativeHotkeyReducer {
        var reducer = NativeHotkeyReducer(); reducer.configure(slots); return reducer
    }
    /// Fn for dictation's hold, and a double tap of the same key for `persistent`.
    private func shared(_ persistent: String) -> NativeHotkeyReducer {
        configured(["push_to_talk": binding(63, modifier: true), persistent: binding(63, modifier: true, activation: "double_tap_toggle")])
    }
    private func binding(_ key: Int, modifier: Bool = false, flags: UInt64 = 0, device: UInt64 = 0, activation: String = "press") -> [String: Any] {
        ["primary_keycode": key, "primary_is_modifier": modifier, "required_flags": flags, "required_device_flags": device, "activation": activation]
    }
    private func event(_ kind: NativeHotkeyEvent.Kind, _ key: Int, _ flags: UInt64, _ time: TimeInterval, allowsSessionKeys: Bool = true) -> NativeHotkeyEvent {
        NativeHotkeyEvent(kind: kind, keycode: key, flags: flags, time: time, allowsSessionKeys: allowsSessionKeys)
    }
}
