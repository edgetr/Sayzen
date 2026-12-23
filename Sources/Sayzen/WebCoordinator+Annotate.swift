import AppKit
import AVFoundation
import Foundation

// Annotate in the app: the controller (AnnotateSession.swift) wired to this Mac's screen, microphone, speech model,
// the island's buttons, the agents, the clipboard and Notes.
//
// Surfaces: starting, stopping and discarding come from the island, the main window (Settings › Annotate), the menu
// bar or the shortcut; everything done with a result (choosing frames, the send card, sending, copying, saving) only
// from the island, where the result and its approval are shown; Settings and a note's frames only from the main
// window.

extension WebCoordinator {
    static let annotateCommands: Set<String> = [
        "annotate_status", "annotate_start", "annotate_stop", "annotate_discard", "annotate_pen", "annotate_result",
        "annotate_prepare", "annotate_back", "annotate_send", "annotate_copy", "annotate_save_note", "annotate_remove_frame",
        "annotate_open_note", "annotate_note_frames",
    ]
    /// Commands the island alone sends: the result and its send card are shown only there.
    static let annotateIslandCommands: Set<String> = [
        "annotate_pen", "annotate_result", "annotate_prepare", "annotate_back", "annotate_send", "annotate_copy", "annotate_save_note",
        "annotate_remove_frame", "annotate_open_note",
    ]

    func startAnnotate() {
        let model = self.model
        let environment = AnnotateEnvironment(
            screenAllowed: { CGPreflightScreenCaptureAccess() },
            requestScreen: {
                // macOS asks once; after that the person turns it on in System Settings (Settings › Annotate says so).
                let asked = UserDefaults.standard.bool(forKey: "sayzen.screen-recording-requested")
                UserDefaults.standard.set(true, forKey: "sayzen.screen-recording-requested")
                if !CGRequestScreenCaptureAccess() && asked { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }
            },
            display: { AnnotateScreenStream.displayUnderPointer() },
            openScreen: { display, recorder, began, isCurrent in
                try await AnnotateScreenStream.start(displayID: display, recorder: recorder, began: began, isCurrent: isCurrent)
            },
            openMicrophone: { [weak self] in
                let selection = self?.backend.microphoneSelection ?? .system
                if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
                    guard await AVCaptureDevice.requestAccess(for: .audio) else { throw CaptureError.microphoneDenied }
                }
                return try await withCheckedThrowingContinuation { continuation in
                    AudioGraphQueue.shared.async {
                        do { continuation.resume(returning: try MicrophoneInputUnit.open(selection)) } catch { continuation.resume(throwing: error) }
                    }
                }
            },
            openInk: { [weak self] screen, clock in
                guard let screen else { return nil }
                return AnnotateInkWindow(screen: screen, color: NSColor(cgColor: self?.annotateInkColor ?? AnnotateEnvironment.defaultInk) ?? .systemGray, clock: clock)
            },
            transcribe: AnnotateEnvironment.narration(model),
            busy: { [weak self] in
                guard let self else { return true }
                return self.model.phase.isBusy || self.model.voiceSession.capturing
            },
            summarize: { [weak model] turns in
                guard let model, !turns.isEmpty else { return nil }
                let transcript = MeetingTranscript.text(turns, names: ("They", "They"))
                let prompt = "Transcript:\n<transcript>\n\(transcript.prefix(60_000))\n</transcript>"
                if let completion = model.meetingCompletion(),
                   let reply = try? await OnDeviceCleanup.withTimeout(seconds: 30, { try await completion.respond(AnnotationResult.summaryInstructions, prompt) }),
                   let text = MeetingSummarizer.cleaned(reply) { return (text, "provider") }
                let onDevice = model.onDeviceModel
                if onDevice.availability().available,
                   let reply = try? await OnDeviceCleanup.withTimeout(seconds: 30, { try await onDevice.respond(AnnotationResult.summaryInstructions, String(prompt.prefix(6_000)), 200) }),
                   let text = MeetingSummarizer.cleaned(reply) { return (text, "on_device") }
                return nil
            },
            inkColor: { [weak self] in self?.annotateInkColor ?? AnnotateEnvironment.defaultInk }
        )
        let controller = AnnotateController(environment: environment)
        controller.settings = { [weak self] in AnnotateSettings(settings: self?.backend.settings ?? [:]) }
        controller.onChange = { [weak self] in
            guard let self else { return }
            self.loadBackgroundSurfaces()
            self.scheduleSynchronization()
            if self.main.isLoaded { self.main.emit("annotate-changed", self.annotateStatus()) }
        }
        annotate = controller
        // Earlier builds wrote each piece of narration to a temporary WAV; one a crash left behind goes now.
        Task.detached(priority: .utility) {
            AnnotateEnvironment.removeLegacyNarration(in: FileManager.default.temporaryDirectory)
            HeardSpeechFiles.removeLeftovers(in: FileManager.default.temporaryDirectory)
        }
    }

    /// The accent, as ink: the colour of every line drawn and of the lines in the frames. The values are the accents
    /// of web/src/styles/accent.css; Graphite, nearly black or nearly white there by theme, is a grey that shows on both.
    var annotateInkColor: CGColor {
        let accents: [String: (Double, Double, Double)] = ["iris": (0x8b, 0x80, 0xf9), "ultramarine": (0x3d, 0x3d, 0xf2), "clay": (0xd9, 0x77, 0x57),
                                                           "graphite": (0x9a, 0x9a, 0x9a), "rose": (0xe7, 0x79, 0x9c)]
        let rgb = accents[backend.settings["accent"] as? String ?? "graphite"] ?? accents["graphite"]!
        return CGColor(srgbRed: rgb.0 / 255, green: rgb.1 / 255, blue: rgb.2 / 255, alpha: 1)
    }

    var annotateSnapshot: [String: Any]? {
        guard var value = annotate?.snapshot else { return nil }
        if annotate?.isRecording == true {
            // The keys that hold the pen: the dictation shortcut's, as the hint names them.
            let hotkeys = backend.settings["hotkeys"] as? [String: Any] ?? [:]
            if let binding = hotkeys["push_to_talk"] as? [String: Any] {
                let display = NativeHotkeys.bindingDisplay(binding)
                value["penKeys"] = ((display[1] as? [String]) ?? []) + [display[0] as? String ?? ""].filter { !$0.isEmpty }
            }
        }
        return value
    }
    /// Annotate has the island: the bar while recording, its result, its send card, or why it failed.
    var annotateOnScreen: Bool { annotate?.isActive ?? false }
    var annotateRecording: Bool { annotate?.isRecording ?? false }

    /// An approved voice request, Settings or the menu: starts, or stops a recording under way (a result on screen is replaced by a new one).
    /// `display` is the one an approval named; without it, the one under the pointer is recorded.
    func toggleAnnotate(on display: (id: CGDirectDisplayID, screen: NSScreen?)? = nil) {
        guard let annotate else { return }
        if annotate.isRecording { annotate.stop(); return }
        // Not over a dictation, a question, a conversation or a meeting being recorded: each has the microphone.
        guard !model.phase.isBusy, !model.voiceSession.capturing, conversation?.isActive != true, meetings?.isRecording != true else {
            NSSound.beep(); return
        }
        guard AnnotateSettings(settings: backend.settings).enabled else { openScreen("settings/annotate"); return }
        annotate.start(on: display)
    }

    func annotateStatus() -> [String: Any] {
        let settings = AnnotateSettings(settings: backend.settings)
        return ["enabled": settings.enabled, "max_seconds": settings.maxSeconds, "choices": AnnotateSettings.lengthChoices,
                "screen_recording": CGPreflightScreenCaptureAccess(), "annotate": annotateSnapshot ?? NSNull()]
    }

    func invokeAnnotate(_ name: String, args: [String: Any], surface: WebSurface) async throws -> Any? {
        guard let annotate else { throw LocalCommandError(message: "Annotate isn't available.", kind: "annotate", code: "unavailable") }
        if Self.annotateIslandCommands.contains(name), surface !== command {
            throw LocalCommandError(message: "An annotation is handled in the island.", code: "forbidden")
        }
        switch name {
        case "annotate_status", "annotate_note_frames":
            guard surface === main else { throw LocalCommandError(message: "Annotate is set up in the main window.", code: "forbidden") }
            if name == "annotate_status" { return annotateStatus() }
            return try annotateNoteFrames(args)
        case "annotate_start":
            guard surface === main || surface === command else { throw LocalCommandError(message: "Annotate starts from the island, Settings, the menu or its shortcut.", code: "forbidden") }
            if !annotate.isRecording { toggleAnnotate() }
            return annotateStatus()
        case "annotate_stop":
            guard surface === main || surface === command else { throw LocalCommandError(message: "Annotate stops from the island or Settings.", code: "forbidden") }
            annotate.stop(); return nil
        case "annotate_discard":
            guard surface === main || surface === command else { throw LocalCommandError(message: "Annotate is discarded from the island or Settings.", code: "forbidden") }
            annotate.discard(); return nil
        case "annotate_pen":
            guard let on = args["on"] as? Bool else { throw LocalCommandError(message: "on must be true or false.", kind: "annotate", code: "invalid") }
            // The island's Pen stays on until it is pressed again.
            annotate.latchPen(on); return nil
        case "annotate_result":
            return annotateResultPayload()
        case "annotate_remove_frame":
            // The removal voids what the send card had prepared at once (AnnotateController.removeFrame), so Send
            // can't go with the old frames while the card is made again.
            try annotate.removeFrame(args["id"] as? String ?? "")
            if annotate.phase == .confirm, let preview = annotate.confirmation, let agent = preview["agent"] as? String {
                do { try await prepareAnnotationSend(agent: agent, project: preview["folder"] as? String, chosen: true) }
                catch let error as LocalCommandError where error.code == "stale" {
                    // Changed again meanwhile: that change makes its own card.
                } catch { annotate.back(); throw error }
            }
            return annotateResultPayload()
        case "annotate_prepare":
            guard let agent = args["agent"] as? String ?? agents.defaultAgentID else {
                throw LocalCommandError(message: "No agent is connected to Sayzen. Connect Claude Code or Codex in Agents.", kind: "annotate", code: "no_agent")
            }
            let project = args["project"] as? String
            try await prepareAnnotationSend(agent: agent, project: project?.isEmpty == true ? nil : project, chosen: args.keys.contains("project"))
            return annotateResultPayload()
        case "annotate_back":
            annotate.back(); return nil
        case "annotate_send":
            return try await sendAnnotation(result: args["result"] as? String, revision: (args["revision"] as? NSNumber)?.intValue)
        case "annotate_copy":
            try copyAnnotation(); return nil
        case "annotate_save_note":
            try saveAnnotationNote(); return annotate.snapshot
        case "annotate_open_note":
            guard let id = annotate.noteID else { return nil }
            openScreen("notes/\(id)"); annotate.close(); return nil
        default: return nil
        }
    }

    /// The result as the island shows it, with the agents it can go to and the send card's preview.
    private func annotateResultPayload() -> [String: Any] {
        guard let annotate, let result = annotate.result else { return ["state": annotate?.phase.rawValue ?? "idle"] }
        var value = result.payload
        value["state"] = annotate.phase.rawValue
        // Send names the card it answers by this, so a card the result changed under can't send.
        value["revision"] = annotate.revision
        let connected = agents.connectedAgentIDs
        value["agents"] = AgentKind.ids.map { ["id": $0, "name": AgentKind.name($0), "connected": connected.contains($0)] }
        value["defaultAgent"] = agents.defaultAgentID ?? NSNull()
        if let preview = annotate.confirmation { value["confirmation"] = preview }
        if let message = annotate.message { value["message"] = message }
        if let detail = annotate.messageDetail { value["detail"] = detail }
        if let note = annotate.noteID { value["noteId"] = note }
        return value
    }

    /// The task arguments an annotation sends: the brief, and the frames as pictures.
    static func annotationTask(_ result: AnnotationResult, agent: String, project: String?) -> [String: Any] {
        let pictures = !result.frames.isEmpty
        var arguments: [String: Any] = ["op": "start", "agent": agent, "title": result.title, "task": result.brief(),
                                        "attach_image": pictures]
        if let project { arguments["project"] = project }
        if pictures { arguments["_images"] = result.images }
        return arguments
    }

    /// The send card: the agent's own preview of the task (its folder, model, the brief), and everything that travels.
    private func prepareAnnotationSend(agent: String, project: String?, chosen: Bool = false) async throws {
        guard let annotate, let edition = annotate.edition else { throw LocalCommandError(message: "There's no annotation open.", kind: "annotate", code: "no_result") }
        guard AgentKind.ids.contains(agent) else { throw LocalCommandError(message: AgentKind.choiceMessage, kind: "annotate", code: "invalid") }
        // The projects to choose from; one the person named while talking is picked for them.
        let rows = (try? await agents.invoke("get_agent_projects", args: [:]) as? [[String: Any]]) ?? []
        // A frame taken out (or the result closed) while the projects were read: this card would show what no longer
        // travels. The change that did it makes its own.
        guard annotate.edition == edition, let result = annotate.result else { throw Self.staleAnnotation }
        let projects = rows.compactMap { row -> (name: String, path: String)? in
            guard let path = row["path"] as? String else { return nil }
            return ((row["name"] as? String) ?? URL(fileURLWithPath: path).lastPathComponent, path)
        }
        let folder = chosen ? project : project ?? AnnotationResult.mentionedProject(result.said, projects: projects)
        var arguments = Self.annotationTask(result, agent: agent, project: folder)
        var preview = try agents.prepareTask(arguments: arguments)
        arguments["_prepared"] = preview
        preview["projects"] = projects.prefix(40).map { ["name": $0.name, "path": $0.path] }
        preview["pictures"] = arguments["attach_image"] as? Bool == true ? result.frames.count : 0
        guard annotate.confirm(preview.filter { !$0.key.hasPrefix("_") }, arguments: arguments, for: edition) else { throw Self.staleAnnotation }
    }
    static let staleAnnotation = LocalCommandError(message: "The annotation changed. Choose where to send it again.", kind: "annotate", code: "stale")

    /// The send card's Send: the task starts with exactly what the card showed.
    private func sendAnnotation(result: String?, revision: Int?) async throws -> Any? {
        // Only what was prepared for the card on screen, from the result as it is now, and only once.
        guard let annotate, let arguments = annotate.takePrepared(result: result, revision: revision) else {
            throw LocalCommandError(message: "Choose where to send it first.", kind: "annotate", code: "no_confirmation")
        }
        let sent = annotate.result?.id
        do {
            let handed = try await agents.runTask(arguments: arguments, sessionID: nil)
            // Sent: the frames and words leave Sayzen's memory; the task goes on in the agent's marker. A new
            // recording started while the task was being handed over is another one, and is left alone.
            if annotate.result?.id == sent, annotate.phase != .recording { annotate.close() }
            return handed.filter { !$0.key.hasPrefix("_") }
        } catch {
            annotate.report("send_failed", detail: error.localizedDescription)
            return nil
        }
    }

    /// Copy: a contact sheet of the frames and the words, as one clipboard item.
    private func copyAnnotation() throws {
        guard let annotate, let result = annotate.result else { throw LocalCommandError(message: "There's no annotation open.", kind: "annotate", code: "no_result") }
        let board = model.clipboard
        board.clearContents()
        let item = NSPasteboardItem()
        if let sheet = ContactSheet.render(result.frames), let png = InkCompositor.png(sheet) { item.setData(png, forType: .png) }
        item.setString(result.clipboardText, forType: .string)
        board.writeObjects([item])
        annotate.report("copied")
    }

    /// Save as a note: the summary and what was said as its text; the frames sealed beside it.
    private func saveAnnotationNote() throws {
        guard let annotate, let result = annotate.result else { throw LocalCommandError(message: "There's no annotation open.", kind: "annotate", code: "no_result") }
        do {
            let store = AnnotationFrameStore(directory: model.storageDirectory, key: { [credentials = model.credentialStore] in try credentials.historyKey(create: true) })
            let frames = result.frames.isEmpty ? nil : try store.save(result.frames)
            do {
                let note = try notes.createAnnotation(title: result.title, body: result.noteBody, frames: frames, count: result.frames.count,
                                                      durationMs: Int((result.duration * 1000).rounded()))
                annotate.report("saved", note: note.id)
            } catch {
                if let frames { store.remove(frames) }
                throw error
            }
        } catch {
            annotate.report("save_failed", detail: error.localizedDescription)
        }
    }

    /// A saved annotation's frames for its note, opened from their sealed file.
    private func annotateNoteFrames(_ args: [String: Any]) throws -> [[String: Any]] {
        let note = try notes.note(try NotesCommands.id(args))
        guard let name = NotesStore.annotationFrames(note) else { return [] }
        let store = AnnotationFrameStore(directory: model.storageDirectory, key: { [credentials = model.credentialStore] in try credentials.historyKey(create: false) })
        return try store.load(name).map { ["id": $0.id, "timeMs": Int(($0.time * 1000).rounded()), "reason": $0.reason.rawValue,
                                           "thumbnail": $0.thumbnailURI, "image": "data:image/jpeg;base64," + $0.jpeg.base64EncodedString()] }
    }
}

extension AnnotateEnvironment {
    /// Graphite, the default accent, as ink: a mid grey that shows on light and dark screens alike.
    static let defaultInk = CGColor(srgbRed: 0x9a / 255.0, green: 0x9a / 255.0, blue: 0x9a / 255.0, alpha: 1)

    /// The narration's pieces are transcribed from memory, as a meeting's are: nothing said is written to disk.
    static func narration(_ model: AppModel) -> MeetingTranscriber.Transcribe {
        { [weak model] samples in
            guard let model else { throw CancellationError() }
            return try await model.meetingTranscript(samples: samples)
        }
    }

    /// The name earlier builds gave each piece of narration they wrote out to be transcribed.
    static func isLegacyNarration(_ name: String) -> Bool {
        guard name.hasPrefix("sayzen-annotate-"), name.hasSuffix(".wav") else { return false }
        return UUID(uuidString: String(name.dropFirst("sayzen-annotate-".count).dropLast(".wav".count))) != nil
    }

    /// Deletes narration earlier builds left in `directory` (a crash mid-transcription kept it, unsealed); returns how
    /// many went.
    @discardableResult
    static func removeLegacyNarration(in directory: URL) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter(isLegacyNarration).reduce(0) { count, name in
            (try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))) != nil ? count + 1 : count
        }
    }
}
