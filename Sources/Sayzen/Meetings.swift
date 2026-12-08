import AVFoundation
import CoreAudio
import Foundation
import os

// Meetings (docs/NOTES.md, "Meetings"): Sayzen notices a call starting (MeetingDetection.swift), asks in the island
// whether to record it (or follows the person's Always or Never for that app), records the person's microphone and the
// call's sound as two tracks (MeetingCapture.swift), transcribes them on this Mac during the call, and once the call
// ends writes a meeting note in Notes (MeetingNotes.swift). Nothing is recorded without the person's choice; while
// recording, the island says so with the time and a Stop button.

/// The per-app choice: ask each time (the default), always record, never record.
enum MeetingPolicy: String, CaseIterable, Sendable {
    case ask, always, never
    init(saved: Any?) { self = (saved as? String).flatMap(MeetingPolicy.init(rawValue:)) ?? .ask }
}

/// What the meeting controller needs from the rest of Sayzen, as closures, so tests run a whole meeting with fakes.
struct MeetingEnvironment {
    var clients: @MainActor () -> [AudioClient] = { AudioProcesses.clients() }
    /// The same read for the watcher's timer, made away from the main thread: asking Core Audio whether each process
    /// captures is slow (measured: 80 to 120 ms for the 44 processes of one Mac, every 3 s, on the main thread, when
    /// each one's output was asked too; 36 ms without). nil (tests): the timer reads `clients` where it runs.
    var readClients: (@Sendable () -> [AudioClient])? = nil
    var resolver: @MainActor () -> MeetingResolver
    var now: () -> Date = Date.init
    /// The microphone, as dictation opens it.
    var openMicrophone: @MainActor () async throws -> CaptureInput
    /// The call's sound: a tap on these processes, or nil where macOS has no process taps.
    var openTap: @MainActor (_ sighting: MeetingSighting, _ clients: [AudioClient]) throws -> CaptureInput?
    /// Keeps a running tap on the call's processes as they change.
    var followTap: @MainActor (_ input: CaptureInput, _ sighting: MeetingSighting, _ clients: [AudioClient]) -> Void = { _, _, _ in }
    var transcribe: MeetingTranscriber.Transcribe
    /// Dictation, Commands or a conversation is using the speech model or the microphone now.
    var busy: @MainActor () -> Bool
    /// An event in the calendar happening now, if Calendar access was already given.
    var calendar: @MainActor (_ at: Date, _ sighting: MeetingSighting) -> (title: String, attendees: [String])? = { _, _ in nil }
    var summarize: @MainActor (_ turns: [MeetingTurn], _ context: MeetingContext) async -> (result: MeetingSummarizer.Result, model: String?)
    /// Creates the note; returns its id.
    var createNote: @MainActor (_ title: String, _ body: String, _ record: MeetingRecord) throws -> String
    /// Gives a note made with its transcript first its summary (`NotesStore.completeMeeting`).
    var completeNote: @MainActor (_ id: String, _ placeholder: String, _ body: String, _ record: MeetingRecord) throws -> Void = { _, _, _, _ in throw CancellationError() }
    /// Keeps the meeting's audio (mixed, encoded, sealed, written); returns the file's name.
    var saveAudio: (_ tracks: [MeetingAudioTrack]) throws -> String = { _ in throw CancellationError() }
    /// The same in two steps, when given: the slow part (mixing, encoding and sealing in memory: measured 2.4 s for
    /// an hour's call) away from the main thread while the last pieces are transcribed, then the file written with
    /// `writeAudio`. Nothing reaches the disk before `writeAudio`.
    var sealAudio: (@Sendable (_ tracks: [MeetingAudioTrack]) throws -> Data)? = nil
    var writeAudio: (_ sealed: Data) throws -> String = { _ in throw CancellationError() }
}

/// A finished meeting whose note couldn't be saved (or given its summary): kept in memory, with its transcript, until
/// Try again saves it (`MeetingController.retrySaving`).
struct UnsavedMeeting {
    var title: String
    var body: String
    var record: MeetingRecord
    /// Set when the note exists with its transcript and only the summary is missing from it.
    var noteID: String?
    var placeholder: String
}

@MainActor final class MeetingController {
    nonisolated private static let log = Logger(subsystem: "com.sayzen.mac", category: "meeting")
    enum Phase: String { case idle, offer, recording, writing, done }

    /// How often Core Audio is read; an offer waits this long for an answer; a finished note's card shows this long.
    static let pollInterval: TimeInterval = 3
    static let offerTimeout: TimeInterval = 90
    static let doneShown: TimeInterval = 20
    /// Starts and stops the call's tap, in order, away from the main thread and the microphones' queue.
    nonisolated static let tapQueue = DispatchQueue(label: "Sayzen.meeting.tap-control", qos: .userInitiated)
    /// Reads Core Audio for the watcher, one look at a time.
    nonisolated static let watchQueue = DispatchQueue(label: "Sayzen.meeting.watch", qos: .utility)

    var environment: MeetingEnvironment
    /// Settings › Meetings: recognition on or off, whether audio is kept, and each service's policy.
    var enabled: () -> Bool = { true }
    var keepsAudio: () -> Bool = { false }
    var policy: (String) -> MeetingPolicy = { _ in .ask }
    var setPolicy: (String, MeetingPolicy) -> Void = { _, _ in }
    /// Something the island or Settings shows changed.
    var onChange: (() -> Void)?
    /// A call began or ended, whatever its policy (Never included): "Hey Sayzen" isn't listened for during one.
    var onCallChanged: (() -> Void)?
    /// A call is under way, recorded or not: the other side could otherwise say "Hey Sayzen" and be heard as the person.
    var callInProgress: Bool { detector.current != nil }

    private(set) var phase: Phase = .idle
    private(set) var detector = MeetingDetector()
    /// The call being offered, recorded or written up.
    private(set) var sighting: MeetingSighting?
    private var offeredAt: Date?
    private(set) var startedAt: Date?
    private var endedAt: Date?
    private var event: (title: String, attendees: [String])?
    private var microphone: CaptureInput?
    private var tap: CaptureInput?
    private var you: MeetingTrack?
    private var them: MeetingTrack?
    private(set) var transcriber: MeetingTranscriber?
    /// Why the recording ended: "stopped" (the person), "call_ended", "turned_off", "failed".
    private(set) var endedBy: String?
    private(set) var noteID: String?
    /// What the island says besides the note: "nothing_heard" (no note was made), "note_failed", "microphone",
    /// "transcription_failed" (the note says no piece could be transcribed).
    private(set) var message: String?
    /// Finished meetings whose notes couldn't be saved yet; Try again saves them.
    private(set) var unsaved: [UnsavedMeeting] = []
    private var doneAt: Date?
    private var timer: Timer?
    private var writing: Task<Void, Never>?
    private var generation = UUID()
    /// A call that began while another was recorded or written up: offered once that one is done, if it still goes on.
    private(set) var waitingCall: MeetingSighting?
    /// The kept audio being mixed, encoded and sealed in memory while the last pieces are transcribed.
    private var sealing: Task<Data, Error>?
    /// The note whose summary is being written: saved with its transcript (or about to be), so quitting can finish it.
    private var summarising: (meeting: UnsavedMeeting, context: MeetingContext)?
    /// A look whose Core Audio read is still under way.
    private var looking = false
    /// Sayzen is quitting: nothing more is watched, recorded or written.
    private(set) var closed = false

    init(environment: MeetingEnvironment) { self.environment = environment }

    var isRecording: Bool { phase == .recording }

    /// Starts reading Core Audio every few seconds.
    func start() {
        guard timer == nil, !closed else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.look() }
        }
    }

    /// What the timer does: reads who uses the microphone away from the main thread, then looks at it here (`tick`).
    /// A read still under way when the next is due is the one used: looks never pile up.
    func look() {
        guard !closed else { return }
        guard let read = environment.readClients, enabled() else { tick(); return }
        guard !looking else { return }
        looking = true
        Self.watchQueue.async { [weak self] in
            let clients = read()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.looking = false
                self.observe(clients)
            }
        }
    }

    /// Sayzen is quitting (or restarting into an update). A call being recorded, or one whose note is still being
    /// written, becomes a note now, with what was transcribed so far: a quit leaves no time to transcribe the rest or
    /// to ask a model. Nothing recorded stays behind: the tracks' temporary files go in every phase.
    func shutdown() {
        guard !closed else { return }
        closed = true
        timer?.invalidate(); timer = nil
        waitingCall = nil
        let interrupted = phase == .recording || phase == .writing
        closeInputs()
        // Each track's queue is emptied first: what it heard is then settled, and its file closed and gone.
        let themHeard = them?.end() ?? false
        you?.end()
        if interrupted { saveBeforeQuitting(themHeard: themHeard) }
        transcriber?.cancel(); writing?.cancel(); sealing?.cancel(); sealing = nil
        // Notes that couldn't be saved earlier get one more try: after this their transcripts are gone.
        if !unsaved.isEmpty {
            let waiting = unsaved
            unsaved = []
            for meeting in waiting { save(meeting) }
        }
        // Nothing is on screen any more; the note just saved keeps its id.
        phase = .idle; sighting = nil; you = nil; them = nil
    }

    /// The note of a meeting Sayzen's quitting cut short. The summary's place says what happened.
    private func saveBeforeQuitting(themHeard: Bool) {
        if var pending = summarising {
            // The transcript is whole and in Notes (or its save failed and is tried once more): only the summary is missing.
            summarising = nil
            let body = MeetingSummarizer.closed(pending.context, complete: true, audioLost: false)
            pending.meeting.body = body
            pending.meeting.record.summary = .init(body: body, engine: "none", problem: "failed", detail: MeetingSummarizer.closedDetail)
            save(pending.meeting)
            return
        }
        guard let call = sighting, let startedAt, let transcriber else { return }
        if phase == .recording { endedBy = "quit" }
        let draft = draft(call: call, started: startedAt, ended: endedAt ?? environment.now(), transcriber: transcriber, themHeard: themHeard, audioFile: nil)
        // Nothing transcribed yet: no note that holds nothing.
        guard !draft.turns.isEmpty else { return }
        // Audio asked for and heard, but still in the tracks' temporary files: mixing and encoding it takes seconds a quit doesn't have.
        let audioLost = keepsAudio() && [you, them].contains { ($0?.written ?? 0) > 0 }
        let body = MeetingSummarizer.closed(draft.context, complete: false, audioLost: audioLost)
        var record = draft.record
        record.summary = .init(body: body, engine: "none", problem: "failed", detail: MeetingSummarizer.closedDetail)
        save(UnsavedMeeting(title: draft.title, body: body, record: record, noteID: nil, placeholder: body))
    }

    // MARK: Watching

    /// One look at who uses the microphone. Recognition off: nothing is offered, and a recording stops.
    func tick() { observe(nil) }

    /// `read` is what Core Audio said, when the timer already asked away from the main thread.
    private func observe(_ read: [AudioClient]?) {
        guard !closed else { return }
        let now = environment.now()
        if phase == .offer, let offeredAt, now.timeIntervalSince(offeredAt) >= Self.offerTimeout { clearOffer() }
        // A note that couldn't be saved stays on screen with Try again until the person answers it.
        if phase == .done, message != "note_failed", let doneAt, now.timeIntervalSince(doneAt) >= Self.doneShown { dismiss() }
        guard enabled() else {
            if phase == .recording { stop(endedBy: "turned_off") }
            if phase == .offer { clearOffer() }
            waitingCall = nil
            let hadCall = callInProgress
            detector.reset()
            if hadCall { onCallChanged?() }
            return
        }
        let clients = read ?? environment.clients()
        let seen = environment.resolver().sighting(clients, current: detector.current)
        if phase == .recording, let tap, let sighting { environment.followTap(tap, sighting, clients) }
        let event = detector.observe(seen, at: now)
        if event != nil { onCallChanged?() }
        switch event {
        case .began(let call)?: began(call, clients: clients)
        case .ended(let call)?:
            if waitingCall?.service == call.service { waitingCall = nil }
            if phase == .recording, sighting?.service == call.service { stop(endedBy: "call_ended") }
            else if phase == .offer, sighting?.service == call.service { clearOffer() }
        case nil: break
        }
    }

    private func began(_ call: MeetingSighting, clients: @autoclosure () -> [AudioClient]) {
        // A recording under way, or a note being written, goes on: never two recordings at once. The new call waits
        // for it (`offerWaitingCall`).
        guard phase == .idle || phase == .done else {
            if phase == .recording || phase == .writing { waitingCall = call }
            return
        }
        switch policy(call.service) {
        case .never: return
        // A site's call Sayzen isn't sure of (another window, another tab) is asked about even under Always.
        case .always where !call.isSite || call.confident: dismiss(); record(call, clients: clients())
        case .always, .ask:
            dismiss()
            sighting = call; offeredAt = environment.now(); phase = .offer
            Self.log.info("meeting offered: \(call.service, privacy: .public)")
            onChange?()
        }
    }

    /// The meeting before is done. A call that began meanwhile is offered now (or recorded, under Always), if it is
    /// still going on: the detector still holds it, which it does until that call's app lets go of the microphone.
    private func offerWaitingCall() {
        guard let waiting = waitingCall else { return }
        waitingCall = nil
        guard !closed, enabled(), let call = detector.current, call.service == waiting.service else { return }
        began(call, clients: environment.clients())
    }

    private func clearOffer() {
        guard phase == .offer else { return }
        phase = .idle; sighting = nil; offeredAt = nil
        onChange?()
    }

    /// The island's answer to "Record this meeting?": "record", "always", "never" or "not_now".
    func respond(_ choice: String) throws {
        guard phase == .offer, let call = sighting else { throw LocalCommandError(message: "There's no meeting to record.", kind: "meetings", code: "no_offer") }
        switch choice {
        case "record": record(call, clients: environment.clients())
        case "always": setPolicy(call.service, .always); record(call, clients: environment.clients())
        case "never": setPolicy(call.service, .never); clearOffer()
        case "not_now": clearOffer()
        default: throw LocalCommandError(message: "Choose record, always, never or not_now.", kind: "meetings", code: "invalid")
        }
    }

    // MARK: Recording

    private func record(_ call: MeetingSighting, clients: [AudioClient]) {
        let began = environment.now(), current = UUID()
        generation = current
        sighting = call; offeredAt = nil; startedAt = began; endedAt = nil; endedBy = nil; noteID = nil; message = nil
        phase = .recording
        event = environment.calendar(began, call).map { (title: $0.title.trimmingCharacters(in: .whitespacesAndNewlines), attendees: $0.attendees) }
        let transcriber = MeetingTranscriber(transcribe: environment.transcribe, busy: environment.busy)
        transcriber.onChange = { [weak self] in self?.onChange?() }
        self.transcriber = transcriber
        let keep = keepsAudio()
        let hand: @Sendable (MeetingSegment) -> Void = { [weak self] segment in
            Task { @MainActor [weak self] in
                guard let self, self.generation == current, !self.closed else { return }
                self.transcriber?.add(segment)
            }
        }
        let you = MeetingTrack(speaker: "you", began: began, keepsAudio: keep, emit: hand)
        let them = MeetingTrack(speaker: "them", began: began, keepsAudio: keep, emit: hand)
        self.you = you; self.them = them
        Self.log.info("meeting recording: \(call.service, privacy: .public)")
        // The call's sound: without it the note has only the person's side, and says so.
        do {
            if let input = try environment.openTap(call, clients) {
                tap = input
                // Started off the main thread and off the microphones' queue: the first start waits while macOS asks
                // for System Audio Recording (measured: 90 s with the question unanswered), and neither the app nor
                // dictation may wait with it.
                Self.tapQueue.async {
                    do { try input.start { buffer in them.append(buffer) } }
                    catch { Self.log.error("meeting tap didn't start: \(String(describing: error), privacy: .public)") }
                }
            }
        } catch {
            Self.log.error("meeting tap failed: \(String(describing: error), privacy: .public)")
            tap = nil
        }
        onChange?()
        Task { [weak self] in
            guard let self else { return }
            do {
                let input = try await self.environment.openMicrophone()
                guard self.generation == current, self.phase == .recording, !self.closed else { AudioGraphQueue.shared.async { input.stop() }; return }
                self.microphone = input
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                    AudioGraphQueue.shared.async {
                        do { try input.start { buffer in you.append(buffer) }; done.resume() } catch { done.resume(throwing: error) }
                    }
                }
            } catch {
                guard self.generation == current, self.phase == .recording, !self.closed else { return }
                Self.log.error("meeting microphone failed: \(String(describing: error), privacy: .public)")
                // Without the microphone, the call's sound alone still makes a note; without either there is nothing.
                if self.tap == nil { self.message = "microphone"; self.stop(endedBy: "failed") }
            }
        }
    }

    /// Sayzen's own listening (dictation, Commands, a conversation) began or ended: those words aren't the meeting's.
    func ownListening(_ listening: Bool) {
        guard phase == .recording, let startedAt else { return }
        transcriber?.markOwnListening(listening, at: environment.now().timeIntervalSince(startedAt))
    }

    private func closeInputs() {
        let microphone = microphone, tap = tap
        self.microphone = nil; self.tap = nil
        AudioGraphQueue.shared.async { microphone?.stop() }
        Self.tapQueue.async { tap?.stop() }
    }

    /// Stops recording and writes the note: the transcription finishes, the summary is written, the note is made.
    func stop(endedBy reason: String) {
        guard phase == .recording, let call = sighting, let startedAt, let transcriber, let you, let them else { return }
        let ended = environment.now(), current = generation
        endedBy = reason; endedAt = ended; phase = .writing
        Self.log.info("meeting stopped: \(reason, privacy: .public)")
        let microphone = microphone, tap = tap
        self.microphone = nil; self.tap = nil
        onChange?()
        writing = Task { [weak self] in
            // Stopped first, so no more audio arrives: both inputs at once, each on its own queue.
            async let microphoneStopped: Void = withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                AudioGraphQueue.shared.async { microphone?.stop(); done.resume() }
            }
            async let tapStopped: Void = withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                Self.tapQueue.async { tap?.stop(); done.resume() }
            }
            _ = await (microphoneStopped, tapStopped)
            // Then each track hands over the speech it still holds.
            for track in [you, them] { if let last = await track.finish() { transcriber.add(last) } }
            // The tracks are whole now: the kept audio is sealed while the last pieces are transcribed.
            self?.sealKeptAudio([you, them])
            await transcriber.drain()
            guard let self, self.generation == current, !self.closed else { return }
            await self.finish(call: call, started: startedAt, ended: ended, transcriber: transcriber, tracks: [you, them])
        }
    }

    /// The tracks' kept audio worth keeping: asked for, and louder than digital silence.
    private func keptAudio(_ tracks: [MeetingTrack]) -> [MeetingAudioTrack] {
        guard keepsAudio(), tracks.contains(where: \.heardSound) else { return [] }
        return tracks.compactMap(\.keptAudio).filter { $0.samples > 0 }
    }

    private func sealKeptAudio(_ tracks: [MeetingTrack]) {
        guard !closed, let seal = environment.sealAudio else { return }
        let kept = keptAudio(tracks)
        guard !kept.isEmpty else { return }
        sealing = Task.detached(priority: .userInitiated) { try seal(kept) }
    }

    /// What a meeting's note is made from: the transcript in order, and the record around it (its summary still to come).
    private func draft(call: MeetingSighting, started: Date, ended: Date, transcriber: MeetingTranscriber, themHeard: Bool,
                       audioFile: String?) -> (turns: [MeetingTurn], context: MeetingContext, record: MeetingRecord, title: String) {
        let turns = MeetingTranscript.merge(transcriber.turns, envelopes: transcriber.envelopes)
        let failed = transcriber.failures
        let eventTitle = event.flatMap { $0.title.isEmpty ? nil : $0.title }
        let context = MeetingContext(serviceName: call.serviceName, started: started, ended: ended, eventTitle: eventTitle,
                                     attendees: event?.attendees ?? [], themSilent: !themHeard, failedPieces: failed, audioKept: audioFile != nil)
        let record = MeetingRecord(service: call.service, serviceName: call.serviceName, app: call.appBundleID, appName: call.appName,
                                   page: call.page?.absoluteString, started: started, ended: ended, eventTitle: eventTitle,
                                   attendees: event?.attendees ?? [], transcript: turns, summary: .init(body: "", engine: "none", problem: "pending"),
                                   model: nil, endedBy: endedBy ?? "stopped", audioFile: audioFile, themHeard: themHeard, failedPieces: failed)
        return (turns, context, record, MeetingRecord.title(eventTitle: eventTitle, serviceName: call.serviceName, started: started))
    }

    private func finish(call: MeetingSighting, started: Date, ended: Date, transcriber: MeetingTranscriber, tracks: [MeetingTrack]) async {
        defer { for track in tracks { track.discardFile() } }
        // The audio, when the person asked for it, is kept whatever the transcript holds: sealed first, so a note that
        // fails to save or a transcript with no words never costs the recording. Only digital silence isn't kept.
        var audioFile: String?
        let kept = keptAudio(tracks), sealed = sealing
        sealing = nil
        if !kept.isEmpty {
            do {
                if let sealed {
                    let data = try await sealed.value
                    // Sayzen quit while it was sealed: nothing was written, and nothing is now.
                    guard !closed else { return }
                    audioFile = try environment.writeAudio(data)
                } else { audioFile = try environment.saveAudio(kept) }
            } catch {
                guard !closed else { return }
                Self.log.error("meeting audio wasn't kept: \(String(describing: error), privacy: .public)")
            }
        } else { sealed?.cancel() }
        let themHeard = tracks.last?.heardSound ?? false
        let draft = draft(call: call, started: started, ended: ended, transcriber: transcriber, themHeard: themHeard, audioFile: audioFile)
        let turns = draft.turns, context = draft.context, title = draft.title, failed = draft.record.failedPieces
        var record = draft.record
        guard !turns.isEmpty || failed > 0 || audioFile != nil else {
            // Nothing was said and nothing failed: no empty note in Notes; the island says so.
            message = message ?? "nothing_heard"
            sighting = call
            finished(); return
        }
        if turns.isEmpty {
            // No words: every piece failed (the note says so, and why), or only the kept recording has anything.
            let body = failed > 0 ? MeetingSummarizer.transcriptionFailed(context, detail: transcriber.lastFailure) : MeetingSummarizer.nothingHeard(context)
            record.summary = .init(body: body, engine: "none", problem: failed > 0 ? "transcription_failed" : "empty", detail: failed > 0 ? transcriber.lastFailure : nil)
            if failed > 0 { message = "transcription_failed" }
            save(UnsavedMeeting(title: title, body: body, record: record, noteID: nil, placeholder: body))
        } else {
            // The transcript is saved before the summary is written: a summary that fails or takes long never costs it.
            let placeholder = MeetingSummarizer.writing(context)
            record.summary = .init(body: placeholder, engine: "none", problem: "pending")
            var pending = UnsavedMeeting(title: title, body: placeholder, record: record, noteID: nil, placeholder: placeholder)
            do { pending.noteID = try environment.createNote(title, placeholder, record); noteID = pending.noteID }
            catch { Self.log.error("meeting transcript wasn't saved: \(String(describing: error), privacy: .public)") }
            summarising = (pending, context)
            let summary = await environment.summarize(turns, context)
            // Sayzen quit meanwhile: the note already says so in the summary's place (`saveBeforeQuitting`).
            guard !closed else { return }
            summarising = nil
            pending.body = summary.result.body; pending.record.summary = summary.result; pending.record.model = summary.model
            save(pending)
        }
        finished()
    }

    /// The meeting is over and its card shows; a call that waited for it is offered.
    private func finished() {
        phase = .done; doneAt = environment.now()
        onChange?()
        offerWaitingCall()
    }

    /// Saves a finished meeting's note (or gives the saved transcript its summary); one that fails is kept to try again.
    @discardableResult
    private func save(_ meeting: UnsavedMeeting) -> Bool {
        do {
            if let id = meeting.noteID {
                do { try environment.completeNote(id, meeting.placeholder, meeting.body, meeting.record); noteID = id }
                catch NotesError.notFound {
                    // The person deleted the note while its summary was being written. Nothing is left to complete,
                    // and it isn't made again: kept to try again, this could never succeed.
                    noteID = nil
                }
            } else { noteID = try environment.createNote(meeting.title, meeting.body, meeting.record) }
            return true
        } catch {
            // The note couldn't be saved (the Keychain): the island says so with Try again; the transcript waits here,
            // and the audio, if kept, stays sealed.
            Self.log.error("meeting note failed: \(String(describing: error), privacy: .public)")
            unsaved.append(meeting); noteID = meeting.noteID; message = "note_failed"
            return false
        }
    }

    /// Try again: saves every meeting whose note couldn't be saved. The card then offers the note.
    func retrySaving() {
        guard !unsaved.isEmpty else { return }
        let waiting = unsaved
        unsaved = []
        var saved = 0
        for meeting in waiting where save(meeting) { saved += 1 }
        if unsaved.isEmpty, message == "note_failed" { message = nil }
        if saved > 0, phase == .done { doneAt = environment.now() }
        onChange?()
    }

    /// Hides the finished card.
    func dismiss() {
        guard phase == .done else { return }
        phase = .idle; sighting = nil; noteID = nil; message = nil; doneAt = nil; endedBy = nil; startedAt = nil; endedAt = nil
        onChange?()
    }

    // MARK: What the pages see

    /// The island's view of the meeting (the overlay snapshot's `meeting`), or nil when there is nothing to show.
    var snapshot: [String: Any]? {
        guard phase != .idle, let call = sighting else { return nil }
        var value: [String: Any] = ["state": phase.rawValue, "service": call.service, "serviceName": call.serviceName, "appName": call.appName,
                                    "site": call.isSite]
        if let title = event?.title, !title.isEmpty { value["title"] = title }
        if let startedAt { value["startedAtMs"] = Int64((startedAt.timeIntervalSince1970 * 1000).rounded()) }
        if let endedBy { value["endedBy"] = endedBy }
        if let noteID { value["noteId"] = noteID }
        if let message { value["message"] = message }
        if phase == .recording || phase == .writing, let transcriber {
            value["turns"] = transcriber.turns.count
            value["waiting"] = transcriber.waiting
        }
        if !unsaved.isEmpty { value["unsaved"] = unsaved.count }
        return value
    }
}
