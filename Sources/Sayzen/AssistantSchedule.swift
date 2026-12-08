import Foundation

/// Something the person asked Sayzen to do on its own, again and again or once: "every weekday at 10, summarize my
/// important email". Sayzen runs it as a turn of its own (AssistantConversation.Kind.scheduled).
struct AssistantSchedule: Equatable {
    enum Repeat: Equatable {
        /// At a time of day, on the given weekdays (1 Sunday … 7 Saturday; empty is every day).
        case daily(hour: Int, minute: Int, weekdays: [Int])
        /// Every so many minutes (15 at least).
        case interval(minutes: Int)
        /// Once, at a moment.
        case once(Date)
    }

    var id: String
    var title: String
    var prompt: String
    var repeats: Repeat
    var enabled = true
    var createdAt = Date()
    var lastRunAt: Date?
    /// "done" or "failed", with what it said.
    var lastOutcome: String?
    var lastResult: String?

    /// A run missed while the Mac slept or Sayzen was closed is made up for this long after its time; later, it waits
    /// for the next one.
    static let catchUp: TimeInterval = 6 * 3600

    /// When it runs next after `date`, or nil when it never will again.
    func next(after date: Date, calendar: Calendar = .current) -> Date? {
        switch repeats {
        case .once(let at): return at > date ? at : nil
        case .interval(let minutes): return date.addingTimeInterval(TimeInterval(max(15, minutes)) * 60)
        case .daily(let hour, let minute, let weekdays):
            var components = DateComponents(); components.hour = hour; components.minute = minute; components.second = 0
            var candidate = date
            for _ in 0..<8 {
                guard let found = calendar.nextDate(after: candidate, matching: components, matchingPolicy: .nextTime) else { return nil }
                if weekdays.isEmpty || weekdays.contains(calendar.component(.weekday, from: found)) { return found }
                candidate = found
            }
            return nil
        }
    }

    /// The run that is due at `now`, if any: the latest of its times since the last run (or since it was made) that
    /// has come. After days away, that is today's, not the first one missed.
    func due(at now: Date, calendar: Calendar = .current) -> Date? {
        guard enabled else { return nil }
        let since = lastRunAt ?? createdAt
        if case .interval(let minutes) = repeats {
            let step = TimeInterval(max(15, minutes)) * 60
            let passed = floor(now.timeIntervalSince(since) / step)
            return passed >= 1 ? since.addingTimeInterval(passed * step) : nil
        }
        guard var latest = next(after: since, calendar: calendar), latest <= now else { return nil }
        // At most a year of daily times; a schedule missed for longer starts again from its latest.
        for _ in 0..<400 {
            guard let following = next(after: latest, calendar: calendar), following <= now else { break }
            latest = following
        }
        return latest
    }

    /// Whether a due run is still worth making up, or was missed by too long.
    static func catchesUp(_ due: Date, now: Date) -> Bool { now.timeIntervalSince(due) <= catchUp }

    /// When it runs next from now, for the person to see.
    func upcoming(now: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard enabled else { return nil }
        if case .interval(let minutes) = repeats {
            let at = (lastRunAt ?? createdAt).addingTimeInterval(TimeInterval(max(15, minutes)) * 60)
            return max(at, now)
        }
        if let due = due(at: now, calendar: calendar), Self.catchesUp(due, now: now) { return now }
        return next(after: now, calendar: calendar)
    }
}

// MARK: Stored and shown as JSON

extension AssistantSchedule {
    static func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
    /// An ISO 8601 date, with or without fractional seconds (a page's toISOString() has them).
    static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        if let date = ISO8601DateFormatter().date(from: text) { return date }
        let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }

    var repeatPayload: [String: Any] {
        switch repeats {
        case .daily(let hour, let minute, let weekdays):
            return ["kind": "daily", "time": String(format: "%02d:%02d", hour, minute), "weekdays": weekdays]
        case .interval(let minutes): return ["kind": "interval", "minutes": minutes]
        case .once(let at): return ["kind": "once", "at": Self.iso(at)]
        }
    }

    var payload: [String: Any] {
        var value: [String: Any] = ["id": id, "title": title, "prompt": prompt, "repeat": repeatPayload, "enabled": enabled, "createdAt": Self.iso(createdAt)]
        value["lastRunAt"] = lastRunAt.map(Self.iso) ?? NSNull()
        value["lastOutcome"] = lastOutcome ?? NSNull()
        value["lastResult"] = lastResult ?? NSNull()
        value["nextRunAt"] = upcoming().map(Self.iso) ?? NSNull()
        return value
    }

    /// The when of a schedule, from the page or the model: {kind: daily, time: "10:00", weekdays: [2,3,4,5,6]},
    /// {kind: interval, minutes: 60} or {kind: once, at: ISO date}.
    static func repeats(from value: Any?) throws -> Repeat {
        guard let value = value as? [String: Any], let kind = value["kind"] as? String else { throw Self.invalid("Say when it runs.") }
        switch kind {
        case "daily", "weekly", "weekdays":
            let time = (value["time"] as? String ?? "").split(separator: ":").compactMap { Int($0) }
            guard time.count == 2, (0..<24).contains(time[0]), (0..<60).contains(time[1]) else { throw Self.invalid("Give the time as HH:MM.") }
            var weekdays = (value["weekdays"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.intValue }
            if kind == "weekdays", weekdays.isEmpty { weekdays = [2, 3, 4, 5, 6] }
            guard weekdays.allSatisfy({ (1...7).contains($0) }) else { throw Self.invalid("Weekdays are 1 (Sunday) to 7 (Saturday).") }
            return .daily(hour: time[0], minute: time[1], weekdays: Array(Set(weekdays)).sorted())
        case "interval":
            guard let minutes = (value["minutes"] as? NSNumber)?.intValue, minutes >= 15, minutes <= 60 * 24 * 7 else {
                throw Self.invalid("Repeat at most every 15 minutes.")
            }
            return .interval(minutes: minutes)
        case "once":
            guard let at = date(value["at"]) else { throw Self.invalid("Give the moment as an ISO 8601 date.") }
            return .once(at)
        default: throw Self.invalid("A schedule repeats daily, every so many minutes, or once.")
        }
    }

    init(payload: [String: Any]) throws {
        let title = (payload["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = (payload["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, prompt.count <= 4_000 else { throw Self.invalid("Say what to do, in at most 4000 characters.") }
        self.init(id: payload["id"] as? String ?? UUID().uuidString, title: String((title.isEmpty ? prompt : title).prefix(80)), prompt: prompt,
                  repeats: try Self.repeats(from: payload["repeat"]))
        enabled = payload["enabled"] as? Bool ?? true
        createdAt = Self.date(payload["createdAt"]) ?? Date()
        lastRunAt = Self.date(payload["lastRunAt"])
        lastOutcome = payload["lastOutcome"] as? String
        lastResult = payload["lastResult"] as? String
    }

    static func invalid(_ message: String) -> LocalCommandError { LocalCommandError(message: message, code: "invalid_request") }
}
