import Foundation

/// Google stopped accepting the account's sign-in (revoked, expired or changed): the connection has to sign in again.
enum GoogleAPIError: LocalizedError {
    case signInNeeded
    var errorDescription: String? { "Google asks you to sign in again: Settings › Connections." }
}

/// One Google service a connection reaches through Google's own REST APIs (not the preview MCP servers).
enum GoogleService: String, CaseIterable, Sendable {
    case gmail, calendar, drive

    /// OAuth scopes requested at sign-in; `openid` and `email` let Settings show which account is connected.
    var scopes: [String] {
        let own: [String]
        switch self {
        case .gmail: own = ["https://www.googleapis.com/auth/gmail.readonly", "https://www.googleapis.com/auth/gmail.compose"]
        case .calendar: own = ["https://www.googleapis.com/auth/calendar.readonly", "https://www.googleapis.com/auth/calendar.events"]
        case .drive: own = ["https://www.googleapis.com/auth/drive.readonly"]
        }
        return own + ["openid", "email"]
    }

    /// MCP tool definitions, as tools/list returns them.
    var tools: [[String: Any]] {
        switch self {
        case .gmail: return [
            Self.tool("search_mail", "Search Gmail", "Search the user's Gmail with Gmail search syntax (from:, to:, subject:, is:unread, newer_than:2d, label:, has:attachment). Returns one line per message: id, thread, date, sender, subject, snippet and whether it is unread. Read a message in full with read_mail.",
                      ["query": ["type": "string", "description": "Gmail search, e.g. \"is:unread newer_than:1d\". Empty lists the newest messages."],
                       "max": ["type": "integer", "minimum": 1, "maximum": 25, "description": "Messages to return, 1–25 (default 10)."]], required: [], readOnly: true),
            Self.tool("read_mail", "Read a Gmail message", "Read one Gmail message in full: its headers and text body.",
                      ["id": ["type": "string", "description": "The message id from search_mail."]], required: ["id"], readOnly: true),
            Self.tool("create_draft", "Draft an email in Gmail", "Save a plain-text email as a draft in the user's Gmail. Nothing is sent: the user reviews and sends it from Gmail. To reply, pass the thread_id and the original message's Message-ID as in_reply_to.",
                      ["to": ["type": "string", "description": "Recipients, comma separated."], "subject": ["type": "string"], "body": ["type": "string", "description": "Plain text."],
                       "cc": ["type": "string", "description": "Copy recipients, comma separated."], "thread_id": ["type": "string", "description": "The thread to add the draft to, for a reply."],
                       "in_reply_to": ["type": "string", "description": "The Message-ID header of the message being answered."]], required: ["to", "subject", "body"], readOnly: false),
        ]
        case .calendar: return [
            Self.tool("list_events", "Read Google Calendar", "List events from the user's Google calendars (every calendar they show) in a time range, soonest first: title, start, end, location, calendar, attendees, Meet link and id. Defaults to the next 24 hours.",
                      ["from": ["type": "string", "description": "Start of the range, ISO 8601 (default now)."], "to": ["type": "string", "description": "End of the range, ISO 8601."],
                       "hours": ["type": "integer", "minimum": 1, "maximum": 744, "description": "Length of the range when `to` is not given (default 24, at most 744)."],
                       "query": ["type": "string", "description": "Only events matching these words."]], required: [], readOnly: true),
            Self.tool("create_event", "Add a Google Calendar event", "Add an event to the user's Google Calendar. Use ISO 8601 date-times for a timed event, or YYYY-MM-DD dates for an all-day one (the end date is exclusive).",
                      ["title": ["type": "string"], "start": ["type": "string", "description": "ISO 8601 date-time, or YYYY-MM-DD for all day."], "end": ["type": "string", "description": "ISO 8601 date-time, or YYYY-MM-DD for all day."],
                       "description": ["type": "string"], "location": ["type": "string"], "attendees": ["type": "array", "items": ["type": "string"], "description": "Guests' email addresses; Google invites them."],
                       "calendar_id": ["type": "string", "description": "The calendar to add it to (default \"primary\")."]], required: ["title", "start", "end"], readOnly: false),
        ]
        case .drive: return [
            Self.tool("search_files", "Search Google Drive", "Search the user's Google Drive by words in a file's name or content. Returns one line per file: id, name, type, when it changed, owner and link. Read one with read_file.",
                      ["query": ["type": "string", "description": "Words to look for."], "max": ["type": "integer", "minimum": 1, "maximum": 25, "description": "Files to return, 1–25 (default 10)."]], required: ["query"], readOnly: true),
            Self.tool("read_file", "Read a Google Drive file", "Read a file from Google Drive as text: Docs and Slides as plain text, Sheets as CSV, and plain text files as they are. Other files return their details only.",
                      ["id": ["type": "string", "description": "The file id from search_files."]], required: ["id"], readOnly: true),
        ]
        }
    }

    private static func tool(_ name: String, _ title: String, _ description: String, _ properties: [String: Any], required: [String], readOnly: Bool) -> [String: Any] {
        ["name": name, "title": title, "description": description,
         "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false],
         "annotations": ["readOnlyHint": readOnly, "destructiveHint": false, "openWorldHint": true]]
    }

    /// The account's address from the ID token Google's token endpoint returned (straight over TLS, so not re-verified).
    static func accountEmail(fromIDToken token: String) -> String? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let data = GoogleText.base64URL(String(parts[1])),
              let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let email = claims["email"] as? String, !email.isEmpty else { return nil }
        return email
    }
}

/// Answers tools/call for one Google service with the account's access token.
struct GoogleAPI: Sendable {
    let service: GoogleService
    var session: URLSession = PrivateSession.shared
    /// The current access token; `true` asks for a refreshed one (after a 401).
    let token: @Sendable (_ refresh: Bool) async throws -> String

    /// An MCP tools/call result envelope. A tool-level failure (bad arguments, Google refusing the request) comes back
    /// as `isError`; this throws only for cancellation or when no token can be had.
    func call(_ name: String, arguments: [String: Any]) async throws -> [String: Any] {
        do { return Self.envelope(try await run(name, arguments: Arguments(arguments))) }
        catch let failure as ToolFailure { return Self.envelope(failure.message, error: true) }
        catch let failure as URLError where failure.code != .cancelled {
            return Self.envelope("Google couldn't be reached: \(failure.localizedDescription)", error: true)
        }
        catch let failure as URLError where failure.code == .cancelled { throw CancellationError() }
    }

    private static func envelope(_ text: String, error: Bool = false) -> [String: Any] {
        var value: [String: Any] = ["content": [["type": "text", "text": text]]]
        if error { value["isError"] = true }
        return value
    }

    private func run(_ name: String, arguments: Arguments) async throws -> String {
        switch (service, name) {
        case (.gmail, "search_mail"): return try await searchMail(arguments)
        case (.gmail, "read_mail"): return try await readMail(arguments)
        case (.gmail, "create_draft"): return try await createDraft(arguments)
        case (.calendar, "list_events"): return try await listEvents(arguments)
        case (.calendar, "create_event"): return try await createEvent(arguments)
        case (.drive, "search_files"): return try await searchFiles(arguments)
        case (.drive, "read_file"): return try await readFile(arguments)
        default: throw ToolFailure("There is no tool \(name) in this Google connection.")
        }
    }

    // MARK: Gmail

    private static let gmail = "https://gmail.googleapis.com/gmail/v1/users/me"

    private func searchMail(_ arguments: Arguments) async throws -> String {
        let query = try arguments.string("query") ?? ""
        let max = try arguments.integer("max", in: 1...25) ?? 10
        var items = [("maxResults", String(max))]
        if !query.isEmpty { items.append(("q", query)) }
        let list = try await json(url("\(Self.gmail)/messages", items))
        let ids = (list["messages"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        guard !ids.isEmpty else { return query.isEmpty ? "No messages." : "No messages match \"\(query)\"." }
        let headers = ["From", "To", "Subject", "Date"].map { ("metadataHeaders", $0) }
        let messages = try await AsyncWork.map(ids) { id in
            try Task.checkCancellation()
            let message = try await json(url("\(Self.gmail)/messages/\(try Self.segment(id))", [("format", "metadata")] + headers))
            let header = Self.headers(message["payload"] as? [String: Any])
            let unread = (message["labelIds"] as? [String] ?? []).contains("UNREAD")
            var line = "- id: \(id); thread: \(message["threadId"] as? String ?? "")"
            if let date = header["date"] { line += "; date: \(date)" }
            line += "; from: \(header["from"] ?? "unknown"); subject: \(header["subject"].map { $0.isEmpty ? "(none)" : $0 } ?? "(none)")"
            if unread { line += "; unread" }
            let snippet = GoogleText.entities(message["snippet"] as? String ?? "")
            if !snippet.isEmpty { line += "; snippet: \(snippet)" }
            return line
        }
        return ([query.isEmpty ? "\(ids.count) newest messages:" : "\(ids.count) messages for \"\(query)\":"] + messages).joined(separator: "\n")
    }

    private func readMail(_ arguments: Arguments) async throws -> String {
        let id = try arguments.required("id")
        let message = try await json(url("\(Self.gmail)/messages/\(try Self.segment(id))", [("format", "full")]))
        let payload = message["payload"] as? [String: Any]
        let header = Self.headers(payload)
        // A long body comes as an attachment of the message rather than inline: it's fetched (up to 2 MB) like one.
        func text(_ mime: String) async throws -> String? {
            switch Self.part(payload, mime: mime) {
            case .inline(let data, let charset): return GoogleText.base64URL(data).map { GoogleText.decoded($0, charset: charset) }
            case .attachment(let attachment, let size, let charset):
                guard size <= 2_000_000 else { return nil }
                let fetched = try await json(url("\(Self.gmail)/messages/\(try Self.segment(id))/attachments/\(try Self.segment(attachment))", []))
                return (fetched["data"] as? String).flatMap(GoogleText.base64URL).map { GoogleText.decoded($0, charset: charset) }
            case nil: return nil
            }
        }
        var body = try await text("text/plain") ?? ""
        if body.isEmpty, let html = try await text("text/html") { body = GoogleText.strippingHTML(html) }
        if body.isEmpty {
            body = GoogleText.entities(message["snippet"] as? String ?? "")
            if !body.isEmpty { body += "\n[Only the start of this message could be read.]" }
        }
        if body.count > 20_000 { body = String(body.prefix(20_000)) + "\n[The rest of the message is cut off.]" }
        var lines = ["id: \(id)", "thread: \(message["threadId"] as? String ?? "")"]
        for (key, label) in [("from", "From"), ("to", "To"), ("cc", "Cc"), ("date", "Date"), ("subject", "Subject"), ("message-id", "Message-ID")] {
            if let value = header[key], !value.isEmpty { lines.append("\(label): \(value)") }
        }
        if (message["labelIds"] as? [String] ?? []).contains("UNREAD") { lines.append("Unread") }
        return (lines + ["", body]).joined(separator: "\n")
    }

    private func createDraft(_ arguments: Arguments) async throws -> String {
        let to = try arguments.required("to"), subject = try arguments.string("subject") ?? "", body = try arguments.string("body") ?? ""
        let cc = try arguments.string("cc"), thread = try arguments.string("thread_id"), replyTo = try arguments.string("in_reply_to")
        for value in [to, subject, cc ?? "", replyTo ?? ""] where value.rangeOfCharacter(from: .newlines) != nil { throw ToolFailure("Recipients, subject and in_reply_to must be on one line.") }
        var lines = ["To: \(to)"]
        if let cc, !cc.isEmpty { lines.append("Cc: \(cc)") }
        lines.append("Subject: \(GoogleText.headerWord(subject))")
        if let replyTo, !replyTo.isEmpty { lines += ["In-Reply-To: \(replyTo)", "References: \(replyTo)"] }
        lines += ["MIME-Version: 1.0", "Content-Type: text/plain; charset=\"UTF-8\"", "Content-Transfer-Encoding: base64", ""]
        let encodedBody = Data(body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n").utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        let raw = lines.joined(separator: "\r\n") + "\r\n" + encodedBody
        var message: [String: Any] = ["raw": GoogleText.base64URLEncoded(Data(raw.utf8))]
        if let thread, !thread.isEmpty { message["threadId"] = thread }
        let draft = try await json(url("\(Self.gmail)/drafts", []), method: "POST", body: ["message": message])
        return "Draft saved in Gmail (draft id \(draft["id"] as? String ?? "unknown")) to \(to), subject \"\(subject)\". Nothing was sent: it waits in Gmail's Drafts."
    }

    private static func headers(_ payload: [String: Any]?) -> [String: String] {
        var result: [String: String] = [:]
        for header in payload?["headers"] as? [[String: Any]] ?? [] {
            if let name = header["name"] as? String, let value = header["value"] as? String, result[name.lowercased()] == nil { result[name.lowercased()] = value }
        }
        return result
    }

    private enum Body { case inline(String, charset: String?), attachment(id: String, size: Int, charset: String?) }
    /// The first part of this MIME type with a body, depth first (multipart/alternative inside multipart/mixed and so
    /// on): its data inline, or the attachment Gmail keeps a long one in.
    private static func part(_ payload: [String: Any]?, mime: String) -> Body? {
        guard let payload else { return nil }
        // A file attached to the mail (a .txt among them) is not its body, whatever its type.
        let disposition = headers(payload)["content-disposition"]?.lowercased() ?? ""
        if !((payload["filename"] as? String) ?? "").isEmpty || disposition.hasPrefix("attachment") { return nil }
        if (payload["mimeType"] as? String)?.lowercased() == mime, let body = payload["body"] as? [String: Any] {
            let charset = GoogleText.charset(headers(payload)["content-type"])
            if let data = body["data"] as? String, !data.isEmpty { return .inline(data, charset: charset) }
            if let attachment = body["attachmentId"] as? String, !attachment.isEmpty { return .attachment(id: attachment, size: (body["size"] as? NSNumber)?.intValue ?? 0, charset: charset) }
        }
        for child in payload["parts"] as? [[String: Any]] ?? [] { if let found = part(child, mime: mime) { return found } }
        return nil
    }

    // MARK: Calendar

    private static let calendarBase = "https://www.googleapis.com/calendar/v3"

    private func listEvents(_ arguments: Arguments) async throws -> String {
        let from = try arguments.string("from").map { try Self.date($0, field: "from") } ?? Date()
        let hours = try arguments.integer("hours", in: 1...744) ?? 24
        let to = try arguments.string("to").map { try Self.date($0, field: "to") } ?? from.addingTimeInterval(TimeInterval(hours) * 3600)
        guard to > from else { throw ToolFailure("`to` must be after `from`.") }
        guard to.timeIntervalSince(from) <= 744 * 3600 else { throw ToolFailure("Ask for at most 31 days at a time.") }
        let query = try arguments.string("query") ?? ""

        // Every calendar the person shows, across the list's pages; a long list is read up to a limit that's said.
        var listed: [[String: Any]] = [], listToken: String?
        repeat {
            var query = [("minAccessRole", "reader"), ("maxResults", "250")]
            if let listToken { query.append(("pageToken", listToken)) }
            let list = try await json(url("\(Self.calendarBase)/users/me/calendarList", query))
            listed += list["items"] as? [[String: Any]] ?? []; listToken = list["nextPageToken"] as? String
        } while listToken != nil && listed.count < 1000
        var calendars = listed.filter { $0["selected"] as? Bool == true || $0["primary"] as? Bool == true }
            .compactMap { item -> (id: String, name: String)? in
                guard let id = item["id"] as? String else { return nil }
                return (id, item["summaryOverride"] as? String ?? item["summary"] as? String ?? id)
            }
        if calendars.isEmpty { calendars = [("primary", "Calendar")] }
        let calendarLimit = 30, skipped = calendars.dropFirst(calendarLimit).map(\.name)
        calendars = Array(calendars.prefix(calendarLimit))

        var items = [("timeMin", Self.rfc3339(from)), ("timeMax", Self.rfc3339(to)), ("singleEvents", "true"), ("orderBy", "startTime"), ("maxResults", "250")]
        if !query.isEmpty { items.append(("q", query)) }
        let eventQuery = items
        let batches = try await AsyncWork.map(calendars) { calendar -> (events: [(start: Date, line: String)], failure: String?, cut: Bool) in
            try Task.checkCancellation()
            // Each calendar's events across their pages, at most 1000; past that the reply says the list was cut.
            var found: [[String: Any]] = [], token: String?
            repeat {
                var query = eventQuery
                if let token { query.append(("pageToken", token)) }
                do {
                    let page = try await json(url("\(Self.calendarBase)/calendars/\(try Self.segment(calendar.id))/events", query))
                    found += page["items"] as? [[String: Any]] ?? []; token = page["nextPageToken"] as? String
                } catch let failure as ToolFailure { return ([], "\(calendar.name): \(failure.message)", false) }
            } while token != nil && found.count < 1000
            var events: [(start: Date, line: String)] = []
            for event in found where event["status"] as? String != "cancelled" {
                let start = event["start"] as? [String: Any] ?? [:], end = event["end"] as? [String: Any] ?? [:]
                let allDay = start["dateTime"] == nil
                let startText = start["dateTime"] as? String ?? start["date"] as? String ?? ""
                var line = "- \(event["summary"] as? String ?? "(no title)"); start: \(startText); end: \(end["dateTime"] as? String ?? end["date"] as? String ?? "")"
                if allDay { line += "; all day" }
                if let location = event["location"] as? String, !location.isEmpty { line += "; location: \(location)" }
                line += "; calendar: \(calendar.name)"
                if let attendees = event["attendees"] as? [[String: Any]], !attendees.isEmpty { line += "; attendees: \(attendees.count)" }
                if let meet = event["hangoutLink"] as? String { line += "; meet: \(meet)" }
                line += "; id: \(event["id"] as? String ?? "")"
                if let link = event["htmlLink"] as? String { line += "; link: \(link)" }
                events.append(((try? Self.date(startText, field: "start")) ?? .distantFuture, line))
            }
            return (events, nil, token != nil)
        }
        let events = batches.flatMap(\.events), failures = batches.compactMap(\.failure)
        let cut = zip(calendars, batches).compactMap { $1.cut ? $0.name : nil }
        if events.isEmpty && failures.count == calendars.count, let first = failures.first { throw ToolFailure(first) }
        let range = "\(Self.rfc3339(from)) to \(Self.rfc3339(to))"
        // The soonest events, as many as fit well under the tool result's size limit; the rest are counted, not dropped
        // silently.
        let sorted = events.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element.line)
        var shown: [String] = [], size = 0
        for line in sorted { if size + line.count > 90_000 { break }; shown.append(line); size += line.count + 1 }
        var lines = events.isEmpty ? ["No events from \(range)\(query.isEmpty ? "" : " matching \"\(query)\"")."]
            : ["\(events.count) events from \(range):"] + shown
        if shown.count < sorted.count { lines.append("\(sorted.count - shown.count) later events not shown. Ask for a shorter range to see them.") }
        if !failures.isEmpty { lines.append("Couldn't read: " + failures.joined(separator: "; ")) }
        if !cut.isEmpty { lines.append("More events than shown in: " + cut.joined(separator: "; ") + ". Ask for a shorter range to see them all.") }
        if !skipped.isEmpty { lines.append("Not read (more than \(calendarLimit) calendars shown): " + skipped.joined(separator: "; ") + ".") }
        return lines.joined(separator: "\n")
    }

    private func createEvent(_ arguments: Arguments) async throws -> String {
        let title = try arguments.required("title"), startText = try arguments.required("start"), endText = try arguments.required("end")
        let calendar = try arguments.string("calendar_id").flatMap { $0.isEmpty ? nil : $0 } ?? "primary"
        let allDay = Self.isDay(startText)
        guard allDay == Self.isDay(endText) else { throw ToolFailure("Give both start and end as dates (all day) or both as date-times.") }
        let start = try Self.date(startText, field: "start"), end = try Self.date(endText, field: "end")
        guard end > start else { throw ToolFailure("The end must be after the start.") }
        func moment(_ text: String, _ date: Date) -> [String: Any] { allDay ? ["date": text] : ["dateTime": Self.rfc3339(date)] }
        var event: [String: Any] = ["summary": title, "start": moment(startText, start), "end": moment(endText, end)]
        if let description = try arguments.string("description"), !description.isEmpty { event["description"] = description }
        if let location = try arguments.string("location"), !location.isEmpty { event["location"] = location }
        if let attendees = try arguments.strings("attendees"), !attendees.isEmpty {
            guard attendees.allSatisfy({ $0.contains("@") && !$0.contains(" ") }) else { throw ToolFailure("Attendees must be email addresses.") }
            event["attendees"] = attendees.map { ["email": $0] }
        }
        // Guests get Google's invitation: without sendUpdates Google adds them silently.
        let created = try await json(url("\(Self.calendarBase)/calendars/\(try Self.segment(calendar))/events", event["attendees"] == nil ? [] : [("sendUpdates", "all")]), method: "POST", body: event)
        var text = "Event added: \(title), \(startText) to \(endText) (id \(created["id"] as? String ?? "unknown"))."
        if let link = created["htmlLink"] as? String { text += " Link: \(link)" }
        return text
    }

    private static func isDay(_ text: String) -> Bool { text.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil }

    /// ISO 8601 with or without fractional seconds or an offset (a missing offset is the Mac's own time zone), or a bare date.
    private static func date(_ text: String, field: String) throws -> Date {
        let value = text.trimmingCharacters(in: .whitespaces)
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
            let formatter = ISO8601DateFormatter(); formatter.formatOptions = options
            if let date = formatter.date(from: value) { return date }
        }
        let local = DateFormatter(); local.locale = Locale(identifier: "en_US_POSIX"); local.timeZone = .current
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd"] {
            local.dateFormat = format
            if let date = local.date(from: value) { return date }
        }
        throw ToolFailure("`\(field)` isn't an ISO 8601 date or date-time: \(text)")
    }

    private static func rfc3339(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime]; formatter.timeZone = .current
        return formatter.string(from: date)
    }

    // MARK: Drive

    private static let drive = "https://www.googleapis.com/drive/v3"
    private static let downloadLimit = 2 * 1024 * 1024

    private func searchFiles(_ arguments: Arguments) async throws -> String {
        let query = try arguments.required("query"), max = try arguments.integer("max", in: 1...25) ?? 10
        let escaped = query.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        let list = try await json(url("\(Self.drive)/files", [("q", "fullText contains '\(escaped)' and trashed = false"), ("pageSize", String(max)),
                                                               ("fields", "files(id,name,mimeType,modifiedTime,webViewLink,owners(displayName))")]))
        let files = list["files"] as? [[String: Any]] ?? []
        guard !files.isEmpty else { return "No files in Google Drive match \"\(query)\"." }
        return (["\(files.count) files for \"\(query)\":"] + files.map { file in
            var line = "- id: \(file["id"] as? String ?? ""); name: \(file["name"] as? String ?? ""); type: \(Self.kind(file["mimeType"] as? String ?? ""))"
            if let modified = file["modifiedTime"] as? String { line += "; modified: \(modified)" }
            if let owner = (file["owners"] as? [[String: Any]])?.first?["displayName"] as? String { line += "; owner: \(owner)" }
            if let link = file["webViewLink"] as? String { line += "; link: \(link)" }
            return line
        }).joined(separator: "\n")
    }

    private func readFile(_ arguments: Arguments) async throws -> String {
        let id = try arguments.required("id"), path = "\(Self.drive)/files/\(try Self.segment(id))"
        let file = try await json(url(path, [("fields", "id,name,mimeType,size,modifiedTime,webViewLink")]))
        let name = file["name"] as? String ?? id, mime = file["mimeType"] as? String ?? ""
        let details = "Name: \(name)\nType: \(Self.kind(mime))" + ((file["modifiedTime"] as? String).map { "\nModified: \($0)" } ?? "") + ((file["webViewLink"] as? String).map { "\nLink: \($0)" } ?? "")
        let exports = ["application/vnd.google-apps.document": "text/plain", "application/vnd.google-apps.spreadsheet": "text/csv", "application/vnd.google-apps.presentation": "text/plain"]
        let data: Data
        if let export = exports[mime] {
            data = try await send(url("\(path)/export", [("mimeType", export)])).0
        } else if mime.hasPrefix("text/") || ["application/json", "application/xml", "application/x-yaml", "application/yaml", "application/csv"].contains(mime) {
            if let size = Int(file["size"] as? String ?? ""), size > Self.downloadLimit { return details + "\n\nThis file is larger than 2 MB, so it wasn't read. Open it from the link." }
            data = try await send(url(path, [("alt", "media")])).0
        } else {
            return details + "\n\nThis kind of file can't be read as text. Open it from the link."
        }
        guard data.count <= Self.downloadLimit else { return details + "\n\nThis file is larger than 2 MB, so it wasn't read. Open it from the link." }
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        if text.count > 40_000 { text = String(text.prefix(40_000)) + "\n[The rest of the file is cut off.]" }
        return details + "\n\n" + text
    }

    private static func kind(_ mime: String) -> String {
        ["application/vnd.google-apps.document": "Google Doc", "application/vnd.google-apps.spreadsheet": "Google Sheet", "application/vnd.google-apps.presentation": "Google Slides",
         "application/vnd.google-apps.folder": "folder", "application/vnd.google-apps.form": "Google Form", "application/pdf": "PDF"][mime] ?? mime
    }

    // MARK: Requests

    /// A path segment for an id from the model: anything outside the unreserved characters is percent-encoded, so an id
    /// can't climb out of its path.
    private static func segment(_ value: String) throws -> String {
        guard !value.isEmpty, value.count <= 1024 else { throw ToolFailure("That id isn't valid.") }
        return GoogleText.percentEncoded(value)
    }

    private func url(_ base: String, _ items: [(String, String)]) throws -> URL {
        guard var components = URLComponents(string: base) else { throw ToolFailure("That request isn't valid.") }
        if !items.isEmpty { components.percentEncodedQueryItems = items.map { URLQueryItem(name: $0.0, value: GoogleText.percentEncoded($0.1)) } }
        guard let url = components.url else { throw ToolFailure("That request isn't valid.") }
        return url
    }

    private func json(_ url: URL, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        let (data, _) = try await send(url, method: method, body: body)
        guard let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw ToolFailure("Google sent an answer Sayzen couldn't read.") }
        return value
    }

    /// One request with the access token; a 401 refreshes the token and tries once more, a second one means signing in again.
    private func send(_ url: URL, method: String = "GET", body: [String: Any]? = nil) async throws -> (Data, HTTPURLResponse) {
        var refreshed = false
        while true {
            try Task.checkCancellation()
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            request.httpMethod = method
            request.setValue("Bearer \(try await token(refreshed))", forHTTPHeaderField: "Authorization")
            // The token may have taken a refresh: a connection switched off or replaced meanwhile sends nothing.
            try Task.checkCancellation()
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let body {
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            }
            let (data, raw) = try await session.data(for: request)
            guard let response = raw as? HTTPURLResponse else { throw ToolFailure("Google sent an answer Sayzen couldn't read.") }
            if response.statusCode == 401 {
                if refreshed { throw GoogleAPIError.signInNeeded }
                refreshed = true; continue
            }
            guard (200..<300).contains(response.statusCode) else { throw ToolFailure(Self.failure(data, status: response.statusCode)) }
            return (data, response)
        }
    }

    private static func failure(_ data: Data, status: Int) -> String {
        let error = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"]
        let message = (error as? [String: Any])?["message"] as? String ?? error as? String
        switch status {
        case 403: return "Google refused this (HTTP 403)\(message.map { ": \($0)" } ?? "."). The connection may lack this permission; connecting it again in Settings › Connections asks for it."
        case 404: return "Google found nothing with that id (HTTP 404)."
        case 429: return "Google is limiting requests right now (HTTP 429). Try again in a minute."
        default: return "Google refused the request (HTTP \(status))\(message.map { ": \($0)" } ?? ".")"
        }
    }
}

/// Typed reads of a tool's arguments; a wrong type is the model's mistake, answered as a tool error.
private struct Arguments {
    let raw: [String: Any]
    init(_ raw: [String: Any]) { self.raw = raw }
    func string(_ key: String) throws -> String? {
        guard let value = raw[key], !(value is NSNull) else { return nil }
        guard let text = value as? String else { throw failure("`\(key)` must be text.") }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func required(_ key: String) throws -> String {
        guard let text = try string(key), !text.isEmpty else { throw failure("`\(key)` is required.") }
        return text
    }
    func integer(_ key: String, in range: ClosedRange<Int>) throws -> Int? {
        guard let value = raw[key], !(value is NSNull) else { return nil }
        let number: Int?
        if let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue == value.doubleValue.rounded() { number = value.intValue }
        else { number = nil }
        guard let number, range.contains(number) else { throw failure("`\(key)` must be a whole number from \(range.lowerBound) to \(range.upperBound).") }
        return number
    }
    func strings(_ key: String) throws -> [String]? {
        guard let value = raw[key], !(value is NSNull) else { return nil }
        guard let list = value as? [String], list.count <= 100 else { throw failure("`\(key)` must be a list of text.") }
        return list.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    private func failure(_ message: String) -> Error { ToolFailure(message) }
}

/// Text helpers for Google's encodings: base64url bodies, RFC 2047 headers, HTML bodies and query values.
enum GoogleText {
    static func base64URL(_ text: String) -> Data? {
        var value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/").filter { !$0.isWhitespace }
        while value.count % 4 != 0 { value += "=" }
        return Data(base64Encoded: value)
    }
    static func base64URLString(_ text: String) -> String? { base64URL(text).map { String(decoding: $0, as: UTF8.self) } }
    /// Body bytes in the charset their part declares (ISO-8859-9, Windows-1254…), UTF-8 when none or unknown.
    static func decoded(_ data: Data, charset: String?) -> String {
        if let charset, !charset.isEmpty {
            let encoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if encoding != kCFStringEncodingInvalidId, let text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) { return text }
        }
        return String(decoding: data, as: UTF8.self)
    }
    /// The charset parameter of a Content-Type header value.
    static func charset(_ contentType: String?) -> String? {
        guard let contentType else { return nil }
        for parameter in contentType.split(separator: ";").dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2, pair[0].lowercased() == "charset" { return pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        }
        return nil
    }
    static func base64URLEncoded(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    /// A header value as-is when it is plain ASCII, else an RFC 2047 encoded word.
    static func headerWord(_ text: String) -> String {
        text.unicodeScalars.allSatisfy({ $0.isASCII }) ? text : "=?UTF-8?B?\(Data(text.utf8).base64EncodedString())?="
    }
    static func percentEncoded(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
    static func entities(_ text: String) -> String {
        var value = text
        for (entity, character) in [("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&amp;", "&")] {
            value = value.replacingOccurrences(of: entity, with: character)
        }
        return value
    }
    static func strippingHTML(_ html: String) -> String {
        var value = html.replacingOccurrences(of: #"(?is)<(script|style|head)\b.*?</\1\s*>"#, with: "", options: .regularExpression)
        value = value.replacingOccurrences(of: #"(?i)<br\s*/?>|</(p|div|li|tr|h[1-6])\s*>"#, with: "\n", options: .regularExpression)
        value = value.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        value = entities(value).replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        return value.replacingOccurrences(of: #"\s*\n\s*(\n\s*)+"#, with: "\n\n", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A tool-level failure: told to the model as an isError result, never thrown out of `GoogleAPI.call`.
private struct ToolFailure: Error { let message: String; init(_ message: String) { self.message = message } }
