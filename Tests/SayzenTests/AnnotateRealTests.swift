import AVFoundation
import XCTest
@testable import Sayzen

/// Annotate on this Mac, without disturbing anyone: a few seconds of the real screen through ScreenCaptureKit (only when
/// the app running the tests already has Screen Recording; it is never asked for here), fake ink drawn into the frames
/// picked, a `say` file (written, never played) transcribed by Whisper on this Mac, and the task an agent would get,
/// printed. No agent is started.
///
/// Off unless SAYZEN_ANNOTATE_REAL=1. SAYZEN_ANNOTATE_OUT=<folder> keeps the contact sheet there to look at.
@MainActor final class AnnotateRealTests: XCTestCase {
    func testARealAnnotationIsCapturedTranscribedAndPackaged() async throws {
        guard ProcessInfo.processInfo.environment["SAYZEN_ANNOTATE_REAL"] == "1" else { throw XCTSkip("Set SAYZEN_ANNOTATE_REAL=1 to run this.") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-annotate-real-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // The screen: real when allowed, otherwise frames made here.
        let began = Date()
        let recorder = AnnotateFrameRecorder()
        var real = false
        if CGPreflightScreenCaptureAccess() {
            let display = AnnotateScreenStream.displayUnderPointer()
            let stream = try await AnnotateScreenStream.start(displayID: display.id, recorder: recorder, began: began, isCurrent: { true })
            try await Task.sleep(for: .milliseconds(1_500))
            recorder.wantInk()   // as if the pen lifted here
            try await Task.sleep(for: .milliseconds(1_800))
            await stream.stop()
            real = true
            print("REAL: captured \(recorder.received) frame(s) of \(stream.displayName) in 3.3 s")
        } else {
            print("REAL: Screen Recording isn't allowed for the app running the tests, so frames are injected instead.")
            for (index, gray) in [0.95, 0.95, 0.4, 0.4, 0.8].enumerated() {
                let context = CGContext(data: nil, width: 1512, height: 982, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.setFillColor(CGColor(gray: gray, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 1512, height: 982))
                if index == 3 { recorder.wantInk() }
                recorder.receive(context.makeImage()!, time: Double(index) * 0.7)
            }
        }
        let kept = recorder.finish()
        XCTAssertFalse(kept.isEmpty, "frames were kept")
        print("REAL: kept \(kept.count) frame(s): \(kept.map { "\($0.reason.rawValue)@\(String(format: "%.1f", $0.time))s \($0.jpeg.count / 1024) KB" }.joined(separator: ", "))")

        // The narration: `say` writes a file (nothing plays), cut at pauses like the microphone's, transcribed by Whisper.
        let voice = folder.appendingPathComponent("said.aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", voice.path, "This button here is the wrong colour. It should be the accent, like the others."]
        try say.run(); say.waitUntilExit()
        let segments = Collector()
        let track = MeetingTrack(speaker: "you", began: began, keepsAudio: false) { segments.add($0) }
        track.append(samples: Array(repeating: 0, count: 8_000) + (try samples16k(voice)) + Array(repeating: 0, count: 16_000))
        if let last = await track.finish() { segments.add(last) }
        let whisper = WhisperService(modelsDirectory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Sayzen/Models", isDirectory: true))
        let model = "large-v3-v20240930_626MB"
        guard whisper.hasCachedModel(model) else { throw XCTSkip("Whisper \(model) isn't in Sayzen's models folder.") }
        try await whisper.prepare(model: model)
        let transcriber = MeetingTranscriber(transcribe: { samples in
            let url = folder.appendingPathComponent(UUID().uuidString + ".wav")
            try WAVFile.write(samples, to: url)
            return try await whisper.transcribe(audioPath: url.path, language: "en")
        }, busy: { false })
        for segment in segments.items { transcriber.add(segment) }
        await transcriber.drain()
        let turns = MeetingTranscript.merge(transcriber.turns)
        print("REAL: transcript\n" + turns.map { "[\(AnnotationResult.clock($0.start))–\(AnnotationResult.clock($0.end))] \($0.text)" }.joined(separator: "\n"))
        XCTAssertTrue(MeetingTranscript.words(turns.map(\.text).joined(separator: " ")).contains("button"), "Whisper heard the narration")

        // Fake ink: a circle drawn and lifted just before the frame the pen asked for.
        let inkTime = (kept.first { $0.reason == .ink }?.time ?? kept.last!.time) - 0.2
        let circle = InkStroke(points: (0...24).map { step in
            let angle = Double(step) / 24 * 2 * .pi
            return InkPoint(x: 0.5 + 0.08 * cos(angle), y: 0.45 + 0.06 * sin(angle), t: inkTime - 0.5 + Double(step) / 48)
        })
        let duration = max(3.3, kept.last!.time + 0.5)
        let frames = AnnotateController.frames(kept: kept, strokes: [circle], turns: turns, duration: duration,
                                               color: AnnotateEnvironment.defaultInk, displayWidth: NSScreen.main?.frame.width ?? 1512)
        XCTAssertFalse(frames.isEmpty)
        XCTAssertTrue(frames.contains { $0.reason == .ink }, "the mark's frame was picked")
        let result = AnnotationResult(duration: duration, frames: frames, turns: turns,
                                      summary: AnnotationResult.plainSummary(turns, strokes: 1, frames: frames.count), summaryEngine: "words",
                                      appName: NSWorkspace.shared.frontmostApplication?.localizedName, displayName: nil, strokes: 1)
        let sheet = try XCTUnwrap(ContactSheet.render(result.frames))
        let png = try XCTUnwrap(InkCompositor.png(sheet))
        if let keep = ProcessInfo.processInfo.environment["SAYZEN_ANNOTATE_OUT"] {
            try FileManager.default.createDirectory(atPath: keep, withIntermediateDirectories: true)
            try png.write(to: URL(fileURLWithPath: keep).appendingPathComponent(real ? "contact-sheet-real.png" : "contact-sheet-injected.png"))
        }

        // What would be sent: printed, never started.
        let task = WebCoordinator.annotationTask(result, agent: "claude", project: nil)
        let images = task["_images"] as? [[String: Any]] ?? []
        print("REAL: would send to Claude Code: \(images.count) picture(s), \(images.reduce(0) { $0 + (($1["data"] as? Data)?.count ?? 0) } / 1024) KB, attach_image=\(task["attach_image"] ?? "nil")")
        print("REAL: brief\n\(task["task"] as? String ?? "")")
        print("REAL: clipboard text\n\(result.clipboardText)\nREAL: contact sheet \(sheet.width)×\(sheet.height), \(png.count / 1024) KB")
        XCTAssertLessThanOrEqual(images.count, AgentRuntime.maximumImages)
        XCTAssertTrue(images.allSatisfy { (($0["data"] as? Data)?.count ?? .max) <= 2_000_000 }, "every picture fits what an agent task takes")
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [MeetingSegment] = []
        func add(_ segment: MeetingSegment) { lock.lock(); stored.append(segment); lock.unlock() }
        var items: [MeetingSegment] { lock.lock(); defer { lock.unlock() }; return stored }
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
}
