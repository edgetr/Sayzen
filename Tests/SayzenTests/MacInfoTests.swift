import Foundation
import XCTest
@testable import Sayzen

/// Calendar and Mail, read without holding the main thread and without choosing mail the slow way. Nothing here
/// touches the real calendar, and nothing opens or asks Mail: the choosing is plain AppleScript, run by itself.
@MainActor final class MacInfoTests: XCTestCase {
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (main: Bool, start: Date, end: Date)?
        func set(_ main: Bool, _ start: Date, _ end: Date) { lock.lock(); value = (main, start, end); lock.unlock() }
        var read: (main: Bool, start: Date, end: Date)? { lock.lock(); defer { lock.unlock() }; return value }
    }

    // MARK: Calendar

    func testTheCalendarIsReadOffTheMainThreadAndGivesTheSameRows() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000), seen = Seen()
        let events = [
            MacInfo.Event(title: "Standup", start: now.addingTimeInterval(600), end: now.addingTimeInterval(1_500), calendar: "Work",
                          location: "", url: "https://example.com/call", notes: String(repeating: "n", count: 500), attendees: ["Can", "Dana"]),
            MacInfo.Event(title: "Holiday", start: now.addingTimeInterval(86_400), end: now.addingTimeInterval(172_800), allDay: true, calendar: "Home",
                          location: "Izmir", notes: "", attendees: []),
            MacInfo.Event(start: now.addingTimeInterval(90_000), end: now.addingTimeInterval(93_600)),
        ]
        let json = try await MacInfo.calendar(["hours": 48, "from_hours_ago": 2], now: now, access: {}) { start, end in
            seen.set(Thread.isMainThread, start, end)
            return events
        }
        let read = try XCTUnwrap(seen.read)
        XCTAssertFalse(read.main, "EventKit's synchronous read does not hold the main thread")
        XCTAssertEqual(read.start, now.addingTimeInterval(-2 * 3600)); XCTAssertEqual(read.end, now.addingTimeInterval(48 * 3600))
        let rows = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["events"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["title"] as? String }, ["Standup", "Holiday", ""])
        XCTAssertEqual(Set(rows[0].keys), ["title", "start", "end", "allDay", "calendar", "url", "notes", "attendees"], "an empty location is left out")
        let stamp = ISO8601DateFormatter(); stamp.timeZone = .current; stamp.formatOptions = [.withInternetDateTime]
        XCTAssertEqual(rows[0]["start"] as? String, stamp.string(from: events[0].start)); XCTAssertEqual(rows[0]["end"] as? String, stamp.string(from: events[0].end))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["now"] as? String, stamp.string(from: now))
        XCTAssertEqual((rows[0]["notes"] as? String)?.count, 400)
        XCTAssertEqual(rows[0]["attendees"] as? [String], ["Can", "Dana"]); XCTAssertEqual(rows[0]["allDay"] as? Bool, false)
        XCTAssertEqual(Set(rows[1].keys), ["title", "start", "end", "allDay", "calendar", "location", "attendees"], "empty notes are left out")
        XCTAssertEqual(rows[1]["allDay"] as? Bool, true); XCTAssertEqual(rows[1]["attendees"] as? [String], [])
        XCTAssertEqual(Set(rows[2].keys), ["title", "start", "end", "allDay", "calendar"])

        // The limits on the arguments are what they were, and nothing is read without access.
        _ = try await MacInfo.calendar(["hours": 10_000, "from_hours_ago": 10_000], now: now, access: {}) { start, end in seen.set(Thread.isMainThread, start, end); return [] }
        XCTAssertEqual(seen.read?.start, now.addingTimeInterval(-7 * 86_400)); XCTAssertEqual(seen.read?.end, now.addingTimeInterval(14 * 86_400))
        let untouched = Seen()
        do {
            _ = try await MacInfo.calendar([:], now: now, access: { throw LocalCommandError(message: "Sayzen isn't allowed to read Calendar.") }) { start, end in untouched.set(true, start, end); return [] }
            XCTFail("refused")
        } catch { XCTAssertNil(untouched.read) }
    }

    func testEventsComeEarliestFirstAndAtMostEighty() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let starts = (0..<200).map { base.addingTimeInterval(Double(($0 * 7_919) % 200) * 60) }
        let chosen = MacInfo.earliest(starts) { $0 }
        XCTAssertEqual(chosen.count, 80)
        XCTAssertEqual(chosen, Array(starts.sorted().prefix(80)))
        XCTAssertEqual(MacInfo.earliest(Array(starts.prefix(3))) { $0 }.count, 3)
    }

    // MARK: Mail

    /// The choosing as it was written before, with a plain list and a look through the chosen ones for every position.
    static let selectionAsItWas = """
    on asItWas(theDates, total, wanted)
        if total < wanted then set wanted to total
        set chosen to {}
        repeat wanted times
            set best to 0
            repeat with i from 1 to total
                if chosen does not contain i then
                    if best = 0 then
                        set best to i
                    else if item i of theDates > item best of theDates then
                        set best to i
                    end if
                end if
            end repeat
            set end of chosen to best
        end repeat
        return chosen
    end asItWas
    """

    /// The same choosing in Swift: the newest first, and of equals the one listed first.
    private func expected(_ dates: [Int], total: Int, wanted: Int) -> [Int] {
        let total = min(total, dates.count)
        return Array((1...max(total, 1)).filter { $0 <= total }.sorted { dates[$0 - 1] != dates[$1 - 1] ? dates[$0 - 1] > dates[$1 - 1] : $0 < $1 }.prefix(wanted))
    }

    func testTheNewestMailIsChosenAsBeforeInTheSameOrder() async throws {
        var seed: UInt64 = 42
        func random(_ bound: Int) -> Int { seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return Int((seed >> 33) % UInt64(bound)) }
        var cases: [(dates: [Int], total: Int, wanted: Int)] = [
            ([5, 3, 5, 1], 4, 2), ([5, 3, 5, 1], 4, 25), ([7], 1, 1), ([2, 2, 2, 2, 2], 5, 3), ([1, 2, 3, 4, 5, 6], 6, 6), ([6, 5, 4, 3, 2, 1], 6, 4),
            ([9, 1, 8, 2, 7, 3], 4, 3),          // Mail returned more dates than messages: the extra ones aren't looked at
        ]
        for count in [10, 40, 90] { cases.append(((0..<count).map { _ in random(count / 2) }, count, [1, 25, 60][cases.count % 3])) }
        var script = MacInfo.mailSelection + "\n" + Self.selectionAsItWas + """

        on joined(theList)
            set AppleScript's text item delimiters to ","
            set theText to theList as text
            set AppleScript's text item delimiters to ""
            return theText
        end joined
        set out to ""

        """
        for (dates, total, wanted) in cases {
            let list = "{" + dates.map(String.init).joined(separator: ", ") + "}"
            script += "set out to out & joined(newestFirst(\(list), \(total), \(wanted))) & \"|\" & joined(asItWas(\(list), \(total), \(wanted))) & linefeed\n"
        }
        // Real dates, as Mail gives them, and fewer dates than messages (which used to stop the whole read).
        script += """
        set base to current date
        set out to out & joined(newestFirst({base + 30, base + 90, base, base + 90, base + 60}, 5, 3)) & "|" & joined(asItWas({base + 30, base + 90, base, base + 90, base + 60}, 5, 3)) & linefeed
        set out to out & joined(newestFirst({4, 9, 6}, 5, 2)) & linefeed
        return out
        """
        let result = try await LocalProcess.run("/usr/bin/osascript", ["-"], input: script, timeout: 60, outputLimit: 200_000)
        XCTAssertEqual(result.status, 0, result.errors)
        let lines = result.output.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, cases.count + 2)
        for (line, value) in zip(lines, cases) {
            let both = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            XCTAssertEqual(both.count, 2)
            XCTAssertEqual(both[0], both[1], "the same messages in the same order as the script chose before")
            XCTAssertEqual(both[0], expected(value.dates, total: value.total, wanted: value.wanted).map(String.init).joined(separator: ","))
        }
        XCTAssertEqual(lines[cases.count], "2,4,5|2,4,5", "dates compare as numbers do")
        XCTAssertEqual(lines[cases.count + 1], "2,3", "with fewer dates than messages, the ones there are chosen from")
    }

    func testTheMailScriptAsksMailWhatItAlwaysDid() {
        let script = MacInfo.mailScript(hours: 48, limit: 30, unreadOnly: true)
        for line in [
            "tell application \"Mail\"",
            "set cutoff to (current date) - (48 * hours)",
            "set found to (messages of inbox whose date received > cutoff and read status is false)",
            "set theDates to date received of (messages of inbox whose date received > cutoff and read status is false)",
            "set wanted to 30",
            "set chosen to my newestFirst(theDates, total, wanted)",
            "set m to item best of found",
            "set body to content of m",
            "(sender of m) & us & (subject of m) & us & ((date received of m) as «class isot» as string) & us & (read status of m as string) & us & (flagged status of m as string) & us & (name of mailbox of m) & us & body",
        ] { XCTAssertTrue(script.contains(line), line) }
        XCTAssertFalse(script.contains("chosen does not contain"), "no look through the chosen ones for every message")
        XCTAssertTrue(MacInfo.mailScript(hours: 24, limit: 25, unreadOnly: false).contains("set found to (messages of inbox whose date received > cutoff)\n"))
        XCTAssertFalse(script.contains("activate") || script.contains("launch"), "the script never opens Mail by itself")
    }
}
