import Foundation
import XCTest
@testable import Sayzen

final class DictationVocabularyTests: XCTestCase {
    private let email = SnippetEntry(trigger: "my email", content: "ada.yilmaz@example.com")
    private let volplane = [VocabularyEntry(spoken: "Volplane", written: "Volplane")]

    // MARK: Snippets

    func testSnippetExpandsInsideASentenceWhateverTheCaseAndPunctuation() {
        for (said, written) in [
            ("You can reach me at My Email!", "You can reach me at ada.yilmaz@example.com!"),
            ("Write to my e-mail, please.", "Write to ada.yilmaz@example.com, please."),
            ("My email is below.", "ada.yilmaz@example.com is below."),
            ("Check my emails.", "Check my emails."),
        ] {
            XCTAssertEqual(TextRules.apply(said, vocabulary: [], snippets: [email]), written, said)
        }
        // Turkish dotted and dotless I match, and a longer phrase wins over one inside it.
        let work = SnippetEntry(trigger: "İş adresim", content: "Levent Plaza, İstanbul"), home = SnippetEntry(trigger: "adresim", content: "Bağdat Caddesi 214/7")
        XCTAssertEqual(TextRules.apply("Kargoyu IŞ ADRESIM yerine adresim olarak gönder.", vocabulary: [], snippets: [home, work]),
                       "Kargoyu Levent Plaza, İstanbul yerine Bağdat Caddesi 214/7 olarak gönder.")
    }

    func testAWholeDictationThatIsTheSnippetIsTheSnippetAloneAndTheDictionaryNeverRewritesIt() {
        let prepared = TextRules.prepare("My email.", vocabulary: volplane, snippets: [email])
        XCTAssertEqual(prepared.text, "ada.yilmaz@example.com")
        XCTAssertTrue(prepared.isWholeSnippet)
        XCTAssertFalse(TextRules.prepare("Send it to my email.", vocabulary: [], snippets: [email]).isWholeSnippet)
        let vocabulary = [VocabularyEntry(spoken: "gmail", written: "Gmail"), VocabularyEntry(spoken: "yilmaz", written: "Yılmaz")]
        XCTAssertEqual(TextRules.apply("Use my email for gmail.", vocabulary: vocabulary, snippets: [email]), "Use ada.yilmaz@example.com for Gmail.")
    }

    // MARK: Snippets with the AI cleanup

    /// Without the cleanup a phrase always expands, even where the sentence is about the thing itself.
    private static let examples = ["Use my email.", "You can reach me at my email.", "Bana iş adresim üzerinden ulaşın.", "Check my email.", "My email app is slow.", "İş adresim çok uzak."]
    private static let workAddress = SnippetEntry(trigger: "iş adresim", content: "Levent Plaza, İstanbul")

    func testTheCleanupGetsEveryPhraseMarkedAndWithoutItEveryExampleExpands() {
        let prepared = TextRules.prepare("you can reach me at my email or my e-mail, wall plane", vocabulary: volplane, snippets: [email, Self.workAddress])
        XCTAssertEqual(prepared.cleanupInput, "you can reach me at ⟦1:my email⟧ or ⟦1:my e-mail⟧, Volplane")
        XCTAssertEqual(prepared.offered.map(\.trigger), ["my email"], "only the snippet that was said is offered")
        XCTAssertEqual(prepared.text, "you can reach me at ada.yilmaz@example.com or ada.yilmaz@example.com, Volplane")
        XCTAssertTrue(DictationVocabulary.cleanupSystem("Fix punctuation.", vocabulary: volplane, snippets: prepared.offered).contains("ada.yilmaz@example.com"))
        XCTAssertFalse(DictationVocabulary.cleanupSystem("Fix punctuation.", vocabulary: [], snippets: []).contains("⟦"), "no snippet said: no snippet instructions")
        for said in Self.examples {
            let result = TextRules.apply(said, vocabulary: [], snippets: [email, Self.workAddress])
            XCTAssertTrue(result.contains("ada.yilmaz@example.com") || result.contains("Levent Plaza, İstanbul"), said)
        }
    }

    func testTheSavedTextReplacesEachMarkerExactlyAndOnlyAnExplicitKeepLeavesTheWords() {
        let prepared = TextRules.prepare("check my email and send it to my email", vocabulary: volplane, snippets: [email])
        XCTAssertEqual(TextRules.finish("Check my email and send it to ⟦1⟧.", prepared: prepared, vocabulary: volplane), "Check my email and send it to ada.yilmaz@example.com.")
        XCTAssertEqual(TextRules.finish("Send it to ⟦ 1 ⟧.", prepared: prepared, vocabulary: volplane), "Send it to ada.yilmaz@example.com.")
        // A number it never got keeps the words.
        XCTAssertEqual(TextRules.finish("Ask ⟦7:my boss⟧ about wall plane.", prepared: prepared, vocabulary: volplane), "Ask my boss about Volplane.")
        // A careless reply can't drop a snippet: a lost marker still expands where the phrase stands.
        let reach = TextRules.prepare("you can reach me at my email", vocabulary: [], snippets: [email])
        XCTAssertEqual(TextRules.finish("You can reach me at my email.", prepared: reach, vocabulary: []), "You can reach me at ada.yilmaz@example.com.")
        XCTAssertEqual(TextRules.finish("Check ⟦1 KEEP:my email⟧.", prepared: reach, vocabulary: []), "Check my email.")
        XCTAssertEqual(TextRules.finish("Write to me.", prepared: reach, vocabulary: []), "Write to me.", "nothing to fill, nothing invented")
    }

    // MARK: Dictionary

    func testDictionaryWordsComeOutSpelledAsWrittenAndOrdinaryWordsStay() {
        for (said, written) in [("the wall plane text", "the Volplane text"), ("open Vol-plane's settings", "open Volplane's settings"), ("volplane'i aç", "Volplane'i aç")] {
            XCTAssertEqual(TextRules.apply(said, vocabulary: volplane, snippets: []), written, said)
        }
        for said in ["We did some roleplaying.", "The planes glide over the wall.", "The wall is plain."] {
            XCTAssertEqual(TextRules.apply(said, vocabulary: volplane, snippets: []), said)
        }
        let vocabulary = [VocabularyEntry(spoken: "selin idin", written: "Selin Aydın"), VocabularyEntry(spoken: "FitLink", written: "FitLink"),
                          VocabularyEntry(spoken: "", written: "Glide")]
        XCTAssertEqual(TextRules.apply("selin idin uses fit link", vocabulary: vocabulary, snippets: []), "Selin Aydın uses FitLink")
        XCTAssertEqual(TextRules.apply("the planes glide", vocabulary: vocabulary, snippets: []), "the planes glide", "an ordinary-word name only guides Whisper")
        // After the cleanup the spelling is applied again.
        XCTAssertEqual(TextRules.finish("Open volplane.", prepared: TextRules.prepare("open volplane", vocabulary: volplane, snippets: []), vocabulary: volplane), "Open Volplane.")
    }

    func testSpokenLettersAreCapitals() {
        for (said, written) in [("Put plan b in the notes", "Put plan B in the notes"), ("Type v-o-l first", "Type V-O-L first"),
                                ("Capitalize the letter we.", "Capitalize the letter V."), ("Start with the letter be.", "Start with the letter B.")] {
            XCTAssertEqual(TextRules.apply(said, vocabulary: [], snippets: []), written, said)
        }
        for said in ["Read the letter we sent you.", "It's on x.com, e.g. today.", "Ali ve Ayşe geldi."] {
            XCTAssertEqual(TextRules.apply(said, vocabulary: [], snippets: []), said)
        }
        // The rule is English's: in another language a lone letter is a word, and the Dictionary still applies.
        let volplane = [VocabularyEntry(spoken: "wall plane", written: "Volplane")]
        for said in ["Juan y María van al cine.", "Jestem w domu z bratem.", "Put plan b in the notes"] {
            XCTAssertEqual(TextRules.apply(said, vocabulary: [], snippets: [], english: false), said)
        }
        XCTAssertEqual(TextRules.apply("wall plane y María", vocabulary: volplane, snippets: [], english: false), "Volplane y María")
        var preferences = Preferences()
        XCTAssertTrue(preferences.dictatesEnglish)
        preferences.language = "auto"; preferences.whisperModel = "large-v3"
        XCTAssertFalse(preferences.dictatesEnglish, "any language: which one was spoken isn't known")
        preferences.whisperModel = SpeechModelCatalog.parakeet
        XCTAssertTrue(preferences.dictatesEnglish, "Parakeet hears English only")
    }

    func testTheCleanupIsToldEveryDictionaryWordWithinABound() {
        let vocabulary = [VocabularyEntry(spoken: "wall plane", written: "Volplane"), VocabularyEntry(spoken: "", written: "Glide")]
        let system = DictationVocabulary.cleanupSystem("Fix punctuation.", vocabulary: vocabulary)
        XCTAssertTrue(system.hasPrefix("Fix punctuation.\n\n"))
        for word in ["Volplane", "wall plane", "Glide"] { XCTAssertTrue(system.contains(word), word) }
        let many = (0..<400).map { VocabularyEntry(spoken: "", written: "Name\($0)") }
        XCTAssertEqual(DictationVocabulary.cleanupInstructions(vocabulary: many).components(separatedBy: "\n- ").count - 1, DictationVocabulary.promptTermLimit)
    }
}
