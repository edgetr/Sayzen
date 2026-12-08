import AVFoundation
import CoreAudio
import CryptoKit
import Foundation
import XCTest
@testable import Sayzen

/// A microphone or tap that delivers what the test gives it.
final class FakeCaptureInput: CaptureInput, @unchecked Sendable {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private(set) var receive: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private(set) var stopped = false
    var samplesOnStart: [Float] = []
    func start(_ receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        self.receive = receive
        if !samplesOnStart.isEmpty { feed(samplesOnStart) }
    }
    func stop() { stopped = true }
    func feed(_ samples: [Float]) {
        for start in stride(from: 0, to: samples.count, by: 1_600) {
            let piece = Array(samples[start..<min(samples.count, start + 1_600)])
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(piece.count))!
            buffer.frameLength = AVAudioFrameCount(piece.count)
            piece.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: piece.count) }
            receive?(buffer)
        }
    }
}

enum Speech {
    /// A voice-like tone for `seconds`, then quiet for `pause`.
    static func burst(_ seconds: Double, pause: Double = 1.5, level: Float = 0.3) -> [Float] {
        let voiced = (0..<Int(seconds * 16_000)).map { level * sin(Float($0) * 2 * .pi * 220 / 16_000) }
        return voiced + [Float](repeating: 0, count: Int(pause * 16_000))
    }
}

@MainActor final class MeetingsTests: XCTestCase {
    // MARK: Detection

    private func resolver(apps: [pid_t: (String, String)] = [:], parents: [pid_t: pid_t] = [:], browsers: [String: String] = [:],
                          pages: [String: [BrowserPage]] = [:]) -> MeetingResolver {
        MeetingResolver(owningApp: { pid in
            var current = pid
            for _ in 0..<4 {
                if let app = apps[current] { return (app.0, app.1) }
                guard let parent = parents[current] else { return nil }
                current = parent
            }
            return nil
        }, browsers: { browsers }, pages: { pages[$0] ?? [] }, ownPID: 1)
    }

    func testAKnownAppCapturingTheMicrophoneIsACallAndItsHelpersCount() {
        XCTAssertEqual(MeetingCatalog.service(bundleID: "us.zoom.xos")?.id, "zoom")
        XCTAssertEqual(MeetingCatalog.service(bundleID: "us.zoom.CptHost")?.id, "zoom")
        XCTAssertEqual(MeetingCatalog.service(bundleID: "com.tinyspeck.slackmacgap.helper")?.id, "slack")
        XCTAssertEqual(MeetingCatalog.service(bundleID: "com.microsoft.teams2.modulehost")?.id, "teams")
        XCTAssertNil(MeetingCatalog.service(bundleID: "us.zoomer.app"), "a prefix must end at a dot")
        XCTAssertNil(MeetingCatalog.service(bundleID: "com.spotify.client"))

        let zoom = resolver(apps: [100: ("us.zoom.xos", "zoom.us")], parents: [101: 100])
        let sighting = zoom.sighting([AudioClient(pid: 101, bundleID: "", input: true), AudioClient(pid: 200, bundleID: "com.spotify.client", input: false)])
        XCTAssertEqual(sighting?.service, "zoom")
        XCTAssertEqual(sighting?.appName, "zoom.us")
        XCTAssertEqual(sighting?.pids, [101], "a helper is found through the app that started it")
        XCTAssertNil(zoom.sighting([AudioClient(pid: 100, bundleID: "us.zoom.xos", input: false)]), "playing sound isn't a call")
        XCTAssertNil(zoom.sighting([AudioClient(pid: 1, bundleID: "com.sayzen.mac", input: true)]), "Sayzen's own microphone isn't a call")
        // FaceTime's calls run in avconferenced, which no app started.
        XCTAssertEqual(resolver().sighting([AudioClient(pid: 300, bundleID: "com.apple.avconferenced", input: true)])?.serviceName, "FaceTime")
    }

    func testABrowserIsACallOnlyOnAMeetingSite() {
        let browsers = ["com.google.Chrome": "Google Chrome", "com.apple.Safari": "Safari"]
        let meet = BrowserPage(browser: "com.google.Chrome", browserName: "Google Chrome", url: URL(string: "https://meet.google.com/abc-defg-hij"), title: "Meet - abc-defg-hij")
        let news = BrowserPage(browser: "com.google.Chrome", browserName: "Google Chrome", url: URL(string: "https://news.example.com/"), title: "News")
        let chrome = AudioClient(pid: 500, bundleID: "com.google.Chrome.helper", input: true)
        XCTAssertEqual(resolver(browsers: browsers, pages: ["com.google.Chrome": [news, meet]]).sighting([chrome]).map { [$0.service, $0.appName] }, ["meet", "Google Chrome"])
        XCTAssertNil(resolver(browsers: browsers, pages: ["com.google.Chrome": [news]]).sighting([chrome]), "dictating on a website isn't a call")
        // Safari's pages make their sound in WebKit's shared process; a title is enough when no address is given.
        let safari = BrowserPage(browser: "com.apple.Safari", browserName: "Safari", url: nil, title: "Weekly sync | Microsoft Teams")
        let webkit = AudioClient(pid: 600, bundleID: "com.apple.WebKit.GPU", input: true)
        XCTAssertEqual(resolver(browsers: browsers, pages: ["com.apple.Safari": [safari]]).sighting([webkit])?.service, "teams")
        XCTAssertNil(MeetingCatalog.service(page: URL(string: "https://zoom.us/")!), "a service's home page isn't a call")
        XCTAssertEqual(MeetingCatalog.service(page: URL(string: "https://app.slack.com/huddle/T1/C2")!)?.id, "slack")
        XCTAssertNil(MeetingCatalog.service(page: URL(string: "https://app.slack.com/client/T1/C2")!), "Slack's messages aren't a huddle")
        XCTAssertEqual(MeetingCatalog.service(page: URL(string: "https://acme.webex.com/meet/ege")!)?.id, "webex")
    }

    /// Another call app opening the microphone during a call doesn't take over: the call under way stays the one
    /// sighted while it still captures, so its recording isn't ended.
    func testASecondCallAppDoesntEndTheCallUnderWay() {
        let both = resolver(apps: [100: ("us.zoom.xos", "zoom.us"), 200: ("com.microsoft.teams2", "Microsoft Teams")],
                            browsers: ["com.google.Chrome": "Google Chrome"])
        let teams = AudioClient(pid: 200, bundleID: "com.microsoft.teams2", input: true)
        let zoom = AudioClient(pid: 100, bundleID: "us.zoom.xos", input: true)
        let current = both.sighting([zoom])!
        XCTAssertEqual(both.sighting([teams, zoom])?.service, "teams", "with nothing under way the first one is taken")
        XCTAssertEqual(both.sighting([teams, zoom], current: current)?.service, "zoom")
        XCTAssertEqual(both.sighting([teams], current: current)?.service, "teams", "once the call's app stops, the other is seen")
        var detector = MeetingDetector(onset: 0, grace: 15)
        let start = Date()
        _ = detector.observe(current, at: start); _ = detector.observe(current, at: start)
        XCTAssertEqual(detector.current?.service, "zoom")
        XCTAssertNil(detector.observe(both.sighting([teams, zoom], current: detector.current), at: start.addingTimeInterval(20)))
        XCTAssertEqual(detector.current?.service, "zoom")

        // A site's call goes on while its browser still captures, even with a call app on the microphone too.
        let meet = BrowserPage(browser: "com.google.Chrome", browserName: "Google Chrome", url: URL(string: "https://meet.google.com/abc-defg-hij"), title: "Meet", isMain: true)
        let site = resolver(apps: [200: ("com.microsoft.teams2", "Microsoft Teams")], browsers: ["com.google.Chrome": "Google Chrome"], pages: ["com.google.Chrome": [meet]])
        let chrome = AudioClient(pid: 500, bundleID: "com.google.Chrome.helper", input: true)
        let call = site.sighting([chrome])!
        XCTAssertEqual(call.service, "meet")
        XCTAssertEqual(site.sighting([teams, chrome], current: call)?.service, "meet")
    }

    /// A browser's pages don't say which uses the microphone: a site's call is sure only on the main window's front
    /// page (or a browser's only page) with no other service's page open.
    func testASiteCallIsSureOnlyWhenTheMainWindowShowsIt() {
        let browsers = ["com.google.Chrome": "Google Chrome"]
        func page(_ url: String, main: Bool = false) -> BrowserPage {
            BrowserPage(browser: "com.google.Chrome", browserName: "Google Chrome", url: URL(string: url), title: "", isMain: main)
        }
        let chrome = AudioClient(pid: 500, bundleID: "com.google.Chrome.helper", input: true)
        func sighting(_ pages: [BrowserPage]) -> MeetingSighting? { resolver(browsers: browsers, pages: ["com.google.Chrome": pages]).sighting([chrome]) }
        let elsewhere = sighting([page("https://visit.example-health.com/room/42", main: true), page("https://teams.microsoft.com/v2/")])
        XCTAssertEqual(elsewhere?.service, "teams")
        XCTAssertEqual(elsewhere?.confident, false, "the call on screen is another site's")
        XCTAssertEqual(sighting([page("https://meet.google.com/abc-defg-hij", main: true), page("https://news.example.com/")])?.confident, true)
        let two = sighting([page("https://meet.google.com/abc-defg-hij", main: true), page("https://teams.microsoft.com/v2/")])
        XCTAssertEqual(two?.service, "meet", "the main window's call is the one")
        XCTAssertEqual(two?.confident, false, "another service's page is open too")
        XCTAssertEqual(sighting([page("https://meet.google.com/abc-defg-hij")])?.confident, true, "a browser's only page")
        XCTAssertEqual(sighting([page("https://meet.google.com/abc-defg-hij"), page("https://news.example.com/")])?.confident, false, "which window is main isn't known")
        XCTAssertNil(MeetingResolver.service(of: BrowserPage(browser: "com.google.Chrome", browserName: "Google Chrome", url: nil, title: "Google Meet - Wikipedia")),
                     "a title merely naming the service isn't its call")
    }

    /// "Hey Sayzen" isn't listened for during a call, recorded or not: the coordinator hears when one begins and ends,
    /// under Never too.
    func testACallIsKnownWhateverItsPolicySoTheWakeWordRests() {
        let store = NotesStore(file: nil, key: { _ in nil })
        var clock = Date(timeIntervalSince1970: 1_793_540_000), inCall = true, changes = 0
        let controller = controller(policy: .never, clients: { inCall ? [AudioClient(pid: 9, bundleID: "us.zoom.xos", input: true, object: 7)] : [] },
                                    microphone: FakeCaptureInput(), tap: FakeCaptureInput(), store: store, now: { clock })
        controller.onCallChanged = { changes += 1 }
        controller.tick(); clock += 5; controller.tick()
        XCTAssertTrue(controller.callInProgress)
        XCTAssertEqual(controller.phase, .idle, "Never records nothing")
        XCTAssertEqual(changes, 1)
        inCall = false; controller.tick(); clock += 20; controller.tick()
        XCTAssertFalse(controller.callInProgress)
        XCTAssertEqual(changes, 2)
    }

    func testAlwaysAsksAboutASiteCallItIsntSureOf() {
        let store = NotesStore(file: nil, key: { _ in nil })
        var clock = Date(timeIntervalSince1970: 1_793_540_000)
        let pages = [BrowserPage(browser: "com.google.Chrome", browserName: "Google Chrome", url: URL(string: "https://visit.example-health.com/room/42"), title: "Video visit", isMain: true),
                     BrowserPage(browser: "com.google.Chrome", browserName: "Google Chrome", url: URL(string: "https://teams.microsoft.com/v2/"), title: "Chat | Microsoft Teams")]
        let tap = FakeCaptureInput()
        let controller = controller(policy: .always, clients: { [AudioClient(pid: 500, bundleID: "com.google.Chrome.helper", input: true, object: 7)] },
                                    microphone: FakeCaptureInput(), tap: tap, store: store, now: { clock },
                                    resolver: { MeetingResolver(owningApp: { _ in nil }, browsers: { ["com.google.Chrome": "Google Chrome"] }, pages: { _ in pages }, ownPID: 1) })
        controller.tick(); clock += 5; controller.tick()
        XCTAssertEqual(controller.phase, .offer, "Always for Teams doesn't record a call Sayzen isn't sure is Teams")
        XCTAssertNil(tap.receive, "nothing is recorded before the person chooses")
    }

    func testACallBeginsAfterAMomentAndEndsAfterAGracePeriod() {
        let zoom = MeetingSighting(service: "zoom", serviceName: "Zoom", appBundleID: "us.zoom.xos", appName: "zoom.us", pids: [1], page: nil)
        var detector = MeetingDetector(onset: 4, grace: 15)
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertNil(detector.observe(zoom, at: start))
        XCTAssertNil(detector.observe(zoom, at: start + 3), "a moment's check of the microphone isn't a call")
        XCTAssertEqual(detector.observe(zoom, at: start + 6), .began(zoom))
        XCTAssertNil(detector.observe(zoom, at: start + 9))
        XCTAssertNil(detector.observe(nil, at: start + 12), "a reconnect isn't the end")
        XCTAssertNil(detector.observe(zoom, at: start + 20))
        XCTAssertNil(detector.observe(nil, at: start + 30))
        XCTAssertEqual(detector.observe(nil, at: start + 36), .ended(zoom))
        // A quick check that comes and goes never begins.
        XCTAssertNil(detector.observe(zoom, at: start + 40)); XCTAssertNil(detector.observe(nil, at: start + 42)); XCTAssertNil(detector.observe(zoom, at: start + 45))
    }

    // MARK: Transcript

    func testTurnsMergeInOrderAndTheMicrophonesEchoOfTheCallGoes() {
        let merged = MeetingTranscript.merge([
            MeetingTurn(speaker: "them", start: 0, end: 3, text: "Can everyone hear me?"),
            MeetingTurn(speaker: "you", start: 0.4, end: 3.1, text: "can everyone hear me"),   // the speakers, heard again
            MeetingTurn(speaker: "you", start: 4, end: 6, text: "Yes, loud and clear."),
            MeetingTurn(speaker: "you", start: 6.8, end: 8, text: "Let's start."),
            MeetingTurn(speaker: "them", start: 9, end: 10, text: "[BLANK_AUDIO]"),
            MeetingTurn(speaker: "them", start: 11, end: 13, text: "  First, the launch.  "),
        ])
        XCTAssertEqual(merged.map(\.speaker), ["them", "you", "them"])
        XCTAssertEqual(merged[1].text, "Yes, loud and clear. Let's start.", "a pause within one person's turn joins it")
        XCTAssertEqual(merged[1].end, 8)
        XCTAssertEqual(merged[2].text, "First, the launch.")
        XCTAssertEqual(MeetingTranscript.text(merged).components(separatedBy: "\n").first, "[0:00] Them: Can everyone hear me?")
        XCTAssertEqual(MeetingTranscript.clock(3_725), "1:02:05")
    }

    func testAReplyThatRepeatsTheCallsWordsIsNeverTakenForItsEcho() {
        // The reviewer's probe: a reply 0.2 s later that differs by "not".
        let negation = MeetingTranscript.merge([
            MeetingTurn(speaker: "them", start: 10, end: 12.5, text: "We should ship on Friday."),
            MeetingTurn(speaker: "you", start: 10.2, end: 12.8, text: "We should not ship on Friday."),
        ])
        XCTAssertEqual(negation.map(\.speaker), ["them", "you"], "a no makes it a reply")
        XCTAssertEqual(negation.last?.text, "We should not ship on Friday.")
        let number = MeetingTranscript.merge([
            MeetingTurn(speaker: "them", start: 0, end: 2, text: "The launch is on the fifth."),
            MeetingTurn(speaker: "you", start: 0.3, end: 2.2, text: "The launch is on the sixth."),
            MeetingTurn(speaker: "them", start: 5, end: 7, text: "We need 30 seats for the offsite."),
            MeetingTurn(speaker: "you", start: 5.1, end: 7.1, text: "We need 40 seats for the offsite."),
        ])
        XCTAssertEqual(number.filter { $0.speaker == "you" }.count, 2, "another number makes it a reply")
        // Said later, it is a reply, even word for word.
        XCTAssertEqual(MeetingTranscript.merge([MeetingTurn(speaker: "them", start: 0, end: 2, text: "Ship it on Friday"),
                                                MeetingTurn(speaker: "you", start: 2.5, end: 4, text: "Ship it on Friday")]).count, 2)
        // A short agreement is kept unless the sound shows it is the speakers.
        XCTAssertEqual(MeetingTranscript.merge([MeetingTurn(speaker: "them", start: 0, end: 1, text: "Okay."),
                                                MeetingTurn(speaker: "you", start: 0.1, end: 1, text: "Okay.")]).count, 2)
        // More words of the person's own than the call's: a reply that builds on it.
        XCTAssertFalse(MeetingTranscript.isEcho(MeetingTurn(speaker: "you", start: 0, end: 3, text: "can everyone hear me now, Selin?"),
                                                of: MeetingTurn(speaker: "them", start: 0, end: 3, text: "Can everyone hear me?")))
    }

    func testTheSoundTellsTheSpeakersHeardAgainFromTheSameWordsSaidAgain() {
        // The call: a voice whose loudness rises and falls. The echo: the same, quieter, 150 ms later, with room noise.
        var generator = SystemRandomNumberGenerator()
        func voice(_ seconds: Double, seed: Double) -> [Float] {
            (0..<Int(seconds * 16_000)).map { index in
                let t = Double(index) / 16_000
                let syllables = max(0, sin(2 * .pi * (3.1 + seed) * t + seed) * sin(2 * .pi * (0.7 + seed / 3) * t + 2 * seed))
                return Float(syllables * sin(2 * .pi * 180 * t))
            }
        }
        let call = voice(3, seed: 0.0)
        let echo = [Float](repeating: 0, count: 2_400) + call.dropLast(2_400).map { $0 * 0.25 + Float.random(in: -0.01...0.01, using: &generator) }
        let reply = voice(3, seed: 1.3)
        let them = MeetingEcho.envelope(call), heardAgain = MeetingEcho.envelope(echo), answered = MeetingEcho.envelope(reply)
        XCTAssertGreaterThan(MeetingEcho.correlation(heardAgain, at: 0.0, them, at: 0.0) ?? 0, 0.8)
        XCTAssertLessThan(MeetingEcho.correlation(answered, at: 0.0, them, at: 0.0) ?? 1, 0.6)
        let theirs = MeetingTurn(speaker: "them", start: 0, end: 3, text: "Can everyone hear me?")
        let mine = MeetingTurn(speaker: "you", start: 0.1, end: 3, text: "Can everyone hear me?")
        XCTAssertEqual(MeetingTranscript.merge([theirs, mine], envelopes: [them, heardAgain]).map(\.speaker), ["them"], "the speakers heard again go")
        XCTAssertEqual(MeetingTranscript.merge([theirs, mine], envelopes: [them, answered]).map(\.speaker), ["them", "you"],
                       "the same words in another voice stay")
        let okay = [MeetingTurn(speaker: "them", start: 0, end: 3, text: "Okay."), MeetingTurn(speaker: "you", start: 0.1, end: 3, text: "Okay.")]
        XCTAssertEqual(MeetingTranscript.merge(okay, envelopes: [them, heardAgain]).count, 1, "with the sound to show it, a short echo goes too")
    }

    func testPiecesAreCutBetweenTurnsAndALongTurnBetweenWords() {
        let turns = (0..<10).map { MeetingTurn(speaker: "you", start: Double($0 * 10), end: Double($0 * 10 + 5), text: String(repeating: "word ", count: 30).trimmingCharacters(in: .whitespaces)) }
        let pieces = MeetingTranscript.pieces(turns, limit: 400)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertTrue(pieces.allSatisfy { $0.count <= 400 })
        XCTAssertEqual(pieces.joined(separator: "\n").components(separatedBy: "word").count - 1, 300, "nothing is lost")
        let long = [MeetingTurn(speaker: "them", start: 0, end: 60, text: String(repeating: "monologue ", count: 200))]
        XCTAssertTrue(MeetingTranscript.pieces(long, limit: 300).allSatisfy { $0.count <= 300 })
    }

    func testSpeechIsCutAtPausesWithTimesFromTheMeetingsStart() async {
        let segments = Collector()
        let began = Date()
        let track = MeetingTrack(speaker: "them", began: began, keepsAudio: true) { segments.add($0) }
        track.append(samples: Speech.burst(2, pause: 1.5) + Speech.burst(1.5, pause: 0.2))
        let last = await track.finish()
        let cut = segments.items + (last.map { [$0] } ?? [])
        XCTAssertEqual(cut.count, 2)
        XCTAssertEqual(cut[0].speaker, "them")
        XCTAssertEqual(cut[0].start, 0, accuracy: 0.35)
        XCTAssertEqual(cut[1].start, 3.5, accuracy: 0.35)
        XCTAssertTrue(track.heardSound)
        XCTAssertEqual(track.written, Speech.burst(2, pause: 1.5).count + Speech.burst(1.5, pause: 0.2).count, "kept audio holds every sample")
        track.discardFile()
    }

    func testWordsSaidToSayzenDuringTheMeetingAreLeftOut() async {
        var heard: [Int] = []
        let transcriber = MeetingTranscriber(transcribe: { samples in heard.append(samples.count); return "piece \(samples.count)" }, busy: { false })
        transcriber.markOwnListening(true, at: 10)
        transcriber.markOwnListening(false, at: 14)
        transcriber.add(MeetingSegment(speaker: "you", samples: [Float](repeating: 0.1, count: 52_800), start: 10.2, end: 13.5))   // dictation
        transcriber.add(MeetingSegment(speaker: "them", samples: [0.1, 0.2], start: 10.5, end: 12))  // the call goes on
        transcriber.add(MeetingSegment(speaker: "you", samples: [Float](repeating: 0.1, count: 32_000), start: 15, end: 17))
        await transcriber.drain()
        XCTAssertEqual(transcriber.turns.map(\.speaker), ["them", "you"])
        XCTAssertEqual(heard, [2, 32_000])
    }

    func testDictationInsideALongPieceCutsOnlyItsOwnStretch() async {
        // 25 s of the person talking to the meeting, with 2 s of dictation to Sayzen in the middle (10–12 s in).
        let start = 100.0
        let samples = (0..<(25 * 16_000)).map { Float($0 % 16_000) / 16_000 }
        let segment = MeetingSegment(speaker: "you", samples: samples, start: start, end: start + 25)
        let pieces = MeetingTranscriber.mask(segment, [(start + 10)...(start + 12)], open: nil)
        XCTAssertEqual(pieces.count, 2, "what was said either side of the dictation is kept")
        XCTAssertEqual(pieces[0].start, start, accuracy: 0.001); XCTAssertEqual(pieces[0].end, start + 9.5, accuracy: 0.001)
        XCTAssertEqual(pieces[1].start, start + 12.3, accuracy: 0.001); XCTAssertEqual(pieces[1].end, start + 25, accuracy: 0.001)
        XCTAssertEqual(pieces[0].samples.count, Int(9.5 * 16_000))
        XCTAssertEqual(pieces[1].samples.count, Int(12.7 * 16_000))
        XCTAssertEqual(pieces[1].samples.first, samples[Int(12.3 * 16_000)], "each piece holds its own stretch of the audio")
        XCTAssertEqual(pieces.map(\.samples.count).reduce(0, +), samples.count - Int(2.8 * 16_000), "only the dictation (and a little either side) goes")
        // Listening still open at the end: everything from just before it goes.
        let open = MeetingTranscriber.mask(segment, [], open: start + 20)
        XCTAssertEqual(open.count, 1); XCTAssertEqual(open[0].end, start + 19.5, accuracy: 0.001)
        // A leftover too short to hold a word goes, and a piece with no listening in it is untouched.
        XCTAssertEqual(MeetingTranscriber.mask(segment, [(start + 0.2)...(start + 24.8)], open: nil).count, 0)
        XCTAssertEqual(MeetingTranscriber.mask(segment, [(start + 40)...(start + 42)], open: nil).first?.samples.count, samples.count)

        // Through the transcriber: both stretches are transcribed, with their own times.
        var heard: [Int] = []
        let transcriber = MeetingTranscriber(transcribe: { samples in heard.append(samples.count); return "said \(heard.count)" }, busy: { false })
        transcriber.markOwnListening(true, at: start + 10); transcriber.markOwnListening(false, at: start + 12)
        transcriber.add(segment)
        await transcriber.drain()
        XCTAssertEqual(heard, [Int(9.5 * 16_000), Int(12.7 * 16_000)])
        XCTAssertEqual(transcriber.turns.map(\.start), [start, start + 12.3])
    }

    func testAPieceThatFailsIsTriedAgainFromMemoryAndSilenceIsNotAFailure() async {
        var calls = 0
        let transcriber = MeetingTranscriber(transcribe: { samples in
            calls += 1
            if samples.count == 2 { return "" }                      // silence: no words, not a failure
            if samples.count == 3, calls < 4 { throw Refused() }   // fails once, then works when tried again
            if samples.count == 4 { throw Refused() }               // fails for good
            return "words"
        }, busy: { false })
        transcriber.add(MeetingSegment(speaker: "them", samples: [0.1, 0.1], start: 0, end: 1))
        transcriber.add(MeetingSegment(speaker: "them", samples: [0.1, 0.1, 0.1], start: 2, end: 3))
        transcriber.add(MeetingSegment(speaker: "them", samples: [0.1, 0.1, 0.1, 0.1], start: 4, end: 5))
        await transcriber.drain()
        XCTAssertEqual(transcriber.turns.map(\.start), [2], "the piece that failed once was transcribed when tried again")
        XCTAssertEqual(transcriber.failures, 1, "silence isn't a failure; the piece that failed twice is")
        XCTAssertEqual(transcriber.lastFailure, "the provider refused")
        XCTAssertEqual(transcriber.envelopes.count, transcriber.turns.count)
    }

    /// The speech model reloading under a piece (the person changed models) cancels its transcription without the
    /// transcriber being cancelled: the piece goes back in line instead of being dropped.
    func testAPieceCancelledByAModelReloadIsTranscribedAgain() async {
        var calls = 0
        let transcriber = MeetingTranscriber(transcribe: { samples in
            calls += 1
            if calls == 1 { throw CancellationError() }
            return "piece \(samples.count)"
        }, busy: { false })
        transcriber.add(MeetingSegment(speaker: "them", samples: [0.1, 0.1], start: 0, end: 1))
        transcriber.add(MeetingSegment(speaker: "them", samples: [0.1, 0.1, 0.1], start: 2, end: 3))
        await transcriber.drain()
        XCTAssertEqual(transcriber.turns.map(\.text), ["piece 2", "piece 3"], "the interrupted piece keeps its place")
        XCTAssertEqual(transcriber.failures, 0)

        // A model that is cancelled every time still ends: the piece counts as failed after a few tries.
        let stuck = MeetingTranscriber(transcribe: { _ in throw CancellationError() }, busy: { false })
        stuck.add(MeetingSegment(speaker: "them", samples: [0.1], start: 0, end: 1))
        await stuck.drain()
        XCTAssertEqual(stuck.failures, 1)
        XCTAssertTrue(stuck.turns.isEmpty)
    }

    /// A buffer that can't be copied mustn't keep its place in the track's queue: after enough of them the track
    /// would take nothing more.
    func testBuffersThatCantBeCopiedDontFillTheTracksQueue() async {
        let track = MeetingTrack(speaker: "them", began: Date(), keepsAudio: false) { _ in }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let empty = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16)!
        empty.frameLength = 0
        for _ in 0..<300 { track.append(empty) }
        let sound = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600)!
        sound.frameLength = 1_600
        for index in 0..<1_600 { sound.floatChannelData![0][index] = 0.3 * sin(Float(index) * 2 * .pi * 220 / 16_000) }
        track.append(sound)
        _ = await track.finish()
        XCTAssertTrue(track.heardSound, "the buffer after them was still taken")
    }

    func testTranscriptionWaitsWhileDictationUsesTheModel() async throws {
        var busy = true
        let transcriber = MeetingTranscriber(transcribe: { _ in "hello" }, busy: { busy })
        transcriber.add(MeetingSegment(speaker: "them", samples: [0.1], start: 0, end: 1))
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(transcriber.turns.isEmpty, "dictation goes first")
        busy = false
        await transcriber.drain()
        XCTAssertEqual(transcriber.turns.map(\.text), ["hello"])
    }

    // MARK: Summary

    private let context = MeetingContext(serviceName: "Zoom", started: Date(timeIntervalSince1970: 0), ended: Date(timeIntervalSince1970: 1_800), eventTitle: "Launch", attendees: ["Selin"])
    private let turns = [MeetingTurn(speaker: "them", start: 0, end: 4, text: "Ship on Friday?"), MeetingTurn(speaker: "you", start: 5, end: 8, text: "Yes, I'll tell Mert.")]
    struct Refused: LocalizedError { var errorDescription: String? { "the provider refused" } }

    private func model(available: Bool = true, context: Int = 4_096, reply: @escaping @Sendable (String, String) throws -> String) -> OnDeviceModel {
        OnDeviceModel(availability: { available ? .ready : .unavailable("not_enabled") }, contextSize: { context },
                      respond: { instructions, prompt, _ in try reply(instructions, prompt) })
    }

    func testTheProviderWritesTheNoteFromTheWholeTranscript() async {
        let prompts = Collector2()
        let result = await MeetingSummarizer().write(turns, context: context, engines: [
            .provider(name: "model", respond: { system, prompt in prompts.add(prompt); return "```markdown\n## Summary\nShipping Friday.\n```" }),
        ])
        XCTAssertEqual(result.engine, "provider")
        XCTAssertEqual(result.body, "## Summary\nShipping Friday.")
        XCTAssertTrue(prompts.items[0].contains("[0:05] You: Yes, I'll tell Mert."))
        XCTAssertTrue(prompts.items[0].contains("Meeting: Launch") && prompts.items[0].contains("Invited: Selin"))
    }

    func testSmallModelsListsAreTidied() {
        let written = "## Decisions\n- • Ship on Friday\n## Action items\n- • You: ask Codex (by Friday)\n• Selin: new marks\n- [ ] Mert: review\n## Open questions\n- Who owns docs?"
        XCTAssertEqual(MeetingSummarizer.tidy(written), "## Decisions\n- Ship on Friday\n## Action items\n- [ ] You: ask Codex (by Friday)\n- [ ] Selin: new marks\n- [ ] Mert: review\n## Open questions\n- Who owns docs?")
    }

    func testAFailingProviderFallsBackToTheOnDeviceModelAndThenToTheTranscript() async {
        let failing = MeetingSummarizer.Engine.provider(name: "model", respond: { _, _ in throw Refused() })
        let onDevice = await MeetingSummarizer().write(turns, context: context, engines: [failing, .onDevice(model { _, _ in "## Summary\nOn device." })])
        XCTAssertEqual(onDevice.engine, "on_device")
        XCTAssertEqual(onDevice.body, "## Summary\nOn device.")

        let both = await MeetingSummarizer().write(turns, context: context, engines: [failing, .onDevice(model { _, _ in throw Refused() })])
        XCTAssertEqual(both.engine, "none"); XCTAssertEqual(both.problem, "failed")
        XCTAssertTrue(both.body.contains("couldn't write this meeting's notes") && both.body.contains("transcript is below"))

        let none = await MeetingSummarizer().write(turns, context: context, engines: [.onDevice(model(available: false) { _, _ in "never" })])
        XCTAssertEqual(none.problem, "no_engine")
        XCTAssertTrue(none.body.contains("API key") && none.body.contains("Apple Intelligence"))

        var silent = context; silent.themSilent = true
        let unheard = await MeetingSummarizer().write(turns, context: silent, engines: [.onDevice(model { _, _ in "## Summary\nx" })])
        XCTAssertTrue(unheard.body.contains("System Audio Recording"))
        let empty = await MeetingSummarizer().write([], context: context, engines: [])
        XCTAssertEqual(empty.problem, "empty")
    }

    func testALongMeetingGoesInPiecesThatFitEachModel() async {
        var long: [MeetingTurn] = []
        for index in 0..<400 {
            let speaker = index % 2 == 0 ? "you" : "them"
            long.append(MeetingTurn(speaker: speaker, start: Double(index * 10), end: Double(index * 10 + 8), text: "We talked about item \(index) at some length today, with details."))
        }
        let requests = Collector2()
        let result = await MeetingSummarizer().write(long, context: context, engines: [.onDevice(model(context: 4_096) { instructions, prompt in
            requests.add(prompt)
            // The model's context: what it is given must fit.
            if OnDeviceCleanup.estimate(instructions) + OnDeviceCleanup.estimate(prompt) + 700 > 4_096 { throw Refused() }
            return instructions.hasPrefix("You are taking notes") ? "- point" : "## Summary\nAll of it."
        })])
        XCTAssertEqual(result.engine, "on_device")
        XCTAssertGreaterThan(requests.items.count, 3, "the transcript went in pieces, then their notes into the note")
        var summarizer = MeetingSummarizer(); summarizer.providerPiece = 5_000
        let provider = Collector2()
        _ = await summarizer.write(long, context: context, engines: [.provider(name: "m", respond: { system, prompt in provider.add(system); return "## Summary\nok" })])
        XCTAssertGreaterThan(provider.items.count, 2)
        XCTAssertEqual(provider.items.last, MeetingSummarizer.noteInstructions, "the last request writes the note from the pieces' notes")
    }

    // MARK: A whole meeting, with fakes

    private func controller(policy: MeetingPolicy, clients: @escaping () -> [AudioClient], microphone: FakeCaptureInput, tap: FakeCaptureInput,
                            store: NotesStore, now: @escaping () -> Date, summarize: @escaping ([MeetingTurn]) -> MeetingSummarizer.Result = { _ in .init(body: "## Summary\nDone.", engine: "provider") },
                            transcribe: @escaping MeetingTranscriber.Transcribe = { samples in (samples.map(abs).max() ?? 0) > 0.25 ? "We ship on Friday." : "I'll tell Mert." },
                            saving: (() throws -> Void)? = nil,
                            saveAudio: @escaping ([MeetingAudioTrack]) throws -> String = { _ in throw CancellationError() },
                            resolver: (() -> MeetingResolver)? = nil) -> MeetingController {
        let environment = MeetingEnvironment(
            clients: clients,
            resolver: resolver ?? { MeetingResolver(owningApp: { _ in ("us.zoom.xos", "zoom.us") }, browsers: { [:] }, pages: { _ in [] }, ownPID: 1) },
            now: now,
            openMicrophone: { microphone },
            openTap: { _, _ in tap },
            transcribe: transcribe,
            busy: { false },
            calendar: { _, _ in ("Launch review", ["Selin Kaya"]) },
            summarize: { turns, _ in (summarize(turns), "test-model") },
            createNote: { title, body, record in try saving?(); return try store.createMeeting(title: title, body: body, meeting: record.value).id },
            completeNote: { id, placeholder, body, record in try saving?(); try store.completeMeeting(id: id, placeholder: placeholder, body: body, meeting: record.value) },
            saveAudio: saveAudio)
        let controller = MeetingController(environment: environment)
        controller.policy = { _ in policy }
        return controller
    }

    func testAskOffersTheCallAndRecordingWritesAMeetingNote() async throws {
        let store = NotesStore(file: nil, key: { _ in nil })
        var clock = Date(timeIntervalSince1970: 1_793_540_000)
        var inCall = true
        let microphone = FakeCaptureInput(), tap = FakeCaptureInput()
        microphone.samplesOnStart = Speech.burst(1.2, pause: 1.2, level: 0.2)
        tap.samplesOnStart = Speech.burst(1.5, pause: 1.2, level: 0.3)
        let controller = controller(policy: .ask, clients: { inCall ? [AudioClient(pid: 9, bundleID: "us.zoom.xos", input: true, object: 7)] : [] },
                                    microphone: microphone, tap: tap, store: store, now: { clock })
        var policies: [(String, MeetingPolicy)] = []
        controller.setPolicy = { policies.append(($0, $1)) }
        controller.tick(); clock += 5; controller.tick()
        XCTAssertEqual(controller.phase, .offer)
        XCTAssertNil(tap.receive, "nothing is recorded before the person chooses")
        XCTAssertEqual(controller.snapshot?["state"] as? String, "offer")
        try controller.respond("always")
        XCTAssertEqual(policies.first?.0, "zoom"); XCTAssertEqual(policies.first?.1, .always)
        XCTAssertEqual(controller.phase, .recording)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(microphone.receive)
        XCTAssertEqual(controller.snapshot?["title"] as? String, "Launch review")
        // The call ends: after the grace period the recording stops on its own and the note is written.
        clock += 60; inCall = false
        controller.tick(); clock += 20; controller.tick()
        XCTAssertEqual(controller.phase, .writing)
        XCTAssertEqual(controller.endedBy, "call_ended")
        for _ in 0..<50 where controller.phase != .done { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(controller.phase, .done)
        XCTAssertTrue(microphone.stopped && tap.stopped)
        let note = try store.note(XCTUnwrap(controller.noteID))
        XCTAssertEqual(note.kind, "meeting")
        XCTAssertEqual(note.title, "Launch review")
        XCTAssertEqual(note.body, "## Summary\nDone.")
        let turns = MeetingNoteAccess.turns(note.meeting)
        XCTAssertEqual(turns.map(\.speaker).sorted(), ["them", "you"])
        XCTAssertEqual(turns.first { $0.speaker == "them" }?.text, "We ship on Friday.")
        let details = try XCTUnwrap(MeetingNoteAccess.details(note.meeting))
        XCTAssertEqual(details["service"] as? String, "zoom")
        XCTAssertEqual(details["ended_by"] as? String, "call_ended")
        XCTAssertEqual(details["attendees"] as? [String], ["Selin Kaya"])
        XCTAssertEqual((details["summary"] as? [String: Any])?["model"] as? String, "test-model")
        XCTAssertEqual((details["audio"] as? [String: Any])?["kept"] as? Bool, false)
        // The transcript can be searched and read.
        XCTAssertEqual(try store.search("friday").first?.note.id, note.id)
        let read = try JSONSerialization.jsonObject(with: Data(NotesTools.run(NotesTools.read, ["id": note.id], store: store).utf8)) as? [String: Any]
        XCTAssertTrue((read?["transcript"] as? String)?.contains("Them: We ship on Friday.") == true)
        controller.dismiss()
        XCTAssertNil(controller.snapshot)
    }

    func testNeverAndNotNowRecordNothingAndAStoppedRecordingFailingToSummariseKeepsItsTranscript() async throws {
        let store = NotesStore(file: nil, key: { _ in nil })
        var clock = Date(timeIntervalSince1970: 1_793_540_000)
        let clients = { [AudioClient(pid: 9, bundleID: "us.zoom.xos", input: true, object: 7)] }
        let never = controller(policy: .never, clients: clients, microphone: FakeCaptureInput(), tap: FakeCaptureInput(), store: store, now: { clock })
        never.tick(); clock += 5; never.tick()
        XCTAssertEqual(never.phase, .idle)

        let microphone = FakeCaptureInput(), tap = FakeCaptureInput()
        microphone.samplesOnStart = Speech.burst(1.2, pause: 0.1, level: 0.2)
        let asking = controller(policy: .ask, clients: clients, microphone: microphone, tap: tap, store: store, now: { clock },
                                summarize: { turns in MeetingSummarizer.Result(body: "_Sayzen couldn't write this meeting's notes (refused)._", engine: "none", problem: "failed", detail: "refused") })
        asking.tick(); clock += 5; asking.tick()
        try asking.respond("not_now")
        XCTAssertEqual(asking.phase, .idle)
        XCTAssertNil(microphone.receive)
        clock += 5; asking.tick()
        XCTAssertEqual(asking.phase, .idle, "the same call isn't offered again")
        XCTAssertThrowsError(try asking.respond("record"))

        // Turned off mid-way, nothing is offered.
        let off = controller(policy: .always, clients: clients, microphone: FakeCaptureInput(), tap: FakeCaptureInput(), store: store, now: { clock })
        off.enabled = { false }
        off.tick(); clock += 5; off.tick()
        XCTAssertEqual(off.phase, .idle)

        let always = controller(policy: .always, clients: clients, microphone: microphone, tap: tap, store: store, now: { clock },
                                summarize: { _ in MeetingSummarizer.Result(body: "_Sayzen couldn't write this meeting's notes (refused)._", engine: "none", problem: "failed", detail: "refused") })
        always.tick(); clock += 5; always.tick()
        XCTAssertEqual(always.phase, .recording)
        try await Task.sleep(for: .milliseconds(300))
        clock += 30
        always.stop(endedBy: "stopped")
        for _ in 0..<50 where always.phase != .done { try await Task.sleep(for: .milliseconds(100)) }
        let note = try store.note(XCTUnwrap(always.noteID))
        XCTAssertEqual(MeetingNoteAccess.turns(note.meeting).map(\.text), ["I'll tell Mert."], "the transcript is kept when the summary fails")
        XCTAssertEqual((MeetingNoteAccess.details(note.meeting)?["summary"] as? [String: Any])?["problem"] as? String, "failed")
        XCTAssertEqual(MeetingNoteAccess.details(note.meeting)?["them_heard"] as? Bool, false)
        XCTAssertTrue(note.title.hasPrefix("Launch review"))
    }

    func testACallWithNothingSaidMakesNoNote() async throws {
        let store = NotesStore(file: nil, key: { _ in nil })
        var clock = Date(timeIntervalSince1970: 1_793_540_000)
        let controller = controller(policy: .always, clients: { [AudioClient(pid: 9, bundleID: "us.zoom.xos", input: true, object: 7)] },
                                    microphone: FakeCaptureInput(), tap: FakeCaptureInput(), store: store, now: { clock })
        controller.tick(); clock += 5; controller.tick()
        controller.stop(endedBy: "stopped")
        for _ in 0..<50 where controller.phase != .done { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNil(controller.noteID)
        XCTAssertEqual(controller.snapshot?["message"] as? String, "nothing_heard")
        XCTAssertTrue(try store.all().isEmpty)
    }

    private let zoomClients = { [AudioClient(pid: 9, bundleID: "us.zoom.xos", input: true, object: 7)] }

    final class Clock { var now: Date; init(_ seconds: Double) { now = Date(timeIntervalSince1970: seconds) } }

    private func record(_ controller: MeetingController, clock: Clock) async throws {
        controller.tick(); clock.now += 5; controller.tick()
        XCTAssertEqual(controller.phase, .recording)
        try await Task.sleep(for: .milliseconds(300))
        clock.now += 30
        controller.stop(endedBy: "stopped")
        for _ in 0..<80 where controller.phase != .done { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(controller.phase, .done)
    }

    func testAModelThatFailsEveryPieceMakesANoteThatSaysSoAndKeepsTheRequestedAudio() async throws {
        let store = NotesStore(file: nil, key: { _ in nil })
        let clock = Clock(1_793_540_000)
        let microphone = FakeCaptureInput(), tap = FakeCaptureInput()
        microphone.samplesOnStart = Speech.burst(1.2, pause: 1.2, level: 0.2)
        tap.samplesOnStart = Speech.burst(1.5, pause: 1.2, level: 0.3)
        var kept: [Int] = []
        let controller = controller(policy: .always, clients: zoomClients, microphone: microphone, tap: tap, store: store, now: { clock.now },
                                    summarize: { _ in XCTFail("nothing to summarise"); return .init(body: "", engine: "none") },
                                    transcribe: { _ in throw Refused() },
                                    saveAudio: { tracks in kept = tracks.map(\.samples); return UUID().uuidString + ".enc" })
        controller.keepsAudio = { true }
        try await record(controller, clock: clock)
        XCTAssertEqual(controller.snapshot?["message"] as? String, "transcription_failed", "a failure isn't \"nothing heard\"")
        let note = try store.note(XCTUnwrap(controller.noteID))
        XCTAssertTrue(note.body.contains("couldn't transcribe this call (the provider refused)"))
        XCTAssertTrue(note.body.contains("recording is kept"))
        let details = try XCTUnwrap(MeetingNoteAccess.details(note.meeting))
        XCTAssertEqual((details["summary"] as? [String: Any])?["problem"] as? String, "transcription_failed")
        XCTAssertEqual((details["failed_pieces"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((details["audio"] as? [String: Any])?["kept"] as? Bool, true, "the audio the person asked to keep is kept")
        XCTAssertEqual(kept.count, 2); XCTAssertTrue(kept.allSatisfy { $0 > 0 })

        // Keep the audio off: still a note that says transcription failed; nothing is kept for later.
        let clock2 = Clock(1_793_550_000)
        let microphone2 = FakeCaptureInput(), tap2 = FakeCaptureInput()
        microphone2.samplesOnStart = Speech.burst(1.2, pause: 1.2, level: 0.2)
        var savedAudio = false
        let unkept = self.controller(policy: .always, clients: zoomClients, microphone: microphone2, tap: tap2, store: store, now: { clock2.now },
                                     transcribe: { _ in throw Refused() }, saveAudio: { _ in savedAudio = true; return "x" })
        try await record(unkept, clock: clock2)
        let second = try store.note(XCTUnwrap(unkept.noteID))
        XCTAssertTrue(second.body.contains("couldn't transcribe") && second.body.contains("audio wasn't kept"))
        XCTAssertFalse(savedAudio)
    }

    func testKeptAudioIsNeverDeletedBecauseNoWordsWereHeard() async throws {
        let store = NotesStore(file: nil, key: { _ in nil })
        let clock = Clock(1_793_540_000)
        let microphone = FakeCaptureInput(), tap = FakeCaptureInput()
        tap.samplesOnStart = Speech.burst(1.5, pause: 1.2, level: 0.3)
        var saved = false
        let controller = controller(policy: .always, clients: zoomClients, microphone: microphone, tap: tap, store: store, now: { clock.now },
                                    transcribe: { _ in "" }, saveAudio: { _ in saved = true; return UUID().uuidString + ".enc" })
        controller.keepsAudio = { true }
        try await record(controller, clock: clock)
        XCTAssertTrue(saved)
        let note = try store.note(XCTUnwrap(controller.noteID, "the kept recording gets a note, so deleting the note deletes it"))
        XCTAssertTrue(note.body.contains("heard no words") && note.body.contains("recording is kept"))
        XCTAssertNotNil(MeetingNoteAccess.audioFile(note.meeting))
    }

    /// The note is deleted while its summary is being written: it stays deleted, and nothing waits to be tried again.
    func testANoteDeletedWhileItsSummaryIsWrittenIsNotKeptToTryAgain() async throws {
        let store = NotesStore(file: nil, key: { _ in nil })
        let clock = Clock(1_793_540_000)
        let microphone = FakeCaptureInput(), tap = FakeCaptureInput()
        tap.samplesOnStart = Speech.burst(1.5, pause: 1.2, level: 0.3)
        let meetings = controller(policy: .always, clients: zoomClients, microphone: microphone, tap: tap, store: store, now: { clock.now },
                                  summarize: { _ in
                                      for note in (try? store.all()) ?? [] { _ = try? store.delete(id: note.id) }
                                      return .init(body: "## Summary\nDone.", engine: "provider")
                                  })
        try await record(meetings, clock: clock)
        XCTAssertTrue(meetings.unsaved.isEmpty)
        XCTAssertNil(meetings.noteID)
        XCTAssertNil(meetings.snapshot?["message"])
        XCTAssertEqual(try store.all().count, 0, "the person's delete stands")
    }

    func testTheTranscriptIsSavedBeforeTheSummaryAndANoteThatFailsToSaveCanBeSavedAgain() async throws {
        let store = NotesStore(file: nil, key: { _ in nil })
        let clock = Clock(1_793_540_000)
        let microphone = FakeCaptureInput(), tap = FakeCaptureInput()
        tap.samplesOnStart = Speech.burst(1.5, pause: 1.2, level: 0.3)
        // The transcript is in Notes while the summary is written.
        var seenWhileSummarising: [String] = []
        let first = controller(policy: .always, clients: zoomClients, microphone: microphone, tap: tap, store: store, now: { clock.now },
                               summarize: { _ in
                                   seenWhileSummarising = ((try? store.all()) ?? []).flatMap { MeetingNoteAccess.turns($0.meeting).map(\.text) }
                                   return .init(body: "## Summary\nDone.", engine: "provider")
                               })
        try await record(first, clock: clock)
        XCTAssertEqual(seenWhileSummarising, ["We ship on Friday."])
        let note = try store.note(XCTUnwrap(first.noteID))
        XCTAssertEqual(note.body, "## Summary\nDone.", "then the summary takes the placeholder's place")
        XCTAssertEqual((MeetingNoteAccess.details(note.meeting)?["summary"] as? [String: Any])?["engine"] as? String, "provider")
        XCTAssertEqual(try store.all().count, 1)

        // Notes can't be saved at all (the Keychain): the meeting waits in memory with its transcript, and the card stays.
        var broken = true
        let microphone2 = FakeCaptureInput(), tap2 = FakeCaptureInput()
        tap2.samplesOnStart = Speech.burst(1.5, pause: 1.2, level: 0.3)
        let clock2 = Clock(1_793_550_000)
        let failing = controller(policy: .always, clients: zoomClients, microphone: microphone2, tap: tap2, store: store, now: { clock2.now },
                                 saving: { if broken { throw NotesError.unavailable } })
        try await record(failing, clock: clock2)
        XCTAssertNil(failing.noteID)
        XCTAssertEqual(failing.snapshot?["message"] as? String, "note_failed")
        XCTAssertEqual(failing.snapshot?["unsaved"] as? Int, 1)
        XCTAssertEqual(failing.unsaved.first?.record.transcript.map(\.text), ["We ship on Friday."], "the transcript isn't lost")
        clock2.now += 60; failing.tick()
        XCTAssertEqual(failing.phase, .done, "the card with Try again stays until it is answered")
        failing.retrySaving()
        XCTAssertEqual(failing.unsaved.count, 1, "still failing: still kept")
        broken = false
        failing.retrySaving()
        XCTAssertTrue(failing.unsaved.isEmpty)
        XCTAssertNil(failing.snapshot?["message"])
        let saved = try store.note(XCTUnwrap(failing.noteID))
        XCTAssertEqual(saved.body, "## Summary\nDone.")
        XCTAssertEqual(MeetingNoteAccess.turns(saved.meeting).map(\.text), ["We ship on Friday."])

        // Saved with its transcript, then the summary fails to save: Try again gives that same note its summary.
        broken = false
        let clock3 = Clock(1_793_560_000)
        var saves = 0
        let microphone3 = FakeCaptureInput(), tap3 = FakeCaptureInput()
        tap3.samplesOnStart = Speech.burst(1.5, pause: 1.2, level: 0.3)
        let halfway = controller(policy: .always, clients: zoomClients, microphone: microphone3, tap: tap3, store: store, now: { clock3.now },
                                 saving: { saves += 1; if saves == 2 { throw NotesError.unavailable } })
        try await record(halfway, clock: clock3)
        let id = try XCTUnwrap(halfway.noteID, "the transcript's note exists and can be opened")
        XCTAssertTrue(try store.note(id).body.contains("writing this meeting's notes"))
        XCTAssertEqual(halfway.snapshot?["message"] as? String, "note_failed")
        halfway.retrySaving()
        XCTAssertEqual(try store.note(id).body, "## Summary\nDone.")
        XCTAssertEqual(try store.all().count, 3, "no second note")
    }

    // MARK: Stored pieces

    func testTitlesAndTheStoredRecord() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(MeetingRecord.title(eventTitle: nil, serviceName: "Zoom", started: Date(timeIntervalSince1970: 14 * 3600 + 5 * 60), calendar: calendar), "Zoom call, 14:05")
        XCTAssertEqual(MeetingRecord.title(eventTitle: "  Standup ", serviceName: "Zoom", started: Date(), calendar: calendar), "Standup")
    }

    func testKeptAudioIsSealedOnDiskThenMixedAndEncodedInMemory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-meeting-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func track(_ value: Float, count: Int, offset: Double) throws -> MeetingAudioTrack {
            let file = try XCTUnwrap(SealedPCMFile(name: "sayzen-meeting-test"))
            for start in stride(from: 0, to: count, by: 3_000) { file.append([Float](repeating: value, count: min(3_000, count - start))) }
            file.close()
            return MeetingAudioTrack(file: file, offset: offset)
        }
        let loud = try track(0.5, count: 32_000, offset: 0), quiet = try track(0.25, count: 16_000, offset: 1.5)
        defer { loud.file.discard(); quiet.file.discard() }
        // On disk the track is ciphertext: not one run of the 16-bit sample it holds.
        let disk = try Data(contentsOf: loud.file.url)
        let raw = withUnsafeBytes(of: Int16(0.5 * Float(Int16.max)).littleEndian) { Data($0) }
        XCTAssertNil(disk.range(of: raw + raw + raw + raw), "the kept audio is never plaintext on disk")
        XCTAssertGreaterThan(disk.count, 64_000)
        var mixed: [Int16] = []
        try MeetingAudioStore.mix([loud, quiet]) { mixed += $0 }
        XCTAssertEqual(mixed.count, 40_000, "as long as the later track's end")
        XCTAssertEqual(mixed[1_000], 16_383); XCTAssertEqual(mixed[30_000], 16_383 + 8_191); XCTAssertEqual(mixed[39_000], 8_191)
        // AAC in an ADTS stream, made in memory: it plays as a file of its own.
        let encoded = try MeetingAudioStore.encoded([loud, quiet])
        XCTAssertEqual(Array(encoded.prefix(2)), [0xFF, 0xF1])
        let aac = folder.appendingPathComponent("check.aac")
        try encoded.write(to: aac)
        let decoded = try AVAudioFile(forReading: aac)
        XCTAssertEqual(decoded.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(Double(decoded.length), 40_000, accuracy: 4_096)
        XCTAssertLessThan(encoded.count, 40_000, "compressed")

        let key = SymmetricKey(size: .bits256)
        let store = MeetingAudioStore(directory: folder, key: { key })
        let before = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        let name = try store.save(tracks: [loud])
        let after = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        XCTAssertTrue(after.subtracting(before).filter { $0.hasPrefix("sayzen-") }.isEmpty, "saving writes nothing but the sealed file")
        XCTAssertTrue(MeetingAudioStore.valid(name))
        let sealed = try Data(contentsOf: store.folder.appendingPathComponent(name))
        let opened = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key)
        XCTAssertEqual(Array(opened.prefix(2)), [0xFF, 0xF1])
        store.remove(name)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder.appendingPathComponent(name).path))
        XCTAssertFalse(MeetingAudioStore.valid("../notes.sealed"))
        XCTAssertEqual(MeetingNoteAccess.audioFile(.object(["audio": .object(["kept": .bool(true), "file": .string(name)])])), name)
        XCTAssertNil(MeetingNoteAccess.audioFile(.object(["audio": .object(["file": .string("../x.enc")])])))
    }

    func testAMeetingsPiecesAreTranscribedFromMemory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-meeting-transcribe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var fromMemory: [Int] = [], fromFiles = 0
        var services = VoicePipelineServices(start: { _ in throw CancellationError() }, stop: { throw CancellationError() }, cleanup: {},
                                             transcribe: { _, _, _ in fromFiles += 1; return "from a file" }, prepare: { _ in })
        services.transcribeSamples = { samples, _, _ in
            fromMemory.append(samples.count)
            if samples.count == 1 { throw ProviderError.emptyTranscription }
            return "hello there"
        }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false, voicePipeline: services)
        let words = try await model.meetingTranscript(samples: [Float](repeating: 0.1, count: 16_000))
        XCTAssertEqual(words, "hello there")
        let silence = try await model.meetingTranscript(samples: [0])
        XCTAssertEqual(silence, "", "no words is silence, not a failure")
        XCTAssertEqual(fromMemory, [16_000, 1]); XCTAssertEqual(fromFiles, 0)
    }

    func testTheTapTargetsTheCallsProcessesOnly() {
        let zoom = MeetingSighting(service: "zoom", serviceName: "Zoom", appBundleID: "us.zoom.xos", appName: "zoom.us", pids: [9], page: nil)
        let clients = [AudioClient(pid: 9, bundleID: "us.zoom.xos", input: true, object: 1),
                       AudioClient(pid: 10, bundleID: "us.zoom.CptHost", input: false, object: 2),
                       AudioClient(pid: 11, bundleID: "com.spotify.client", input: false, object: 3),
                       AudioClient(pid: ProcessInfo.processInfo.processIdentifier, bundleID: "com.sayzen.mac", input: true, object: 4)]
        XCTAssertEqual(MeetingTapTargets.objects(for: zoom, clients: clients, owner: { _ in nil }), [1, 2])
        let meet = MeetingSighting(service: "meet", serviceName: "Google Meet", appBundleID: "com.apple.Safari", appName: "Safari", pids: [20], page: URL(string: "https://meet.google.com/x-y-z"))
        let safari = [AudioClient(pid: 20, bundleID: "com.apple.WebKit.GPU", input: true, object: 5), AudioClient(pid: 11, bundleID: "com.spotify.client", input: false, object: 3)]
        XCTAssertEqual(MeetingTapTargets.objects(for: meet, clients: safari, owner: { _ in nil }), [5])
    }

    func testMeetingSettingsAreValidated() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-meeting-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        let backend = AppBackend(model: model, migration: LocalMigration(databaseURL: directory.appendingPathComponent("absent.sqlite")))
        XCTAssertEqual(backend.settings["meetings_enabled"] as? Bool, true, "recognition is on by default")
        XCTAssertEqual(backend.settings["meetings_keep_audio"] as? Bool, false, "audio isn't kept by default")
        _ = try await backend.invoke("update_settings_intent", ["intent": ["type": "set_meeting_policy", "service": "zoom", "policy": "always"]])
        XCTAssertEqual((backend.settings["meeting_apps"] as? [String: String])?["zoom"], "always")
        _ = try await backend.invoke("update_settings_intent", ["intent": ["type": "set_meeting_policy", "service": "zoom", "policy": "ask"]])
        XCTAssertNil((backend.settings["meeting_apps"] as? [String: String])?["zoom"])
        do { _ = try await backend.invoke("update_settings_intent", ["intent": ["type": "set_meeting_policy", "service": "skype", "policy": "always"]]); XCTFail() } catch {}
        _ = try await backend.invoke("update_settings_intent", ["intent": ["type": "set_boolean_preference", "key": "meetings_keep_audio", "enabled": true]])
        XCTAssertEqual(backend.settings["meetings_keep_audio"] as? Bool, true)
    }
}

final class Collector: @unchecked Sendable {
    private let lock = NSLock(); private var values: [MeetingSegment] = []
    func add(_ value: MeetingSegment) { lock.lock(); values.append(value); lock.unlock() }
    var items: [MeetingSegment] { lock.lock(); defer { lock.unlock() }; return values }
}
final class Collector2: @unchecked Sendable {
    private let lock = NSLock(); private var values: [String] = []
    func add(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
    var items: [String] { lock.lock(); defer { lock.unlock() }; return values }
}
