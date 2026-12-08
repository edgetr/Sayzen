import AVFoundation
import NaturalLanguage

/// Reads Sayzen's answers aloud with the Mac's own voices, when Settings › Assistant says so (off by default). Speech
/// runs in a system process, so it costs Sayzen almost no memory. The best voice installed for the answer's language
/// is used: Premium, then Enhanced, then the standard one.
@MainActor final class SpeechOutput: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    /// While Sayzen speaks, and a moment after: what the microphone hears then is Sayzen, not the person.
    private(set) var speakingUntil = Date.distantPast
    var onChange: (() -> Void)?
    var isSpeaking: Bool { synthesizer.isSpeaking }

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Speaks `text` (Markdown and links read as plain words), after anything already being said.
    func speak(_ text: String, rate: Double = 1) {
        let plain = Self.plain(text)
        guard !plain.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: String(plain.prefix(2_000)))
        utterance.voice = Self.voice(for: plain)
        utterance.rate = Float(min(max(rate, 0.7), 1.4)) * AVSpeechUtteranceDefaultSpeechRate
        utterance.postUtteranceDelay = 0.1
        // Roughly how long it will take, so the microphone can ignore it even before the first word.
        speakingUntil = max(speakingUntil, Date()).addingTimeInterval(Double(plain.count) / 14 + 1)
        synthesizer.speak(utterance)
        onChange?()
    }

    func stop() {
        guard synthesizer.isSpeaking else { return }
        synthesizer.stopSpeaking(at: .word)
        speakingUntil = Date().addingTimeInterval(0.4)
        onChange?()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished() }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished() }
    }
    private func finished() {
        guard !synthesizer.isSpeaking else { return }
        speakingUntil = Date().addingTimeInterval(0.4)
        onChange?()
    }

    /// The best installed voice for the text's language, or the system's own choice when none fits.
    static func voice(for text: String) -> AVSpeechSynthesisVoice? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let language = recognizer.dominantLanguage?.rawValue ?? Locale.current.language.languageCode?.identifier ?? "en"
        return best(AVSpeechSynthesisVoice.speechVoices(), language: language)
    }

    static func best(_ voices: [AVSpeechSynthesisVoice], language: String) -> AVSpeechSynthesisVoice? {
        let preferredRegion = language == "en" ? (Locale.current.region?.identifier ?? "US") : nil
        let matching = voices.filter { $0.language.hasPrefix(language) && !$0.identifier.lowercased().contains("siri") && !$0.voiceTraits.contains(.isNoveltyVoice) }
        return matching.max { a, b in
            if a.quality != b.quality { return a.quality.rawValue < b.quality.rawValue }
            // Among voices as good, the person's own region (an English voice from where they live).
            let aLocal = preferredRegion.map { a.language.hasSuffix($0) } ?? false, bLocal = preferredRegion.map { b.language.hasSuffix($0) } ?? false
            return !aLocal && bLocal
        }
    }

    /// Words to say: no Markdown marks, links read by their text, code read as is.
    static func plain(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines).map { line -> String in
            var value = line.replacingOccurrences(of: #"^\s*(#+|[-*•]|\d+[.)])\s+"#, with: "", options: .regularExpression)
            value = value.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
            value = value.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
            value = value.replacingOccurrences(of: #"\*\*|__|`|~~"#, with: "", options: .regularExpression)
            return value.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        // Each line ends as a sentence, so a list is read with a pause between its items.
        return lines.map { $0.last.map { ".!?:;".contains($0) } == true ? $0 : $0 + "." }.joined(separator: " ")
    }
}
