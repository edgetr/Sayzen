import Foundation
import CryptoKit

/// What Sayzen's own work needs from the rest of the app. WebCoordinator provides it.
@MainActor protocol AutonomyHost: AnyObject {
    /// An API key is saved for the selected provider: without one nothing can run.
    var autonomyHasProvider: Bool { get }
    /// The person is at the Mac and free to be told something: the screen is on and unlocked, they used the Mac
    /// lately, and they aren't dictating or talking with Sayzen.
    var autonomyMayInterrupt: Bool { get }
    /// What the pulse should know besides its tools: the coding tasks, the user's language.
    func autonomyPulseContext() async -> String
    /// One turn Sayzen takes on its own: its reply, or the error that stopped it.
    func autonomyRun(kind: AssistantConversation.Kind, prompt: String, context: String, record: Bool) async -> (reply: String, error: String?)
    /// Shows what Sayzen has to say in the island (and speaks it when that's on).
    func autonomyPresent(_ item: [String: Any])
    func autonomyChanged()
}

/// Sayzen working on its own: the person's schedules, the pulse that looks every so often at what they might need to
/// know, and the feed of what both said, kept for Home. One run at a time; nothing runs without a key.
@MainActor final class AssistantAutonomy {
    weak var host: AutonomyHost?
    private let file: URL
    private let key: (Bool) throws -> SymmetricKey?
    private static let context = Data("sayzen-assistant-v1".utf8)
    private(set) var schedules: [AssistantSchedule] = []
    private(set) var feed: [[String: Any]] = []
    private(set) var lastPulseAt: Date?
    /// What the pulse told lately, so it doesn't say it twice.
    private var told: [(at: Date, text: String)] = []
    /// What is running now: a schedule's id, or "pulse".
    private(set) var running: String?
    private var ticker: Task<Void, Never>?
    private var storageFailure = false
    /// Minutes between pulses; 0 is off. Read from Settings at each tick.
    var pulseMinutes: () -> Double = { 60 }
    /// When Sayzen last saw the person use the Mac, in seconds.
    var idleSeconds: () -> TimeInterval = { 0 }

    static let pulseChoices: [Double] = [0, 15, 30, 60, 120, 240]
    static let maximumFeed = 120

    init(directory: URL, key: @escaping (Bool) throws -> SymmetricKey?) {
        self.key = key
        file = directory.appendingPathComponent("assistant.sealed")
        let legacy = directory.appendingPathComponent("assistant.json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let sealedExists = FileManager.default.fileExists(atPath: file.path)
            if sealedExists || FileManager.default.fileExists(atPath: legacy.path) {
                var data = try Data(contentsOf: sealedExists ? file : legacy)
                guard data.count <= 8 * 1024 * 1024 + 28 else { throw CocoaError(.fileReadCorruptFile) }
                if sealedExists {
                    guard let secret = try key(false) else { throw StorageError.invalidKey }
                    data = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: secret, authenticating: Self.context)
                }
                guard data.count <= 8 * 1024 * 1024, let stored = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
                schedules = (stored["schedules"] as? [[String: Any]] ?? []).compactMap { try? AssistantSchedule(payload: $0) }
                feed = Array((stored["feed"] as? [[String: Any]] ?? []).prefix(Self.maximumFeed))
                lastPulseAt = AssistantSchedule.date(stored["lastPulseAt"])
                told = (stored["told"] as? [[String: Any]] ?? []).compactMap { row in
                    guard let at = AssistantSchedule.date(row["at"]), let text = row["text"] as? String else { return nil }
                    return (at, text)
                }
                if !sealedExists { try write(schedules) }
                // A previous migration may have committed before its plaintext deletion.
                if FileManager.default.fileExists(atPath: legacy.path) { try FileManager.default.removeItem(at: legacy) }
            }
        } catch { storageFailure = true }
    }

    func start() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled else { return }
                await self?.tick()
            }
        }
    }

    func shutdown() { ticker?.cancel(); ticker = nil }

    // MARK: Each tick

    /// Runs what is due: a schedule first (the person asked for it at that time), then the pulse.
    func tick(now: Date = Date()) async {
        guard running == nil, let host, host.autonomyHasProvider else { return }
        for index in schedules.indices {
            guard let due = schedules[index].due(at: now) else { continue }
            if AssistantSchedule.catchesUp(due, now: now) { await run(scheduleID: schedules[index].id); return }
            // Missed by too long (the Mac was off): it waits for its next time, and a one-off is over.
            schedules[index].lastRunAt = now
            if case .once = schedules[index].repeats { schedules[index].enabled = false }
            persist(); host.autonomyChanged()
        }
        if pulseDue(now: now) { await pulse(now: now) }
    }

    var nextPulseAt: Date? {
        let minutes = pulseMinutes()
        guard minutes > 0 else { return nil }
        return (lastPulseAt ?? .distantPast).addingTimeInterval(minutes * 60)
    }

    private func pulseDue(now: Date) -> Bool {
        guard let next = nextPulseAt, next <= now, let host else { return false }
        // Nobody to tell: it waits until the person is back, rather than speaking to an empty room.
        return host.autonomyMayInterrupt && idleSeconds() < 600
    }

    // MARK: The pulse

    /// Looks at what the person might need to know, and says it only if it's worth it. `asked`: the person pressed
    /// Pulse now, so even "nothing new" is said.
    /// Claims the one slot for work Sayzen does on its own, at once: a request that is told "started" always runs.
    func claim(_ what: String) throws {
        guard running == nil else { throw LocalCommandError(message: "Sayzen is already running something on its own. Try again when it's done.", code: "busy") }
        guard what == "pulse" || schedules.contains(where: { $0.id == what }) else { throw AssistantSchedule.invalid("That schedule no longer exists.") }
        running = what; host?.autonomyChanged()
    }

    /// `claimed`: the slot was taken for it already (`claim("pulse")`).
    func pulse(now: Date = Date(), asked: Bool = false, claimed: Bool = false) async {
        guard let host, claimed ? running == "pulse" : running == nil else { if claimed { running = nil }; return }
        running = "pulse"; lastPulseAt = now; persist(); host.autonomyChanged()
        defer { running = nil; persist(); host.autonomyChanged() }
        told.removeAll { now.timeIntervalSince($0.at) > 12 * 3600 }
        var context = await host.autonomyPulseContext()
        if let previous = told.last?.at ?? feed.first.flatMap({ AssistantSchedule.date($0["at"]) }) {
            context += "\nLast look: \(AssistantSchedule.iso(previous)) (\(Int(now.timeIntervalSince(previous) / 60)) minutes ago)."
        }
        context += told.isEmpty ? "\nAlready told the user: nothing yet." : "\nAlready told the user (don't repeat):\n" + told.map { "- \(AssistantSchedule.iso($0.at)): \($0.text)" }.joined(separator: "\n")
        let result = await host.autonomyRun(kind: .pulse, prompt: asked ? "The user asked: anything I should know right now?" : "Time for a look.", context: context, record: false)
        if let error = result.error {
            if asked { add(kind: "pulse", title: "", text: error, outcome: "failed", present: true) }
            return
        }
        let reply = result.reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty, reply.uppercased() != "QUIET", !reply.uppercased().hasPrefix("QUIET\n") else {
            if asked { add(kind: "pulse", title: "", text: "", outcome: "quiet", present: true) }
            return
        }
        told.append((now, String(reply.prefix(600)))); if told.count > 12 { told.removeFirst(told.count - 12) }
        add(kind: "pulse", title: "", text: reply, outcome: "done", present: true)
    }

    // MARK: Schedules

    /// `claimed`: the slot was taken for it already (`claim(id)`), so it runs even though `running` names it.
    func run(scheduleID: String, claimed: Bool = false) async {
        guard let host, claimed ? running == scheduleID : running == nil, let index = schedules.firstIndex(where: { $0.id == scheduleID }) else {
            if claimed, running == scheduleID { running = nil; host?.autonomyChanged() }
            return
        }
        // Held from here until it ends, whichever way it ends.
        running = scheduleID
        defer { running = nil; persist(); host.autonomyChanged() }
        let schedule = schedules[index]
        // That it ran is saved before it runs: a run that couldn't be marked would run again after a restart.
        var candidate = schedules
        candidate[index].lastRunAt = Date()
        if case .once = schedule.repeats { candidate[index].enabled = false }
        do { try write(candidate) } catch {
            // This time is skipped (not retried every tick); after a restart it may still run, since it never did.
            schedules[index].lastRunAt = candidate[index].lastRunAt
            add(kind: "schedule", title: schedule.title, text: "It didn't run: Sayzen couldn't save that it ran. " + error.localizedDescription,
                outcome: "failed", present: true, scheduleID: scheduleID)
            return
        }
        schedules = candidate
        host.autonomyChanged()
        let context = "This schedule: \"\(schedule.title)\", \(Self.describe(schedule.repeats)). Its last result: \(schedule.lastResult.map { String($0.prefix(600)) } ?? "none yet")."
        let result = await host.autonomyRun(kind: .scheduled, prompt: schedule.prompt, context: context, record: true)
        guard let current = schedules.firstIndex(where: { $0.id == scheduleID }) else { return }
        let text = result.error ?? result.reply.trimmingCharacters(in: .whitespacesAndNewlines)
        schedules[current].lastOutcome = result.error == nil ? "done" : "failed"
        schedules[current].lastResult = String(text.prefix(4_000))
        add(kind: "schedule", title: schedule.title, text: text, outcome: result.error == nil ? "done" : "failed", present: true, scheduleID: scheduleID)
    }

    /// Creates or changes a schedule; returns it as stored.
    @discardableResult func save(_ payload: [String: Any]) throws -> AssistantSchedule {
        var schedule = try AssistantSchedule(payload: payload)
        // Saved first, then used: a schedule that couldn't be saved never runs.
        var candidate = schedules
        if let index = candidate.firstIndex(where: { $0.id == schedule.id }) {
            let old = candidate[index]
            // A new time starts counting from now, so changing it doesn't fire a run that was "due" under the old one.
            if old.repeats != schedule.repeats { schedule.createdAt = Date(); schedule.lastRunAt = nil }
            else { schedule.createdAt = old.createdAt; schedule.lastRunAt = old.lastRunAt }
            // Switched back on: runs missed while it was off aren't made up.
            if schedule.enabled && !old.enabled { schedule.lastRunAt = Date() }
            schedule.lastOutcome = old.lastOutcome; schedule.lastResult = old.lastResult
            candidate[index] = schedule
        } else {
            guard candidate.count < 50 else { throw AssistantSchedule.invalid("There are already 50 schedules. Remove one first.") }
            schedule.createdAt = Date(); schedule.lastRunAt = nil; schedule.lastOutcome = nil; schedule.lastResult = nil
            candidate.append(schedule)
        }
        try write(candidate); schedules = candidate; host?.autonomyChanged()
        return schedule
    }

    func remove(_ id: String) throws {
        guard schedules.contains(where: { $0.id == id }) else { throw AssistantSchedule.invalid("That schedule no longer exists.") }
        let candidate = schedules.filter { $0.id != id }
        try write(candidate); schedules = candidate; host?.autonomyChanged()
    }

    func setEnabled(_ id: String, _ enabled: Bool) throws {
        guard let index = schedules.firstIndex(where: { $0.id == id }) else { throw AssistantSchedule.invalid("That schedule no longer exists.") }
        var candidate = schedules
        // Turned back on, it counts from now: runs missed while it was off aren't made up.
        if enabled && !candidate[index].enabled { candidate[index].lastRunAt = Date() }
        candidate[index].enabled = enabled
        try write(candidate); schedules = candidate; host?.autonomyChanged()
    }

    /// The model's way to manage schedules (mcp__sayzen__schedule).
    func tool(_ arguments: [String: Any]) throws -> String {
        switch arguments["op"] as? String ?? "list" {
        case "list": return Self.json(["schedules": schedules.map(\.payload)])
        case "create", "update":
            var payload = arguments
            if arguments["op"] as? String == "update" {
                guard let id = arguments["id"] as? String, let old = schedules.first(where: { $0.id == id }) else { throw AssistantSchedule.invalid("Give the id of the schedule to change (op list shows them).") }
                payload = old.payload.merging(arguments.filter { !($0.value is NSNull) }) { $1 }
            } else { payload["id"] = UUID().uuidString }
            return Self.json(["saved": try save(payload).payload])
        case "delete":
            let id = arguments["id"] as? String ?? ""
            let title = schedules.first(where: { $0.id == id })?.title
            try remove(id)
            return Self.json(["deleted": id, "title": title ?? ""])
        case "run":
            guard let id = arguments["id"] as? String, schedules.contains(where: { $0.id == id }) else { throw AssistantSchedule.invalid("Give the id of the schedule to run.") }
            // One run at a time: the slot is taken now, so a run that is accepted is never dropped.
            try claim(id)
            Task { await self.run(scheduleID: id, claimed: true) }
            return Self.json(["started": id, "note": "It runs on its own; its result shows in the notch and on Home."])
        default: throw AssistantSchedule.invalid("op is list, create, update, delete or run.")
        }
    }

    /// Registers the model's way to manage schedules (mcp__sayzen__schedule), with how it asks.
    func registerTool(on mcp: MCPRuntime) {
        mcp.registerBuiltin(server: BuiltinServer.sayzen, name: "schedule", title: "Schedules",
            description: "Manage what Sayzen does on its own at set times: op list, create (title, prompt, repeat), update (id plus what changes), delete (id), run (id, now). A schedule's prompt runs later with no conversation around it, so write it as a complete instruction. Its result shows in the notch and on Home.",
            inputSchema: Self.toolSchema, approvalContext: { [weak self] arguments in
                guard let self else { throw CancellationError() }
                return try self.approvalContext(arguments)
            }) { [weak self] arguments in
            guard let self else { throw CancellationError() }
            return try self.tool(arguments)
        }
    }

    /// How the schedule tool asks. Listing never does. Making, changing, pausing, deleting or running a schedule always
    /// does, wherever the person is there to answer (Home's chat, a note's chat, tasks, conversations, Commands), whatever
    /// "Run tools without asking" or "Approve everything" say: what a turn read could have asked for work that then runs
    /// on its own. The card shows the schedule as it would be (its name, when it runs and its whole prompt) and, for a
    /// change, as it is now; it runs only if that schedule is still what the card showed. Work nobody watches is refused
    /// all of them (MCPBuiltinApprovalContext.alwaysAsks, WebCoordinator.unattendedRefuses).
    func approvalContext(_ arguments: [String: Any]) throws -> MCPBuiltinApprovalContext {
        let op = arguments["op"] as? String ?? "list"
        guard op != "list" else { return MCPBuiltinApprovalContext(isPreauthorized: true) }
        func shown(_ schedule: AssistantSchedule) -> [String: Any] {
            ["title": schedule.title, "prompt": schedule.prompt, "repeat": schedule.repeatPayload, "enabled": schedule.enabled]
        }
        var subject: [String: Any] = ["kind": "schedule", "op": op]
        var stored: AssistantSchedule?
        switch op {
        case "create":
            subject.merge(shown(try AssistantSchedule(payload: arguments.merging(["id": UUID().uuidString]) { $1 }))) { $1 }
        case "update", "delete", "run":
            guard let id = arguments["id"] as? String, let old = schedules.first(where: { $0.id == id }) else {
                throw AssistantSchedule.invalid("Give the id of the schedule (op list shows them).")
            }
            stored = old
            guard op == "update" else { subject.merge(shown(old)) { $1 }; break }
            let new = try AssistantSchedule(payload: old.payload.merging(arguments.filter { !($0.value is NSNull) }) { $1 })
            subject.merge(shown(new)) { $1 }
            subject["before"] = shown(old)
            // Only switched off or on again: said as such.
            if new.title == old.title, new.prompt == old.prompt, new.repeats == old.repeats, new.enabled != old.enabled { subject["op"] = new.enabled ? "resume" : "pause" }
        default: throw AssistantSchedule.invalid("op is list, create, update, delete or run.")
        }
        return MCPBuiltinApprovalContext(validate: { [weak self] in
            guard let stored else { return }
            guard let now = self?.schedules.first(where: { $0.id == stored.id }), now.title == stored.title, now.prompt == stored.prompt,
                  now.repeats == stored.repeats, now.enabled == stored.enabled else {
                throw AssistantSchedule.invalid("That schedule changed while the user was asked, so nothing was done. Look at it again (op list).")
            }
        }, subject: subject, alwaysAsks: true)
    }

    static let toolSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "op": ["type": "string", "enum": ["list", "create", "update", "delete", "run"]],
            "id": ["type": "string", "description": "The schedule's id, for update, delete and run."],
            "title": ["type": "string", "description": "A short name, like \"Important email\"."],
            "prompt": ["type": "string", "description": "What to do each time, as a complete instruction (it runs with no conversation around it)."],
            "repeat": ["type": "object", "description": "When: {\"kind\":\"daily\",\"time\":\"10:00\",\"weekdays\":[2,3,4,5,6]} (weekdays 1 Sunday to 7 Saturday; omit for every day), {\"kind\":\"interval\",\"minutes\":60} (15 at least), or {\"kind\":\"once\",\"at\":\"2026-10-26T09:00:00+03:00\"}."],
            "enabled": ["type": "boolean"],
        ],
        "required": ["op"],
    ]

    // MARK: The feed

    func add(kind: String, title: String, text: String, outcome: String, present: Bool, scheduleID: String? = nil) {
        var item: [String: Any] = ["id": UUID().uuidString, "kind": kind, "title": title, "text": String(text.prefix(8_000)),
                                   "outcome": outcome, "at": AssistantSchedule.iso(Date()), "read": false]
        if let scheduleID { item["scheduleId"] = scheduleID }
        // "Nothing new" answers the person's own Pulse now; it isn't worth keeping.
        if outcome != "quiet" { feed.insert(item, at: 0); if feed.count > Self.maximumFeed { feed.removeLast(feed.count - Self.maximumFeed) } }
        persist()
        if present { host?.autonomyPresent(item) }
        host?.autonomyChanged()
    }

    func markRead() {
        guard feed.contains(where: { $0["read"] as? Bool == false }) else { return }
        for index in feed.indices { feed[index]["read"] = true }
        persist(); host?.autonomyChanged()
    }

    func removeFeedItem(_ id: String) {
        feed.removeAll { $0["id"] as? String == id }
        persist(); host?.autonomyChanged()
    }

    var payload: [String: Any] {
        [
            "schedules": schedules.sorted { ($0.upcoming() ?? .distantFuture) < ($1.upcoming() ?? .distantFuture) }.map(\.payload),
            "feed": feed,
            "pulse": ["minutes": pulseMinutes(), "lastAt": lastPulseAt.map(AssistantSchedule.iso) ?? NSNull(),
                      "nextAt": nextPulseAt.map { AssistantSchedule.iso(max($0, Date())) } ?? NSNull(), "choices": Self.pulseChoices],
            "running": running ?? NSNull(),
            "storageFailure": storageFailure,
        ]
    }

    // MARK: Words and storage

    static func describe(_ repeats: AssistantSchedule.Repeat) -> String {
        switch repeats {
        case .daily(let hour, let minute, let weekdays):
            let time = String(format: "%02d:%02d", hour, minute)
            if weekdays.isEmpty { return "every day at \(time)" }
            let names = weekdays.map { Calendar(identifier: .gregorian).weekdaySymbols[$0 - 1] }
            return "on \(names.joined(separator: ", ")) at \(time)"
        case .interval(let minutes): return minutes % 60 == 0 ? "every \(minutes / 60) hour(s)" : "every \(minutes) minutes"
        case .once(let at): return "once, at \(AssistantSchedule.iso(at))"
        }
    }

    private func persist() { try? write(schedules) }
    private func write(_ schedules: [AssistantSchedule]) throws {
        guard !storageFailure else { throw LocalCommandError(message: "Sayzen's saved schedules couldn't be read, so nothing is saved over them.", code: "storage") }
        let value: [String: Any] = ["schedules": schedules.map(\.payload), "feed": feed, "lastPulseAt": lastPulseAt.map(AssistantSchedule.iso) ?? NSNull(),
                                    "told": told.map { ["at": AssistantSchedule.iso($0.at), "text": $0.text] }]
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        guard data.count <= 8 * 1024 * 1024, let secret = try key(true),
              let sealed = try AES.GCM.seal(data, using: secret, authenticating: Self.context).combined else { throw StorageError.invalidKey }
        try sealed.write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
