import XCTest
@testable import Sayzen

/// A final spoken "enter" finishes a recording like letting go of the key, and is never typed.
final class SpokenEnterTests: XCTestCase {
    func testOnlyAWholeFinalEnterCounts() {
        for text in ["enter", "Enter.", "press enter", "Send it, enter. ", "Done (enter)", "Okay, enter."] {
            XCTAssertTrue(SpokenEnter.endsWithEnter(text), text)
        }
        for text in ["", "entertainment", "Enter the room now", "re-enter", "center", "enters", "Gönder, anteş.", "Tamam entır", "Send it, enta."] {
            XCTAssertFalse(SpokenEnter.endsWithEnter(text), text)
        }
    }

    /// "Inter" and "in there" are also words: only a sentence of their own counts, and only while live.
    func testLookalikesCountOnlyAsASentenceOfTheirOwn() {
        for text in ["Send this to the team. Inter.", "In there."] {
            XCTAssertEqual(SpokenEnter.ending(text), .lookalike, text)
        }
        for text in ["Put it in there.", "Okay. Ender.", "printer"] {
            XCTAssertNil(SpokenEnter.ending(text), text)
        }
        XCTAssertFalse(SpokenEnter.endsWithEnter("Okay. Inter.", lookalikes: false))
        // The final transcript keeps them unless one finished the recording.
        XCTAssertEqual(SpokenEnter.stripping("Send this to the team. In there."), "Send this to the team. In there.")
        XCTAssertEqual(SpokenEnter.stripping("Send this to the team. In there.", lookalikes: true), "Send this to the team.")
    }

    func testStrippingKeepsTheSentenceAndRemovesOnlyTheLastWord() {
        for (text, stripped) in [("enter", ""), ("press enter", "press"), ("enter enter", "enter"), ("Send it, enter.", "Send it."),
                                 ("Is it done enter?", "Is it done?"), ("Send this to the team, enter.", "Send this to the team."),
                                 ("Watch this entertainment", "Watch this entertainment"), ("Enter the room.", "Enter the room.")] {
            XCTAssertEqual(SpokenEnter.stripping(text), stripped, text)
        }
    }

    func testTheDetectorWaitsForAPauseOrASecondPassAndFiresOnce() {
        var detector = SpokenEnterDetector()
        XCTAssertFalse(detector.receive("press enter", speakerPaused: false), "still talking")
        XCTAssertFalse(detector.receive("press enter to", speakerPaused: false))
        XCTAssertFalse(detector.receive("press enter to continue, enter", speakerPaused: false))
        XCTAssertTrue(detector.receive("press enter to continue, enter", speakerPaused: false), "a second preview agrees")
        XCTAssertFalse(detector.receive("press enter to continue, enter", speakerPaused: true), "only once per recording")
        var paused = SpokenEnterDetector()
        XCTAssertTrue(paused.receive("Enter.", speakerPaused: true))
        XCTAssertFalse(paused.firedOnLookalike)
        // A lookalike needs both the pause and a second pass.
        var lookalike = SpokenEnterDetector()
        XCTAssertFalse(lookalike.receive("Send it. Inter.", speakerPaused: true))
        XCTAssertFalse(lookalike.receive("Send it. Inter.", speakerPaused: false))
        XCTAssertTrue(lookalike.receive("Send it. Inter.", speakerPaused: true))
        XCTAssertTrue(lookalike.firedOnLookalike)
        var name = SpokenEnterDetector()
        for _ in 0..<3 { XCTAssertFalse(name.receive("Send it, ender.", speakerPaused: true)) }
    }

    func testAPauseIsReportedOnceAsItBeginsWithWhereTheSpeechEnded() {
        var pause = SpeechPause()
        let speech = [Float](repeating: 0.2, count: 16_000), quiet = [Float](repeating: 0.001, count: 8_000)
        XCTAssertNil(pause.began(RecentAudio(samples: speech, end: 1)), "still speaking")
        XCTAssertEqual(pause.began(RecentAudio(samples: speech + quiet, end: 1.5)) ?? 0, 1.0, accuracy: 0.001)
        XCTAssertNil(pause.began(RecentAudio(samples: speech + quiet + quiet, end: 2)), "the same pause is not reported again")
        XCTAssertNil(pause.began(RecentAudio(samples: quiet + speech, end: 3)))
        XCTAssertNotNil(pause.began(RecentAudio(samples: speech + quiet, end: 3.5)), "speaking again re-arms it")
        var silent = SpeechPause()
        XCTAssertNil(silent.began(RecentAudio(samples: [Float](repeating: 0.001, count: 40_000), end: 2.5)), "silence with no speech is no pause")
    }
}
