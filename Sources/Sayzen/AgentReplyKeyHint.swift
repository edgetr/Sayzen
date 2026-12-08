import Foundation

/// Uses the same parsed bindings and labels as shortcut capture. A command hold
/// is preferred; a persistent command is the fallback when hold is unconfigured.
@MainActor enum AgentReplyKeyHint {
    static func make(settings: [String: Any]) -> [String: Any]? {
        let hotkeys = settings["hotkeys"] as? [String: Any] ?? [:]
        for slot in [NativeHotkeySlot.command, .persistentCommand] {
            guard let raw = hotkeys[slot.rawValue] as? [String: Any], let binding = NativeHotkeyBinding(dictionary: raw) else { continue }
            let display = NativeHotkeys.bindingDisplay(raw)
            guard let primary = display.first as? String, !primary.isEmpty else { continue }
            let modifiers = display.count > 1 ? display[1] as? [String] ?? [] : []
            return ["keys": modifiers + [primary], "doubleTap": binding.isDoubleTap,
                    "press": slot.persistent && binding.activation != "double_tap_hold"]
        }
        return nil
    }
}
