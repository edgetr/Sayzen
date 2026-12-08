import AVFoundation
import CoreAudio
import Foundation
import XCTest
@testable import Sayzen

/// A real meeting on this Mac, without anyone hearing it: `say` writes two voices to files (it plays nothing), this
/// process plays "Them" through its own audio output under a muted process tap (macOS sends the sound to the tap and
/// not to the speakers), the tap and Sayzen's track cut it at pauses, Whisper on this Mac transcribes it, "You" is
/// fed in after the microphone's tap point, and Apple's on-device model writes the note when it can.
///
/// Off unless SAYZEN_MEETING_TAP_E2E=1: it needs System Audio Recording for the app running the tests, and Whisper
/// large-v3 in Sayzen's models folder. A tiny probe tone (-70 dBFS) checks the tap hears this process before any
/// speech is played, so a tap that doesn't work never lets speech reach the speakers.
@MainActor final class MeetingTapEndToEndTests: XCTestCase {
    func testARealProcessTapRecordsAndTranscribesTheCall() async throws {
        // "1": the real tap. "files": both voices fed in after the tap point (no System Audio Recording needed).
        let mode = ProcessInfo.processInfo.environment["SAYZEN_MEETING_TAP_E2E"] ?? ""
        guard mode == "1" || mode == "files" else { throw XCTSkip("Set SAYZEN_MEETING_TAP_E2E=1 (the real tap) or files to run this.") }
        guard #available(macOS 14.2, *) else { throw XCTSkip("Process taps need macOS 14.2.") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-meeting-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let them = folder.appendingPathComponent("them.aiff"), you = folder.appendingPathComponent("you.aiff")
        try say("Samantha", "Can we ship the meeting notes on Friday? I think the island is ready.", to: them)
        try say("Daniel", "Yes. I will ask Codex to fix the marker bug before then.", to: you)

        let began = Date()
        let segments = Collector()
        let track = MeetingTrack(speaker: "them", began: began, keepsAudio: false) { segments.add($0) }
        if mode == "files" {
            // "Them" fed in after the tap point: the rest of the pipeline, with no tap and no permission.
            track.append(samples: try samples16k(them) + Array(repeating: 0, count: 16_000))
        } else {
            try await playThroughMutedTap(them, into: track)
        }
        if let last = await track.finish() { segments.add(last) }
        let theirs = segments.items
        XCTAssertFalse(theirs.isEmpty, "the call's sound was cut into speech")
        print("E2E (\(mode)): \(theirs.count) segment(s) of Them, \(theirs.map { String(format: "%.1f–%.1f s", $0.start, $0.end) })")

        // "You": the second voice, fed in after the microphone's tap point.
        let mine = Collector()
        let microphone = MeetingTrack(speaker: "you", began: began, keepsAudio: false) { mine.add($0) }
        microphone.append(samples: Array(repeating: 0, count: 16_000 * 6) + (try samples16k(you)) + Array(repeating: 0, count: 16_000))
        if let last = await microphone.finish() { mine.add(last) }

        let whisper = WhisperService(modelsDirectory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Sayzen/Models", isDirectory: true))
        let model = "large-v3-v20240930_626MB"
        guard whisper.hasCachedModel(model) else { throw XCTSkip("Whisper \(model) isn't in Sayzen's models folder.") }
        try await whisper.prepare(model: model)
        // Pieces are transcribed from memory, as the app does; each is also heard from a 16-bit file (as before), to
        // check the final pass hears the same words either way.
        var differences: [String] = []
        let transcriber = MeetingTranscriber(transcribe: { samples in
            let heard = try await whisper.transcribe(samples: samples, language: "en")
            let url = folder.appendingPathComponent(UUID().uuidString + ".wav")
            try WAVFile.write(samples, to: url)
            let fromFile = try await whisper.transcribe(audioPath: url.path, language: "en")
            if MeetingTranscript.words(heard) != MeetingTranscript.words(fromFile) { differences.append("\(heard) | \(fromFile)") }
            return heard
        }, busy: { false })
        for segment in theirs + mine.items { transcriber.add(segment) }
        await transcriber.drain()
        XCTAssertEqual(differences, [], "memory and a file give the same words")
        let turns = MeetingTranscript.merge(transcriber.turns, envelopes: transcriber.envelopes)
        print("E2E transcript:\n" + MeetingTranscript.text(turns))
        let words = MeetingTranscript.words(turns.filter { $0.speaker == "them" }.map(\.text).joined(separator: " "))
        XCTAssertTrue(words.contains("friday") && words.contains("ship"), "Whisper heard what the tap captured")
        XCTAssertTrue(MeetingTranscript.words(turns.filter { $0.speaker == "you" }.map(\.text).joined(separator: " ")).contains("codex"))

        // The note, with Apple's model when this Mac has it; the transcript is kept either way.
        let context = MeetingContext(serviceName: "FaceTime", started: began, ended: Date(), eventTitle: nil)
        let result = await MeetingSummarizer().write(turns, context: context, engines: [.onDevice(.system)])
        print("E2E summary (\(result.engine)\(result.problem.map { ", " + $0 } ?? "")):\n\(result.body)")
        let store = NotesStore(file: nil, key: { _ in nil })
        let record = MeetingRecord(service: "facetime", serviceName: "FaceTime", app: "com.apple.FaceTime", appName: "FaceTime", page: nil, started: began, ended: Date(),
                                   eventTitle: nil, attendees: [], transcript: turns, summary: result, model: nil, endedBy: "stopped", audioFile: nil, themHeard: true)
        let note = try store.createMeeting(title: MeetingRecord.title(eventTitle: nil, serviceName: "FaceTime", started: began), body: result.body, meeting: record.value)
        XCTAssertEqual(MeetingNoteAccess.turns(note.meeting).count, turns.count)
    }

    /// Plays `file` from this process under a muted tap on this process, so the tap hears it and the speakers don't.
    @available(macOS 14.2, *)
    private func playThroughMutedTap(_ url: URL, into track: MeetingTrack) async throws {
        // This process's own output: an engine running silence, so Core Audio lists it as a process with output.
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        let file = try AVAudioFile(forReading: url)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
        try engine.start()
        defer { player.stop(); engine.stop() }
        try await Task.sleep(for: .milliseconds(500))
        let own = try XCTUnwrap(processObject(ProcessInfo.processInfo.processIdentifier), "this process has a Core Audio process object")
        var clock = Date()
        let tap = try ProcessTapInput(processes: [own], muted: true)
        print("E2E: tap and aggregate device made in \(String(format: "%.2f", Date().timeIntervalSince(clock))) s"); clock = Date()
        try tap.start { buffer in track.append(buffer) }
        defer { tap.stop() }
        print("E2E: tap started in \(String(format: "%.2f", Date().timeIntervalSince(clock))) s")
        // The probe: inaudible, and only past it does speech play.
        let probe = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.processingFormat.sampleRate / 2))!
        probe.frameLength = probe.frameCapacity
        for channel in 0..<Int(file.processingFormat.channelCount) {
            for index in 0..<Int(probe.frameLength) { probe.floatChannelData![channel][index] = 0.000_3 * sin(Float(index) * 2 * .pi * 440 / Float(file.processingFormat.sampleRate)) }
        }
        player.scheduleBuffer(probe, completionHandler: nil); player.play()
        try await Task.sleep(for: .milliseconds(900))
        guard track.heardSound else {
            throw XCTSkip("The tap heard nothing: System Audio Recording isn't allowed for the app running the tests (no speech was played).")
        }
        let played = expectation(description: "played")
        player.scheduleFile(file, at: nil) { played.fulfill() }
        await fulfillment(of: [played], timeout: 30)
        try await Task.sleep(for: .milliseconds(1_200))
        tap.stop()
    }

    private func say(_ voice: String, _ text: String, to url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", voice, "-o", url.path, text]
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CaptureError.cannotRecord }
    }

    private func samples16k(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: input)
        let converter = AVAudioConverter(from: file.processingFormat, to: output)!
        let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(Double(file.length) * 16_000 / file.processingFormat.sampleRate) + 1_024)!
        var supplied = false
        _ = converter.convert(to: converted, error: nil) { _, state in
            if supplied { state.pointee = .endOfStream; return nil }
            supplied = true; state.pointee = .haveData; return input
        }
        return Array(UnsafeBufferPointer(start: converted.floatChannelData![0], count: Int(converted.frameLength)))
    }

    private func processObject(_ pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var qualifier = pid, object = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &qualifier, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }
}
