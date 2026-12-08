import AppKit
import AVFoundation
import EventKit
import Foundation
import UniformTypeIdentifiers

// Meetings in the app (docs/NOTES.md, "Meetings"): the controller (Meetings.swift) wired to this Mac, the island's
// answers and the main window's Settings › Meetings.

extension WebCoordinator {
    /// The island answers the offer, stops a recording, opens or hides the finished note's card; Settings reads the
    /// state and stops a recording; either tries again to save a note that couldn't be saved.
    static let meetingCommands: Set<String> = ["meetings_status", "meeting_respond", "meeting_stop", "meeting_open_note", "meeting_dismiss", "meeting_retry",
                                               "meeting_audio_export"]

    /// A meeting's recording leaves Sayzen only from the main window, where its note is open: the island and the
    /// other pages are refused, as they are for every Notes command.
    static func validateMeetingCommand(_ name: String, surface: WebSurface, main: WebSurface) throws {
        if name == "meeting_audio_export", surface !== main { throw LocalCommandError(message: "A meeting's recording is saved from the main window.", code: "forbidden") }
    }

    func startMeetings() {
        let model = self.model
        // Made once: the browsers are looked up only when something that isn't a call app captures the microphone.
        let resolver = MeetingResolver(
            owningApp: { AudioProcesses.owningApp($0) },
            browsers: { Dictionary(Browsers.recent().map { ($0.bundleID, $0.name) }, uniquingKeysWith: { first, _ in first }) },
            pages: { browser in BrowserPages.pages(browser: browser, name: Browsers.recent().first { $0.bundleID == browser }?.name ?? browser) })
        let audio = MeetingAudioStore(directory: model.storageDirectory, key: { [credentials = model.credentialStore] in try credentials.historyKey(create: true) })
        let environment = MeetingEnvironment(
            readClients: { AudioProcesses.clients() },
            resolver: { resolver },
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
            openTap: { sighting, clients in
                guard #available(macOS 14.2, *) else { return nil }
                let objects = MeetingTapTargets.objects(for: sighting, clients: clients, owner: { AudioProcesses.owningApp($0)?.bundleID })
                guard !objects.isEmpty else { return nil }
                return try ProcessTapInput(processes: objects)
            },
            followTap: { input, sighting, clients in
                guard #available(macOS 14.2, *), let tap = input as? ProcessTapInput else { return }
                tap.follow(MeetingTapTargets.objects(for: sighting, clients: clients, owner: { AudioProcesses.owningApp($0)?.bundleID }))
            },
            // From memory: a meeting's audio is never written to disk to be transcribed (docs/NOTES.md, "Recording").
            transcribe: { [weak model] samples in
                guard let model else { throw CancellationError() }
                return try await model.meetingTranscript(samples: samples)
            },
            busy: { [weak self] in
                guard let self else { return true }
                return self.model.phase.isBusy || self.model.voiceSession.capturing
            },
            calendar: { at, sighting in Self.meetingEvent(at: at, service: sighting.service) },
            summarize: { [weak model] turns, context in
                guard let model else { return (MeetingSummarizer.Result(body: "", engine: "none", problem: "failed"), nil) }
                var engines: [MeetingSummarizer.Engine] = []
                let completion = model.meetingCompletion()
                if let completion { engines.append(.provider(name: completion.model, respond: completion.respond)) }
                engines.append(.onDevice(model.onDeviceModel))
                let result = await MeetingSummarizer().write(turns, context: context, engines: engines)
                return (result, completion?.model)
            },
            createNote: { [weak self] title, body, record in
                guard let self else { throw CancellationError() }
                return try self.notes.createMeeting(title: title, body: body, meeting: record.value).id
            },
            completeNote: { [weak self] id, placeholder, body, record in
                guard let self else { throw CancellationError() }
                try self.notes.completeMeeting(id: id, placeholder: placeholder, body: body, meeting: record.value)
            },
            saveAudio: { tracks in try audio.save(tracks: tracks) },
            sealAudio: { [credentials = model.credentialStore, directory = model.storageDirectory] tracks in
                try MeetingAudioStore(directory: directory, key: { try credentials.historyKey(create: true) }).sealed(tracks: tracks)
            },
            writeAudio: { sealed in try audio.write(sealed) }
        )
        let controller = MeetingController(environment: environment)
        controller.enabled = { [weak self] in self?.backend.settings["meetings_enabled"] as? Bool ?? true }
        controller.keepsAudio = { [weak self] in self?.backend.settings["meetings_keep_audio"] as? Bool == true }
        controller.policy = { [weak self] service in MeetingPolicy(saved: (self?.backend.settings["meeting_apps"] as? [String: Any])?[service]) }
        controller.setPolicy = { [weak self] service, policy in
            Task { @MainActor [weak self] in
                _ = try? await self?.backend.invoke("update_settings_intent", ["intent": ["type": "set_meeting_policy", "service": service, "policy": policy.rawValue]])
            }
        }
        controller.onCallChanged = { [weak self] in self?.scheduleSynchronization() }
        controller.onChange = { [weak self] in
            guard let self else { return }
            self.loadBackgroundSurfaces()
            self.scheduleSynchronization()
            if self.main.isLoaded { self.main.emit("meetings-changed", self.meetingsStatus()) }
        }
        meetings = controller
        // Tests and fixtures never read Core Audio; macOS before 14.2 has no process objects to read. At launch the
        // watcher starts with the rest of Core Audio, once the main page is up (`openCoreAudio`).
        if model.allowsSystemIntegration, AudioProcesses.available, coreAudioOpen { controller.start() }
        // Tracks' temporary files a crash left behind: sealed under a key that died with that launch.
        if model.allowsSystemIntegration {
            Task.detached(priority: .utility) { MeetingTrackFiles.removeLeftovers(in: FileManager.default.temporaryDirectory) }
        }
    }

    /// The meeting as the island's snapshot carries it.
    var meetingSnapshot: [String: Any]? { meetings?.snapshot }
    /// The island asks about a call, or shows a finished note: a card the person answers.
    var meetingCard: Bool { meetings.map { $0.phase == .offer || $0.phase == .done } ?? false }
    /// The island shows Recording (or Writing the note) as a small marker at the notch.
    var meetingMarker: Bool { meetings.map { $0.phase == .recording || $0.phase == .writing } ?? false }

    func meetingsStatus() -> [String: Any] {
        let policies = backend.settings["meeting_apps"] as? [String: Any] ?? [:]
        return ["supported": AudioProcesses.available, "enabled": backend.settings["meetings_enabled"] as? Bool ?? true,
                "keep_audio": backend.settings["meetings_keep_audio"] as? Bool == true,
                "services": MeetingCatalog.services.map { ["id": $0.id, "name": $0.name, "policy": MeetingPolicy(saved: policies[$0.id]).rawValue,
                                                          "site": $0.bundles.isEmpty] },
                "meeting": meetingSnapshot ?? NSNull(), "unsaved": meetings?.unsaved.count ?? 0]
    }

    func invokeMeetings(_ name: String, args: [String: Any], surface: WebSurface) async throws -> Any? {
        try Self.validateMeetingCommand(name, surface: surface, main: main)
        guard let meetings else { throw LocalCommandError(message: "Meetings aren't available.", kind: "meetings", code: "unavailable") }
        switch name {
        case "meetings_status":
            guard surface === main else { throw LocalCommandError(message: "Meetings are set up in the main window.", code: "forbidden") }
            return meetingsStatus()
        case "meeting_respond":
            // Only the island, where the offer is shown, answers it: no page can start a recording on its own.
            guard surface === command else { throw LocalCommandError(message: "A meeting is recorded from the island.", code: "forbidden") }
            try meetings.respond(args["choice"] as? String ?? "")
            return nil
        case "meeting_stop":
            guard surface === command || surface === main else { throw LocalCommandError(message: "A meeting is stopped from the island or Settings.", code: "forbidden") }
            meetings.stop(endedBy: "stopped"); return nil
        case "meeting_open_note":
            guard surface === command || surface === main, let id = meetings.noteID else { return nil }
            openScreen("notes/\(id)"); meetings.dismiss(); return nil
        case "meeting_retry":
            guard surface === command || surface === main else { throw LocalCommandError(message: "A meeting's note is saved again from the island or Settings.", code: "forbidden") }
            meetings.retrySaving(); return nil
        case "meeting_dismiss":
            guard surface === command else { throw LocalCommandError(message: "The meeting's card is closed from the island.", code: "forbidden") }
            meetings.dismiss(); return nil
        case "meeting_audio_export":
            // Only the main window (`validateMeetingCommand`, above).
            let store = MeetingAudioStore(directory: model.storageDirectory, key: { [credentials = model.credentialStore] in try credentials.historyKey(create: false) })
            return try await MeetingAudioExport.save(note: args["id"] as? String ?? "", notes: notes, audio: store) { name, type in
                let panel = NSSavePanel()
                panel.nameFieldStringValue = name; panel.allowedContentTypes = [type]
                let response = await withCheckedContinuation { continuation in panel.begin { continuation.resume(returning: $0) } }
                return response == .OK ? panel.url : nil
            }
        default: return nil
        }
    }

    /// The event in Calendar happening now, if the person already let Sayzen read Calendar (it never asks for it here):
    /// one whose address, place or notes name the meeting's service first, otherwise the one that started closest to now.
    static func meetingEvent(at date: Date, service: String) -> (title: String, attendees: [String])? {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let store = EKEventStore()
        let events = store.events(matching: store.predicateForEvents(withStart: date.addingTimeInterval(-15 * 60), end: date.addingTimeInterval(15 * 60), calendars: nil))
            .filter { !$0.isAllDay && $0.endDate > date.addingTimeInterval(-60) && $0.startDate < date.addingTimeInterval(15 * 60) }
        guard !events.isEmpty else { return nil }
        let hosts = MeetingCatalog.service(service)?.hosts ?? []
        let named = events.first { event in
            let text = [event.url?.absoluteString, event.location, event.notes].compactMap { $0?.lowercased() }.joined(separator: " ")
            return hosts.contains { text.contains($0) }
        }
        guard let event = named ?? events.min(by: { abs($0.startDate.timeIntervalSince(date)) < abs($1.startDate.timeIntervalSince(date)) }) else { return nil }
        let attendees = (event.attendees ?? []).prefix(30).compactMap { person -> String? in
            if let name = person.name, !name.isEmpty { return name }
            let address = person.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
            return address.isEmpty ? nil : address
        }
        return ((event.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines), attendees)
    }
}

extension MeetingAudioExport {
    /// Save audio…: a meeting note's kept recording, unsealed in memory and written where the person chooses (`choose`
    /// is the save panel; it answers nil when they cancel). Answers whether a file was saved. The sealed copy stays.
    /// Errors are the notes' own (`kind: "notes"`: no such note) or `kind: "meetings"`: `missing` (the note has no
    /// kept recording, or its file is gone), `unreadable` (it can't be opened).
    @MainActor static func save(note id: String, notes: NotesStore, audio: MeetingAudioStore,
                                choose: (_ name: String, _ type: UTType) async -> URL?) async throws -> Bool {
        let note: Note
        do { note = try notes.note(id) }
        catch let error as NotesError { throw LocalCommandError(message: error.localizedDescription, kind: "notes", code: error.code) }
        let missing = LocalCommandError(message: "This meeting's recording is no longer available.", kind: "meetings", code: "missing")
        guard let name = MeetingNoteAccess.audioFile(note.meeting),
              FileManager.default.fileExists(atPath: audio.folder.appendingPathComponent(name).path) else { throw missing }
        let exported: (data: Data, fileExtension: String)
        do { exported = file(try audio.open(name)) }
        catch { throw LocalCommandError(message: "This meeting's recording couldn't be opened.", kind: "meetings", code: "unreadable") }
        let type: UTType = exported.fileExtension == "m4a" ? .mpeg4Audio : exported.fileExtension == "wav" ? .wav : UTType(filenameExtension: "aac") ?? .audio
        guard let destination = await choose(fileName(title: note.title, fileExtension: exported.fileExtension), type) else { return false }
        try exported.data.write(to: destination, options: .atomic)
        return true
    }
}
