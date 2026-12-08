import Foundation

/// Resolves the requested dictation cleanup behavior once per voice or
/// retry operation. Callers that do not require cleanup keep their opt-in choice.
enum DictationCleanupPolicy {
    struct Policy: Equatable, Sendable {
        let useAI: Bool
        let prompt: String
        private let rawStyle: String?

        fileprivate init(useAI: Bool, prompt: String, rawStyle: String?) {
            self.useAI = useAI; self.prompt = prompt; self.rawStyle = rawStyle
        }

        func postprocess(_ text: String) -> String {
            guard let rawStyle else { return text }
            return TextRules.applyRawStyle(text, style: rawStyle)
        }
    }

    /// No AI: Whisper's text with the local style rules applied. Used when no provider key is saved, so dictation
    /// works from the first minute with only the on-device model.
    static func local(style: String) -> Policy { Policy(useAI: false, prompt: "", rawStyle: style) }

    static func resolve(preferences: Preferences, formatting: (useAI: Bool, prompt: String)?,
                        style: String, required: Bool) -> Policy {
        // The formatting rule decides first: As spoken (a raw rule) means no AI, even where cleanup is required.
        let useAI = formatting?.useAI ?? (required || preferences.cleanUpText)
        guard required, useAI else {
            // A matching raw rule overrides the legacy global AI checkbox.
            // Legacy AI rules already contain their own style instruction.
            let prompt = formatting.flatMap { $0.useAI ? $0.prompt : nil } ?? preferences.formattingPrompt
            return Policy(useAI: useAI, prompt: prompt, rawStyle: useAI ? nil : style)
        }

        // Lowercase is also applied after inference so the visible style does
        // not depend on whether a provider followed its wording instruction.
        let rawStyle = style == "lowercase" ? style : nil
        // A rule's prompt (FormattingRules.prompt) already carries its style and layout.
        if let rulePrompt = formatting.flatMap({ isNonblank($0.prompt) ? $0.prompt : nil }) {
            return Policy(useAI: true, prompt: rulePrompt, rawStyle: rawStyle)
        }
        let prompt = isNonblank(preferences.formattingPrompt) ? preferences.formattingPrompt : Preferences().formattingPrompt
        return Policy(useAI: true, prompt: prompt + "\n" + FormattingPrompt.styleInstruction(style), rawStyle: rawStyle)
    }

    private static func isNonblank(_ text: String) -> Bool {
        text.unicodeScalars.contains { !$0.properties.isWhitespace }
    }
}
