import Foundation
import XCTest
@testable import Sayzen

/// Google's REST tools: the requests they build, how their answers read, the 401 refresh and argument errors.
final class GoogleConnectionsTests: XCTestCase {
    override func tearDown() { GoogleMockURLProtocol.handler = nil; GoogleMockURLProtocol.requests = []; super.tearDown() }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GoogleMockURLProtocol.self]
        return URLSession(configuration: configuration)
    }
    private func api(_ service: GoogleService, tokens: TokenLog = TokenLog()) -> GoogleAPI {
        GoogleAPI(service: service, session: session(), token: { refresh in tokens.next(refresh) })
    }
    private static func json(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value) }
    private static func text(_ envelope: [String: Any]) -> String { ((envelope["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "" }
    private static func query(_ request: URLRequest) -> [String: [String]] {
        var values: [String: [String]] = [:]
        for item in URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [] { values[item.name, default: []].append(item.value ?? "") }
        return values
    }

    func testA401RefreshesTheTokenAndRetriesOnce() async throws {
        let tokens = TokenLog()
        GoogleMockURLProtocol.handler = { request, _ in
            request.value(forHTTPHeaderField: "Authorization") == "Bearer token-2" ? (200, Self.json(["files": []])) : (401, Data())
        }
        let result = try await api(.drive, tokens: tokens).call("search_files", arguments: ["query": "plan"])
        XCTAssertNil(result["isError"]); XCTAssertTrue(Self.text(result).contains("No files"))
        XCTAssertEqual(tokens.asked, [false, true], "the first token, then one refreshed token")
        XCTAssertEqual(GoogleMockURLProtocol.requests.count, 2)
    }

    func testASecond401MeansSigningInAgain() async {
        GoogleMockURLProtocol.handler = { _, _ in (401, Data()) }
        do { _ = try await api(.gmail).call("search_mail", arguments: [:]); XCTFail("expected signInNeeded") }
        catch { XCTAssertTrue(error is GoogleAPIError); XCTAssertFalse(error.localizedDescription.contains("token-")) }
        XCTAssertEqual(GoogleMockURLProtocol.requests.count, 2, "no third attempt")
    }

    func testSearchMailListsThenReadsEachMessagesHeaders() async throws {
        GoogleMockURLProtocol.handler = { request, _ in
            let path = request.url!.path
            if path.hasSuffix("/messages") { return (200, Self.json(["messages": [["id": "m1", "threadId": "t1"], ["id": "m2", "threadId": "t2"]]])) }
            let id = path.components(separatedBy: "/").last!
            return (200, Self.json(["id": id, "threadId": id == "m1" ? "t1" : "t2", "labelIds": id == "m1" ? ["INBOX", "UNREAD"] : ["INBOX"], "snippet": "Can&#39;t wait &amp; see",
                                    "payload": ["headers": [["name": "From", "value": "Can <can@example.com>"], ["name": "Subject", "value": "Invoice \(id)"], ["name": "Date", "value": "Mon, 26 Oct 2026 09:00:00 +0300"]]]]))
        }
        let result = try await api(.gmail).call("search_mail", arguments: ["query": "is:unread from:can+invoice", "max": 5])
        let list = GoogleMockURLProtocol.requests[0]
        XCTAssertEqual(list.url!.absoluteString.components(separatedBy: "?").first, "https://gmail.googleapis.com/gmail/v1/users/me/messages")
        XCTAssertEqual(Self.query(list)["q"], ["is:unread from:can+invoice"], "a + stays a +")
        XCTAssertTrue(list.url!.absoluteString.contains("from%3Acan%2Binvoice"))
        XCTAssertEqual(Self.query(list)["maxResults"], ["5"])
        let metadata = GoogleMockURLProtocol.requests[1]
        XCTAssertEqual(Self.query(metadata)["format"], ["metadata"]); XCTAssertEqual(Self.query(metadata)["metadataHeaders"], ["From", "To", "Subject", "Date"])
        let text = Self.text(result)
        XCTAssertTrue(text.contains("- id: m1; thread: t1; date: Mon, 26 Oct 2026 09:00:00 +0300; from: Can <can@example.com>; subject: Invoice m1; unread; snippet: Can't wait & see"), text)
        XCTAssertTrue(text.contains("- id: m2") && !text.contains("subject: Invoice m2; unread"))
    }

    func testReadMailDecodesTheTextPartOfANestedMultipart() async throws {
        let body = GoogleText.base64URLEncoded(Data("Merhaba Ege,\nfatura ekte. ✓".utf8))
        GoogleMockURLProtocol.handler = { _, _ in
            (200, Self.json(["id": "m1", "threadId": "t1", "labelIds": ["UNREAD"], "payload": ["mimeType": "multipart/mixed", "headers": [["name": "Subject", "value": "Fatura"], ["name": "Message-ID", "value": "<abc@mail>"]],
                "parts": [["mimeType": "multipart/alternative", "parts": [["mimeType": "text/html", "body": ["data": GoogleText.base64URLEncoded(Data("<p>html</p>".utf8))]], ["mimeType": "text/plain", "body": ["data": body]]]],
                          ["mimeType": "application/pdf", "filename": "fatura.pdf", "body": ["attachmentId": "a1"]]]]]))
        }
        let text = Self.text(try await api(.gmail).call("read_mail", arguments: ["id": "m1"]))
        XCTAssertEqual(Self.query(GoogleMockURLProtocol.requests[0])["format"], ["full"])
        XCTAssertTrue(text.contains("Subject: Fatura") && text.contains("Message-ID: <abc@mail>") && text.contains("Unread"), text)
        XCTAssertTrue(text.hasSuffix("Merhaba Ege,\nfatura ekte. ✓"), text)
    }

    func testReadMailFallsBackToStrippedHTML() async throws {
        GoogleMockURLProtocol.handler = { _, _ in
            (200, Self.json(["id": "m1", "payload": ["mimeType": "text/html", "body": ["data": GoogleText.base64URLEncoded(Data("<style>p{}</style><p>Hello&nbsp;there</p><p>Second</p>".utf8))]]]))
        }
        let text = Self.text(try await api(.gmail).call("read_mail", arguments: ["id": "m1"]))
        XCTAssertTrue(text.hasSuffix("Hello there\nSecond"), text)
    }

    func testCreateDraftEncodesANonASCIISubjectAndTheRawMessage() async throws {
        var sent: [String: Any] = [:]
        GoogleMockURLProtocol.handler = { request, body in
            sent = (try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: Any] ?? [:]
            return (200, Self.json(["id": "d1"]))
        }
        let result = try await api(.gmail).call("create_draft", arguments: ["to": "can@example.com", "subject": "Fatura ödemesi", "body": "Selam,\nekte.", "thread_id": "t1", "in_reply_to": "<abc@mail>"])
        let request = GoogleMockURLProtocol.requests[0]
        XCTAssertEqual(request.httpMethod, "POST"); XCTAssertEqual(request.url!.absoluteString, "https://gmail.googleapis.com/gmail/v1/users/me/drafts")
        let message = try XCTUnwrap(sent["message"] as? [String: Any])
        XCTAssertEqual(message["threadId"] as? String, "t1")
        let raw = try XCTUnwrap(GoogleText.base64URLString(try XCTUnwrap(message["raw"] as? String)))
        XCTAssertTrue(raw.contains("To: can@example.com\r\n"))
        XCTAssertTrue(raw.contains("Subject: =?UTF-8?B?\(Data("Fatura ödemesi".utf8).base64EncodedString())?=\r\n"), raw)
        XCTAssertTrue(raw.contains("In-Reply-To: <abc@mail>\r\nReferences: <abc@mail>\r\n"))
        let encodedBody = try XCTUnwrap(raw.components(separatedBy: "\r\n\r\n").last)
        XCTAssertEqual(String(decoding: Data(base64Encoded: encodedBody, options: .ignoreUnknownCharacters)!, as: UTF8.self), "Selam,\r\nekte.")
        XCTAssertTrue(Self.text(result).contains("Nothing was sent"))
    }

    func testCreateDraftRefusesHeaderInjection() async throws {
        GoogleMockURLProtocol.handler = { _, _ in XCTFail("nothing is sent"); return (500, Data()) }
        let result = try await api(.gmail).call("create_draft", arguments: ["to": "a@example.com\r\nBcc: b@example.com", "subject": "Hi", "body": ""])
        XCTAssertEqual(result["isError"] as? Bool, true)
    }

    func testListEventsMergesSelectedCalendarsByStart() async throws {
        GoogleMockURLProtocol.handler = { request, _ in
            let path = request.url!.path
            if path.hasSuffix("/calendarList") {
                return (200, Self.json(["items": [["id": "primary@example.com", "summary": "Ege", "primary": true, "selected": true], ["id": "team#holiday@group.v.calendar.google.com", "summary": "Team", "selected": true],
                                                  ["id": "hidden", "summary": "Hidden", "selected": false]]]))
            }
            if path.contains("primary") {
                return (200, Self.json(["items": [["id": "e2", "summary": "Design review", "start": ["dateTime": "2026-10-26T16:30:00+03:00"], "end": ["dateTime": "2026-10-26T17:30:00+03:00"], "hangoutLink": "https://meet.google.com/x", "attendees": [["email": "a"], ["email": "b"]]],
                                                  ["id": "gone", "summary": "Cancelled", "status": "cancelled", "start": ["dateTime": "2026-10-26T10:00:00+03:00"], "end": ["dateTime": "2026-10-26T11:00:00+03:00"]]]]))
            }
            return (200, Self.json(["items": [["id": "e1", "summary": "Standup", "location": "Room 2", "start": ["dateTime": "2026-10-26T09:30:00+03:00"], "end": ["dateTime": "2026-10-26T09:45:00+03:00"]],
                                              ["id": "e3", "summary": "Holiday", "start": ["date": "2026-10-29"], "end": ["date": "2026-10-30"]]]]))
        }
        let text = Self.text(try await api(.calendar).call("list_events", arguments: ["from": "2026-10-26T00:00:00+03:00", "hours": 96, "query": "review"]))
        let requests = GoogleMockURLProtocol.requests
        XCTAssertEqual(requests.count, 3, "the list, then the two selected calendars")
        XCTAssertTrue(requests.dropFirst().contains { $0.url!.absoluteString.contains("/calendars/team%23holiday%40group.v.calendar.google.com/events") })
        let events = Self.query(requests[1])
        XCTAssertEqual(events["singleEvents"], ["true"]); XCTAssertEqual(events["orderBy"], ["startTime"]); XCTAssertEqual(events["q"], ["review"])
        let lines = text.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 4, text)
        XCTAssertTrue(lines[1].hasPrefix("- Standup;") && lines[1].contains("location: Room 2") && lines[1].contains("calendar: Team"), text)
        XCTAssertTrue(lines[2].hasPrefix("- Design review;") && lines[2].contains("attendees: 2") && lines[2].contains("meet: https://meet.google.com/x"), text)
        XCTAssertTrue(lines[3].hasPrefix("- Holiday;") && lines[3].contains("all day"), text)
        XCTAssertFalse(text.contains("Cancelled"))
    }

    private static func calendarEvent(_ id: String, hour: String) -> [String: Any] {
        ["id": id, "summary": id, "start": ["dateTime": "2026-10-26T\(hour):00:00Z"], "end": ["dateTime": "2026-10-26T\(hour):30:00Z"]]
    }
    private static func pagedCalendars(_ request: URLRequest) -> (Int, Data) {
        let path = request.url!.path, page: String? = query(request)["pageToken"]?.first
        if path.hasSuffix("/calendarList") {
            // Eleven calendars over two pages: the eleventh used to be left out.
            let ids: ClosedRange<Int> = page == nil ? 1...6 : 7...11
            var body: [String: Any] = ["items": ids.map { number -> [String: Any] in ["id": "c\(number)", "summary": "Cal \(number)", "selected": true] }]
            if page == nil { body["nextPageToken"] = "more" }
            return (200, json(body))
        }
        if path.contains("/calendars/c11/") {
            // Its events over two pages too.
            var body: [String: Any] = ["items": [calendarEvent(page == nil ? "late-one" : "late-two", hour: page == nil ? "10" : "11")]]
            if page == nil { body["nextPageToken"] = "p2" }
            return (200, json(body))
        }
        return (200, json(["items": [Any]()]))
    }

    func testListEventsFollowsEveryPageOfCalendarsAndEvents() async throws {
        GoogleMockURLProtocol.handler = { request, _ in Self.pagedCalendars(request) }
        let text = Self.text(try await api(.calendar).call("list_events", arguments: ["from": "2026-10-26T00:00:00Z", "hours": 24]))
        XCTAssertTrue(text.contains("late-one") && text.contains("late-two"), text)
        XCTAssertFalse(text.contains("More events than shown"), text)
    }

    func testAVeryBusyRangeIsCutToFitAndSaysSo() async throws {
        GoogleMockURLProtocol.handler = { request, _ in
            if request.url!.path.hasSuffix("/calendarList") { return (200, Self.json(["items": [["id": "busy", "summary": "Busy", "selected": true]]])) }
            let items: [[String: Any]] = (0..<1000).map { number in
                ["id": "event-\(number)", "summary": String(repeating: "Planning session ", count: 8) + "\(number)", "location": String(repeating: "Room ", count: 10),
                 "start": ["dateTime": "2026-10-26T10:00:00Z"], "end": ["dateTime": "2026-10-26T11:00:00Z"]]
            }
            return (200, Self.json(["items": items]))
        }
        let text = Self.text(try await api(.calendar).call("list_events", arguments: ["from": "2026-10-26T00:00:00Z", "hours": 48]))
        XCTAssertLessThan(text.count, 128_000)
        XCTAssertTrue(text.contains("later events not shown"), String(text.suffix(200)))
    }

    func testReadMailFetchesALongBodyKeptAsAnAttachment() async throws {
        GoogleMockURLProtocol.handler = { request, _ in
            if request.url!.path.hasSuffix("/attachments/att-1") { return (200, Self.json(["data": GoogleText.base64URLEncoded(Data("The whole long message.".utf8))])) }
            return (200, Self.json(["id": "m1", "threadId": "t1", "snippet": "The whole", "payload": ["mimeType": "multipart/alternative", "headers": [["name": "Subject", "value": "Long"]],
                "parts": [["mimeType": "text/plain", "body": ["attachmentId": "att-1", "size": 120_000]]]]]))
        }
        let text = Self.text(try await api(.gmail).call("read_mail", arguments: ["id": "m1"]))
        XCTAssertTrue(text.contains("The whole long message."), text)
        XCTAssertFalse(text.contains("Only the start"), text)
        XCTAssertEqual(GoogleMockURLProtocol.requests.last?.url?.path, "/gmail/v1/users/me/messages/m1/attachments/att-1")
    }

    func testAnAttachedTextFileIsNotTakenForTheBody() async throws {
        GoogleMockURLProtocol.handler = { request, _ in
            if request.url!.path.contains("/attachments/") { return (200, Self.json(["data": GoogleText.base64URLEncoded(Data("notes.txt contents".utf8))])) }
            return (200, Self.json(["id": "m2", "threadId": "t2", "snippet": "Hello", "payload": ["mimeType": "multipart/mixed", "headers": [["name": "Subject", "value": "Notes"]], "parts": [
                ["mimeType": "text/html", "body": ["data": GoogleText.base64URLEncoded(Data("<p>The real message.</p>".utf8))]],
                ["mimeType": "text/plain", "filename": "notes.txt", "headers": [["name": "Content-Disposition", "value": "attachment; filename=notes.txt"]], "body": ["attachmentId": "att-2", "size": 40]],
            ]]]))
        }
        let text = Self.text(try await api(.gmail).call("read_mail", arguments: ["id": "m2"]))
        XCTAssertTrue(text.contains("The real message."), text)
        XCTAssertFalse(text.contains("notes.txt contents"), text)
    }

    func testABodyIsReadInTheCharsetItDeclares() async throws {
        let latin5 = "Çalışma planı: öğleden sonra gönderilecek.".data(using: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.isoLatin5.rawValue))))!
        GoogleMockURLProtocol.handler = { _, _ in
            (200, Self.json(["id": "m3", "threadId": "t3", "payload": ["mimeType": "text/plain", "headers": [["name": "Content-Type", "value": "text/plain; charset=\"ISO-8859-9\""]],
                                                                       "body": ["data": GoogleText.base64URLEncoded(latin5)]]]))
        }
        let text = Self.text(try await api(.gmail).call("read_mail", arguments: ["id": "m3"]))
        XCTAssertTrue(text.contains("Çalışma planı: öğleden sonra gönderilecek."), text)
    }

    func testCreateEventSendsTimedAndAllDayMoments() async throws {
        var sent: [[String: Any]] = []
        GoogleMockURLProtocol.handler = { _, body in
            sent.append((try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: Any] ?? [:]); return (200, Self.json(["id": "new", "htmlLink": "https://calendar.google.com/e"]))
        }
        let timed = try await api(.calendar).call("create_event", arguments: ["title": "Call Deniz", "start": "2026-10-27T18:00:00+03:00", "end": "2026-10-27T18:30:00+03:00", "attendees": ["deniz@example.com"]])
        XCTAssertNil(timed["isError"]); XCTAssertEqual(GoogleMockURLProtocol.requests[0].url!.path, "/calendar/v3/calendars/primary/events")
        XCTAssertEqual(Self.query(GoogleMockURLProtocol.requests[0])["sendUpdates"], ["all"], "guests get their invitation")
        XCTAssertNotNil((sent[0]["start"] as? [String: Any])?["dateTime"]); XCTAssertEqual((sent[0]["attendees"] as? [[String: Any]])?.first?["email"] as? String, "deniz@example.com")
        _ = try await api(.calendar).call("create_event", arguments: ["title": "Off", "start": "2026-10-29", "end": "2026-10-30"])
        XCTAssertEqual((sent[1]["start"] as? [String: Any])?["date"] as? String, "2026-10-29")
        let mixed = try await api(.calendar).call("create_event", arguments: ["title": "Bad", "start": "2026-10-29", "end": "2026-10-29T10:00:00Z"])
        XCTAssertEqual(mixed["isError"] as? Bool, true)
    }

    func testReadFileExportsAGoogleDocAsPlainText() async throws {
        GoogleMockURLProtocol.handler = { request, _ in
            if request.url!.path.hasSuffix("/export") { return (200, Data("\u{FEFF}Release plan\n1. Ship".utf8)) }
            return (200, Self.json(["id": "doc1", "name": "Plan", "mimeType": "application/vnd.google-apps.document", "webViewLink": "https://docs.google.com/d"]))
        }
        let text = Self.text(try await api(.drive).call("read_file", arguments: ["id": "doc1"]))
        let export = GoogleMockURLProtocol.requests[1]
        XCTAssertEqual(export.url!.path, "/drive/v3/files/doc1/export"); XCTAssertEqual(Self.query(export)["mimeType"], ["text/plain"])
        XCTAssertTrue(text.hasPrefix("Name: Plan\nType: Google Doc") && text.hasSuffix("\n\nRelease plan\n1. Ship"), text)
    }

    func testSearchFilesEscapesTheQuery() async throws {
        GoogleMockURLProtocol.handler = { _, _ in (200, Self.json(["files": [["id": "f1", "name": "Q3 plan", "mimeType": "application/pdf", "owners": [["displayName": "Ege"]]]]])) }
        let text = Self.text(try await api(.drive).call("search_files", arguments: ["query": "Ege's plan"]))
        XCTAssertEqual(Self.query(GoogleMockURLProtocol.requests[0])["q"], ["fullText contains 'Ege\\'s plan' and trashed = false"])
        XCTAssertTrue(text.contains("- id: f1; name: Q3 plan; type: PDF; owner: Ege"), text)
    }

    func testBadArgumentsAndGoogleFailuresAreToolErrors() async throws {
        GoogleMockURLProtocol.handler = { _, _ in (404, Self.json(["error": ["message": "Not Found"]])) }
        for (service, name, arguments) in [(GoogleService.gmail, "search_mail", ["max": 99] as [String: Any]), (.gmail, "search_mail", ["max": true]), (.gmail, "read_mail", [:]),
                                           (.calendar, "list_events", ["from": "tomorrow"]), (.drive, "search_files", ["query": 3]), (.drive, "send_file", [:]), (.gmail, "list_events", [:])] {
            let result = try await api(service).call(name, arguments: arguments)
            XCTAssertEqual(result["isError"] as? Bool, true, "\(service) \(name) \(arguments)")
        }
        XCTAssertTrue(GoogleMockURLProtocol.requests.isEmpty, "bad arguments never reach Google")
        let missing = try await api(.gmail).call("read_mail", arguments: ["id": "../../drafts"])
        XCTAssertEqual(missing["isError"] as? Bool, true); XCTAssertTrue(Self.text(missing).contains("404"))
        XCTAssertTrue(GoogleMockURLProtocol.requests[0].url!.absoluteString.contains("/messages/..%2F..%2Fdrafts"), "an id stays one path segment")
    }

    func testAccountEmailComesFromTheIDTokenPayload() {
        let payload = GoogleText.base64URLEncoded(Self.json(["email": "ege@example.com", "sub": "1"]))
        XCTAssertEqual(GoogleService.accountEmail(fromIDToken: "eyJhbGciOiJSUzI1NiJ9.\(payload).signature"), "ege@example.com")
        XCTAssertNil(GoogleService.accountEmail(fromIDToken: "not-a-jwt"))
    }

    func testEveryToolHasAnObjectSchemaAndAReadOnlyHint() throws {
        let writes: Set<String> = ["create_draft", "create_event"]
        for service in GoogleService.allCases {
            XCTAssertTrue(service.scopes.contains("openid") && service.scopes.contains("email"))
            XCTAssertFalse(service.tools.isEmpty)
            for tool in service.tools {
                let name = try XCTUnwrap(tool["name"] as? String)
                let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
                XCTAssertEqual(schema["type"] as? String, "object"); XCTAssertNotNil(schema["properties"] as? [String: Any])
                let properties = schema["properties"] as! [String: Any]
                for required in schema["required"] as? [String] ?? [] { XCTAssertNotNil(properties[required], "\(name) requires a declared \(required)") }
                XCTAssertEqual((tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, !writes.contains(name), name)
                XCTAssertTrue(JSONSerialization.isValidJSONObject(tool))
            }
        }
    }
}

/// Which tokens a test's API asked for, handing out token-1, token-2, …
private final class TokenLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [Bool] = []
    var asked: [Bool] { lock.withLock { log } }
    func next(_ refresh: Bool) -> String { lock.withLock { log.append(refresh); return "token-\(log.count)" } }
}

private final class GoogleMockURLProtocol: URLProtocol {
    static var handler: ((URLRequest, Data?) throws -> (Int, Data))?
    static var requests: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            var data = Data(); stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let read = stream.read(&buffer, maxLength: buffer.count); if read <= 0 { break }; data.append(buffer, count: read) }
            body = data
        }
        Self.requests.append(request)
        do {
            guard let handler = Self.handler else { throw URLError(.unsupportedURL) }
            let (status, data) = try handler(request, body)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
