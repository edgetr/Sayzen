import AppKit
import CoreGraphics

/// A conversation the island doesn't show: Home's typed chat, or Sayzen working on its own (a schedule, the pulse).
@MainActor final class QuietConversationHost: ConversationHost {
    private weak var coordinator: WebCoordinator?
    let kind: AssistantConversation.Kind
    /// Whether its turns are kept in History (Home's chat and schedules are; the pulse's looks aren't).
    let records: Bool
    /// The conversation ended (with or without a turn): how a run Sayzen waits on learns it is over.
    var onEnded: (() -> Void)?
    init(coordinator: WebCoordinator, kind: AssistantConversation.Kind, records: Bool) {
        self.coordinator = coordinator; self.kind = kind; self.records = records
    }
    func conversationTranscribe(_ url: URL) async throws -> String { throw CancellationError() }
    func conversationRespond(system: String, systemContext: String, messages: [[String: Any]], tools: [[String: Any]],
                             onText: @escaping @MainActor (String) -> Void, onTool: @escaping @MainActor ([String: Any]) -> Void,
                             execute: @escaping @MainActor (String, [String: Any]) async -> String) async throws -> String {
        guard let coordinator else { throw CancellationError() }
        if kind == .typed { coordinator.assistantTasks.expirePersonalResults() }
        return try await coordinator.model.conversationReply(system: kind == .typed ? system + "\n\n" + AssistantTasks.instructions + MacControl.instructions(for: tools) : system, systemContext: systemContext, messages: messages, tools: tools, onText: onText, onTool: onTool, execute: execute)
    }
    func conversationTools() async -> [[String: Any]] { await coordinator?.quietTools(kind: kind) ?? [] }
    func conversationExecute(name: String, arguments: [String: Any], conversation: UUID, turn: UUID) async -> String {
        await coordinator?.quietExecute(kind: kind, name: name, arguments: arguments, conversation: conversation, turn: turn) ?? "Error: Sayzen is closing."
    }
    func conversationContext(conversation: UUID) -> String { coordinator?.conversationContext(conversation: conversation) ?? "" }
    func conversationRecord(conversation: UUID, said: String, reply: String, error: String?, audio: [Float], tools: [[String: Any]]) {
        guard records else { return }
        coordinator?.conversationRecord(conversation: conversation, said: said, reply: reply, error: error, audio: audio, tools: tools)
    }
    func conversationChanged() { coordinator?.homeChanged() }
    func conversationEnded() { onEnded?(); coordinator?.homeChanged() }
}

extension WebCoordinator: AutonomyHost {
    /// Starts Sayzen's own work once the app is up.
    func startAutonomy() {
        // The agents' sign-in status, so a chosen agent can run the pulse and schedules from launch.
        Task { [weak self] in _ = await self?.agents.quietRunners() }
        autonomy.host = self
        autonomy.pulseMinutes = { [weak self] in
            let value = self?.backend.settings["pulse_minutes"] as? Double ?? 60
            return AssistantAutonomy.pulseChoices.contains(value) ? value : 60
        }
        autonomy.idleSeconds = { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) }
        autonomy.registerTool(on: mcp)
        speech.onChange = { [weak self] in
            self?.homeChanged()
            // "Hey Sayzen" listens again once the moment after speech has passed.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self?.scheduleSynchronization() }
        }
        if model.allowsSystemIntegration { autonomy.start() }
    }

    // MARK: AutonomyHost

    /// Sayzen's own key, or a connected agent picked to run its work (which needs no key of Sayzen's).
    var autonomyHasProvider: Bool { model.providerHasKey(model.assistantModel().provider) || quietAgent != nil }
    /// The agent picked in Settings › Assistant › Runs with, while it's connected and signed in: the same test decides
    /// whether Sayzen's own work can run at all and where it runs, so a schedule is never taken by a runner that
    /// then can't run it.
    var quietAgent: String? {
        let runner = backend.settings["pulse_runner"] as? String ?? "sayzen"
        return AgentRuntime.quietModels[runner] != nil && agents.isConnected(runner) && agents.agentStatus(runner) == "ready" ? runner : nil
    }

    var autonomyMayInterrupt: Bool {
        !listeningConditions.screenLocked && !listeningConditions.screensAsleep && !model.phase.isBusy && !model.voiceSession.capturing
            && conversation?.isActive != true
    }

    func autonomyPulseContext() async -> String {
        var lines = ["Write in English."]
        if let value = try? await agents.runTask(arguments: ["op": "status"], sessionID: nil), let tasks = value["tasks"] as? [[String: Any]], !tasks.isEmpty {
            lines.append("Coding tasks (running, then the latest finished): " + WebSurface.json(tasks))
        } else { lines.append("Coding tasks: none.") }
        return lines.joined(separator: "\n")
    }

    func autonomyRun(kind: AssistantConversation.Kind, prompt: String, context: String, record: Bool) async -> (reply: String, error: String?) {
        // A developer's connected agent, when they picked one and it's still connected; Sayzen itself otherwise.
        if kind == .pulse || kind == .scheduled, let runner = quietAgent {
            let instructions = AssistantConversation.system(for: kind) + "\n\n" + AgentRuntime.quietInstructions(agent: runner)
            let full = instructions + "\n\n" + conversationContext(conversation: UUID()) + (context.isEmpty ? "" : "\n\n" + context) + "\n\n" + prompt
            var outcome: (reply: String, error: String?)
            do { outcome = (try await agents.quietRun(agent: runner, prompt: full, timeout: kind == .pulse ? 300 : 900), nil) }
            catch { outcome = ("", quietFailure(error, agent: runner)) }
            // A schedule's run is kept in History like Sayzen's own: what it was asked and what came back.
            if record { conversationRecord(conversation: UUID(), said: prompt, reply: outcome.reply, error: outcome.error, audio: [], tools: []) }
            return outcome
        }
        let host = QuietConversationHost(coordinator: self, kind: kind, records: record)
        let run = AssistantConversation(host: host, timing: .init(settle: .zero, silence: .seconds(3_600), linger: .zero), listens: false, kind: kind)
        run.extraContext = context
        quietRuns[run.id] = run
        defer { quietRuns[run.id] = nil; run.dismiss(); withExtendedLifetime(host) {} }
        // However the run ends (its answer, an error, the conversation closing, or taking too long), it returns once,
        // so Sayzen's own work is never left "running".
        return await withCheckedContinuation { continuation in
            var resumed = false
            let finish: (String, String?) -> Void = { reply, error in
                guard !resumed else { return }; resumed = true
                continuation.resume(returning: (reply, error))
            }
            host.onEnded = { finish("", "It ended without an answer.") }
            let limit = Task { [weak run] in
                try? await Task.sleep(for: .seconds(15 * 60))
                guard !Task.isCancelled else { return }
                finish("", "It took more than 15 minutes, so Sayzen stopped it.")
                run?.dismiss()
            }
            run.onTurnFinished = { turn, error in limit.cancel(); finish(turn.reply, error) }
            run.pendingRequest = prompt
            Task {
                do { try await run.start(selection: .system) }
                catch { limit.cancel(); finish("", error.localizedDescription) }
            }
        }
    }

    /// An agent run's failure in the person's language (menu.json quiet_run.*).
    private func quietFailure(_ error: Error, agent: String) -> String {
        let words = MenuStrings(language: MenuStrings.language(setting: backend.settings["ui_language"] as? String))
        let name = agent == "claude" ? "Claude Code" : "Codex"
        let code = (error as? AgentRuntimeError)?.code ?? "agent_failed"
        let key = ["not_connected", "timeout"].contains(code) ? code : "agent_failed"
        return words["quiet_run.\(key)", values: ["agent": name]]
    }

    func autonomyPresent(_ item: [String: Any]) { present(item, speaks: true) }

    /// Shows the notes that waited while the Mac was locked; only the newest is read aloud.
    func presentDeferredNotes() {
        guard !deferredNotes.isEmpty else { return }
        let notes = deferredNotes; deferredNotes.removeAll()
        for (index, item) in notes.enumerated() { present(item, speaks: index == notes.count - 1) }
    }

    private func present(_ item: [String: Any], speaks: Bool) {
        // Locked or asleep: nothing private shows or is said to the room; it waits until the person is back.
        if listeningConditions.screenLocked || listeningConditions.screensAsleep {
            deferredNotes.append(item); if deferredNotes.count > 10 { deferredNotes.removeFirst(deferredNotes.count - 10) }
            return
        }
        let text = item["text"] as? String ?? ""
        let outcome = item["outcome"] as? String ?? "done"
        var notice: [String: Any] = ["agent": "sayzen", "taskId": item["id"] as? String ?? UUID().uuidString, "line": text,
                                     "answer": text, "outcome": outcome == "failed" ? "error" : "finished",
                                     "source": item["kind"] ?? "pulse", "taskTitle": item["title"] ?? "", "quiet": outcome == "quiet"]
        if let icon = assets.applicationIcon(bundleIdentifier: Bundle.main.bundleIdentifier ?? "com.sayzen.mac") { notice["iconUrl"] = icon }
        if surfaceVisibility.commandEnabled {
            islandNotices.setAvailability(voiceBusy: model.phase != .idle, surfaceReady: surfaceVisibility.commandSurfaceReady(webviewReady: command.isReady))
            islandNotices.submit(notice)
            scheduleSynchronization()
        }
        if speaks, outcome != "quiet", backend.settings["speak_replies"] as? Bool == true, !text.isEmpty {
            // Never over the person: while they dictate or talk with Sayzen, it waits (the newest one) until they're done.
            deferredSpeech = (text, Date()); speakDeferredIfFree()
        }
    }

    func autonomyChanged() { homeChanged() }

    // MARK: Tools of quiet conversations

    /// What the pulse may use: it only looks (the person's notes too, never changing them). (Utilities can open apps,
    /// Mail among them; the time is in its context.)
    /// Connections' tools that only read and run without asking join these (Gmail, Google Calendar, Linear…).
    static let pulseTools: Set<String> = Set(["mcp__system__calendar", "mcp__system__reminders", "mcp__system__mail"]).union(NotesTools.readOnly)
    func pulseMayUse(_ name: String) -> Bool { Self.pulseTools.contains(name) || mcp.isQuietReadTool(name) }

    func quietTools(kind: AssistantConversation.Kind) async -> [[String: Any]] {
        if kind == .typed { return MacControl.direct(await conversationTools(), and: AssistantTasks.name) }
        let tools = await workerTools()
        return kind == .pulse ? tools.filter { pulseMayUse($0["name"] as? String ?? "") } : tools
    }

    /// Work nobody watches may look at the schedules and at how tasks are going, but not set up more work: what a run
    /// read (a mail, a page) could have asked for a schedule or a coding task of its own, and both tools run
    /// without asking.
    static func unattendedRefuses(_ name: String, arguments: [String: Any]) -> Bool {
        if name == "mcp__\(BuiltinServer.sayzen)__schedule" { return (arguments["op"] as? String ?? "list") != "list" }
        if name == AgentToolDefinition.name { return arguments["op"] as? String != "status" }
        return false
    }

    func quietExecute(kind: AssistantConversation.Kind, name: String, arguments: [String: Any], conversation: UUID, turn: UUID) async -> String {
        guard quietRuns[conversation] != nil || homeChat?.id == conversation else { return "Error: The conversation ended." }
        if kind == .pulse, !pulseMayUse(name) { return "Error: The pulse only looks; it can't use \(name)." }
        guard !Self.pictureTools.contains(name) else { return "Error: Pictures aren't available here." }
        var arguments = arguments.filter { !$0.key.hasPrefix("_") }
        // The pulse reads mail only while Mail is open; it never opens it.
        if kind == .pulse { arguments.removeValue(forKey: "open_mail") }
        if name == AgentToolDefinition.name {
            arguments.removeValue(forKey: "attach_image")
            arguments["_conversation"] = conversation.uuidString
            try? await agents.refreshProjectCatalogIfNeeded(arguments: arguments)
        }
        // Home's chat has the person at the window to answer approvals in the island; Sayzen's own work hasn't.
        let attended = kind == .typed
        if attended, name == AssistantTasks.name { arguments["_homeTurn"] = turn.uuidString }
        if !attended, Self.unattendedRefuses(name, arguments: arguments) { return "Error: " + (MCPRuntimeError.unattended.errorDescription ?? "") }
        if attended { attendedTurns.insert(turn) } else { mcp.unattendedOperations.insert(turn) }
        defer {
            if attended { attendedTurns.remove(turn) } else { mcp.unattendedOperations.remove(turn) }
            scheduleSynchronization()
        }
        do { return try await mcp.callTool(name: name, arguments: arguments, operationID: turn) }
        catch { return "Error: " + error.localizedDescription }
    }

    /// The live conversation with this id: the island's, Home's chat, or one of Sayzen's own runs.
    func conversationAsking(_ id: UUID) -> AssistantConversation? {
        if let conversation, conversation.id == id { return conversation }
        if let homeChat, homeChat.id == id { return homeChat }
        return quietRuns[id]
    }

    /// Shows Home's waiting approval in the island again, once nothing else is asking or speaking there.
    func showHomeApprovalAgain() {
        guard homeChatAwaitsApproval, model.phase == .idle, !mcp.hasPendingApproval(outside: attendedTurns) else { return }
        mcp.replayPendingApprovals(operationIDs: attendedTurns)
    }

    /// A Home chat tool is waiting for the person's answer in the island.
    var homeChatAwaitsApproval: Bool { attendedTurns.contains { mcp.hasPendingApproval(operationID: $0) } }

    // MARK: Home

    /// Home's chat: what was typed goes to the conversation (a new one if none is open).
    func homeChatSend(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed.count <= 32_000 else { throw LocalCommandError(message: "That message is too long.") }
        guard model.providerHasKey(model.assistantModel().provider) else { throw LocalCommandError(message: "Add an API key in Settings › AI to talk with Sayzen.", kind: "provider", code: "missing_key") }
        if let chat = homeChat, chat.isActive, !chat.dismissed {
            chat.receive(text: trimmed); homeChanged(); return
        }
        let host = QuietConversationHost(coordinator: self, kind: .typed, records: true)
        let chat = AssistantConversation(host: host, timing: .init(settle: .zero, silence: .seconds(24 * 3_600), linger: .seconds(24 * 3_600)), listens: false, kind: .typed)
        homeChatHost = host
        homeChat = chat
        chat.pendingRequest = trimmed
        Task { try? await chat.start(selection: .system) }
        homeChanged()
    }

    func homeChatNew() {
        if let chat = homeChat, let turn = chat.currentTurn { _ = mcp.cancelPendingApprovals(operationID: turn) }
        homeChat?.dismiss(); homeChat = nil; homeChatHost = nil
        homeChanged()
    }

    /// Everything Home shows of the assistant: the chat, what runs now, the schedules, the pulse and the feed.
    var homePayload: [String: Any] {
        var value = autonomy.payload
        let formatter = ISO8601DateFormatter()
        let completed = assistantTasks.items.compactMap { item -> [String: Any]? in
            guard let at = item.finishedAt, !item.reply.isEmpty else { return nil }
            return ["id": "task:" + item.id.uuidString, "kind": "task", "title": item.title, "text": item.retainedReply,
                    "outcome": item.status == "failed" ? "failed" : "done", "at": formatter.string(from: at), "read": true]
        }
        value["feed"] = completed + (value["feed"] as? [[String: Any]] ?? [])
        value["chat"] = homeChat.map(chatPayload) ?? NSNull()
        value["voice"] = conversation.flatMap { $0.dismissed ? nil : ["phase": $0.phase.rawValue, "thinking": $0.thinking, "reply": $0.reply,
                                                                       "heard": $0.heard.suffix(3).map(\.text).joined(separator: " ")] } ?? NSNull()
        value["speaking"] = speech.isSpeaking
        value["hasKey"] = model.providerHasKey(model.assistantModel().provider)
        // The pulse and schedules can also run in a connected agent, with no key of Sayzen's.
        value["canRunAlone"] = autonomyHasProvider
        value["approvalWaiting"] = homeChatAwaitsApproval
        return value
    }

    func chatPayload(_ chat: AssistantConversation) -> [String: Any] {
        var turns: [[String: Any]] = chat.turns.suffix(40).map { ["said": $0.said, "reply": $0.reply, "actions": $0.actions] }
        if chat.thinking {
            turns.append(["said": chat.currentSaid, "reply": chat.reply, "pending": true,
                          "steps": chat.steps.map { ["id": $0.id, "name": $0.name, "status": $0.status, "arguments": $0.arguments] }])
        }
        if !turns.isEmpty { turns[turns.count - 1]["results"] = assistantTasks.homeResults(for: chat.currentTurn) }
        return ["id": chat.id.uuidString, "turns": turns, "thinking": chat.thinking, "error": chat.failure as Any? ?? NSNull()]
    }

    /// Tells Home what changed, at most every 120 ms (a reply streams in many small pieces).
    func homeChanged() {
        guard !homeEmitScheduled else { return }
        homeEmitScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            self.homeEmitScheduled = false
            if self.main.isLoaded { self.main.emit("assistant-home-changed", self.homePayload) }
            // A Home chat approval needs the island, and its answer needs the island to go again.
            self.scheduleSynchronization()
        }
    }

    /// The menu bar's Look Now: the pulse's look, said even when nothing is new; without a key, Settings › AI opens.
    func pulseNowFromMenu() {
        guard autonomyHasProvider else { openScreen("settings/ai"); return }
        guard (try? autonomy.claim("pulse")) != nil else { return }
        Task { await autonomy.pulse(asked: true, claimed: true) }
    }

    // MARK: Speech

    /// The spoken conversation's reply, once the person has stopped speaking and nothing else records: a reply that
    /// started over their follow-up would make the conversation drop it as Sayzen's own voice.
    func speakPendingReply() {
        guard let pending = pendingReplySpeech else { return }
        guard let current = conversation, !current.dismissed, pending.turn == current.currentTurn else {
            pendingReplySpeech = nil
            return
        }
        guard !current.hasPendingInput, current.phase != .paused, !model.voiceSession.capturing, !model.phase.isBusy else { return }
        pendingReplySpeech = nil
        speak(pending.text)
    }

    /// Reads aloud what Sayzen said on its own once the microphone and conversations are free, checked right before.
    func speakDeferredIfFree() {
        guard let waiting = deferredSpeech, Self.maySpeakDeferred(busy: model.phase.isBusy, capturing: model.voiceSession.capturing,
                                                                  conversation: conversation?.isActive == true, meetingRecording: meetings?.isRecording == true) else { return }
        deferredSpeech = nil
        // Held back more than a few minutes, it is old news: it stays in the notch and Activity, unsaid.
        if Date().timeIntervalSince(waiting.at) < 300 { speak(waiting.text) }
    }

    /// A pulse or schedule announcement waits while Sayzen is busy with the person, and while a meeting records:
    /// read aloud then, it would go into the call and its recording.
    nonisolated static func maySpeakDeferred(busy: Bool, capturing: Bool, conversation: Bool, meetingRecording: Bool) -> Bool {
        !busy && !capturing && !conversation && !meetingRecording
    }

    /// Reads an answer aloud: only with Settings › Assistant's "Read answers aloud" on, and never to a locked Mac.
    func speak(_ text: String) {
        guard model.allowsSystemIntegration, backend.settings["speak_replies"] as? Bool == true,
              !listeningConditions.screenLocked, !listeningConditions.screensAsleep else { return }
        speech.speak(text, rate: backend.settings["speech_rate"] as? Double ?? 1)
    }

    /// How the model picks the language of its answer: the person's, English unless they use another.
    static let replyLanguage = "Reply in the language the user speaks or writes; English unless they use another."

    // MARK: Main window commands

    static let homeCommands: Set<String> = ["get_assistant_home", "assistant_chat_send", "assistant_chat_new", "save_assistant_schedule", "delete_assistant_schedule",
                                            "set_assistant_schedule_enabled", "run_assistant_schedule", "assistant_pulse_now", "assistant_feed_read",
                                            "assistant_feed_remove", "assistant_voice_toggle", "assistant_speak_stop", "assistant_speak_test"]

    func invokeHome(_ name: String, args: [String: Any], surface: WebSurface) async throws -> Any? {
        // Home's chat and schedules can start work and run tools: only the main window may.
        if name != "get_assistant_home", surface !== main { throw LocalCommandError(message: "This is done in the main window.", code: "forbidden") }
        switch name {
        case "get_assistant_home": return homePayload
        case "assistant_chat_send": try homeChatSend(args["text"] as? String ?? ""); return homePayload
        case "assistant_chat_new": homeChatNew(); return homePayload
        case "save_assistant_schedule":
            guard let schedule = args["schedule"] as? [String: Any] else { throw AssistantSchedule.invalid("A schedule is needed.") }
            return try autonomy.save(schedule).payload
        case "delete_assistant_schedule": try autonomy.remove(args["id"] as? String ?? ""); return nil
        case "set_assistant_schedule_enabled": try autonomy.setEnabled(args["id"] as? String ?? "", args["enabled"] as? Bool ?? true); return nil
        case "run_assistant_schedule":
            guard autonomyHasProvider else { throw LocalCommandError(message: "Add an API key in Settings › AI first.", kind: "provider", code: "missing_key") }
            let id = args["id"] as? String ?? ""
            try autonomy.claim(id)
            Task { await autonomy.run(scheduleID: id, claimed: true) }; return nil
        case "assistant_pulse_now":
            guard autonomyHasProvider else { throw LocalCommandError(message: "Add an API key in Settings › AI first.", kind: "provider", code: "missing_key") }
            try autonomy.claim("pulse")
            Task { await autonomy.pulse(asked: true, claimed: true) }; return nil
        case "assistant_feed_read": autonomy.markRead(); return nil
        case "assistant_feed_remove": autonomy.removeFeedItem(args["id"] as? String ?? ""); return nil
        case "assistant_voice_toggle": toggleConversation(); return nil
        case "assistant_speak_stop": speech.stop(); return nil
        case "assistant_speak_test":
            let text = (args["text"] as? String ?? "").prefix(300)
            speech.speak(String(text), rate: backend.settings["speech_rate"] as? Double ?? 1); return nil
        default: throw LocalCommandError(message: "Unknown command.", code: "unsupported")
        }
    }
}
