import Foundation
import XCTest
@testable import Sayzen

/// The conversation's utterances, cut from generated audio: tone stands in for a voice, low noise for a room.
final class ConversationAudioTests: XCTestCase {
    private func tone(_ seconds: Double, level: Float = 0.3) -> [Float] {
        (0..<Int(seconds * 16_000)).map { level * sin(Float($0) * 2 * .pi * 220 / 16_000) }
    }
    private func quiet(_ seconds: Double, level: Float = 0.002) -> [Float] {
        (0..<Int(seconds * 16_000)).map { _ in Float.random(in: -level...level) }
    }
    private func run(_ parts: [[Float]], chunk: Int = 1_000) -> [UtteranceSegmenter.Event] {
        var segmenter = UtteranceSegmenter()
        let samples = parts.flatMap { $0 }
        var events: [UtteranceSegmenter.Event] = []
        var index = 0
        while index < samples.count { events += segmenter.append(Array(samples[index..<min(index + chunk, samples.count)])); index += chunk }
        return events
    }
    private func utterances(_ events: [UtteranceSegmenter.Event]) -> [UtteranceSegmenter.Utterance] {
        events.compactMap { if case .utterance(let value) = $0 { return value } else { return nil } }
    }

    func testOnePhraseBecomesOneUtteranceWithLeadAndTail() throws {
        let found = utterances(run([quiet(1), tone(1.5), quiet(1.5)]))
        let one = try XCTUnwrap(found.first)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(one.start, 0.7, accuracy: 0.1, "300 ms before the voice")
        XCTAssertEqual(one.duration, 2.0, accuracy: 0.15, "the voice plus lead and tail")
    }

    func testAShortGapStaysInOneUtteranceAndALongOneSplits() {
        XCTAssertEqual(utterances(run([quiet(0.5), tone(1), quiet(0.5), tone(1), quiet(1.5)])).count, 1, "a breath between words")
        XCTAssertEqual(utterances(run([quiet(0.5), tone(1), quiet(1.6), tone(1), quiet(1.5)])).count, 2, "a pause between thoughts")
    }

    func testSilenceAndAClickAreNotSpeech() {
        XCTAssertEqual(run([quiet(5)]), [])
        let events = run([quiet(1), tone(0.1), quiet(1.5)])
        XCTAssertEqual(utterances(events), [])
        XCTAssertTrue(events.contains(.discarded))
    }

    func testASteadyRoomIsNotSpeechButAVoiceOverItIs() {
        let room = { (seconds: Double) in self.quiet(seconds, level: 0.04) }
        XCTAssertEqual(utterances(run([room(6)])), [], "a fan above the base level is the room after it settles")
        let found = utterances(run([room(4), tone(1.2, level: 0.4).enumerated().map { $0.element + Float.random(in: -0.04...0.04) }, room(1.6)]))
        XCTAssertEqual(found.count, 1)
    }

    func testAMonologueIsCutAtItsLimitAndFinishingKeepsSpeechStillGoing() {
        var segmenter = UtteranceSegmenter()
        segmenter.maximumSeconds = 3
        XCTAssertFalse(utterances(segmenter.append(tone(8))).isEmpty)
        var open = UtteranceSegmenter()
        _ = open.append(quiet(0.5) + tone(1))
        XCTAssertNotNil(open.finish())
    }

    func testWAVHeaderDescribes16kMono16Bit() {
        let data = WAVFile.data([0, 0.5, -0.5, 1])
        XCTAssertEqual(data.count, 44 + 8)
        XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(data[22], 1, "mono")
        XCTAssertEqual(UInt32(data[24]) | UInt32(data[25]) << 8 | UInt32(data[26]) << 16, 16_000)
        XCTAssertEqual(data[34], 16, "16-bit")
    }
}
