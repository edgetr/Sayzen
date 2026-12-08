import Foundation

/// Sayzen hears English, or any language the Whisper model knows when the person asks for that. English is the
/// default and the only language with its own handling (spoken "enter", spelled letters, agent names).
enum SpokenLanguages {
    /// The choices: English, or whatever Whisper detects.
    static let all = ["en", "any"]

    /// The saved selection as one of the two. Older saves listed English and Turkish: one with English (or with
    /// neither, which meant both) is English, and Turkish alone is any language.
    static func normalized(_ selection: [String]) -> [String] {
        if selection.contains("any") || (selection.contains("tr") && !selection.contains("en")) { return ["any"] }
        return ["en"]
    }

    /// The language Whisper is told to hear: English, or "auto" to detect it.
    static func whisperLanguage(_ selection: [String]) -> String {
        normalized(selection) == ["any"] ? "auto" : "en"
    }
}
