import AVFoundation
import ApplicationServices
import CryptoKit
import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import Sayzen

/// Values counted from any thread.
final class Tally<Value>: @unchecked Sendable {
    private let lock = NSLock(); private var values: [Value] = []
    func add(_ value: Value) { lock.lock(); values.append(value); lock.unlock() }
    var items: [Value] { lock.lock(); defer { lock.unlock() }; return values }
    var count: Int { items.count }
}

/// An input whose stop takes a while, and says when it began and ended.
final class SlowStopInput: CaptureInput, @unchecked Sendable {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let lock = NSLock()
    private var span: (began: Date, ended: Date)?
    func start(_ receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {}
    func stop() {
        let began = Date()
        Thread.sleep(forTimeInterval: 0.2)
        lock.lock(); span = (began, Date()); lock.unlock()
    }
    var stopped: (began: Date, ended: Date)? { lock.lock(); defer { lock.unlock() }; return span }
}

/// Meetings' changes of 2026-11-10: quitting keeps the meeting, a call that begins while a note is written, WhatsApp
/// Web, what a look costs, crash leftovers, Save audio…, and the way from Stop to the note.
@MainActor final class MeetingImprovementsTests: XCTestCase {
    final class Clock { var now: Date; init(_ seconds: Double = 1_793_540_000) { now = Date(timeIntervalSince1970: seconds) } }
    /// Held shut until the test opens it.
    final class Gate {
        var open = false
        /// Returns once the test opens it, giving way meanwhile even inside a cancelled task.
        func passed() async { while !open { await Task.yield(); try? await Task.sleep(for: .milliseconds(10)) } }
    }
    struct Refused: LocalizedError { var errorDescription: String? { "refused" } }

    private let zoom = AudioClient(pid: 9, bundleID: "us.zoom.xos", input: true, object: 7)
    private let teams = AudioClient(pid: 12, bundleID: "com.microsoft.teams2", input: true, object: 8)
    private let words: MeetingTranscriber.Transcribe = { samples in (samples.map(abs).max() ?? 0) > 0.25 ? "We ship on Friday." : "I'll tell Mert." }

    private func environment(clients: @escaping @MainActor () -> [AudioClient], microphone: CaptureInput, tap: CaptureInput?, store: NotesStore, clock: Clock,
                             transcribe: MeetingTranscriber.Transcribe? = nil, summarize: (@MainActor () async -> MeetingSummarizer.Result)? = nil) -> MeetingEnvironment {
        MeetingEnvironment(
            clients: clients,
            resolver: { MeetingResolver(owningApp: { _ in nil }, browsers: { [:] }, pages: { _ in [] }, ownPID: 1) },
            now: { clock.now },
            openMicrophone: { microphone },
            openTap: { _, _ in tap },
            transcribe: transcribe ?? words,
            busy: { false },
            summarize: { _, _ in
                if let summarize { return (await summarize(), "test-model") }
                return (.init(body: "## Summary\nDone.", engine: "provider"), "test-model")
            },
            createNote: { title, body, record in try store.createMeeting(title: title, body: body, meeting: record.value).id },
            completeNote: { id, placeholder, body, record in try store.completeMeeting(id: id, placeholder: placeholder, body: body, meeting: record.value) })
    }

    private func speaking() -> (microphone: FakeCaptureInput, tap: FakeCaptureInput) {
        let microphone = FakeCaptureInput(), tap = FakeCaptureInput()
        microphone.samplesOnStart = Speech.burst(1.2, pause: 1.2, level: 0.2)
        tap.samplesOnStart = Speech.burst(1.5, pause: 1.2, level: 0.3)
        return (microphone, tap)
    }

    private func wait(_ seconds: Double = 8, until done: () -> Bool) async {
        for _ in 0..<Int(seconds * 50) where !done() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func trackFiles() -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []).filter(MeetingTrackFiles.isOne))
    }

    // MARK: Quitting

    func testQuittingDuringARecordingSavesWhatWasTranscribedAndLeavesNoTrackFiles() async throws {
        let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock()
        let (microphone, tap) = speaking()
        let before = trackFiles()
        var summarised = false, keptAudio = false
        var environment = environment(clients: { [self.zoom] }, microphone: microphone, tap: tap, store: store, clock: clock,
                                      summarize: { summarised = true; return .init(body: "never", engine: "provider") })
        environment.saveAudio = { _ in keptAudio = true; return UUID().uuidString + ".enc" }
        let meetings = MeetingController(environment: environment)
        meetings.policy = { _ in .always }
        meetings.keepsAudio = { true }
        meetings.tick(); clock.now += 5; meetings.tick()
        XCTAssertEqual(meetings.phase, .recording)
        await wait { meetings.transcriber?.turns.count == 2 }
        XCTAssertEqual(trackFiles().subtracting(before).count, 2, "each track waits in a temporary file while audio is kept")
        clock.now += 600

        meetings.shutdown()

        let note = try store.note(XCTUnwrap(meetings.noteID, "quitting makes the note"))
        XCTAssertEqual(MeetingNoteAccess.turns(note.meeting).map(\.text).sorted(), ["I'll tell Mert.", "We ship on Friday."], "every turn transcribed by then is kept")
        XCTAssertTrue(note.body.contains("Sayzen was closed before this call was fully transcribed"))
        XCTAssertTrue(note.body.contains("The recording wasn't kept"), "the note says what the quit cost")
        let details = try XCTUnwrap(MeetingNoteAccess.details(note.meeting))
        XCTAssertEqual(details["ended_by"] as? String, "quit")
        XCTAssertEqual((details["duration_ms"] as? NSNumber)?.intValue, 600_000)
        XCTAssertEqual((details["summary"] as? [String: Any])?["problem"] as? String, "failed")
        XCTAssertEqual((details["summary"] as? [String: Any])?["detail"] as? String, "Sayzen was closed.")
        XCTAssertEqual((details["audio"] as? [String: Any])?["kept"] as? Bool, false)
        XCTAssertEqual(trackFiles().subtracting(before), [], "the tracks' temporary files go at once")
        XCTAssertNil(meetings.snapshot)
        await wait(1) { microphone.stopped && tap.stopped }
        XCTAssertTrue(microphone.stopped && tap.stopped)
        // Nothing goes on after the quit: no model is asked, nothing more is recorded or saved.
        microphone.feed(Speech.burst(1.5, pause: 1.2, level: 0.3))
        meetings.tick()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(summarised); XCTAssertFalse(keptAudio)
        XCTAssertEqual(try store.all().count, 1)
        XCTAssertEqual(MeetingNoteAccess.turns(try store.note(note.id).meeting).count, 2)
    }

    func testQuittingBeforeAnythingWasTranscribedMakesNoNote() async throws {
        let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock()
        let meetings = MeetingController(environment: environment(clients: { [self.zoom] }, microphone: FakeCaptureInput(), tap: FakeCaptureInput(), store: store, clock: clock))
        meetings.policy = { _ in .always }
        meetings.tick(); clock.now += 5; meetings.tick()
        XCTAssertEqual(meetings.phase, .recording)
        meetings.shutdown()
        XCTAssertTrue(try store.all().isEmpty)
        XCTAssertNil(meetings.noteID)
    }

    func testQuittingWhileTheLastPiecesAreTranscribedSavesTheRest() async throws {
        let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock()
        let (microphone, tap) = speaking()
        var calls = 0
        let meetings = MeetingController(environment: environment(clients: { [self.zoom] }, microphone: microphone, tap: tap, store: store, clock: clock,
                                                                  transcribe: { _ in
                                                                      calls += 1
                                                                      if calls > 1 { try await Task.sleep(for: .seconds(30)) }   // the second piece never finishes in time
                                                                      return "We ship on Friday."
                                                                  }))
        meetings.policy = { _ in .always }
        meetings.tick(); clock.now += 5; meetings.tick()
        await wait { meetings.transcriber?.turns.count == 1 && calls == 2 }
        clock.now += 60
        meetings.stop(endedBy: "stopped")
        XCTAssertEqual(meetings.phase, .writing)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(try store.all().isEmpty, "the note waits for the transcription")

        meetings.shutdown()

        let note = try store.note(XCTUnwrap(meetings.noteID))
        XCTAssertEqual(MeetingNoteAccess.turns(note.meeting).map(\.text), ["We ship on Friday."])
        XCTAssertTrue(note.body.contains("may stop early"))
        XCTAssertEqual(MeetingNoteAccess.details(note.meeting)?["ended_by"] as? String, "stopped", "how the recording ended stays as it was")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(try store.all().count, 1, "the interrupted writing makes no second note")
    }

    func testQuittingWhileTheSummaryIsWrittenFinishesTheNoteThatIsThere() async throws {
        let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock()
        let (microphone, tap) = speaking()
        let gate = Gate()
        let meetings = MeetingController(environment: environment(clients: { [self.zoom] }, microphone: microphone, tap: tap, store: store, clock: clock,
                                                                  summarize: {
                                                                      await gate.passed()
                                                                      return .init(body: "## Summary\nToo late.", engine: "provider")
                                                                  }))
        meetings.policy = { _ in .always }
        meetings.tick(); clock.now += 5; meetings.tick()
        await wait { meetings.transcriber?.turns.count == 2 }
        meetings.stop(endedBy: "call_ended")
        await wait { meetings.noteID != nil }
        let id = try XCTUnwrap(meetings.noteID)
        XCTAssertTrue(try store.note(id).body.contains("writing this meeting's notes"))

        meetings.shutdown()

        var note = try store.note(id)
        XCTAssertTrue(note.body.hasPrefix("_Sayzen was closed before it wrote this meeting's notes."), "the placeholder never stays: nothing is writing them any more")
        XCTAssertFalse(note.body.contains("writing this meeting's notes"))
        XCTAssertEqual(MeetingNoteAccess.turns(note.meeting).count, 2)
        XCTAssertEqual((MeetingNoteAccess.details(note.meeting)?["summary"] as? [String: Any])?["problem"] as? String, "failed")
        XCTAssertEqual(MeetingNoteAccess.details(note.meeting)?["ended_by"] as? String, "call_ended")
        // The model answers after the quit: its answer isn't written over (or under) what the note says.
        gate.open = true
        try await Task.sleep(for: .milliseconds(300))
        note = try store.note(id)
        XCTAssertFalse(note.body.contains("Too late"))
        XCTAssertEqual(try store.all().count, 1)
    }

    func testQuittingTriesOnceMoreToSaveANoteThatCouldNotBeSaved() async throws {
        let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock()
        let (microphone, tap) = speaking()
        var broken = true
        var environment = environment(clients: { [self.zoom] }, microphone: microphone, tap: tap, store: store, clock: clock)
        environment.createNote = { title, body, record in
            if broken { throw NotesError.unavailable }
            return try store.createMeeting(title: title, body: body, meeting: record.value).id
        }
        let meetings = MeetingController(environment: environment)
        meetings.policy = { _ in .always }
        meetings.tick(); clock.now += 5; meetings.tick()
        await wait { meetings.transcriber?.turns.count == 2 }
        meetings.stop(endedBy: "stopped")
        await wait { meetings.phase == .done }
        XCTAssertEqual(meetings.unsaved.count, 1)
        broken = false
        meetings.shutdown()
        XCTAssertTrue(meetings.unsaved.isEmpty)
        let note = try XCTUnwrap(try store.all().first, "the transcript that waited in memory is saved before it is gone")
        XCTAssertEqual(note.body, "## Summary\nDone.")
        XCTAssertEqual(MeetingNoteAccess.turns(note.meeting).count, 2)
    }

    // MARK: A call that begins while the note before is written

    /// Zoom recorded under Always, then Teams starts as Zoom ends; the summary of the first waits for `gate`.
    private func backToBack(policy: @escaping (String) -> MeetingPolicy, gate: Gate, store: NotesStore, clock: Clock) async -> (MeetingController, () -> Void, FakeCaptureInput) {
        var capturing = [zoom]
        let (microphone, tap) = speaking()
        let second = FakeCaptureInput()
        var opened = 0
        var environment = environment(clients: { capturing }, microphone: microphone, tap: tap, store: store, clock: clock,
                                      summarize: {
                                          await gate.passed()
                                          return .init(body: "## Summary\nDone.", engine: "provider")
                                      })
        environment.openMicrophone = { opened += 1; return opened == 1 ? microphone : second }
        let meetings = MeetingController(environment: environment)
        meetings.policy = policy
        meetings.tick(); clock.now += 5; meetings.tick()
        XCTAssertEqual(meetings.phase, .recording)
        await wait { meetings.transcriber?.turns.count == 2 }
        // Zoom lets go of the microphone and Teams takes it.
        capturing = [teams]
        clock.now += 3; meetings.tick(); clock.now += 16; meetings.tick()
        XCTAssertEqual(meetings.phase, .writing)
        XCTAssertEqual(meetings.endedBy, "call_ended")
        clock.now += 3; meetings.tick(); clock.now += 5; meetings.tick()
        XCTAssertEqual(meetings.phase, .writing, "never two at once: the note before is still being written")
        XCTAssertEqual(meetings.waitingCall?.service, "teams", "the call that began meanwhile is remembered")
        return (meetings, { capturing = [] }, second)
    }

    func testACallThatBeginsWhileANoteIsWrittenIsRecordedOnceItIsDone() async throws {
        let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock(), gate = Gate()
        let (meetings, _, second) = await backToBack(policy: { _ in .always }, gate: gate, store: store, clock: clock)
        gate.open = true
        await wait { meetings.phase == .recording }
        XCTAssertEqual(meetings.phase, .recording, "Always: the waiting call is recorded as soon as the first note is done")
        XCTAssertEqual(meetings.sighting?.service, "teams")
        XCTAssertNil(meetings.waitingCall)
        XCTAssertEqual(try store.all().count, 1)
        XCTAssertEqual(try store.all().first?.body, "## Summary\nDone.")
        await wait(1) { second.receive != nil }
        XCTAssertNotNil(second.receive, "its microphone is opened")
    }

    func testACallThatBeginsWhileANoteIsWrittenIsOfferedOnceItIsDone() async throws {
        let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock(), gate = Gate()
        let (meetings, _, second) = await backToBack(policy: { $0 == "zoom" ? .always : .ask }, gate: gate, store: store, clock: clock)
        gate.open = true
        await wait { meetings.phase == .offer }
        XCTAssertEqual(meetings.phase, .offer)
        XCTAssertEqual(meetings.snapshot?["service"] as? String, "teams")
        XCTAssertNil(second.receive, "asked, not recorded")
        XCTAssertEqual(try store.all().count, 1)
    }

    func testACallThatEndedBeforeTheNoteWasDoneIsNotOffered() async throws {
        let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock(), gate = Gate()
        let (meetings, hangUp, _) = await backToBack(policy: { _ in .always }, gate: gate, store: store, clock: clock)
        hangUp()
        clock.now += 3; meetings.tick(); clock.now += 16; meetings.tick()
        XCTAssertNil(meetings.waitingCall, "it ended: nothing waits")
        gate.open = true
        await wait { meetings.phase == .done }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(meetings.phase, .done, "the first meeting's card shows; nothing else is offered")
        XCTAssertEqual(try store.all().count, 1)
    }

    func testTurningMeetingsOffForgetsTheWaitingCall() async throws {
        let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock(), gate = Gate()
        let (meetings, _, second) = await backToBack(policy: { _ in .always }, gate: gate, store: store, clock: clock)
        meetings.enabled = { false }
        clock.now += 3; meetings.tick()
        XCTAssertNil(meetings.waitingCall)
        gate.open = true
        await wait { meetings.phase == .done }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(meetings.phase, .done)
        XCTAssertNil(second.receive)
    }

    // MARK: WhatsApp Web

    func testWhatsAppWebsCallsAreOnItsFirstPageAndOtherServicesHomePagesAreNotCalls() {
        XCTAssertEqual(MeetingCatalog.service(page: URL(string: "https://web.whatsapp.com/")!)?.id, "whatsapp")
        XCTAssertEqual(MeetingCatalog.service(page: URL(string: "https://web.whatsapp.com")!)?.id, "whatsapp")
        XCTAssertNil(MeetingCatalog.service(page: URL(string: "https://www.whatsapp.com/")!), "the marketing site isn't WhatsApp Web")
        for home in ["https://zoom.us/", "https://meet.google.com/", "https://teams.microsoft.com/", "https://acme.webex.com/", "https://facetime.apple.com/",
                     "https://app.slack.com/", "https://discord.com/"] {
            XCTAssertNil(MeetingCatalog.service(page: URL(string: home)!), "\(home) is a home page, not a call")
        }
        XCTAssertEqual(MeetingCatalog.services.filter(\.callsAtRoot).map(\.id), ["whatsapp"])
        // In a browser using the microphone, that page is a call.
        let page = BrowserPage(browser: "com.google.Chrome", browserName: "Google Chrome", url: URL(string: "https://web.whatsapp.com/"), title: "WhatsApp")
        let resolver = MeetingResolver(owningApp: { _ in nil }, browsers: { ["com.google.Chrome": "Google Chrome"] }, pages: { _ in [page] }, ownPID: 1)
        XCTAssertEqual(resolver.sighting([AudioClient(pid: 500, bundleID: "com.google.Chrome.helper", input: true)])?.service, "whatsapp")
    }

    // MARK: What a look costs

    func testTheBrowsersAreLookedUpOnlyWhenSomethingThatIsNotACallAppCaptures() {
        var lookups = 0
        let resolver = MeetingResolver(owningApp: { $0 == 100 ? ("us.zoom.xos", "zoom.us") : nil },
                                       browsers: { lookups += 1; return ["com.google.Chrome": "Google Chrome"] }, pages: { _ in [] }, ownPID: 1)
        XCTAssertNil(resolver.sighting([AudioClient(pid: 100, bundleID: "us.zoom.xos", input: false), AudioClient(pid: 7, bundleID: "com.spotify.client", input: false)]))
        XCTAssertNil(resolver.sighting([]))
        XCTAssertEqual(lookups, 0, "nothing captures: nothing is looked up")
        XCTAssertEqual(resolver.sighting([AudioClient(pid: 100, bundleID: "us.zoom.xos", input: true)])?.service, "zoom")
        XCTAssertEqual(lookups, 0, "a call app needs no browser")
        XCTAssertNil(resolver.sighting([AudioClient(pid: 500, bundleID: "com.google.Chrome.helper", input: true), AudioClient(pid: 501, bundleID: "com.google.Chrome.helper", input: true),
                                        AudioClient(pid: 9, bundleID: "com.apple.Dictation", input: true)]))
        XCTAssertEqual(lookups, 1, "once a look, however many processes capture")
    }

    func testABrowserCallsPagesAreNotReadAgainWhileTheBrowserKeepsCapturing() {
        var front = BrowserPage(browser: "com.google.Chrome", browserName: "Google Chrome", url: URL(string: "https://meet.google.com/abc-defg-hij"), title: "Meet")
        var reads = 0
        let resolver = MeetingResolver(owningApp: { _ in nil }, browsers: { ["com.google.Chrome": "Google Chrome"] }, pages: { _ in reads += 1; return [front] }, ownPID: 1)
        var chrome = [AudioClient(pid: 500, bundleID: "com.google.Chrome.helper", input: true)]
        var detector = MeetingDetector()
        var now = Date(timeIntervalSince1970: 1_000)
        func look() -> MeetingDetector.Event? {
            defer { now += 3 }
            return detector.observe(resolver.sighting(chrome, current: detector.current), at: now)
        }
        XCTAssertNil(look())
        XCTAssertNil(look(), "3 s: not yet a call")
        XCTAssertEqual(look(), .began(MeetingSighting(service: "meet", serviceName: "Google Meet", appBundleID: "com.google.Chrome", appName: "Google Chrome",
                                                      pids: [500], page: URL(string: "https://meet.google.com/abc-defg-hij"))))
        XCTAssertEqual(reads, 3, "until the call is known its pages are read")
        // An hour of looks: the browser capturing is what says the call goes on. Another tab comes to the front,
        // and the call's audio moves to another process; neither ends it, and no page is read.
        front.url = URL(string: "https://docs.example.com/notes"); front.title = "Notes"
        chrome = [AudioClient(pid: 777, bundleID: "com.google.Chrome.helper", input: true)]
        for _ in 0..<1_200 { XCTAssertNil(look()) }
        XCTAssertEqual(reads, 3, "not read again for the whole call")
        XCTAssertEqual(detector.current?.pids, [777], "the call's processes are followed")
        XCTAssertEqual(detector.current?.page?.host, "meet.google.com")
        // The browser lets go of the microphone: after the grace period the call has ended.
        chrome = []
        var ended: MeetingDetector.Event?
        for _ in 0..<6 where ended == nil { ended = look() }
        XCTAssertEqual(ended?.sighting.service, "meet")
        XCTAssertEqual(reads, 3)
        // Dictating on a page that isn't a call is looked at each time, as before: a call may start there.
        chrome = [AudioClient(pid: 500, bundleID: "com.google.Chrome.helper", input: true)]
        XCTAssertNil(look()); XCTAssertNil(look())
        XCTAssertEqual(reads, 5)
        // A call app's call takes no page read at all, and comes before a browser's.
        XCTAssertEqual(resolver.sighting(chrome + [zoom], current: nil)?.service, "zoom")
    }

    func testABrowserThatStopsAnsweringIsAskedNoMoreInThatLook() {
        let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let windows = (0..<3).map { _ in AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier) }
        // A browser whose windows answer with a document each (as Safari's do).
        var answering = BrowserQuestions(ask: { _, attribute in
            switch attribute {
            case kAXWindowsAttribute: return (.success, windows as CFArray, 0.001)
            case kAXDocumentAttribute: return (.success, "https://meet.google.com/abc-defg-hij" as CFString, 0.001)
            case kAXTitleAttribute: return (.success, "Meet" as CFString, 0.001)
            default: return (.attributeUnsupported, nil, 0.001)
            }
        })
        let pages = BrowserPages.pages(of: application, browser: "com.apple.Safari", name: "Safari", questions: &answering)
        XCTAssertEqual(pages.count, 3)
        XCTAssertEqual(pages.first?.url?.host, "meet.google.com"); XCTAssertEqual(pages.first?.title, "Meet")
        XCTAssertFalse(answering.unanswered)

        // One that answers about its first window and then hangs: the question that waited its whole time is the last.
        var asked = 0
        var hanging = BrowserQuestions(ask: { _, attribute in
            asked += 1
            if attribute == kAXWindowsAttribute { return (.success, windows as CFArray, 0.001) }
            if asked <= 3 { return attribute == kAXDocumentAttribute ? (.success, "https://news.example.com/" as CFString, 0.001) : (.success, "News" as CFString, 0.001) }
            return (.cannotComplete, nil, Double(BrowserQuestions.patience))
        })
        let some = BrowserPages.pages(of: application, browser: "com.apple.Safari", name: "Safari", questions: &hanging)
        XCTAssertEqual(some.map(\.title), ["News"], "what it answered is kept; the window it hung on isn't a page with no address")
        XCTAssertTrue(hanging.unanswered)
        XCTAssertEqual(asked, 4, "one wait, not one for every window and element")

        // "Cannot complete" at once (an element that went away) isn't a browser that hangs: the walk goes on.
        var gone = BrowserQuestions(ask: { _, attribute in
            if attribute == kAXWindowsAttribute { return (.success, windows as CFArray, 0.001) }
            return attribute == kAXTitleAttribute ? (.success, "Untitled" as CFString, 0.001) : (.cannotComplete, nil, 0.001)
        })
        XCTAssertEqual(BrowserPages.pages(of: application, browser: "com.apple.Safari", name: "Safari", questions: &gone).count, 3)
        XCTAssertFalse(gone.unanswered)
        XCTAssertEqual(BrowserQuestions.patience, 0.25)
    }

    func testTheTimerReadsCoreAudioAwayFromTheMainThreadOneLookAtATime() async throws {
        let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock()
        let reads = Tally<Bool>()
        let hold = DispatchSemaphore(value: 0)
        let helper = AudioClient(pid: 10, bundleID: "us.zoom.CptHost", input: false, object: 2)
        let zoom = zoom
        var environment = environment(clients: { [zoom, helper] }, microphone: FakeCaptureInput(), tap: FakeCaptureInput(), store: store, clock: clock)
        let blocking = Tally<Bool>()
        var onMain = 0
        environment.clients = { onMain += 1; return [zoom, helper] }
        environment.readClients = {
            reads.add(Thread.isMainThread)
            if blocking.count > 0 { hold.wait() }
            return [zoom, helper]
        }
        var followed: [[AudioClient]] = []
        environment.followTap = { _, _, clients in followed.append(clients) }
        let meetings = MeetingController(environment: environment)
        meetings.policy = { _ in .ask }
        meetings.look()
        await wait { reads.count == 1 }
        try await Task.sleep(for: .milliseconds(100))   // the look itself, back on the main thread
        clock.now += 5
        meetings.look()
        await wait { meetings.phase == .offer }
        XCTAssertEqual(meetings.phase, .offer, "a look through the timer's path reaches the same offer")
        XCTAssertEqual(reads.items, [false, false], "never on the main thread")
        XCTAssertEqual(onMain, 0, "and the main thread reads nothing itself")

        // A slow read: the looks due meanwhile wait for it instead of piling up behind it.
        blocking.add(true)
        meetings.look(); meetings.look(); meetings.look()
        await wait { reads.count == 3 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(reads.count, 3)
        try meetings.respond("record")
        XCTAssertEqual(meetings.phase, .recording)
        XCTAssertEqual(onMain, 1, "the answer to the offer reads the processes itself, as before")
        hold.signal()
        await wait { followed.count == 1 }
        XCTAssertEqual(followed.first, [zoom, helper], "while recording, each look's processes are what the tap follows")
        XCTAssertEqual(reads.count, 3)
        meetings.look()
        await wait { reads.count == 4 }
        hold.signal()
        await wait { followed.count == 2 }
        // Meetings off: nothing is read at all.
        meetings.enabled = { false }
        meetings.look()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(reads.count, 4)
        meetings.shutdown()
        hold.signal(); hold.signal()
    }

    // MARK: Crash leftovers

    func testTrackFilesACrashLeftAreRemovedAndKeptRecordingsAreNot() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-leftovers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let meetings = folder.appendingPathComponent("Meetings")
        try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-3_600)
        func make(_ name: String, in directory: URL? = nil, written: Date) throws -> URL {
            let url = (directory ?? folder).appendingPathComponent(name)
            try Data([1, 2, 3]).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: url.path)
            return url
        }
        let crashedYou = try make("sayzen-meeting-you-\(UUID().uuidString).sealed", written: old)
        let crashedThem = try make("sayzen-meeting-them-\(UUID().uuidString).sealed", written: old)
        let inUse = try make("sayzen-meeting-you-\(UUID().uuidString).sealed", written: Date())
        let other = try make("sayzen-wake-\(UUID().uuidString).wav", written: old)
        let unrelated = try make("notes.sealed", written: old)
        let kept = try make(UUID().uuidString + ".enc", in: meetings, written: old)
        let keptLookalike = try make("sayzen-meeting-you-\(UUID().uuidString).sealed", in: meetings, written: old)
        let directory = folder.appendingPathComponent("sayzen-meeting-folder.sealed")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: directory.path)

        XCTAssertEqual(MeetingTrackFiles.removeLeftovers(in: folder), 2)
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        XCTAssertFalse(exists(crashedYou)); XCTAssertFalse(exists(crashedThem))
        XCTAssertTrue(exists(inUse), "one written in the last minute may be a recording under way")
        XCTAssertTrue(exists(other)); XCTAssertTrue(exists(unrelated)); XCTAssertTrue(exists(directory))
        XCTAssertTrue(exists(kept), "kept recordings are never touched")
        XCTAssertTrue(exists(keptLookalike), "nothing inside Meetings/ is looked at")
        XCTAssertEqual(MeetingTrackFiles.removeLeftovers(in: folder), 0)
        // The name a track's file really gets is one this removes.
        let file = try XCTUnwrap(SealedPCMFile(name: "sayzen-meeting-you"))
        defer { file.discard() }
        XCTAssertTrue(MeetingTrackFiles.isOne(file.url.lastPathComponent))
        XCTAssertEqual(file.url.deletingLastPathComponent().standardizedFileURL, FileManager.default.temporaryDirectory.standardizedFileURL)
    }

    // MARK: Save audio…

    private func tone(_ seconds: Double, offset: Double = 0) throws -> MeetingAudioTrack {
        let file = try XCTUnwrap(SealedPCMFile(name: "sayzen-meeting-test"))
        let samples = (0..<Int(seconds * 16_000)).map { 0.3 * sin(Float($0) * 2 * .pi * 440 / 16_000) }
        for start in stride(from: 0, to: samples.count, by: 4_000) { file.append(Array(samples[start..<min(samples.count, start + 4_000)])) }
        file.close()
        return MeetingAudioTrack(file: file, offset: offset)
    }

    private func record(audioFile: String?) -> MeetingRecord {
        MeetingRecord(service: "zoom", serviceName: "Zoom", app: "us.zoom.xos", appName: "zoom.us", page: nil, started: Date(timeIntervalSince1970: 0), ended: Date(timeIntervalSince1970: 60),
                      eventTitle: nil, attendees: [], transcript: [], summary: .init(body: "x", engine: "none"), model: nil, endedBy: "stopped", audioFile: audioFile, themHeard: true)
    }

    func testAKeptRecordingIsSavedAsAnM4AThePersonCanPlay() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = SymmetricKey(size: .bits256)
        let audio = MeetingAudioStore(directory: folder, key: { key })
        let track = try tone(4)
        defer { track.file.discard() }
        let name = try audio.save(tracks: [track])
        let notes = NotesStore(file: nil, key: { _ in nil })
        let note = try notes.createMeeting(title: "Design review: Q4/roadmap", body: "x", meeting: record(audioFile: name).value)
        let destination = folder.appendingPathComponent("out.m4a")
        var asked: (name: String, type: UTType)?

        let saved = try await MeetingAudioExport.save(note: note.id, notes: notes, audio: audio) { name, type in asked = (name, type); return destination }

        XCTAssertTrue(saved)
        XCTAssertEqual(asked?.name, "Design review  Q4 roadmap.m4a", "the note's title, without what a file name can't hold")
        XCTAssertEqual(asked?.type, .mpeg4Audio)
        let written = try Data(contentsOf: destination)
        XCTAssertTrue(RecordingAudio.isMP4(written), "an MPEG-4 file, as History's recordings are")
        // It plays: the same length and the same sound as the stored stream.
        let stored = try audio.open(name)
        let stream = folder.appendingPathComponent("stored.aac")
        try stored.write(to: stream)
        let exported = try AVAudioFile(forReading: destination), original = try AVAudioFile(forReading: stream)
        XCTAssertEqual(exported.fileFormat.sampleRate, 16_000); XCTAssertEqual(exported.fileFormat.channelCount, 1)
        XCTAssertEqual(Double(exported.length), 64_000, accuracy: 4_096)
        XCTAssertEqual(Double(exported.length), Double(original.length), accuracy: 4_096)
        func samples(_ file: AVAudioFile) throws -> [Float] {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        }
        let heard = try samples(exported)
        let loudness = (heard[16_000..<48_000].reduce(0) { $0 + $1 * $1 } / 32_000).squareRoot()
        XCTAssertEqual(loudness, 0.3 / Float(2).squareRoot(), accuracy: 0.03, "the tone that was recorded, at its level")
        // The frames are the stored ones, untouched: nothing was encoded again.
        let frames = try XCTUnwrap(ADTSStream(stored))
        XCTAssertEqual(frames.sampleRate, 16_000); XCTAssertEqual(frames.channels, 1)
        XCTAssertEqual(Data(written.suffix(frames.frames.last!.count)), stored.suffix(frames.frames.last!.count))
        XCTAssertEqual(written.count - written.range(of: Data("mdat".utf8))!.upperBound, frames.frames.reduce(0) { $0 + $1.count })
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.folder.appendingPathComponent(name).path), "the sealed copy stays with its note")

        // Cancelled in the panel: nothing is written, and the answer says so.
        let second = folder.appendingPathComponent("never.m4a")
        let cancelled = try await MeetingAudioExport.save(note: note.id, notes: notes, audio: audio) { _, _ in nil }
        XCTAssertFalse(cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testSavingARecordingThatIsNotThereSaysSo() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = SymmetricKey(size: .bits256)
        let audio = MeetingAudioStore(directory: folder, key: { key })
        let notes = NotesStore(file: nil, key: { _ in nil })
        var asked = false
        func failure(_ id: String, store: MeetingAudioStore? = nil) async -> LocalCommandError? {
            do { _ = try await MeetingAudioExport.save(note: id, notes: notes, audio: store ?? audio) { _, _ in asked = true; return nil }; return nil }
            catch { return error as? LocalCommandError }
        }
        let unknown = await failure("no-such-note")
        XCTAssertEqual(unknown?.kind, "notes"); XCTAssertEqual(unknown?.code, "not_found")
        let unkept = try notes.createMeeting(title: "No audio", body: "x", meeting: record(audioFile: nil).value)
        let none = await failure(unkept.id)
        XCTAssertEqual(none?.kind, "meetings"); XCTAssertEqual(none?.code, "missing")
        let gone = try notes.createMeeting(title: "Deleted", body: "x", meeting: record(audioFile: UUID().uuidString + ".enc").value)
        let missing = await failure(gone.id)
        XCTAssertEqual(missing?.code, "missing")
        // Sealed under another key (or damaged): it can't be opened, and nothing is offered to save.
        let track = try tone(1)
        defer { track.file.discard() }
        let name = try audio.save(tracks: [track])
        let sealed = try notes.createMeeting(title: "Sealed", body: "x", meeting: record(audioFile: name).value)
        let other = SymmetricKey(size: .bits256)
        let unreadable = await failure(sealed.id, store: MeetingAudioStore(directory: folder, key: { other }))
        XCTAssertEqual(unreadable?.kind, "meetings"); XCTAssertEqual(unreadable?.code, "unreadable")
        XCTAssertFalse(asked, "the panel never opens for a recording that can't be saved")
    }

    func testARecordingLeavesAsWhatItIs() throws {
        // Kept as WAV (the encoder failed that day): saved as WAV. A stream that isn't whole frames: as it is.
        let wav = WAVFile.header(samples: 4, rate: 16_000) + Data(count: 8)
        XCTAssertEqual(MeetingAudioExport.file(wav).fileExtension, "wav"); XCTAssertEqual(MeetingAudioExport.file(wav).data, wav)
        let broken = Data([0xFF, 0xF1, 0x60, 0x40, 0x01, 0x3F, 0xFC, 0x00])   // a frame that says it is longer than the stream
        XCTAssertEqual(MeetingAudioExport.file(broken).fileExtension, "aac"); XCTAssertEqual(MeetingAudioExport.file(broken).data, broken)
        XCTAssertNil(ADTSStream(Data([1, 2, 3, 4, 5, 6, 7, 8])))
        XCTAssertEqual(MeetingAudioExport.fileName(title: "  ..  ", fileExtension: "m4a"), "Meeting.m4a")
        XCTAssertEqual(MeetingAudioExport.fileName(title: "Zoom call, 14:05", fileExtension: "m4a"), "Zoom call, 14 05.m4a")
        XCTAssertEqual(MeetingAudioExport.fileName(title: String(repeating: "a", count: 300), fileExtension: "wav").count, 84)
    }

    func testOnlyTheMainWindowTakesARecordingOut() throws {
        let root = FileManager.default.temporaryDirectory
        let assets = LocalAssetRegistry()
        let main = WebSurface(label: "main", page: "app/index.html", root: root, assets: assets, loadNow: false)
        XCTAssertTrue(WebCoordinator.meetingCommands.contains("meeting_audio_export"))
        XCTAssertNoThrow(try WebCoordinator.validateMeetingCommand("meeting_audio_export", surface: main, main: main))
        for label in ["command-modal", "overlay", "toast", "main"] {
            let other = WebSurface(label: label, page: "app/island.html", root: root, assets: assets, loadNow: false)
            XCTAssertThrowsError(try WebCoordinator.validateMeetingCommand("meeting_audio_export", surface: other, main: main), label) { error in
                XCTAssertEqual((error as? LocalCommandError)?.code, "forbidden")
            }
            XCTAssertNoThrow(try WebCoordinator.validateMeetingCommand("meeting_stop", surface: other, main: main))
        }
    }

    // MARK: From Stop to the note

    func testTheNoteIsWrittenTheMomentTheLastPieceIsTranscribed() async throws {
        var times: [Double] = []
        for _ in 0..<5 {
            let transcriber = MeetingTranscriber(transcribe: { _ in "words" }, busy: { false })
            transcriber.add(MeetingSegment(speaker: "them", samples: [0.1], start: 0, end: 1))
            let began = Date()
            await transcriber.drain()
            times.append(Date().timeIntervalSince(began))
            XCTAssertEqual(transcriber.turns.count, 1)
        }
        XCTAssertLessThan(times.sorted()[2], 0.1, "no waiting on a clock after the last piece (it was 150 ms)")
        // The same results as before: a piece that fails is tried again, pieces added while it drains are taken too.
        var calls = 0
        let transcriber = MeetingTranscriber(transcribe: { samples in
            calls += 1
            if samples.count == 3, calls == 1 { throw Refused() }
            try await Task.sleep(for: .milliseconds(30))
            return "piece \(samples.count)"
        }, busy: { false })
        transcriber.add(MeetingSegment(speaker: "them", samples: [0.1, 0.1, 0.1], start: 0, end: 1))
        transcriber.add(MeetingSegment(speaker: "you", samples: [0.1, 0.1], start: 2, end: 3))
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(15))
            transcriber.add(MeetingSegment(speaker: "them", samples: [0.1], start: 4, end: 5))
        }
        await transcriber.drain()
        XCTAssertEqual(transcriber.turns.map(\.text), ["piece 2", "piece 1", "piece 3"])
        XCTAssertEqual(transcriber.failures, 0); XCTAssertEqual(transcriber.waiting, 0)
    }

    func testTheMicrophoneAndTheTapStopAtTheSameTime() async throws {
        let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock()
        let microphone = SlowStopInput(), tap = SlowStopInput()
        let meetings = MeetingController(environment: environment(clients: { [self.zoom] }, microphone: microphone, tap: tap, store: store, clock: clock))
        meetings.policy = { _ in .always }
        meetings.tick(); clock.now += 5; meetings.tick()
        try await Task.sleep(for: .milliseconds(200))
        meetings.stop(endedBy: "stopped")
        await wait { meetings.phase == .done }
        let first = try XCTUnwrap(microphone.stopped), second = try XCTUnwrap(tap.stopped)
        XCTAssertTrue(first.began < second.ended && second.began < first.ended, "neither waits for the other to finish stopping")
    }

    func testKeptAudioIsSealedAwayFromTheMainThreadWhileTheLastPiecesAreTranscribed() async throws {
        let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock()
        let (microphone, tap) = speaking()
        let events = Tally<String>()
        let sealedOnMain = Tally<Bool>()
        let lastPiece = Gate()
        var calls = 0, wholeSaves = 0, written: [Data] = []
        var environment = environment(clients: { [self.zoom] }, microphone: microphone, tap: tap, store: store, clock: clock,
                                      transcribe: { _ in
                                          calls += 1
                                          if calls > 1 { await lastPiece.passed(); events.add("transcribed") }   // the last piece takes its time
                                          return "We ship on Friday."
                                      })
        environment.saveAudio = { _ in wholeSaves += 1; return "never.enc" }
        environment.sealAudio = { tracks in
            sealedOnMain.add(Thread.isMainThread)
            events.add("sealed \(tracks.count) tracks of \(tracks.allSatisfy { $0.samples > 0 } ? "sound" : "nothing")")
            return Data("sealed".utf8)
        }
        let name = UUID().uuidString + ".enc"
        environment.writeAudio = { data in written.append(data); events.add("written"); return name }
        let meetings = MeetingController(environment: environment)
        meetings.policy = { _ in .always }
        meetings.keepsAudio = { true }
        meetings.tick(); clock.now += 5; meetings.tick()
        await wait { calls == 2 }
        meetings.stop(endedBy: "stopped")
        await wait { events.count == 1 }
        XCTAssertEqual(events.items, ["sealed 2 tracks of sound"], "sealed while the last piece is still being transcribed")
        XCTAssertEqual(meetings.phase, .writing)
        lastPiece.open = true
        await wait { meetings.phase == .done }
        XCTAssertEqual(events.items, ["sealed 2 tracks of sound", "transcribed", "written"], "and written once the transcript is ready")
        XCTAssertEqual(sealedOnMain.items, [false])
        XCTAssertEqual(written, [Data("sealed".utf8)]); XCTAssertEqual(wholeSaves, 0)
        let note = try store.note(XCTUnwrap(meetings.noteID))
        XCTAssertEqual(MeetingNoteAccess.audioFile(note.meeting), name)
    }

    func testKeepTheAudioTurnedOffBeforeTheNoteWritesNoFileAndQuittingMeanwhileWritesNone() async throws {
        for quitting in [false, true] {
            let store = NotesStore(file: nil, key: { _ in nil }), clock = Clock()
            let (microphone, tap) = speaking()
            let lastPiece = Gate(), sealed = Tally<Bool>()
            var calls = 0, written = 0, keeps = true
            var environment = environment(clients: { [self.zoom] }, microphone: microphone, tap: tap, store: store, clock: clock,
                                          transcribe: { _ in
                                              calls += 1
                                              if calls > 1 { await lastPiece.passed() }
                                              return "We ship on Friday."
                                          })
            environment.sealAudio = { _ in sealed.add(true); return Data("sealed".utf8) }
            environment.writeAudio = { _ in written += 1; return UUID().uuidString + ".enc" }
            let meetings = MeetingController(environment: environment)
            meetings.policy = { _ in .always }
            meetings.keepsAudio = { keeps }
            meetings.tick(); clock.now += 5; meetings.tick()
            await wait { calls == 2 }
            meetings.stop(endedBy: "stopped")
            await wait { sealed.count == 1 }
            try await Task.sleep(for: .milliseconds(50))
            if quitting { meetings.shutdown() } else { keeps = false }
            lastPiece.open = true
            await wait(2) { meetings.phase == .done }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(written, 0, quitting ? "quit while it was sealed in memory: nothing reaches the disk" : "the setting as it is when the note is made decides, as before")
            let note = try XCTUnwrap(try store.all().first)
            XCTAssertNil(MeetingNoteAccess.audioFile(note.meeting))
        }
    }

    func testSealingThenWritingKeepsTheSameRecordingAsSavingAtOnce() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-seal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = SymmetricKey(size: .bits256)
        let audio = MeetingAudioStore(directory: folder, key: { key })
        let you = try tone(3), them = try tone(2, offset: 1.5)
        defer { you.file.discard(); them.file.discard() }
        let atOnce = try audio.save(tracks: [you, them])
        let sealed = try audio.sealed(tracks: [you, them])
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: audio.folder.path))?.count, 1, "sealing writes nothing")
        let inSteps = try audio.write(sealed)
        XCTAssertNotEqual(atOnce, inSteps)
        XCTAssertEqual(try audio.open(atOnce), try audio.open(inSteps), "the same audio either way")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: audio.folder.appendingPathComponent(inSteps).path)[.posixPermissions] as? Int, 0o600)
        XCTAssertThrowsError(try audio.open("../notes.sealed"))
    }
}

private extension MeetingDetector.Event {
    var sighting: MeetingSighting {
        switch self { case .began(let call), .ended(let call): return call }
    }
}
