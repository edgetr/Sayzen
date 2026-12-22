import Foundation

/// What a hands-free conversation needs from the rest of Sayzen. WebCoordinator provides it; tests provide a script.
@MainActor protocol ConversationHost: AnyObject {
    /// Words in one utterance's audio, or an error when nothing was said.
    func conversationTranscribe(_ url: URL) async throws -> String
    /// The same from the audio in memory (16 kHz mono). Sayzen itself answers this one, so what is said in a
    /// conversation never touches the disk; a host that only reads files gets one, deleted once it has answered.
    func conversationTranscribe(samples: [Float]) async throws -> String
    /// One model turn: the reply, with the tools offered and run through `execute`. The model is told `system` then
    /// `systemContext`; changing context is attached to the newest message to preserve cached history.
    func conversationRespond(system: String, systemContext: String, messages: [[String: Any]], tools: [[String: Any]],
                             onText: @escaping @MainActor (String) -> Void, onTool: @escaping @MainActor ([String: Any]) -> Void,
                             execute: @escaping @MainActor (String, [String: Any]) async -> String) async throws -> String
    /// Every tool Sayzen offers right now (its own, the person's MCP servers and the agent tool).
    func conversationTools() async -> [[String: Any]]
    /// Runs one of those tools for this conversation.
    func conversationExecute(name: String, arguments: [String: Any], conversation: UUID, turn: UUID) async -> String
    /// What the model should know at each turn: the time, and the tasks this conversation started.
    func conversationContext(conversation: UUID) -> String
    /// Keeps a finished turn in History.
    func conversationRecord(conversation: UUID, said: String, reply: String, error: String?, audio: [Float], tools: [[String: Any]])
    func conversationChanged()
    func conversationEnded()
}

extension ConversationHost {
    func conversationTranscribe(samples: [Float]) async throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-said-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try WAVFile.write(samples, to: url)
        return try await conversationTranscribe(url)
    }
}

/// A hands-free conversation with the assistant: the microphone stays open, each thing said is transcribed on its
/// own, and what was said since the last reply goes to the model once the person has paused for a moment (so "rework
/// Volplane… don't do it" arrives as one thought). The model acts through its tools, starting background tasks for
/// coding work, and keeps listening until the person says they are done, presses Esc, or goes quiet.
@MainActor final class AssistantConversation {
    struct Timing: Sendable {
        /// After the last utterance ends (itself 0.9 s of quiet), how long to wait for more before acting.
        var settle: Duration = .milliseconds(1_200)
        /// Quiet that ends the conversation.
        var silence: Duration = .seconds(120)
        /// How long the finished conversation stays on screen before folding away.
        var linger: Duration = .seconds(45)
    }
    enum Phase: String { case listening, paused, finishing, ended }
    /// Who the conversation is with: the person speaking (the island), the person typing (Home's chat), or nobody,
    /// when Sayzen works on its own (a scheduled task, the pulse).
    enum Kind: String { case voice, typed, scheduled, pulse }
    struct Heard: Equatable { let id: UUID; var text: String; var pending: Bool }
    struct Step { let id: String; var name: String; var arguments: [String: Any]; var status: String; var result: String }
    struct Turn { var said: String; var reply: String; var actions: [String]; var context = "" }

    let id = UUID()
    let startedAt = Date()
    let kind: Kind
    /// Said to the model at every turn after the shared context: what a schedule is, what the pulse already told.
    var extraContext = ""
    /// Earlier turns carry the context they were answered with (stable, so the provider's cache holds). A note's chat
    /// sends the whole note as context every turn, so its earlier turns go without it.
    var historyKeepsContext = true
    /// Each finished turn, with its error if it failed: how work Sayzen does on its own learns its result.
    var onTurnFinished: ((Turn, String?) -> Void)?
    private(set) var phase: Phase = .listening
    private(set) var heard: [Heard] = []
    private(set) var steps: [Step] = []
    private(set) var reply = ""
    private(set) var speaking = false
    private(set) var thinking = false
    private(set) var turns: [Turn] = []
    private(set) var levels: [Float] = []
    private(set) var failure: String?
    /// What kind of failure, for the island to word it in the person's language (microphone, not_heard, missing_key);
    /// nil shows `failure` as it is (a provider's own message).
    private(set) var failureCode: String?
    private(set) var endedAt: Date?
    /// What the turn being answered was said in, for tools that pass the person's own words on.
    private(set) var currentSaid = ""

    private weak var host: ConversationHost?
    private let timing: Timing
    private let capture: ConversationCapture?
    private var transcription: Task<Void, Never>?
    private var transcriptions: [Task<Void, Never>] = []
    private var pendingTranscriptions = 0
    private var ready: [(id: UUID, text: String, audio: [Float], focus: ComputerFocus?)] = []
    private var settleTimer: Task<Void, Never>?
    private var silenceTimer: Task<Void, Never>?
    private var lingerTimer: Task<Void, Never>?
    private var turn: Task<Void, Never>?
    /// "That's all" was said: anything transcribed after it was said after it.
    private var stopPhraseHeard = false
    /// Listening has stopped and the microphone is handing over what was still being said.
    private var draining = false
    /// The operation of the turn running now (its tool approvals belong to it).
    private(set) var currentTurn: UUID?
    /// What was said with "Hey Sayzen": answered once the microphone is open, even if its first opening is replaced.
    /// A combined wake phrase was recognized *after* the person spoke. We have no
    /// trustworthy window for it. Never sample the desktop while waiting for a wake word.
    var pendingRequest: String?
    /// True while Sayzen itself speaks: the microphone hears its voice then, not the person's.
    var ignoresSpeech: () -> Bool = { false }
    var onSpokenStop: (() -> Void)?
    var onVoiceInterruption: (() -> Void)?
    var computerFocus: (() -> ComputerFocus?)?
    private var nextFocus: ComputerFocus?
    private(set) var turnFocus: ComputerFocus?
    typealias VoiceTurn = (operation: UUID, conversation: UUID, focus: ComputerFocus?)
    /// A final "enter" or "that's all" can leave a spoken request to answer after the
    /// microphone closes. Keep its voice context, but never its authority to operate a window.
    var voiceTurn: VoiceTurn? {
        guard kind == .voice, !dismissed, let currentTurn else { return nil }
        return (currentTurn, id, isListening ? turnFocus : nil)
    }
    var allowsSpeechInterruption: () -> Bool = { false }
    /// The utterance being heard began while Sayzen spoke.
    private var ownVoiceUtterance = false

    static let endToolName = "end_conversation"
    static let endTool: [String: Any] = [
        "name": endToolName,
        "description": "Stop listening: the user said they are done (\"that's all\", \"stop listening\", \"thanks, that's enough\"). Work already started keeps going. Give a one-line wrap-up in your reply.",
        "input_schema": ["type": "object", "properties": [:] as [String: Any]],
    ]

    /// `listens: false` takes no microphone (typed conversations and tests).
    init(host: ConversationHost, timing: Timing = .init(), listens: Bool = true, kind: Kind = .voice) {
        self.host = host; self.timing = timing; self.capture = listens && kind == .voice ? ConversationCapture() : nil; self.kind = kind
    }

    /// Opens the microphone and starts listening.
    func start(selection: MicrophoneSelection) async throws {
        guard let capture else { armSilence(); deliverPendingRequest(); return }
        capture.selection = selection
        capture.onLevels = { [weak self] levels in
            guard let self, self.phase == .listening else { return }
            self.levels = levels; self.host?.conversationChanged()
        }
        capture.onSpeechStarted = { [weak self] in self?.speechStarted() }
        capture.onDiscarded = { [weak self] in self?.speechDiscarded() }
        capture.onUtterance = { [weak self] utterance in self?.receive(utterance) }
        capture.onFailure = { [weak self] in self?.fail("The microphone stopped.", code: "microphone") }
        try await capture.open()
        armSilence()
        deliverPendingRequest()
    }

    private func deliverPendingRequest() {
        guard let text = pendingRequest, !text.isEmpty, phase == .listening else { return }
        pendingRequest = nil
        receive(text: text)
    }

    var isListening: Bool { phase == .listening }
    /// The person is mid-utterance, or the microphone is still handing over what they said as listening stopped:
    /// nothing Sayzen says may start now, or what they said would be dropped as Sayzen's own voice.
    var isTakingIn: Bool { speaking || draining }
    var hasPendingInput: Bool { isTakingIn || pendingTranscriptions > 0 || !ready.isEmpty }
    var isActive: Bool { phase != .ended }

    // MARK: What was said

    func speechStarted() {
        guard phase == .listening else { return }
        // Begun while Sayzen spoke: the utterance it starts is Sayzen's own voice, however long after it ends.
        let duringOutput = ignoresSpeech()
        ownVoiceUtterance = duringOutput && !allowsSpeechInterruption()
        if duringOutput && !ownVoiceUtterance { onSpokenStop?() }
        guard !ownVoiceUtterance else { return }
        onVoiceInterruption?()
        // An earlier sound may still be transcribing and turn out to be noise.
        // Bind each utterance separately, then use the earliest one we actually send.
        nextFocus = computerFocus?()
        speaking = true
        settleTimer?.cancel()
        armSilence()
        host?.conversationChanged()
    }

    /// Sound that started like speech but was too short to be (a cough, a click): the person isn't speaking.
    func speechDiscarded() {
        guard speaking else { return }
        speaking = false
        nextFocus = nil
        armSilence(); scheduleDispatch()
        host?.conversationChanged()
    }

    /// One utterance from the microphone: transcribed in the order it was said.
    func receive(_ utterance: UtteranceSegmenter.Utterance) {
        guard phase == .listening || (phase == .finishing || phase == .paused) && draining else { return }
        // Heard while Sayzen spoke, or begun then: its own voice, dropped rather than answered.
        let duringOutput = ownVoiceUtterance || (ignoresSpeech() && !allowsSpeechInterruption())
        ownVoiceUtterance = false
        speaking = false
        let focus = nextFocus
        nextFocus = nil
        if duringOutput { scheduleDispatch(); host?.conversationChanged(); return }
        let entry = Heard(id: UUID(), text: "", pending: true)
        heard.append(entry)
        if heard.count > 24 { heard.removeFirst(heard.count - 24) }
        pendingTranscriptions += 1
        let previous = transcription, samples = utterance.samples
        let work = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            var text = ""
            do {
                text = try await self.host?.conversationTranscribe(samples: samples) ?? ""
            } catch is CancellationError {
            } catch {
                // Said but not heard: the island says so rather than the words vanishing.
                self.failure = "That couldn't be heard: \(error.localizedDescription)"; self.failureCode = "not_heard"
            }
            guard !Task.isCancelled else { return }
            self.transcribed(entry.id, text: text, audio: samples, focus: focus)
        }
        transcription = work
        transcriptions.removeAll { $0.isCancelled }
        transcriptions.append(work); if transcriptions.count > 32 { transcriptions.removeFirst() }
        armSilence()
        host?.conversationChanged()
    }

    /// Text said, as if transcribed (typed input and tests).
    func receive(text: String) {
        guard phase == .listening else { return }
        speaking = false
        let entry = Heard(id: UUID(), text: "", pending: true)
        heard.append(entry); pendingTranscriptions += 1
        transcribed(entry.id, text: text, audio: [], focus: nil)
    }

    private func transcribed(_ id: UUID, text raw: String, audio: [Float], focus: ComputerFocus?) {
        pendingTranscriptions -= 1
        defer { finishIfDone() }
        guard !dismissed, phase != .ended else { return }
        if kind == .voice, StopPhrase.cancelsRequest(raw) {
            heard.removeAll { $0.id == id }
            onSpokenStop?()
            stopPhraseHeard = true
            // Bare Stop retracts work waiting for the pause, including an approval. "That's all"
            // and a final "enter" below still send what was said before them.
            ready.removeAll()
            settleTimer?.cancel()
            turn?.cancel()
            thinking = false
            stopListening(); host?.conversationChanged(); return
        }
        // Only speech is read as speech: what was typed, or a schedule's prompt, is sent as it is ("okay" included).
        let spoken = kind == .voice
        // A final spoken "enter" finishes listening, like letting go of the key: what came before it is still sent.
        let enter = spoken && !stopPhraseHeard && SpokenEnter.endsWithEnter(raw.trimmingCharacters(in: .whitespacesAndNewlines), lookalikes: false)
        defer { if enter { stopPhraseHeard = true; stopListening(); host?.conversationChanged() } }
        let text = spoken ? Self.cleaned(raw) : raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Still handled when it has scrolled out of the shown list (a long backlog): only its line is gone.
        let index = heard.firstIndex(where: { $0.id == id })
        guard !text.isEmpty, !(spoken && Self.isNoise(text, seconds: Double(audio.count) / 16_000)) else {
            if let index { heard.remove(at: index) }
            host?.conversationChanged(); scheduleDispatch(); return
        }
        if let index { heard[index].text = text; heard[index].pending = false }
        // Transcribed in order, so this was said after "that's all": not a request any more. What was said before it
        // may have been waiting for this transcription: it goes now.
        guard !stopPhraseHeard else { scheduleDispatch(); return }
        if spoken, StopPhrase.matches(text) {
            // "That's all": stop listening now; whatever was already said is still answered.
            stopPhraseHeard = true
            stopListening()
            host?.conversationChanged()
            return
        }
        ready.append((id, text, audio, focus))
        host?.conversationChanged()
        scheduleDispatch()
    }

    private func scheduleDispatch() {
        settleTimer?.cancel()
        guard !ready.isEmpty, !thinking, phase != .paused else { return }
        // Still speaking or still transcribing: the batch isn't complete yet.
        guard !speaking, !draining, pendingTranscriptions == 0 else { return }
        let wait = phase == .listening ? timing.settle : .zero
        settleTimer = Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard !Task.isCancelled else { return }
            self?.dispatch()
        }
    }

    // MARK: Turns

    private func dispatch() {
        guard !ready.isEmpty, !thinking, !dismissed, phase != .ended, phase != .paused, let host else { return }
        let batch = ready; ready.removeAll()
        let said = batch.map(\.text).joined(separator: " ")
        // Each utterance's audio, with a short gap between them, kept with the turn in History.
        let audio = batch.flatMap { $0.audio + [Float](repeating: 0, count: $0.audio.isEmpty ? 0 : 4_800) }
        thinking = true; reply = ""; steps.removeAll(); failure = nil; failureCode = nil; currentSaid = said
        let turnID = UUID()
        currentTurn = turnID
        turnFocus = batch.first?.focus
        host.conversationChanged()
        turn = Task { [weak self] in
            guard let self else { return }
            defer { if self.currentTurn == turnID { self.turnFocus = nil } }
            var actions: [String] = []
            var turnError: String?
            var sentContext = ""
            do {
                // Only a spoken conversation has listening to stop.
                let tools = await host.conversationTools() + (self.kind == .voice ? [Self.endTool] : [])
                try Task.checkCancellation()
                // The instructions stay the same; the time and the tasks, which change every turn, come after them.
                let system = Self.system(for: self.kind)
                let context = "\n\n" + host.conversationContext(conversation: self.id)
                    + (self.extraContext.isEmpty ? "" : "\n\n" + self.extraContext)
                sentContext = context
                let messages = self.messages(adding: said)
                let text = try await host.conversationRespond(system: system, systemContext: context, messages: messages, tools: tools,
                    onText: { [weak self] fragment in
                        guard let self, self.currentTurn == turnID, !Task.isCancelled else { return }
                        self.reply += fragment; self.host?.conversationChanged()
                    },
                    onTool: { [weak self] event in
                        guard let self, self.currentTurn == turnID, !Task.isCancelled else { return }
                        self.track(event)
                    },
                    execute: { [weak self] name, arguments in
                        guard let self, self.currentTurn == turnID, !Task.isCancelled else { return "Error: The conversation ended." }
                        if self.kind == .voice, name == Self.endToolName {
                            self.stopListening()
                            actions.append("stopped listening")
                            return "Listening has stopped. Work already started keeps going. Reply with a one-line wrap-up."
                        }
                        let result = await host.conversationExecute(name: name, arguments: arguments, conversation: self.id, turn: turnID)
                        // A later tool call can quote the private result. Keep local session
                        // events like stopping listening, but no provider-supplied action details.
                        if name == ComputerTool.name || !self.steps.contains(where: {
                            $0.name == ComputerTool.name || PersonalTools.privateMacActions.contains($0.name)
                        }) {
                            actions.append(Self.action(name: name, arguments: arguments, result: result))
                        }
                        // Kept on its step at once: closed before the provider reports it, the turn still saves what the
                        // tool returned (a task's id, so the task stays this conversation's).
                        if let index = self.steps.lastIndex(where: { $0.name == name && $0.status == "running" }) {
                            self.steps[index].status = result.hasPrefix("Error:") ? "error" : "completed"
                            self.steps[index].result = name == ComputerTool.name ? "" : String(result.prefix(128_000))
                        }
                        return result
                    })
                try Task.checkCancellation()
                self.reply = text
            } catch is CancellationError {
                // Closed mid-turn: what it already started (a task) is still saved, so it stays this conversation's.
                if self.currentTurn == turnID, !actions.isEmpty { self.record(said: said, audio: audio, error: nil) }
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.failure = error.localizedDescription; turnError = error.localizedDescription
                self.failureCode = (error as? LocalCommandError)?.code == "missing_key" ? "missing_key" : nil
                if self.reply.isEmpty { self.reply = "" }
            }
            guard !self.dismissed else {
                if !actions.isEmpty { self.record(said: said, audio: audio, error: turnError) }
                return
            }
            let notice = PersonalTools.privateReply(for: self.steps.map(\.name))
            self.turns.append(Turn(said: said, reply: notice ?? self.reply, actions: actions, context: sentContext))
            self.record(said: said, audio: audio, error: turnError)
            self.onTurnFinished?(Turn(said: said, reply: self.reply, actions: actions), turnError)
            self.thinking = false
            self.armSilence()
            self.scheduleDispatch()
            self.finishIfDone()
            host.conversationChanged()
        }
    }

    /// `error` is this turn's own failure (the provider's), not a notice shown meanwhile (a word not heard).
    private func record(said: String, audio: [Float], error: String?) {
        host?.conversationRecord(conversation: id, said: said, reply: reply, error: error, audio: audio,
                                 tools: steps.map { ["id": $0.id, "name": $0.name, "input": $0.arguments, "status": $0.status, "result": $0.result] })
    }

    /// The conversation so far: what was said and answered, with what each turn did, then what was just said.
    private func messages(adding said: String) -> [[String: Any]] {
        var messages: [[String: Any]] = []
        for turn in turns.suffix(20) {
            messages.append(["role": "user", "content": turn.context.isEmpty || !historyKeepsContext ? turn.said : turn.context + "\n\n" + turn.said])
            let actions = turn.actions.filter { !$0.hasPrefix("assistant_task ") }
            let done = actions.isEmpty ? "" : "\n\n(Done in this turn: " + actions.joined(separator: "; ") + ")"
            let answer = (turn.reply.isEmpty ? "…" : turn.reply) + done
            messages.append(["role": "assistant", "content": answer])
        }
        messages.append(["role": "user", "content": said])
        return messages
    }

    private func track(_ raw: [String: Any]) {
        let event = ComputerTool.redacted(raw)
        let id = event["id"] as? String ?? UUID().uuidString
        let status = event["status"] as? String ?? "running"
        let step = Step(id: id, name: event["name"] as? String ?? "", arguments: event["input"] as? [String: Any] ?? [:], status: status, result: String((event["result"] as? String ?? "").prefix(128_000)))
        if let index = steps.firstIndex(where: { $0.id == id }) { steps[index] = step } else { steps.append(step) }
        host?.conversationChanged()
    }

    // MARK: Ending

    /// Interrupt only the computer turn the person is talking over. Retain their request for
    /// corrections, with no window data or assumption that a pending edit finished.
    func interruptComputerTurn(_ owner: UUID) {
        guard kind == .voice, owner == currentTurn, thinking, !dismissed else { return }
        turn?.cancel()
        turn = nil
        turns.append(Turn(said: currentSaid, reply: ComputerError.interrupted.localizedDescription, actions: []))
        currentTurn = nil
        turnFocus = nil
        thinking = false
        reply = ComputerError.interrupted.localizedDescription
        steps.removeAll()
        host?.conversationChanged()
    }

    /// Stops listening. A turn already running, and what was already said, are still answered.
    func stopListening() {
        guard phase == .listening || phase == .paused else { return }
        let hearing = phase == .listening
        phase = .finishing
        speaking = false; levels = []
        silenceTimer?.cancel(); settleTimer?.cancel()
        if draining {
            // A pause's hand-over is still running (resumed and stopped quickly): it finishes this, with what it holds.
            scheduleDispatch()
        } else if hearing, let capture {
            // What was being said as listening stopped is still heard: the microphone hands it over first.
            draining = true
            Task { [weak self] in
                let last = await capture.drain()
                guard let self else { return }
                if let last { self.receive(last) }
                self.draining = false
                self.scheduleDispatch(); self.finishIfDone()
                self.host?.conversationChanged()
            }
        } else {
            capture?.close()
            // Said but not yet sent: send it now rather than waiting for a pause that will never come.
            scheduleDispatch()
        }
        finishIfDone()
        host?.conversationChanged()
    }

    /// Ends once listening has stopped and nothing is left: no transcription, nothing said waiting, no reply running.
    private func finishIfDone() {
        guard phase == .finishing, !draining, pendingTranscriptions == 0, ready.isEmpty, !thinking else { return }
        finish()
    }

    /// Esc: stop listening; a second Esc (or Close) while it finishes or once it has ended folds it away.
    func end() {
        if phase == .ended || phase == .finishing { dismiss(); return }
        stopListening()
    }

    private func finish() {
        guard phase != .ended else { return }
        capture?.close()
        phase = .ended; endedAt = Date(); speaking = false; thinking = false; levels = []
        silenceTimer?.cancel(); settleTimer?.cancel()
        lingerTimer = Task { [weak self, linger = timing.linger] in
            try? await Task.sleep(for: linger)
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
        host?.conversationChanged()
        host?.conversationEnded()
    }

    private(set) var dismissed = false
    func dismiss() {
        guard !dismissed else { return }
        dismissed = true; pendingRequest = nil
        nextFocus = nil; turnFocus = nil; computerFocus = nil
        if phase != .ended {
            capture?.close(); turn?.cancel(); draining = false
            for work in transcriptions { work.cancel() }
            transcriptions.removeAll(); ready.removeAll()
            phase = .ended; endedAt = Date()
        }
        lingerTimer?.cancel(); silenceTimer?.cancel(); settleTimer?.cancel()
        host?.conversationChanged()
    }

    private func fail(_ message: String, code: String = "microphone") {
        failure = message; failureCode = code
        stopListening()
    }

    private func armSilence() {
        silenceTimer?.cancel()
        guard phase == .listening else { return }
        silenceTimer = Task { [weak self, silence = timing.silence] in
            try? await Task.sleep(for: silence)
            guard !Task.isCancelled, let self, self.phase == .listening else { return }
            // Never in the middle of something: speech, a transcription or a reply restart the wait.
            if self.speaking || self.thinking || self.pendingTranscriptions > 0 { self.armSilence(); return }
            self.stopListening()
        }
    }

    /// A held question can interrupt a computer turn just like a spoken correction.
    /// Retire that turn before pausing so its cancellation cannot become a spoken answer.
    func pauseForRecording(cancelApprovals: (UUID) -> Void) {
        guard isListening else { return }
        onVoiceInterruption?()
        // Any other approval would be hidden behind the new question.
        if thinking, let currentTurn { cancelApprovals(currentTurn) }
        pause()
    }

    /// While the person dictates or holds the key for a single question, the conversation stops hearing them.
    func pause() {
        guard phase == .listening else { return }
        phase = .paused; speaking = false; levels = []
        silenceTimer?.cancel(); settleTimer?.cancel()
        // What was said just before the key went down is still heard: the microphone hands it over first (once: a
        // pause during a hand-over already under way leaves it to finish).
        if let capture, !draining {
            draining = true
            Task { [weak self] in
                let last = await capture.drain()
                guard let self else { return }
                if let last { self.receive(last) }
                self.draining = false
                // Stopped while it handed over: it can finish now.
                self.scheduleDispatch(); self.finishIfDone()
                self.host?.conversationChanged()
            }
        }
        host?.conversationChanged()
    }

    private var resumeSelection: MicrophoneSelection?
    private var resuming: Task<Void, Never>?

    func resume(selection: MicrophoneSelection) {
        guard phase == .paused else { return }
        phase = .listening
        // Several resumes close together (microphone changes) open the microphone once, the latest one.
        resumeSelection = selection
        guard resuming == nil else { host?.conversationChanged(); return }
        resuming = Task { [weak self] in
            guard let self else { return }
            // The pause's hand-over finishes first: reopening the microphone would drop it.
            while self.draining { try? await Task.sleep(for: .milliseconds(20)) }
            self.resuming = nil
            guard self.phase == .listening, let selection = self.resumeSelection else { return }
            do {
                try await self.start(selection: selection)
                self.scheduleDispatch()
            } catch is CancellationError {}
            catch { self.fail(error.localizedDescription) }
        }
        host?.conversationChanged()
    }

    // MARK: For the island

    var snapshot: [String: Any] {
        [
            "id": id.uuidString, "phase": phase.rawValue, "speaking": speaking, "thinking": thinking,
            "heard": heard.suffix(6).map { ["id": $0.id.uuidString, "text": $0.text, "pending": $0.pending] },
            "steps": steps.map { ["id": $0.id, "name": $0.name, "arguments": $0.arguments, "status": $0.status] },
            "reply": reply, "error": failure as Any? ?? NSNull(), "errorCode": failureCode as Any? ?? NSNull(), "levels": levels,
            "turns": turns.count,
        ]
    }

    // MARK: Words

    static func system(for kind: Kind) -> String {
        switch kind {
        case .voice: return system
        case .typed: return typed + "\n\n" + howToAct
        case .scheduled: return scheduled
        case .pulse: return pulse
        }
    }

    static let system = """
    You are Sayzen, in a hands-free voice conversation on the user's Mac. Each user message is what they said since your last reply, transcribed on this Mac; it can contain recognition mistakes, so read it for meaning. Your replies show in a small panel at the top of the screen: one or two short sentences, in the language the user speaks, unless they ask for detail. No Markdown headings.

    """ + howToAct + """

    - When the user says they are done ("that's all", "stop listening", "thanks, that's enough"), call end_conversation last, after checking any requested change. Reply with a one-line wrap-up of what is running or done.
    """

    static let typed = """
    You are Sayzen, the user's assistant on their Mac, in the chat on Sayzen's Home screen. The user types to you. Keep replies short and in the language the user writes in; use brief Markdown (bold, short lists, links) where it helps, never headings. Sayzen also works on its own: scheduled tasks and the pulse; a task can create, change and remove schedules for the user.
    """

    static let scheduled = """
    You are Sayzen, running a task the user scheduled, on their Mac. Nobody is watching while you work: do the task with your tools, completely and on your own, without asking questions. Then reply with the result for the user to read in a small panel at the top of the screen: the result itself, short (a few lines; a short list when there are several items), in the language the task is written in, no preamble, no Markdown headings. If something couldn't be done, say what and why in one line. Tools that ask for approval can't run here; never start, send, delete or buy anything the task didn't clearly ask for.
    """

    static let pulse = """
    You are Sayzen's pulse: every so often you look, on your own, at what the user might need to know right now, and only speak up when it's worth interrupting them. You decide what matters. Look with your tools where it's useful: upcoming meetings (mcp__system__calendar), reminders due (mcp__system__reminders), new important mail (mcp__system__mail, unread only, since the last pulse), and the coding tasks listed below. Other tools you have come from the user's connections (Gmail, Google Calendar, their work apps): look there too when it fits, the same way. Several things can matter at once; mention each briefly.

    Worth saying: a meeting starting within about 30 minutes (with its link or place), something overdue or due soon, mail that needs the user (a person writing to them directly, a deadline, a problem, a reply they're waiting for; not newsletters, receipts or notifications), a task that finished, failed or waits for them. Not worth saying: anything already told (listed below), routine mail, things far off.

    Only look, never change anything: don't send, start, stop, open or create anything. If nothing is worth interrupting the user for, reply with exactly QUIET and nothing else. Otherwise reply with what matters, at most three short lines, most important first, in the user's language (see below), no greeting, no Markdown headings.
    """

    static let howToAct = """
    How to act:
    - Answer questions about how to do something in words only. Carry out clear action requests directly. A quick action one of your tools here does, do now, in this turn; one request can take several steps in several apps. Longer work is a task. Several requests in one message: handle each, starting tasks together where they are independent.
    - Coding and changes inside a project (fix, build, refactor, review, write tests, update a site) are tasks too: give assistant_task the complete brief and name the project, and its worker hands the work to the user's coding agent. Never automate window controls through a script, shell command, task or agent.
    - Don't act on hedges or thinking aloud ("I think X needs some changes", "I'm not sure about Y"). Note them; if still unclear when the user finishes, ask once.
    - If the user takes something back ("don't do it", "never mind", "actually no"), don't do it. If you already started a task for it, stop it or, if they want its changes gone, update it to discard them.
    - A request too vague to brief well ("do some work in Sayzen"): ask one short question instead of guessing.
    - "How is X going?": answer in a sentence or two from the task lists that come with the message.
    - Never repeat something you already did in this conversation (see "Done in this turn").
    - "Every morning at 10, …", "remind me every Friday …", "each hour check …": start a task to create that schedule, saying when it runs and what to do each time. The schedule then runs on its own and shows its result in the notch.
    """

    private static func action(name: String, arguments: [String: Any], result: String) -> String {
        if name == ComputerTool.name { return result.hasPrefix("Error") ? "computer (failed)" : "computer" }
        let op = arguments["op"] as? String, project = arguments["project"] as? String, title = arguments["title"] as? String
        var parts = [name.replacingOccurrences(of: "mcp__sayzen__", with: "").replacingOccurrences(of: "mcp__system__", with: "").replacingOccurrences(of: "mcp__web__", with: "")]
        if let op { parts.append(op) }
        // Which action on the Mac, so a later turn doesn't repeat it.
        if MacControl.tools.contains(name) {
            parts += ["action", "name"].compactMap { (arguments[$0] as? String).map { String($0.prefix(80)) } }
        }
        if let title { parts.append("\"\(title.prefix(80))\"") }
        if let project { parts.append("in \(project)") }
        if let data = result.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let task = object["taskId"] as? String { parts.append("task \(task)") }
        if result.hasPrefix("Error") { parts.append("(failed)") }
        return parts.joined(separator: " ")
    }

    static func cleaned(_ text: String) -> String {
        SpokenEnter.stripping(text.trimmingCharacters(in: .whitespacesAndNewlines), lookalikes: false).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What Whisper writes for a cough or a breath ("Thank you.", "you"): dropped when the sound was short.
    static func isNoise(_ text: String, seconds: Double) -> Bool {
        let bare = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        let phantoms: Set<String> = ["you", "thank you", "thanks for watching", "bye", "okay", "hmm", "uh", "um"]
        return bare.isEmpty || (phantoms.contains(bare) && seconds < 1.2)
    }
}

/// Saying you're done: matched on its own, with politeness around it ("okay, that's all, thanks!"), so "that's all
/// I need for the email" is still a request. Anything less clear-cut is the model's call (end_conversation).
enum StopPhrase {
    /// Stop is local. Do not turn a cancellation into a new provider request.
    static func cancelsRequest(_ raw: String) -> Bool {
        let words = raw.lowercased().split { $0.isWhitespace || $0.isPunctuation }
        let stop = words.drop(while: { ["okay", "ok", "sayzen", "please"].contains($0) })
        return stop == ["stop"] || stop == ["stop", "listening"] || stop == ["stop", "please"]
    }

    static let phrases: Set<String> = [
        "stop listening", "you can stop listening", "stop listening to me", "you can stop listening to me", "that's all", "that is all", "that's it", "that's all for now", "that's it for now",
        "that's enough", "that'll be all", "we're done", "i'm done", "we're good", "all done",
    ]
    /// Words around the phrase that don't change it.
    static let fillers: Set<String> = ["ok", "okay", "alright", "so", "yeah", "yes", "well", "thanks", "thank", "you", "sayzen", "for", "now", "please"]
    static func matches(_ text: String) -> Bool {
        var words = text.lowercased().replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "'"))).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count <= 10 else { return false }
        while let first = words.first, fillers.contains(first), !phrases.contains(words.joined(separator: " ")) { words.removeFirst() }
        while let last = words.last, fillers.contains(last), !phrases.contains(words.joined(separator: " ")) { words.removeLast() }
        return phrases.contains(words.joined(separator: " "))
    }
}
