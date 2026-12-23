import AppKit
import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import os

// Annotate, part two: one recording from start to result. The controller asks for the screen, the microphone and the
// ink window through closures (AnnotateEnvironment), so tests run a whole annotation with injected frames, audio and
// strokes. Nothing is captured before the person starts it, and everything lives in memory until it is sent, copied,
// saved or closed.

/// Keeps the few frames worth keeping while recording (FrameKeeper decides), as JPEG, from ScreenCaptureKit's queue.
final class AnnotateFrameRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var keeper = FrameKeeper()
    private var frames: [KeptFrame] = []
    private var latest: (time: Double, image: CGImage)?
    private var lastKeptTime: Double?
    private(set) var received = 0
    /// The long side kept frames are encoded at.
    let longSide: CGFloat

    init(longSide: CGFloat = AnnotationFrame.longSide, limit: Int = 90) {
        self.longSide = longSide
        keeper.limit = limit
    }

    /// The pen lifted: the next frame is kept.
    func wantInk() { lock.lock(); keeper.wantInk(); lock.unlock() }

    /// A frame arrived, `time` seconds into the recording.
    func receive(_ image: CGImage, time: Double) {
        let signature = FrameSignature(image)
        lock.lock()
        received += 1
        latest = (time, image)
        let decision = keeper.decide(time: time, signature: signature)
        lock.unlock()
        guard let decision, let jpeg = InkCompositor.jpeg(image, longSide: longSide, quality: 0.8) else { return }
        let kept = KeptFrame(time: time, reason: decision.reason, change: decision.change, jpeg: jpeg,
                             pixelSize: CGSize(width: image.width, height: image.height))
        lock.lock(); defer { lock.unlock() }
        frames.append(kept); lastKeptTime = time
        if let drop = FrameKeeper.indexToDrop(frames, limit: keeper.limit) { frames.remove(at: drop) }
    }

    /// Everything kept, with the very last frame added as the end when it wasn't kept already.
    func finish() -> [KeptFrame] {
        lock.lock()
        var result = frames
        let last = latest, lastKept = lastKeptTime
        frames.removeAll(); latest = nil
        lock.unlock()
        if let last, lastKept.map({ $0 < last.time }) ?? true, let jpeg = InkCompositor.jpeg(last.image, longSide: longSide, quality: 0.8) {
            result.append(KeptFrame(time: last.time, reason: .end, change: 0, jpeg: jpeg, pixelSize: CGSize(width: last.image.width, height: last.image.height)))
        }
        return result
    }

    /// Drops everything (Discard).
    func discard() { lock.lock(); frames.removeAll(); latest = nil; lock.unlock() }
}

/// A running screen capture: stopped when the recording ends.
protocol AnnotateScreenSource: AnyObject {
    /// The display's name, as the island and the result say it.
    var displayName: String { get }
    func stop() async
    /// `handler` runs once if the capture ends by something other than `stop()`: macOS stopped it (the display went
    /// away, the person used the system's own stop control).
    func whenEnded(_ handler: @escaping @Sendable () -> Void)
}
extension AnnotateScreenSource {
    func whenEnded(_ handler: @escaping @Sendable () -> Void) {}
}

/// A screen capture made first (ScreenCaptureKit's discovery, which takes a moment) and started second, so a
/// recording stopped or discarded in between never starts it.
protocol AnnotateStartableScreen: AnnotateScreenSource {
    func startCapture() async throws
}

enum AnnotateScreenStart {
    /// Makes the capture, then starts it only if the recording that asked is still the current one, checked right
    /// before starting; a start the recording ended during is stopped again. Throws CancellationError when the
    /// recording is gone.
    static func open<Source: AnnotateStartableScreen>(make: () async throws -> Source, isCurrent: @escaping @MainActor () -> Bool) async throws -> Source {
        let source = try await make()
        guard !Task.isCancelled, await isCurrent() else { await source.stop(); throw CancellationError() }
        do { try await source.startCapture() } catch { await source.stop(); throw error }
        guard !Task.isCancelled, await isCurrent() else { await source.stop(); throw CancellationError() }
        return source
    }
}

/// The ink window: the person draws on it while the pen is on; each finished stroke is handed over.
@MainActor protocol AnnotateInkSurface: AnyObject {
    var onStroke: ((InkStroke) -> Void)? { get set }
    var pen: Bool { get }
    func setPen(_ on: Bool)
    func close()
}

/// What the controller needs from the rest of Sayzen, as closures.
struct AnnotateEnvironment {
    var now: () -> Date = Date.init
    /// Whether Screen Recording is allowed, and asking for it (only when the person starts Annotate).
    var screenAllowed: @MainActor () -> Bool
    var requestScreen: @MainActor () -> Void = {}
    /// The display to record: the one under the pointer.
    var display: @MainActor () -> (id: CGDirectDisplayID, screen: NSScreen?)
    /// Starts recording that display into `recorder`; `began` is time zero. `isCurrent` says whether the recording
    /// that asked is still under way: capture starts only while it is (AnnotateScreenStart).
    var openScreen: @MainActor (_ display: CGDirectDisplayID, _ recorder: AnnotateFrameRecorder, _ began: Date,
                                _ isCurrent: @escaping @MainActor () -> Bool) async throws -> AnnotateScreenSource
    var openMicrophone: @MainActor () async throws -> CaptureInput
    /// The ink window on that display; nil in tests that draw by calling `addStroke`.
    var openInk: @MainActor (_ screen: NSScreen?, _ clock: @escaping () -> Double) -> AnnotateInkSurface?
    var transcribe: MeetingTranscriber.Transcribe
    /// Dictation or Commands is using the speech model now (it goes first).
    var busy: @MainActor () -> Bool = { false }
    /// One or two sentences from the transcript, and which engine wrote them; nil when none could.
    var summarize: @MainActor (_ turns: [MeetingTurn]) async -> (text: String, engine: String)? = { _ in nil }
    /// The colour ink is drawn in (the accent).
    var inkColor: @MainActor () -> CGColor = { CGColor(srgbRed: 0.545, green: 0.502, blue: 0.976, alpha: 1) }
    /// The app in front when the recording began.
    var frontmostApp: @MainActor () -> String? = { NSWorkspace.shared.frontmostApplication?.localizedName }
}

@MainActor final class AnnotateController {
    nonisolated private static let log = Logger(subsystem: "com.sayzen.mac", category: "annotate")
    enum Phase: String { case idle, recording, processing, ready, confirm, failed }

    /// A finished result waits this long for the person before it is closed (and dropped).
    static let readyTimeout: TimeInterval = 15 * 60
    /// A failure's line shows this long.
    static let failureShown: TimeInterval = 8

    var environment: AnnotateEnvironment
    var settings: () -> AnnotateSettings = { AnnotateSettings() }
    /// Something the island or Settings shows changed.
    var onChange: (() -> Void)?

    private(set) var phase: Phase = .idle
    private(set) var startedAt: Date?
    private(set) var maxSeconds: Double = AnnotateSettings.defaultLength
    private(set) var strokes: [InkStroke] = []
    private(set) var result: AnnotationResult?
    /// Why it failed: "screen_permission", "screen_failed", "microphone", "nothing", "busy".
    private(set) var failure: String?
    /// What the ready card says after an action: "copied", "saved", "send_failed", "save_failed".
    private(set) var message: String?
    private(set) var messageDetail: String?
    private(set) var noteID: String?
    /// The send card's preview (agent, project, brief): set while the person confirms.
    private(set) var confirmation: [String: Any]?
    /// Counts changes to the result and its send card, so the island fetches them again.
    private(set) var revision = 0
    /// Which result, as edited so far: a send prepared for one is void once a frame comes out or the result changes.
    struct Edition: Equatable { let result: UUID; let edits: Int }
    /// The task arguments the send card shows, for the edition they were made from. Cleared on every edit and every
    /// way out (Back, Close, Discard, a new recording, the 15 minutes running out), so nothing waits to be sent.
    struct PreparedSend { let edition: Edition; let arguments: [String: Any] }
    private(set) var prepared: PreparedSend?
    private var edits = 0
    /// The result as it is now, for a send card being prepared.
    var edition: Edition? { result.map { Edition(result: $0.id, edits: edits) } }
    /// The dictation key's hands-free press (its own key, fn + Space, or the island's Pen) keeps the pen on until the
    /// next one; a held key only while held.
    private(set) var penLatched = false
    private(set) var displayName: String?
    /// The recorded display's width in points, so ink drawn into a frame is as wide as it looked.
    private var displayWidth: CGFloat = 1512
    private var appName: String?
    private var recorder: AnnotateFrameRecorder?
    private var screen: AnnotateScreenSource?
    private var microphone: CaptureInput?
    private var track: MeetingTrack?
    private var transcriber: MeetingTranscriber?
    private(set) var ink: AnnotateInkSurface?
    private var timer: Timer?
    private var work: Task<Void, Never>?
    /// The screen and microphone being opened: cancelled when the recording ends before they are.
    private var starting: [Task<Void, Never>] = []
    private var generation = UUID()
    private var shownAt: Date?

    init(environment: AnnotateEnvironment) { self.environment = environment }

    var isRecording: Bool { phase == .recording }
    /// Annotate has the island: recording, writing it up, or a result (or failure) on screen.
    var isActive: Bool { phase != .idle }
    var pen: Bool { ink?.pen ?? false }
    var elapsed: Double { startedAt.map { environment.now().timeIntervalSince($0) } ?? 0 }

    // MARK: Recording

    /// Starts a recording of the display under the pointer. Nothing is captured before this.
    /// Records `chosen`, the display an approval named, or the one under the pointer.
    func start(on chosen: (id: CGDirectDisplayID, screen: NSScreen?)? = nil) {
        guard phase == .idle || phase == .failed || phase == .ready || phase == .confirm else { return }
        guard settings().enabled else { return }
        // A result still on screen, its send card too, is closed (and dropped) by a new recording.
        clear()
        guard environment.screenAllowed() else {
            // The first time, macOS asks; after that the person turns it on in System Settings.
            environment.requestScreen()
            fail("screen_permission"); return
        }
        let began = environment.now(), current = UUID()
        generation = current
        startedAt = began; maxSeconds = settings().maxSeconds; strokes = []; failure = nil; message = nil; penLatched = false
        appName = environment.frontmostApp()
        phase = .recording
        let recorder = AnnotateFrameRecorder()
        self.recorder = recorder
        let transcriber = MeetingTranscriber(transcribe: environment.transcribe, busy: environment.busy)
        self.transcriber = transcriber
        let hand: @Sendable (MeetingSegment) -> Void = { [weak self] segment in
            Task { @MainActor [weak self] in
                guard let self, self.generation == current else { return }
                self.transcriber?.add(segment)
            }
        }
        let track = MeetingTrack(speaker: "you", began: began, keepsAudio: false, emit: hand)
        self.track = track
        let display = chosen ?? environment.display()
        displayWidth = display.screen?.frame.width ?? 1512
        let ink = environment.openInk(display.screen) { [weak self] in self?.elapsed ?? 0 }
        ink?.onStroke = { [weak self] stroke in self?.addStroke(stroke) }
        self.ink = ink
        startTimer(every: 0.5)
        Self.log.info("annotate recording")
        onChange?()
        let isCurrent: @MainActor () -> Bool = { [weak self] in self?.generation == current && self?.phase == .recording }
        let screenStart = Task { [weak self] in
            guard let self else { return }
            do {
                let source = try await self.environment.openScreen(display.id, recorder, began, isCurrent)
                guard isCurrent() else { await source.stop(); return }
                self.screen = source; self.displayName = source.displayName
                // The screen stopped by itself: the recording ends there and is written up, rather than going on
                // "annotating" with the microphone open and no pictures arriving.
                source.whenEnded { [weak self, weak source] in
                    Task { @MainActor in
                        guard let self, let source, self.screen === source, self.phase == .recording else { return }
                        Self.log.info("annotate screen ended by itself; stopping")
                        self.stop()
                    }
                }
                self.onChange?()
            } catch {
                guard self.generation == current, self.phase == .recording else { return }
                Self.log.error("annotate screen failed: \(String(describing: error), privacy: .public)")
                self.abandon(); self.fail("screen_failed")
            }
        }
        let microphoneStart = Task { [weak self] in
            guard let self else { return }
            do {
                let input = try await self.environment.openMicrophone()
                guard !Task.isCancelled, isCurrent() else { AudioGraphQueue.shared.async { input.stop() }; return }
                self.microphone = input
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                    AudioGraphQueue.shared.async {
                        do { try input.start { buffer in track.append(buffer) }; done.resume() } catch { done.resume(throwing: error) }
                    }
                }
            } catch {
                // Without the microphone the drawing still counts: the result has pictures and no words.
                Self.log.error("annotate microphone failed: \(String(describing: error), privacy: .public)")
            }
        }
        starting = [screenStart, microphoneStart]
    }

    /// The screen and microphone still opening are told to stop: what they open after this is closed again.
    private func cancelStarting() {
        starting.forEach { $0.cancel() }; starting = []
    }

    /// A finished stroke from the ink window (or a test).
    func addStroke(_ stroke: InkStroke) {
        guard phase == .recording, !stroke.points.isEmpty else { return }
        strokes.append(stroke)
        recorder?.wantInk()
        onChange?()
    }

    /// The pen from the island's button, or the dictation key held or toggled while annotating.
    func setPen(_ on: Bool) {
        guard phase == .recording, let ink, ink.pen != on else { return }
        ink.setPen(on)
        onChange?()
    }

    /// The pen stays on (or off) until the next hands-free press: the island's Pen and the dictation key's hands-free
    /// press.
    func latchPen(_ on: Bool) {
        guard phase == .recording else { return }
        penLatched = on; setPen(on)
    }

    /// The hotkey actions while Annotate has the island. Recording, the dictation key is the pen: held, it draws until
    /// let go; its hands-free press (its own key, fn + Space after fn, or a second tap) turns the pen on or off. Other
    /// keys rest (the narration is already being recorded). Returns whether Annotate took the action.
    func takesKey(_ action: NativeHotkeyAction) -> Bool {
        guard isActive else { return false }
        switch action {
        case .start(let mode, let persistent):
            guard isRecording, mode == .dictation else { return true }
            if persistent { latchPen(!penLatched) } else { setPen(true) }
        case .promoteToPersistent(let mode), .replaceWithPersistent(let mode):
            // The key held a moment ago put the pen down; the chord (or the second tap) keeps it there, or, when it
            // was already kept down, lifts it.
            if isRecording, mode == .dictation { latchPen(!penLatched) }
        case .stop, .cancelRecording:
            if isRecording, pen, !penLatched { setPen(false) }
        default: return false
        }
        return true
    }

    /// Speech given straight to the recording (tests feed a file's samples here instead of the microphone).
    func feed(samples: [Float]) { track?.append(samples: samples) }

    /// The timer's beat (every half second while recording, every second after): the length limit and how long a
    /// result or failure stays.
    func tick() {
        let now = environment.now()
        switch phase {
        case .recording:
            if let startedAt, now.timeIntervalSince(startedAt) >= maxSeconds { stop() }
            else if !settings().enabled { discard() }
        case .ready, .confirm:
            if let shownAt, now.timeIntervalSince(shownAt) >= Self.readyTimeout { close() }
        case .failed:
            if let shownAt, now.timeIntervalSince(shownAt) >= Self.failureShown { close() }
        default: break
        }
    }

    /// Stops recording and writes it up: the narration's last words are transcribed, frames picked, ink drawn in.
    func stop() {
        guard phase == .recording, let startedAt, let transcriber, let track, let recorder else { return }
        let ended = environment.now(), current = generation
        let duration = max(0, ended.timeIntervalSince(startedAt))
        phase = .processing
        let microphone = microphone, screen = screen, strokes = strokes, color = environment.inkColor(), displayWidth = displayWidth
        self.microphone = nil; self.screen = nil
        cancelStarting()
        ink?.close(); ink = nil
        onChange?()
        Self.log.info("annotate stopped after \(Int(duration), privacy: .public) s")
        work = Task { [weak self] in
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                AudioGraphQueue.shared.async { microphone?.stop(); done.resume() }
            }
            await screen?.stop()
            if let last = await track.finish() { transcriber.add(last) }
            await transcriber.drain()
            guard let self, self.generation == current else { return }
            let turns = MeetingTranscript.merge(transcriber.turns)
            let kept = recorder.finish()
            // Rendering the pictures and writing from the transcript have no dependency on each other.
            async let written: (text: String, engine: String)? = turns.isEmpty ? nil : self.environment.summarize(turns)
            let frames = await Task.detached(priority: .userInitiated) {
                AnnotateController.frames(kept: kept, strokes: strokes, turns: turns, duration: duration, color: color, displayWidth: displayWidth)
            }.value
            guard self.generation == current else { return }
            if frames.isEmpty && turns.isEmpty && strokes.isEmpty { self.clearCapture(); self.fail("nothing"); return }
            let summarized = turns.isEmpty ? await self.environment.summarize(turns) : await written
            guard self.generation == current else { return }
            let summary = summarized ?? (AnnotationResult.plainSummary(turns, strokes: strokes.count, frames: frames.count), "words")
            self.result = AnnotationResult(duration: duration, frames: frames, turns: turns, summary: summary.text, summaryEngine: summary.engine,
                                           appName: self.appName, displayName: self.displayName, strokes: strokes.count)
            self.clearCapture()
            self.phase = .ready; self.shownAt = self.environment.now()
            self.onChange?()
        }
    }

    /// The frames that go out: picked from what was kept, ink drawn in, scaled for sending, with thumbnails.
    nonisolated static func frames(kept: [KeptFrame], strokes: [InkStroke], turns: [MeetingTurn], duration: Double, color: CGColor,
                                   displayWidth: CGFloat = 1512, selector: KeyframeSelector = KeyframeSelector()) -> [AnnotationFrame] {
        guard !kept.isEmpty else { return [] }
        let picks = selector.select(frames: kept.map { ($0.time, $0.change) }, marks: InkTiming.marks(strokes),
                                    speech: turns.map { ($0.start, $0.end) }, duration: duration)
        var used = Set<Int>()
        var result: [AnnotationFrame] = []
        for pick in picks {
            // A mark's frame is the one kept when the pen lifted (FrameKeeper.wantInk), at or after the mark's end.
            let target = pick.reason == .ink ? pick.time - selector.inkDelay : pick.time
            guard let index = nearest(kept, to: target, after: pick.reason == .ink), used.insert(index).inserted else { continue }
            let frame = kept[index]
            guard let image = InkCompositor.image(frame.jpeg) else { continue }
            // Drawn at the time of the picked moment: a mark just finished is in it even if the frame came a moment later.
            let at = max(frame.time, pick.time)
            // The line as wide in the picture as it looked on the display.
            let scale = CGFloat(image.width) / max(1, displayWidth)
            guard let drawn = InkCompositor.composite(image, strokes: InkTiming.inFrame(strokes, at: at), color: color, scale: scale),
                  let jpeg = InkCompositor.jpeg(drawn, longSide: AnnotationFrame.longSide, quality: 0.78),
                  let thumbnail = InkCompositor.jpeg(drawn, longSide: AnnotationFrame.thumbnailSide, quality: 0.65) else { continue }
            result.append(AnnotationFrame(id: UUID().uuidString, time: frame.time, reason: pick.reason, jpeg: jpeg, thumbnail: thumbnail))
        }
        return result.sorted { $0.time < $1.time }
    }

    /// The kept frame for a moment: for a mark, the first one at or after it (the pen had lifted); otherwise the closest.
    nonisolated static func nearest(_ frames: [KeptFrame], to time: Double, after: Bool) -> Int? {
        if after, let index = frames.indices.filter({ frames[$0].time >= time - 0.05 }).min(by: { frames[$0].time < frames[$1].time }),
           frames[index].time - time <= 3 { return index }
        return frames.indices.min { abs(frames[$0].time - time) < abs(frames[$1].time - time) }
    }

    // MARK: Ending

    /// Esc or Discard while recording, or Close on a result: nothing is kept.
    func discard() {
        switch phase {
        case .recording:
            abandon()
            Self.log.info("annotate discarded")
            onChange?()
        case .processing, .ready, .confirm, .failed: close()
        case .idle: break
        }
    }

    /// Stops every input and drops what was captured.
    private func abandon() {
        generation = UUID()
        cancelStarting()
        let microphone = microphone, screen = screen
        AudioGraphQueue.shared.async { microphone?.stop() }
        if let screen { Task { await screen.stop() } }
        recorder?.discard()
        Task { [track] in _ = await track?.finish() }
        transcriber?.cancel()
        timer?.invalidate(); timer = nil
        ink?.close(); ink = nil
        self.microphone = nil; self.screen = nil; recorder = nil; self.track = nil; transcriber = nil
        strokes = []; phase = .idle; startedAt = nil; penLatched = false; prepared = nil
    }

    /// The inputs are gone; a result or failure that follows closes by itself after a while (tick).
    private func clearCapture() {
        ink?.close(); ink = nil
        microphone = nil; screen = nil; recorder = nil; track = nil; transcriber = nil
        startTimer(every: 1)
    }

    private func startTimer(every seconds: TimeInterval) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    }

    /// The result (or failure) leaves the island, and its frames leave memory.
    func close() {
        work?.cancel(); work = nil
        generation = UUID()
        cancelStarting()
        timer?.invalidate(); timer = nil
        ink?.close(); ink = nil
        recorder?.discard(); transcriber?.cancel()
        microphone = nil; screen = nil; recorder = nil; track = nil; transcriber = nil
        result = nil; confirmation = nil; prepared = nil; failure = nil; message = nil; messageDetail = nil; noteID = nil
        strokes = []; startedAt = nil; displayName = nil; shownAt = nil; penLatched = false
        phase = .idle
        onChange?()
    }

    private func clear() {
        if phase != .idle { close() }
    }

    private func fail(_ reason: String) {
        failure = reason; phase = .failed; shownAt = environment.now()
        startTimer(every: 1)
        onChange?()
    }

    // MARK: The result

    /// Takes one frame out of the result before it goes anywhere.
    func removeFrame(_ id: String) throws {
        guard phase == .ready || phase == .confirm, var result else { throw LocalCommandError(message: "There's no annotation open.", kind: "annotate", code: "no_result") }
        guard result.frames.contains(where: { $0.id == id }) else { throw LocalCommandError(message: "That frame isn't in this annotation.", kind: "annotate", code: "invalid") }
        result.frames.removeAll { $0.id == id }
        // What travels changed: whatever was prepared to go can't go any more, until the card is made again.
        self.result = result; edits += 1; prepared = nil; revision += 1
        onChange?()
    }

    /// The send card: shown with its preview, and the arguments it sends, if they were made from the result as it is
    /// now. Returns false (and changes nothing) for a preparation the result changed under.
    @discardableResult
    func confirm(_ preview: [String: Any], arguments: [String: Any], for prepared: Edition) -> Bool {
        guard phase == .ready || phase == .confirm, let current = edition, prepared == current else { return false }
        confirmation = preview; self.prepared = PreparedSend(edition: current, arguments: arguments)
        phase = .confirm; message = nil; messageDetail = nil; revision += 1
        onChange?()
        return true
    }
    func back() {
        guard phase == .confirm else { return }
        confirmation = nil; prepared = nil; phase = .ready; revision += 1
        onChange?()
    }

    /// Send: the prepared arguments, once, if the card the person answered (`result`, `revision`) is the one on screen
    /// and they were made from the result as it is now; nil otherwise.
    func takePrepared(result id: String?, revision shown: Int?) -> [String: Any]? {
        guard phase == .confirm, let prepared, let current = edition, prepared.edition == current,
              id == current.result.uuidString, shown == revision else { return nil }
        self.prepared = nil
        return prepared.arguments
    }

    /// After an action on the result: what the card says ("copied", "saved", "send_failed", "save_failed").
    func report(_ value: String, detail: String? = nil, note: String? = nil) {
        guard phase == .ready || phase == .confirm else { return }
        message = value; messageDetail = detail
        if let note { noteID = note }
        if phase == .confirm, value == "send_failed" { phase = .ready; confirmation = nil; prepared = nil }
        shownAt = environment.now(); revision += 1
        onChange?()
    }

    // MARK: What the pages see

    /// The island's view (the overlay snapshot's `annotate`), or nil when Annotate isn't on screen. The frames
    /// themselves are fetched with `annotate_result`, not pushed with every snapshot.
    var snapshot: [String: Any]? {
        guard phase != .idle else { return nil }
        var value: [String: Any] = ["state": phase.rawValue, "revision": revision]
        if let startedAt { value["startedAtMs"] = Int64((startedAt.timeIntervalSince1970 * 1000).rounded()) }
        value["maxMs"] = Int(maxSeconds * 1000)
        if phase == .recording {
            value["pen"] = pen; value["strokes"] = strokes.count
            if let transcriber { value["pieces"] = transcriber.turns.count }
        }
        if let displayName { value["display"] = displayName }
        if let result { value["resultId"] = result.id.uuidString; value["frames"] = result.frames.count; value["durationMs"] = Int((result.duration * 1000).rounded()) }
        if let failure { value["failure"] = failure }
        if let message { value["message"] = message }
        if let messageDetail { value["detail"] = messageDetail }
        if let noteID { value["noteId"] = noteID }
        return value
    }
}

// MARK: Frames kept with a note

/// An annotation saved to Notes keeps its frames beside the note, sealed with the History key, in
/// `Annotations/<id>.enc` in Sayzen's data folder. Deleting the note deletes them.
struct AnnotationFrameStore {
    let directory: URL
    let key: () throws -> SymmetricKey?

    var folder: URL { directory.appendingPathComponent("Annotations", isDirectory: true) }

    static func valid(_ name: String) -> Bool {
        name == URL(fileURLWithPath: name).lastPathComponent && name.hasSuffix(".enc") && UUID(uuidString: String(name.dropLast(4))) != nil
    }

    /// Seals the frames (JPEG, with their times and reasons); returns the file's name.
    func save(_ frames: [AnnotationFrame]) throws -> String {
        guard let sealing = try key() else { throw StorageError.invalidKey }
        let value = frames.map { ["id": $0.id, "time": $0.time, "reason": $0.reason.rawValue, "jpeg": $0.jpeg.base64EncodedString(),
                                  "thumbnail": $0.thumbnail.base64EncodedString()] as [String: Any] }
        let data = try JSONSerialization.data(withJSONObject: value)
        guard let sealed = try AES.GCM.seal(data, using: sealing).combined else { throw StorageError.corruptHistory }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = UUID().uuidString + ".enc", url = folder.appendingPathComponent(name)
        try sealed.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return name
    }

    /// The frames of a saved annotation, opened.
    func load(_ name: String) throws -> [AnnotationFrame] {
        guard Self.valid(name), let sealing = try key() else { throw StorageError.invalidKey }
        let data = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: folder.appendingPathComponent(name))), using: sealing)
        let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let id = row["id"] as? String, let time = row["time"] as? Double, let jpeg = (row["jpeg"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let thumbnail = (row["thumbnail"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return nil }
            return AnnotationFrame(id: id, time: time, reason: Keyframe.Reason(rawValue: row["reason"] as? String ?? "") ?? .change, jpeg: jpeg, thumbnail: thumbnail)
        }
    }

    func remove(_ name: String) {
        guard Self.valid(name) else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
    }
}
