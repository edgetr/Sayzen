import XCTest
@testable import Sayzen

final class LiveWordsTests: XCTestCase {
    typealias Word = LiveWords.Word

    /// A speaker saying one word every 0.4 s, from `start`.
    private func said(_ text: String, from start: Double = 0) -> [Word] {
        text.split(separator: " ").enumerated().map { index, word in
            Word(text: String(word), start: start + Double(index) * 0.4, end: start + Double(index) * 0.4 + 0.3)
        }
    }

    /// What a pass over the audio up to `end` hears: the words said in its window, some of them heard differently.
    private func heard(_ speech: [Word], until end: Double, window: Double = LiveWords.window, as spelling: [String: String] = [:]) -> [Word] {
        speech.filter { $0.start >= end - window && $0.end <= end }.map { Word(text: spelling[$0.text] ?? $0.text, start: $0.start, end: $0.end) }
    }

    func testAWordShowsOnceTwoPassesAgreeAndNeverChanges() {
        var words = LiveWords()
        XCTAssertFalse(words.receive(said("Send the codecs"), until: 1.2))
        XCTAssertEqual(words.text, "")
        XCTAssertTrue(words.receive(said("Send the Codex task"), until: 1.6))
        XCTAssertEqual(words.text, "Send the")
        XCTAssertTrue(words.receive(said("Send the Codex task to"), until: 2.0))
        XCTAssertEqual(words.text, "Send the Codex task")
        // A later pass that revises a shown word leaves it as it was, and an empty pass keeps the words.
        XCTAssertTrue(words.receive(said("Sent the codex task to Ayşe"), until: 2.4))
        XCTAssertFalse(words.receive([], until: 2.8))
        XCTAssertEqual(words.text, "Send the Codex task to")
    }

    func testTheWordsKeepUpWithALongRecording() {
        let speech = said((1...240).map { "w\($0)" }.joined(separator: " "))
        var words = LiveWords()
        var end = 1.0
        while end < 97 {
            _ = words.receive(heard(speech, until: end, window: words.windowLength(now: end)), until: end)
            end += 1.5
        }
        XCTAssertEqual(words.shown, (1...words.shown.count).map { "w\($0)" }, "in order, none repeated or skipped")
        XCTAssertGreaterThan(words.shown.count, 230, "about two passes behind the speaker")
    }

    /// The report: the bubble stopped at "…ionary works in the app. And I think it works, but it wrote" for the rest
    /// of a one-minute recording. The last shown word was heard differently by the next passes, then slid out of the
    /// window, and passes were lined up by the last shown words, so no later pass could be placed.
    func testAShownWordHeardDifferentlyLaterDoesNotStopTheWords() {
        let speech = said("the dictionary works in the app and I think it works but it wrote the name of my project slightly wrong the first time and then it corrected itself after I added the word")
        var words = LiveWords()
        _ = words.receive(heard(speech, until: 5.5), until: 5.5)
        _ = words.receive(heard(speech, until: 5.9), until: 5.9)
        XCTAssertTrue(words.text.hasSuffix("but it wrote"), words.text)
        // From now on every pass hears "wrote" as "rode", and the earliest words drop out of the window.
        var end = 7.0
        while end < 15 {
            _ = words.receive(heard(speech, until: end, as: ["wrote": "rode"]), until: end)
            end += 1.5
        }
        XCTAssertTrue(words.text.hasPrefix("the dictionary works in the app and I think it works but it wrote the name of my project slightly wrong"), words.text)
        XCTAssertFalse(words.text.contains("rode"), "a shown word never changes and is never repeated")
        XCTAssertTrue(words.text.hasSuffix("after I added"), words.text)
    }

    /// Whisper often leaves out what was said before a pause once the pause is in the middle of its window.
    func testAPauseThatDropsTheShownWordsFromThePassesDoesNotStopThem() {
        let speech = said("and the way the snippets expand out loud") + said("then I paused for a moment to think about what else to check", from: 6.0)
        var words = LiveWords()
        _ = words.receive(heard(speech, until: 3.4), until: 3.4)
        _ = words.receive(heard(speech, until: 3.6), until: 3.6)
        XCTAssertEqual(words.text, "and the way the snippets expand out loud")
        var end = 7.0
        while end < 12 {
            _ = words.receive(heard(speech, until: end).filter { $0.start > 3.6 }, until: end)
            end += 1.5
        }
        XCTAssertEqual(words.text, "and the way the snippets expand out loud then I paused for a moment to think about what")
    }

    func testWordsThePassesKeepDisagreeingOnAreShownBeforeTheyLeaveTheWindow() {
        let speech = said("ask codex to fix the failing tests in the engine and open a pull request when it is done please")
        var words = LiveWords()
        var end = 1.0, flip = false
        while end < 9 {
            // Every pass hears "codex" another way, so no two passes in a row agree on it.
            flip.toggle()
            _ = words.receive(heard(speech, until: end, as: ["codex": flip ? "Codex" : "codecs", "to": flip ? "to" : "two"]), until: end)
            if end == 6 { XCTAssertEqual(words.text, "ask", "still waiting for two passes to agree") }
            end += 1.0
        }
        XCTAssertTrue(words.text.hasPrefix("ask"), words.text)
        XCTAssertGreaterThan(words.shown.count, 8, "shown after waiting, as the latest pass heard them: \(words.text)")
    }

    func testTheWindowReachesBackToTheFirstUnshownWordAndUntimedWordsAreSpreadByLength() {
        var words = LiveWords()
        XCTAssertEqual(words.windowLength(now: 30), LiveWords.longestWindow)
        _ = words.receive(said("one two three"), until: 1.2)
        _ = words.receive(said("one two three"), until: 1.4)
        XCTAssertEqual(words.windowLength(now: 9.1), 10.0, accuracy: 0.001, "from two seconds before the last shown word ended")
        let estimated = LiveWords.estimate("I said enter", from: 2, to: 4)
        XCTAssertEqual(estimated.last?.end ?? 0, 4, accuracy: 0.0001)
        XCTAssertTrue(zip(estimated, estimated.dropFirst()).allSatisfy { $0.end <= $1.start + 0.0001 && $0.start < $0.end })
        XCTAssertEqual(LivePreview(text: "I said enter", words: estimated).shifted(by: 10).words.first?.start, 12)
    }
}
