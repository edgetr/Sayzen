import Foundation
import XCTest
@testable import Sayzen

/// A fixed stand-in for the system spelling dictionaries, so the results don't depend on this Mac.
private let ordinaryWords: Set<String> = [
    "i", "work", "on", "today", "is", "ready", "open", "now", "say", "zen", "hello", "there", "buy", "sell", "milk",
    "one", "two", "red", "blue", "cat", "dogs", "wall", "plane", "volplane", "receive", "will", "it", "a", "lot", "of",
    "run", "get", "pods", "cubicle", "ask", "code", "about", "go", "to", "the", "store", "use", "daily", "please", "send",
    "report", "team", "tomorrow", "can", "you", "forward", "summary", "everyone", "monday", "mail", "number", "clawed",
]
private func ordinary(_ word: String) -> Bool { ordinaryWords.contains(word) }

/// Learning from the person's own fixes to pasted dictation: only the corrected word and what was heard are kept.
final class CorrectionLearningTests: XCTestCase {
    // MARK: Observation

    func testSpanIsComparedOnlyAfterTypingSettlesAndKeepsWatchingAfterAPause() throws {
        let now = Date(), text = "Open Sayzin today."
        var observation = try XCTUnwrap(CorrectionObservation(insertedText: text, fieldValue: "Existing: " + text + " Suffix", insertedRange: NSRange(location: 10, length: text.utf16.count), now: now))
        XCTAssertNil(observation.update(fieldValue: "Existing: Open Sayz today. Suffix", ownerMatches: true, now: now.addingTimeInterval(0.2)))
        XCTAssertNil(observation.update(fieldValue: "Existing: Open Sayz today. Suffix", ownerMatches: true, now: now.addingTimeInterval(1.5)), "still settling")
        XCTAssertEqual(observation.update(fieldValue: "Existing: Open Sayz today. Suffix", ownerMatches: true, now: now.addingTimeInterval(2.3)), "Open Sayz today.")
        XCTAssertTrue(observation.isActive, "a pause mid-word is compared, and watching goes on")
        XCTAssertNil(observation.update(fieldValue: "Existing: Open Sayzen today. Suffix", ownerMatches: true, now: now.addingTimeInterval(3.2)))
        XCTAssertEqual(observation.update(fieldValue: "Existing: Open Sayzen today. Suffix", ownerMatches: true, now: now.addingTimeInterval(5.3)), "Open Sayzen today.")
        // Sent or cleared: the last steady version, unless it was still being typed.
        var sent = try XCTUnwrap(CorrectionObservation(insertedText: "ship wall plane", fieldValue: "ship wall plane", insertedRange: NSRange(location: 0, length: 15), now: now))
        XCTAssertNil(sent.update(fieldValue: "ship Volplane", ownerMatches: true, now: now.addingTimeInterval(0.2)))
        XCTAssertEqual(sent.update(fieldValue: "", ownerMatches: true, now: now.addingTimeInterval(1)), "ship Volplane")
        XCTAssertFalse(sent.isActive)
    }

    func testAnotherFieldOwnerOrTheDeadlineEndsObservationForGood() throws {
        let now = Date()
        for (value, owner, delay) in [("different Sayzen suffix", true, 0.1), ("prefix Sayzen suffix", false, 0.1), ("prefix Sayzen suffix", true, 41.0)] {
            var observation = try XCTUnwrap(CorrectionObservation(insertedText: "Sayzin", fieldValue: "prefix Sayzin suffix", insertedRange: NSRange(location: 7, length: 6), now: now))
            XCTAssertNil(observation.update(fieldValue: value, ownerMatches: owner, now: now.addingTimeInterval(delay)))
            XCTAssertFalse(observation.isActive)
            XCTAssertNil(observation.update(fieldValue: "prefix Sayzen suffix", ownerMatches: true, now: now.addingTimeInterval(45)))
        }
        XCTAssertNil(CorrectionObservation(insertedText: "Sayzin", fieldValue: "Other field", insertedRange: NSRange(location: 0, length: 6)))
    }

    /// The pasted text is found where the paste left it, or where an app that reports its caret late shows it.
    func testThePastedTextIsFoundInTheField() throws {
        let inserted = "Ask say zen to open edge tr.", value = "Hello. " + inserted + " Bye."
        let caret = CFRange(location: ("Hello. " + inserted as NSString).length, length: 0)
        XCTAssertEqual(CorrectionObservation.locate(inserted, in: value, caret: caret)?.prefix, "Hello. ")
        XCTAssertEqual(CorrectionObservation.locate(inserted, in: value, caret: nil)?.suffix, " Bye.")
        XCTAssertEqual(CorrectionObservation.locate(inserted + " ", in: "Hello. " + inserted, caret: nil)?.insertedText, inserted, "the app dropped a trailing space")
        XCTAssertNil(CorrectionObservation.locate(inserted, in: "Hello.", caret: CFRange(location: 6, length: 0)))
    }

    // MARK: Diffing

    @MainActor private func pairs(_ from: String, _ to: String, startsSentence: Bool = true) -> [String] {
        CorrectionDiff.corrections(from: from, to: to, startsSentence: startsSentence, isOrdinary: ordinary).map { "\($0.heard) → \($0.corrected)" }
    }
    @MainActor func testMisheardWordsAndNamesAreLearned() {
        XCTAssertEqual(pairs("I work on wall plane today.", "I work on Volplane today."), ["wall plane → Volplane"])
        XCTAssertEqual(pairs("ask clawed code about wall plane", "ask Claude Code about Volplane"), ["clawed code → Claude Code", "wall plane → Volplane"])
        XCTAssertEqual(pairs("run cubicle get pods", "run kubectl get pods"), ["cubicle → kubectl"])
        XCTAssertEqual(pairs("İstanbull", "İstanbul"), ["İstanbull → İstanbul"])
        XCTAssertEqual(pairs("I use volplane daily", "I use Volplane daily"), ["volplane → Volplane"], "capitals count when they make a name")
    }
    @MainActor func testRewritesDeletionsTyposAddressesAndSentenceCapitalsTeachNothing() {
        for (from, to) in [("hello there", "Hello there"), ("go to the store", "go to The store"), ("buy milk", "sell milk"),
                           ("open wall plane now", "open now"), ("I will receive it", "I will recieve it"), ("mail ege@example.com", "mail ege@examples.com"),
                           ("number 1234", "number 1235")] {
            XCTAssertEqual(pairs(from, to), [], "\(from) → \(to)")
        }
    }

    // MARK: Learning into the Dictionary

    @MainActor private func makeBackend() -> (AppBackend, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-correction-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let backend = AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false))
        backend.correctionLearning.isOrdinaryWord = ordinary
        return (backend, directory)
    }
    @MainActor func testCorrectionIsAddedWithWhatWasHeardAndUndoTakesItOut() async throws {
        let (backend, directory) = makeBackend()
        var learned: [String: Any]?
        backend.onEvent = { event, payload in if event == "correction-learning:learned" { learned = payload as? [String: Any] } }
        XCTAssertTrue(backend.correctionLearning.learn(inserted: "I work on wall plane today.", edited: "I work on Volplane today."))
        XCTAssertEqual(backend.dictionary.first?["misspellings"] as? [String], ["wall plane"])
        XCTAssertEqual(TextRules.apply("Ship wall plane today", vocabulary: backend.model.vocabulary, snippets: []), "Ship Volplane today")
        XCTAssertEqual(ToastNotice.learned(try XCTUnwrap(learned))?.actions, ["undo"])
        let id = try XCTUnwrap(learned?["learnedId"] as? String)
        XCTAssertTrue(backend.undoLearnedCorrection(id: id)); XCTAssertFalse(backend.undoLearnedCorrection(id: id))
        // Taken back once, the same edit doesn't teach it again this session.
        backend.correctionLearning.learn(inserted: "I work on wall plane today.", edited: "I work on Volplane today.")
        XCTAssertTrue(backend.dictionary.isEmpty)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("frontend-state.json"))) as? [String: Any])
        XCTAssertEqual((saved["dictionary"] as? [Any])?.count, 0)
    }
    @MainActor func testUndoAfterLaterChangesRemovesOnlyWhatWasLearned() async throws {
        let (backend, _) = makeBackend()
        var ids: [String] = []
        backend.onEvent = { event, payload in if event == "correction-learning:learned", let id = (payload as? [String: Any])?["learnedId"] as? String { ids.append(id) } }
        _ = try await backend.invoke("save_dictionary_term", ["word": "Volplane", "misspellings": ["vol plane"]])
        backend.correctionLearning.learn(inserted: "open wall plane", edited: "open Volplane", startsSentence: false)
        XCTAssertEqual(backend.dictionary.first?["misspellings"] as? [String], ["vol plane", "wall plane"])
        _ = try await backend.invoke("save_dictionary_term", ["word": "Sayzen", "misspellings": []])
        XCTAssertTrue(backend.undoLearnedCorrection(id: try XCTUnwrap(ids.first)))
        XCTAssertEqual(backend.dictionary.map { $0["word"] as? String }, ["Volplane", "Sayzen"])
        XCTAssertEqual(backend.dictionary.first?["misspellings"] as? [String], ["vol plane"])
    }
    @MainActor func testSettingOffKnownWordsAndConflictsAddNothing() async throws {
        let (backend, _) = makeBackend()
        var learnedEvents = 0
        backend.onEvent = { event, _ in if event == "correction-learning:learned" { learnedEvents += 1 } }
        _ = try await backend.invoke("update_settings_intent", ["intent": ["type": "set_boolean_preference", "key": "learn_corrections", "enabled": false]])
        backend.correctionLearning.learn(inserted: "open wall plane", edited: "open Volplane")
        XCTAssertTrue(backend.dictionary.isEmpty)
        _ = try await backend.invoke("update_settings_intent", ["intent": ["type": "set_boolean_preference", "key": "learn_corrections", "enabled": true]])
        // Sayzen wrote a Dictionary word; changing it is a rephrase or a typo, not a mishearing.
        _ = try await backend.invoke("save_dictionary_term", ["word": "Sayzen", "misspellings": []])
        backend.correctionLearning.learn(inserted: "open Sayzen", edited: "open Sayzan")
        // A misspelling that already belongs to another word isn't moved.
        _ = try await backend.invoke("save_dictionary_term", ["word": "Existing", "misspellings": ["Sayzin"]])
        backend.correctionLearning.learn(inserted: "open Sayzin", edited: "open Sayzon")
        XCTAssertEqual(backend.dictionary.map { $0["word"] as? String }, ["Sayzen", "Existing"])
        XCTAssertEqual(learnedEvents, 0)
    }
    @MainActor func testFullDictionaryKeepsTheCorrectionAsASuggestionToAddLater() async throws {
        let (backend, _) = makeBackend()
        for index in 0..<AppBackend.handWrittenLimit { _ = try await backend.invoke("save_dictionary_term", ["word": "Term\(index)", "misspellings": []]) }
        backend.correctionLearning.learn(inserted: "open wall plane", edited: "open Volplane")
        let listedValue = try await backend.invoke("get_correction_suggestions", [:])
        let listed = try XCTUnwrap(listedValue as? [[String: Any]])
        XCTAssertEqual(listed.first?["heardWord"] as? String, "wall plane")
        _ = try await backend.invoke("delete_dictionary_term", ["id": try XCTUnwrap(backend.dictionary.first?["id"] as? String)])
        let result = try await backend.invoke("accept_correction_suggestion", ["candidateId": try XCTUnwrap(listed.first?["candidateId"] as? String)]) as? [String: Any]
        XCTAssertEqual(result?["action"] as? String, "created")
        XCTAssertEqual(backend.dictionary.last?["misspellings"] as? [String], ["wall plane"])
        // Suggestions expire.
        let other = try XCTUnwrap(backend.correctionLearning.propose(heardWord: "Istanbull", correctWord: "Istanbul"))
        XCTAssertNil(backend.correctionLearning.candidate(id: other.id, now: other.createdAt.addingTimeInterval(301)))
    }

    /// A change to the dictated words that the person didn't make (a page's script, a collaborator) teaches nothing,
    /// and ends the watch.
    @MainActor func testAChangeNobodyTypedEndsTheWatchWithoutLearning() throws {
        let now = Date()
        var observation = try XCTUnwrap(CorrectionObservation.locate("Open Sayz today.", in: "Existing: Open Sayz today. Suffix", caret: nil, now: now))
        XCTAssertNil(observation.update(fieldValue: "Existing: Open Sayzen today. Suffix", ownerMatches: true, typed: false, now: now.addingTimeInterval(0.4)))
        XCTAssertFalse(observation.isActive)
        XCTAssertNil(observation.update(fieldValue: "Existing: Open Sayzen today. Suffix", ownerMatches: true, typed: true, now: now.addingTimeInterval(3)))
    }

    /// A script that waits for any key press elsewhere and then rewrites a word teaches nothing: the change has to be
    /// where the caret is.
    @MainActor func testAChangeAwayFromTheCaretTeachesNothing() throws {
        let now = Date(), field = "Existing: Open Sayz today. Suffix"
        let start = ("Existing: " as NSString).length
        var away = try XCTUnwrap(CorrectionObservation.locate("Open Sayz today.", in: field, caret: nil, now: now))
        // The caret sits at the end of the field, far from "Sayz".
        XCTAssertNil(away.update(fieldValue: "Existing: Open Sayzen today. Suffix", ownerMatches: true, typed: true, caret: ("Existing: Open Sayzen today. Suffix" as NSString).length, now: now.addingTimeInterval(0.4)))
        XCTAssertFalse(away.isActive)
        var there = try XCTUnwrap(CorrectionObservation.locate("Open Sayz today.", in: field, caret: nil, now: now))
        // Typing "en" after "Sayz" leaves the caret just after it.
        XCTAssertNil(there.update(fieldValue: "Existing: Open Sayzen today. Suffix", ownerMatches: true, typed: true, caret: start + ("Open Sayzen" as NSString).length, now: now.addingTimeInterval(0.4)))
        XCTAssertTrue(there.isActive)
        XCTAssertEqual(there.update(fieldValue: "Existing: Open Sayzen today. Suffix", ownerMatches: true, typed: true, caret: start + ("Open Sayzen" as NSString).length, now: now.addingTimeInterval(2.6)), "Open Sayzen today.")
        XCTAssertTrue(CorrectionObservation.touches(caret: 4, from: "Open Sayz", to: "Open"), "a deletion leaves the caret where the text went")
        // In repeated text the change could be at several places: the caret at any of them counts.
        XCTAssertTrue(CorrectionObservation.touches(caret: 5, from: "Sayz Sayz Sam", to: "Sayz Sam"), "backspacing the first of two")
        XCTAssertTrue(CorrectionObservation.touches(caret: 5, from: "Open the the door", to: "Open the door"), "deleting the first of \"the the\"")
        XCTAssertTrue(CorrectionObservation.touches(caret: 3, from: "na na.", to: "na na na."), "typing at the start of a repeat")
        XCTAssertFalse(CorrectionObservation.touches(caret: 20, from: "Open Sayz today. Suffix text", to: "Open Sayzen today. Suffix text"))
    }
}
