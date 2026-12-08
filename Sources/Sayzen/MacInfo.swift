import AppKit
import EventKit
import Foundation

/// What the assistant can look at on this Mac without changing anything: Calendar and Reminders (EventKit, so repeating
/// events are included) and recent mail in Mail.app. Each reads only when a tool asks, and keeps nothing.
@MainActor enum MacInfo {
    /// Used from the main actor, and by `storedEvents` off it: EventKit's own advice for its synchronous reads.
    nonisolated(unsafe) private static let store = EKEventStore()

    // MARK: Calendar

    /// A calendar event as plain values, so it can be read off the main actor and handed back.
    struct Event: Sendable {
        var title = ""
        var start: Date
        var end: Date
        var allDay = false
        var calendar = ""
        var location: String? = nil
        var url: String? = nil
        var notes: String? = nil
        /// Nil for an event nobody is invited to.
        var attendees: [String]? = nil
    }

    /// Events from now (or from `from_hours_ago` back) to `hours` ahead, earliest first.
    static func calendar(_ arguments: [String: Any]) async throws -> String {
        try await calendar(arguments, access: { try await access(to: .event) }, read: { storedEvents(from: $0, to: $1) })
    }

    /// `read` gives the events between two moments, earliest first and at most 80; it runs off the main actor.
    static func calendar(_ arguments: [String: Any], now: Date = Date(), access: () async throws -> Void,
                         read: @escaping @Sendable (Date, Date) -> [Event]) async throws -> String {
        let hours = min(max(number(arguments["hours"]) ?? 12, 1), 24 * 14)
        let back = min(max(number(arguments["from_hours_ago"]) ?? 0, 0), 24 * 7)
        try await access()
        let start = now.addingTimeInterval(-back * 3600), end = now.addingTimeInterval(hours * 3600)
        // EventKit answers synchronously, and two weeks of a full calendar take a while: not on the main thread.
        let events = await Task.detached(priority: .userInitiated) { read(start, end) }.value
        let format = isoFormatter()
        return json(["now": format.string(from: now), "events": events.map { event -> [String: Any] in
            var row: [String: Any] = ["title": event.title, "start": format.string(from: event.start), "end": format.string(from: event.end), "allDay": event.allDay, "calendar": event.calendar]
            if let location = event.location, !location.isEmpty { row["location"] = location }
            if let url = event.url { row["url"] = url }
            if let notes = event.notes, !notes.isEmpty { row["notes"] = String(notes.prefix(400)) }
            if let attendees = event.attendees { row["attendees"] = attendees }
            return row
        }])
    }

    /// The first `limit` by start, earliest first.
    nonisolated static func earliest<Item>(_ items: [Item], limit: Int = 80, start: (Item) -> Date) -> [Item] {
        Array(items.sorted { start($0) < start($1) }.prefix(limit))
    }

    /// EventKit's events between two moments: the earliest 80, as plain values.
    nonisolated private static func storedEvents(from start: Date, to end: Date) -> [Event] {
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return earliest(store.events(matching: predicate)) { $0.startDate }.map { event in
            Event(title: event.title ?? "", start: event.startDate, end: event.endDate, allDay: event.isAllDay, calendar: event.calendar?.title ?? "",
                  location: event.location, url: event.url?.absoluteString, notes: event.notes,
                  attendees: event.attendees.flatMap { $0.isEmpty ? nil : $0.prefix(12).compactMap(\.name) })
        }
    }

    // MARK: Reminders

    /// Reminders not yet done: those due by the end of `days` from today (overdue included), or all of them.
    static func reminders(_ arguments: [String: Any]) async throws -> String {
        try await access(to: .reminder)
        let days = number(arguments["days"]).map { min(max($0, 0), 60) }
        let end = days.map { Calendar.current.startOfDay(for: Date()).addingTimeInterval(($0 + 1) * 86_400) }
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: end, calendars: nil)
        let found: [EKReminder] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { continuation.resume(returning: $0 ?? []) }
        }
        let format = isoFormatter()
        let rows = found.map { reminder -> (Date?, [String: Any]) in
            let due = reminder.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
            var row: [String: Any] = ["title": reminder.title ?? "", "list": reminder.calendar?.title ?? ""]
            if let due { row["due"] = format.string(from: due); row["overdue"] = due < Date() }
            if reminder.priority > 0 { row["priority"] = reminder.priority <= 4 ? "high" : reminder.priority == 5 ? "medium" : "low" }
            if let notes = reminder.notes, !notes.isEmpty { row["notes"] = String(notes.prefix(300)) }
            return (due, row)
        }.sorted { ($0.0 ?? .distantFuture) < ($1.0 ?? .distantFuture) }
        return json(["now": iso(Date()), "reminders": rows.prefix(80).map(\.1)])
    }

    static func access(to type: EKEntityType) async throws {
        let status = EKEventStore.authorizationStatus(for: type)
        let name = type == .event ? "Calendar" : "Reminders"
        switch status {
        case .fullAccess: return
        case .notDetermined:
            let granted = type == .event ? try await store.requestFullAccessToEvents() : try await store.requestFullAccessToReminders()
            guard granted else { throw LocalCommandError(message: "Sayzen isn't allowed to read \(name). Allow it in System Settings › Privacy & Security › \(name).") }
        default:
            throw LocalCommandError(message: "Sayzen isn't allowed to read \(name). Allow it in System Settings › Privacy & Security › \(name).")
        }
    }

    // MARK: Mail

    /// Messages received in Mail.app's inboxes in the last `hours`, newest first, with the start of each. Mail isn't
    /// opened for a look Sayzen takes on its own (`open_mail` false): it says Mail is closed instead.
    static func mail(_ arguments: [String: Any]) async throws -> String {
        let hours = min(max(number(arguments["hours"]) ?? 24, 1), 24 * 14)
        let limit = Int(min(max(number(arguments["limit"]) ?? 25, 1), 60))
        let unreadOnly = arguments["unread_only"] as? Bool ?? false
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty
        guard running || arguments["open_mail"] as? Bool == true else {
            return json(["mailOpen": false, "note": "Mail.app isn't open, so mail wasn't read. Pass open_mail true to open it."])
        }
        let script = mailScript(hours: Int(hours), limit: limit, unreadOnly: unreadOnly)
        let result = try await LocalProcess.run("/usr/bin/osascript", ["-"], input: script, timeout: 60, outputLimit: 400_000)
        guard result.status == 0 else {
            let detail = result.errors.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.contains("-1743") || detail.localizedCaseInsensitiveContains("not authorized") {
                throw LocalCommandError(message: "Sayzen isn't allowed to read Mail. Allow it in System Settings › Privacy & Security › Automation › Sayzen.")
            }
            throw LocalCommandError(message: "Mail couldn't be read: " + String(detail.prefix(300)))
        }
        return json(["now": iso(Date()), "messages": parseMail(result.output, limit: limit)])
    }

    static let messageMark = "\u{1E}", fieldMark = "\u{1F}"

    /// Which of `theDates` (the first `total` of them) are the newest `wanted`, newest first: their positions, counted
    /// from one. Of two messages received in the same second, the one Mail listed first comes first. Plain AppleScript
    /// with nothing of Mail's in it, so it can be run by itself.
    ///
    /// It takes the newest that isn't taken yet, `wanted` times. The lists are a script object's properties because
    /// AppleScript reads `item i` of such a list at once, and of a plain variable only by going through the list:
    /// that, and looking each position up in the chosen ones, made this `wanted × total × total` steps.
    static let mailSelection = """
    on newestFirst(theDates, total, wanted)
        script box
            property sortDates : theDates
            property isTaken : {}
        end script
        if (count of box's sortDates) < total then set total to count of box's sortDates
        if total < wanted then set wanted to total
        repeat total times
            set end of box's isTaken to false
        end repeat
        set chosen to {}
        repeat wanted times
            set best to 0
            repeat with i from 1 to total
                if not (item i of box's isTaken) then
                    if best = 0 then
                        set best to i
                    else if item i of box's sortDates > item best of box's sortDates then
                        set best to i
                    end if
                end if
            end repeat
            set item best of box's isTaken to true
            set end of chosen to best
        end repeat
        return chosen
    end newestFirst
    """

    /// Reads the dates of every message that matches in one go, picks the newest `limit` of them, and reads only
    /// those: Mail doesn't list messages in date order, so taking the first ones would miss the newest. The messages
    /// and their dates are two questions to Mail (it answers one property of many messages at a time).
    static func mailScript(hours: Int, limit: Int, unreadOnly: Bool) -> String {
        let filter = "date received > cutoff" + (unreadOnly ? " and read status is false" : "")
        return mailSelection + """

        set rs to character id 30
        set us to character id 31
        tell application "Mail"
            set cutoff to (current date) - (\(hours) * hours)
            set found to (messages of inbox whose \(filter))
            set total to count of found
            if total = 0 then return ""
            set theDates to date received of (messages of inbox whose \(filter))
            set wanted to \(limit)
            if total < wanted then set wanted to total
            set chosen to my newestFirst(theDates, total, wanted)
            set out to ""
            repeat with n from 1 to (count of chosen)
                set best to item n of chosen
                set m to item best of found
                set body to ""
                try
                    set body to content of m
                    if length of body > 500 then set body to text 1 thru 500 of body
                end try
                set out to out & rs & (sender of m) & us & (subject of m) & us & ((date received of m) as «class isot» as string) & us & (read status of m as string) & us & (flagged status of m as string) & us & (name of mailbox of m) & us & body
            end repeat
            return out
        end tell
        """
    }

    /// The script's records, newest first, at most `limit`.
    static func parseMail(_ output: String, limit: Int = 60) -> [[String: Any]] {
        let rows = output.components(separatedBy: messageMark).compactMap { record -> (String, [String: Any])? in
            let fields = record.components(separatedBy: fieldMark)
            guard fields.count >= 7 else { return nil }
            let body = fields[6...].joined(separator: " ").replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            return (fields[2], ["from": fields[0], "subject": fields[1], "received": fields[2], "read": fields[3] == "true",
                                "flagged": fields[4] == "true", "mailbox": fields[5], "start": String(body.trimmingCharacters(in: .whitespaces).prefix(400))])
        }
        return rows.sorted { $0.0 > $1.0 }.prefix(limit).map(\.1)
    }

    // MARK: Helpers

    /// A finite number from the model's arguments; "NaN", infinities and the like count as not given.
    static func number(_ value: Any?) -> Double? {
        ((value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)).flatMap { $0.isFinite ? $0 : nil }
    }
    private static func iso(_ date: Date) -> String { isoFormatter().string(from: date) }
    /// Made once per answer, not once per date: making one costs far more than using it.
    private static func isoFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter(); formatter.timeZone = .current; formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }
    private static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
