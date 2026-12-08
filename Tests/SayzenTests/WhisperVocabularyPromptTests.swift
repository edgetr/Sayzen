import XCTest
import WhisperKit
@testable import Sayzen

final class WhisperVocabularyPromptTests: XCTestCase {
    private func entry(_ spoken: String, _ written: String = "") -> VocabularyEntry {
        .init(spoken: spoken, written: written)
    }
    private func prepare(_ entries: [VocabularyEntry], limit: Int = 111) -> WhisperVocabularyPrompt.Prepared? {
        WhisperVocabularyPrompt.prepare(vocabulary: entries, tokenLimit: limit, specialTokenBegin: 50_000,
                                        encode: { $0.unicodeScalars.map { Int($0.value) } })
    }

    func testCanonicalSpellingsAreDeduplicatedAndNormalized() throws {
        let prompt = try XCTUnwrap(prepare([entry("say zen", "Sayzen"), entry("Türkçe"), entry("", " São\nPaulo "), entry("  \t"),
                                            entry("Café"), entry("Cafe\u{301}"), entry("OS\u{0}Name")]))
        XCTAssertEqual(prompt.text, " Sayzen, Türkçe, São Paulo, Café, OS Name")
        XCTAssertEqual(prompt.tokens, prompt.text.unicodeScalars.map { Int($0.value) })
        XCTAssertNil(prepare([]))
    }

    func testTokenBudgetSkipsWholePhrasesAndSpecialTokensCannotAlterTheDecoder() throws {
        let prompt = try XCTUnwrap(prepare([entry("One"), entry(String(repeating: "x", count: 100)), entry("Two")], limit: 9))
        XCTAssertEqual(prompt.text, " One, Two")
        XCTAssertNil(prepare([entry("toolong")], limit: 3))
        let result = WhisperVocabularyPrompt.prepare(vocabulary: [entry("special"), entry("negative"), entry("ordinary")],
            specialTokenBegin: 50_000, encode: { text in text.contains("special") ? [50_001] : text.contains("negative") ? [-1] : [123] })
        XCTAssertEqual(result?.text, " ordinary")
        XCTAssertEqual(result?.tokens, [123])
        // The SDK tokenizer's own wrappers are removed before the budget counts.
        let wrapped = try XCTUnwrap(WhisperVocabularyPrompt.prepare(vocabulary: [entry("Sayzen")], tokenLimit: 7, specialTokenBegin: 50_000,
            encode: { text in [50_001, 50_002] + text.unicodeScalars.map { Int($0.value) } + [50_000] }))
        XCTAssertEqual(wrapped.tokens, " Sayzen".unicodeScalars.map { Int($0.value) })
    }

    func testSDKOptionsCarryHintsWithoutForcingThemIntoTheTranscript() throws {
        let tokenizer = FixtureTokenizer()
        let automatic = WhisperVocabularyPrompt.decodingOptions(language: " AUTO ", vocabulary: [entry("Sayzen")], tokenizer: tokenizer)
        XCTAssertNil(automatic.language)
        XCTAssertTrue(automatic.detectLanguage)
        XCTAssertEqual(automatic.promptTokens, tokenizer.encode(text: " " + WhisperVocabularyPrompt.agentPrompt + " Sayzen"))
        XCTAssertNil(automatic.prefixTokens, "a vocabulary hint must not be forced into the transcript")
        let explicit = WhisperVocabularyPrompt.decodingOptions(language: " tr ", vocabulary: [], tokenizer: tokenizer)
        XCTAssertEqual(explicit.language, "tr")
        XCTAssertFalse(explicit.detectLanguage)
        XCTAssertEqual(explicit.promptTokens, tokenizer.encode(text: " " + WhisperVocabularyPrompt.agentPrompt), "the agents' names are always a hint")
        XCTAssertNil(WhisperVocabularyPrompt.decodingOptions(language: nil, vocabulary: [entry("One")], tokenizer: nil).promptTokens)
    }

    func testAgentNamesLeadThePromptAndKeepTheWholeDictionary() throws {
        let lead = " " + WhisperVocabularyPrompt.agentPrompt
        let full = try XCTUnwrap(WhisperVocabularyPrompt.prepare(vocabulary: (0..<100).map { entry("t\($0)") }, lead: WhisperVocabularyPrompt.agentPrompt,
                                                                 specialTokenBegin: 50_000, encode: { _ in [1] }))
        XCTAssertTrue(full.text.hasPrefix(lead + " t0, t1"))
        XCTAssertTrue(full.text.hasSuffix(", t99"))
        // A Dictionary entry spelling a name the same way is not repeated.
        let tokenizer = FixtureTokenizer()
        let repeated = WhisperVocabularyPrompt.decodingOptions(language: "en", vocabulary: [entry("codex", "Codex"), entry("claude code")], tokenizer: tokenizer)
        XCTAssertEqual(repeated.promptTokens, tokenizer.encode(text: lead))
        // The prompt stays within its budget however large the Dictionary is.
        let many = (0..<120).map { VocabularyEntry(spoken: "project \($0)", written: "Project\($0)") }
        let prepared = WhisperVocabularyPrompt.prepare(vocabulary: many, tokenLimit: WhisperVocabularyPrompt.promptBudget,
                                                       lead: WhisperVocabularyPrompt.agentPrompt, specialTokenBegin: 50_000,
                                                       encode: { text in text.unicodeScalars.map { Int($0.value) % 1000 } })
        XCTAssertLessThanOrEqual(prepared?.tokens.count ?? .max, WhisperVocabularyPrompt.promptBudget)
    }

    /// Whisper recites its prompt over silence; real speech with the same names is kept.
    func testThePromptRecitedOverSilenceIsNoSpeech() {
        let vocabulary = [VocabularyEntry(spoken: "volplane", written: "Volplane"), VocabularyEntry(spoken: "say zen", written: "Sayzen")]
        XCTAssertTrue(WhisperVocabularyPrompt.isEcho("Volplane, Sayzen, Volplane, Sayzen, Volplane.", vocabulary: vocabulary))
        XCTAssertTrue(WhisperVocabularyPrompt.isEcho("Claude Code, Claude Code, Claude Code", vocabulary: []))
        for speech in ["Sayzen", "Volplane and Sayzen", "Ask Codex to fix the Volplane build", "Sayzen'i ve Volplane'i güncelle"] {
            XCTAssertFalse(WhisperVocabularyPrompt.isEcho(speech, vocabulary: vocabulary), speech)
        }
    }

    func testEnglishOrAnyLanguageIsHeardAndLargeGPUsRunTheEncoder() {
        XCTAssertEqual(SpokenLanguages.normalized(["en"]), ["en"])
        XCTAssertEqual(SpokenLanguages.normalized(["any"]), ["any"])
        XCTAssertEqual(SpokenLanguages.normalized([]), ["en"], "the old default (both) is English")
        XCTAssertEqual(SpokenLanguages.normalized(["en", "tr"]), ["en"])
        XCTAssertEqual(SpokenLanguages.normalized(["tr"]), ["any"], "Turkish alone keeps being heard, as any language")
        XCTAssertEqual(SpokenLanguages.normalized(["de"]), ["en"])
        XCTAssertEqual(SpokenLanguages.whisperLanguage(["en"]), "en")
        XCTAssertEqual(SpokenLanguages.whisperLanguage(["any"]), "auto")
        XCTAssertEqual(SpokenLanguages.whisperLanguage(["tr"]), "auto")
        XCTAssertEqual(WhisperComputePolicy.options(gpuCores: 40).audioEncoderCompute, .cpuAndGPU)
        XCTAssertFalse(WhisperComputePolicy.usesGPUEncoder(gpuCores: 10))
        XCTAssertFalse(WhisperComputePolicy.usesGPUEncoder(gpuCores: nil), "unknown hardware keeps WhisperKit's default")
    }
}

private struct FixtureTokenizer: WhisperTokenizer {
    let specialTokens = SpecialTokens(endToken: 50_000, englishToken: 50_001, noSpeechToken: 50_002,
        noTimestampsToken: 50_003, specialTokenBegin: 50_000, startOfPreviousToken: 50_004,
        startOfTranscriptToken: 50_005, timeTokenBegin: 50_006, transcribeToken: 50_007,
        translateToken: 50_008, whitespaceToken: 32)
    let allLanguageTokens = Set<Int>()
    func encode(text: String) -> [Int] { text.unicodeScalars.map { Int($0.value) } }
    func decode(tokens: [Int]) -> String { String(String.UnicodeScalarView(tokens.compactMap(Unicode.Scalar.init))) }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) { ([decode(tokens: tokenIds)], [tokenIds]) }
}
