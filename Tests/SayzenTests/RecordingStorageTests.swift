import AVFoundation
import Foundation
import XCTest
@testable import Sayzen

/// Recordings are kept as AAC and only for as long as the person chose.
@MainActor final class RecordingStorageTests: XCTestCase {
    private func tone(_ seconds: Double) -> [Float] { (0..<Int(seconds * 16_000)).map { 0.3 * sin(Float($0) * 2 * .pi * 220 / 16_000) } }

    func testRecordingsAreCompressedAndStillPlay() throws {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-tone-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        try WAVFile.write(tone(5), to: wav)
        let original = try Data(contentsOf: wav).count
        let compressed = try XCTUnwrap(RecordingAudio.compressed(wav))
        XCTAssertTrue(RecordingAudio.isMP4(compressed))
        XCTAssertLessThan(compressed.count, original / 4, "AAC is a fraction of the WAV")
        let back = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-back-\(UUID()).\(RecordingAudio.fileExtension(compressed))")
        defer { try? FileManager.default.removeItem(at: back) }
        try compressed.write(to: back)
        let file = try AVAudioFile(forReading: back)
        XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, 5, accuracy: 0.2, "it decodes back to the same length")
    }

    func testOldRecordingsGoButTheirWordsStay() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-retention-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        let id = UUID()
        model.appendConversationTurn(conversation: id, said: "Old thought", reply: "Old reply", audio: tone(1), tools: [])
        model.appendConversationTurn(conversation: id, said: "New thought", reply: "New reply", audio: tone(1), tools: [])
        XCTAssertEqual(model.history.compactMap(\.audioPath).count, 2)
        model.history[1].date = Date().addingTimeInterval(-40 * 86_400)
        let oldPath = try XCTUnwrap(model.history[1].audioPath)
        model.recordingRetentionDays = 30
        model.pruneRecordings()
        XCTAssertNil(model.history[1].audioPath, "past the retention, the recording goes")
        XCTAssertEqual(model.history[1].text, "Old thought", "its words stay")
        XCTAssertNotNil(model.history[0].audioPath, "a recent one stays")
        XCTAssertThrowsError(try model.audioData(path: oldPath))
        model.recordingRetentionDays = 0
        model.pruneRecordings()
        XCTAssertNotNil(model.history[0].audioPath, "kept forever")
        model.recordingRetentionDays = -1
        model.appendConversationTurn(conversation: id, said: "Unrecorded", reply: "", audio: tone(1), tools: [])
        XCTAssertNil(model.history[0].audioPath, "\"don't keep\" saves no audio")
        model.pruneRecordings()
        XCTAssertTrue(model.history.allSatisfy { $0.audioPath == nil })
    }

    func testRecordingsStayWhenHistoryCannotBeSaved() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-retention-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        model.appendConversationTurn(conversation: UUID(), said: "Old thought", reply: "", audio: tone(1), tools: [])
        model.history[0].date = Date().addingTimeInterval(-40 * 86_400)
        let path = try XCTUnwrap(model.history[0].audioPath)
        model.historyPersistenceWriter = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        model.recordingRetentionDays = 30
        model.pruneRecordings()
        XCTAssertEqual(model.history[0].audioPath, path, "History still points at it")
        XCTAssertNoThrow(try model.audioData(path: path), "so it isn't deleted")
    }
}
