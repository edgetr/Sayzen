import Foundation
import WhisperKit

/// Local decoder conditioning, using WhisperKit's previous-text prompt rather
/// than a forced transcript prefix. It is a recognition hint, not a guarantee.
enum WhisperVocabularyPrompt {
    struct Prepared: Equatable {
        let text: String
        let tokens: [Int]
    }
    // WhisperKit 1.1.1 TextDecoder.prefillDecoderInputs uses this same budget.
    static let tokenLimit = max(0, Constants.maxTokenContext / 2 - 1)

    /// The coding agents Sayzen hands tasks to, as one short sentence that leads every prompt, ahead of the
    /// Dictionary, so the token budget never drops it. Without it Large v3 Turbo wrote "Codex" as "Jodex". It is a sentence on purpose: as a bare list ("Claude Code, Claude,
    /// Codex") the names were repeated for seconds over silence ("Claude Code, Claude Code, …"); as a sentence,
    /// silence comes out as it does with no prompt at all.
    static let agentPrompt = "Ask Claude, Claude Code, or Codex."
    /// Tokens the prompt may use, well under WhisperKit's limit. A long list of terms slows decoding and, over
    /// silence, makes the model recite the list back. Only the final transcription uses it; the live preview runs
    /// without a prompt, which shifted its word timings and emptied its passes. The agent
    /// sentence and roughly 25 to 30 names fit: the Dictionary's own words first, then the most recent projects.
    static let promptBudget = 72
    static let agentNames = ["Claude", "Claude Code", "Codex"]

    static func prepare(vocabulary: [VocabularyEntry], tokenLimit: Int = tokenLimit, lead: String? = nil,
                        specialTokenBegin: Int, encode: (String) -> [Int]) -> Prepared? {
        guard tokenLimit > 0, specialTokenBegin > 0 else { return nil }
        func fold(_ term: String) -> String { term.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX")) }
        // The Whisper tokenizer may wrap an encoding in SOT/task/EOT tokens. Strip these exactly as the SDK's
        // prefill does, before budgeting, so normal dictionary spellings still reach decoding.
        func tokens(_ text: String) -> [Int] { encode(text).filter { $0 >= 0 && $0 < specialTokenBegin } }
        let fits = lead.map { tokens(" " + $0) }.map { !$0.isEmpty && $0.count <= tokenLimit } ?? false
        let lead = fits ? lead : nil
        func render(_ terms: [String]) -> String {
            " " + ([lead].compactMap { $0 } + (terms.isEmpty ? [] : [terms.joined(separator: ", ")])).joined(separator: " ")
        }
        // Names the lead already says are not repeated from the Dictionary.
        var seen = Set(lead == nil ? [] : agentNames.map(fold)), accepted: [String] = []
        var acceptedTokens = lead == nil ? [] : tokens(render([]))
        for entry in vocabulary.prefix(100) {
            let written = normalized(entry.written)
            let term = written.isEmpty ? normalized(entry.spoken) : written
            guard !term.isEmpty, term.count <= 128, seen.insert(fold(term)).inserted else { continue }
            let text = render(accepted + [term])
            guard text.count <= 4096 else { continue }
            let candidate = tokens(text)
            // Keep complete phrases; letting the SDK take a suffix can cut a
            // spelling in half. A dictionary value cannot inject task tokens.
            guard !candidate.isEmpty, candidate.count <= tokenLimit else { continue }
            accepted.append(term); acceptedTokens = candidate
        }
        guard !acceptedTokens.isEmpty else { return nil }
        return Prepared(text: render(accepted), tokens: acceptedTokens)
    }

    static func decodingOptions(language: String?, vocabulary: [VocabularyEntry],
                                tokenizer: (any WhisperTokenizer)?) -> DecodingOptions {
        let prompt = tokenizer.flatMap { tokenizer in
            prepare(vocabulary: vocabulary, tokenLimit: min(tokenLimit, promptBudget), lead: agentPrompt, specialTokenBegin: tokenizer.specialTokens.specialTokenBegin,
                    encode: { tokenizer.encode(text: $0) })
        }
        return decodingOptions(language: language, promptTokens: prompt?.tokens)
    }

    /// The options for already prepared prompt tokens.
    static func decodingOptions(language: String?, promptTokens: [Int]?) -> DecodingOptions {
        let selected = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = selected?.isEmpty == false && selected?.lowercased() != "auto" ? selected : nil
        return DecodingOptions(verbose: false, task: .transcribe, language: language,
                               usePrefillPrompt: true, detectLanguage: language == nil,
                               skipSpecialTokens: true, withoutTimestamps: true,
                               promptTokens: promptTokens)
    }

    /// Whether a transcript is the prompt echoed back rather than speech: every word is a prompt word and some word
    /// repeats ("Volplane, Sayzen, Volplane, Sayzen…", "Ask Claude, Claude Code, or Codex."). Over silence the model
    /// can recite its hint; that is treated as no speech. Saying a single name, or names in a real sentence, is kept.
    static func isEcho(_ text: String, vocabulary: [VocabularyEntry]) -> Bool {
        func words(_ value: String) -> [String] {
            value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") }).map(String.init)
        }
        let spoken = words(text)
        guard spoken.count >= 3 else { return false }
        let known = Set(words(agentPrompt) + vocabulary.flatMap { words($0.written) + words($0.spoken) })
        guard spoken.allSatisfy(known.contains) else { return false }
        var counts: [String: Int] = [:]
        for word in spoken { counts[word, default: 0] += 1 }
        return counts.values.contains { $0 > 1 }
    }

    private static func normalized(_ value: String) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? Unicode.Scalar(32)! : $0
        })).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").precomposedStringWithCanonicalMapping
    }
}
