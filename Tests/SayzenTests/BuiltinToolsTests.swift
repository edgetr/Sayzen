import XCTest
import AppKit
import ImageIO
@testable import Sayzen

final class BuiltinToolsTests: XCTestCase {
    @MainActor func testOpenActionRejectsProgramsWithCommandGuidance() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sh")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            _ = try await BuiltinTools.files(["action": "open", "path": file.path])
            XCTFail("the open action must not launch a script")
        } catch {
            XCTAssertEqual((error as? LocalCommandError)?.message,
                           "Sayzen opens documents and folders, not programs or scripts. Ask to run it as a command instead.")
        }
    }

    @MainActor func testOpenRefusesProgramsAndResolvesLinksBeforeOpening() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for ext in ["app", "command", "sh", "tool", "terminal", "workflow", "scpt", "applescript", "pkg", "mpkg", "jar", "webloc", "inetloc", "fileloc", "prefPane", "saver"] {
            let url = directory.appendingPathComponent("payload." + ext)
            try Data().write(to: url)
            XCTAssertThrowsError(try BuiltinTools.documentToOpen(url), ext)
        }
        let executable = directory.appendingPathComponent("innocent.txt")
        try Data().write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o701], ofItemAtPath: executable.path)
        XCTAssertThrowsError(try BuiltinTools.documentToOpen(executable))
        let link = directory.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: executable)
        XCTAssertThrowsError(try BuiltinTools.documentToOpen(link))
        let alias = directory.appendingPathComponent("alias.txt")
        let bookmark = try executable.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(bookmark, to: alias)
        XCTAssertThrowsError(try BuiltinTools.documentToOpen(alias))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: executable.path)
        XCTAssertEqual(try BuiltinTools.documentToOpen(link), executable.resolvingSymlinksInPath())
        XCTAssertEqual(try BuiltinTools.documentToOpen(alias), executable.resolvingSymlinksInPath())
        XCTAssertEqual(try BuiltinTools.documentToOpen(directory), directory.resolvingSymlinksInPath())
    }

    /// What the provider is offered is exactly what is registered, under the names the handlers answer to.
    @MainActor func testTheRegisteredCatalogIsWhatTheProviderAndSettingsSee() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-catalog-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        let tools = BuiltinTools(model: model)
        // Stop its timer before yielding: catalog inspection never reads this Mac's clipboard or runs a handler.
        tools.shutdown()
        let runtime = MCPRuntime(directory: directory)
        defer { runtime.shutdown(); model.shutdown() }
        tools.install(into: runtime)
        let expected: Set<String> = ["web:web_search", "web:fetch_url", "web:youtube_summary", "web:deep_research",
                                     "system:utilities", "system:find_read_open", "system:clipboard_history", "system:run_command", "system:run_script", "system:shortcuts",
                                     "system:calendar", "system:reminders", "system:mail",
                                     "sayzen:analyze_image", "sayzen:search_history", "sayzen:search_docs"]
        // Settings › Connections lists them from the same listing as the person's own servers.
        let listing = try await runtime.invoke("list_mcp_servers", args: [:])
        let entries = try XCTUnwrap((listing as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(Set(entries.map { "\($0["server_id"] as? String ?? ""):\($0["name"] as? String ?? "")" }), expected)
        XCTAssertTrue(entries.allSatisfy { $0["available"] as? Bool == true && $0["enabled"] as? Bool == true })
        let definitions = try await runtime.toolDefinitions()
        XCTAssertEqual(Set(definitions.compactMap { $0["name"] as? String }), Set(expected.map { "mcp__" + $0.replacingOccurrences(of: ":", with: "__") }))
    }

    func testArithmeticPrecedenceAndInvalidInputs() throws {
        XCTAssertEqual(try Arithmetic.evaluate(" -(2+3)*4 + 1.5 / .5 "), -17)
        for expression in ["1/0", "1..3", "1 2", "(1+2", "1);system('x')", "", String(repeating: " ", count: 999) + "1+2",
                           String(repeating: "(", count: 65) + "1" + String(repeating: ")", count: 65)] {
            XCTAssertThrowsError(try Arithmetic.evaluate(expression), expression)
        }
    }

    func testRequestedTimezonesUseActualOffsetsForSameInstant() throws {
        let date = ISO8601DateFormatter().date(from: "2026-10-21T12:00:00Z")!
        let result = try BuiltinDateTime.report(timezones: ["UTC", "Europe/Istanbul", "America/New_York"], at: date)
        let zones = try XCTUnwrap(result["timezones"] as? [[String: Any]])
        XCTAssertEqual(zones.map { $0["utc_offset_seconds"] as? Int }, [0, 10_800, -14_400])
        XCTAssertEqual(zones[1]["date_time"] as? String, "2026-10-21T15:00:00+03:00")
        XCTAssertThrowsError(try BuiltinDateTime.report(timezones: ["MadeUp/Timezone"]))
        XCTAssertThrowsError(try BuiltinDateTime.report(timezones: Array(repeating: "UTC", count: 11)))
    }

    func testSearchMarkupAndReadableText() {
        let results = PublicSearch.parse(Self.resultsHTML)
        XCTAssertEqual(results.map(\.url.absoluteString), ["https://example.com/one?q=a&b=c", "https://swift.org/documentation/"], "redirects unwrapped, duplicates and javascript: dropped")
        XCTAssertEqual(results.map(\.title), ["First & real", "Swift Documentation"])
        XCTAssertEqual(results.map(\.snippet), ["Source text with café ☕", "Official documentation"])
        XCTAssertEqual(PublicWeb.text("<style>hidden</style><script>evil()</script><p>Hi&nbsp;&amp; &#x2615; &#233;</p>"), "Hi & ☕ é")
    }

    @MainActor func testSearchUsesEncodedQueryAndReadsEachSourceHonestly() async throws {
        let visited = URLLog()
        let result = try await BuiltinTools.search("swift & unicode ☕", readPages: true) { url in
            await visited.append(url)
            if url.host == "html.duckduckgo.com" { return Self.resultsHTML }
            if url.host == "example.com" { throw URLError(.cannotConnectToHost) }
            return "<p>Actual source: \(url.host!)</p>"
        }
        let rows = try XCTUnwrap(try decode(result)["results"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertNil(rows[0]["text"]); XCTAssertNotNil(rows[0]["read_error"], "a failed source says so")
        XCTAssertEqual(rows[1]["text"] as? String, "Actual source: swift.org")
        let requests = await visited.values
        XCTAssertEqual(URLComponents(url: requests[0], resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "swift & unicode ☕")
        XCTAssertEqual(requests.count, 3)
    }

    @MainActor func testCancellationDuringAConcurrentSearchPropagates() async throws {
        let visited = URLLog()
        do {
            _ = try await BuiltinTools.search("test", readPages: true) { url in
                await visited.append(url)
                if url.host == "html.duckduckgo.com" { return Self.resultsHTML }
                throw CancellationError()
            }
            XCTFail("Search must propagate cancellation")
        } catch is CancellationError { }
        let requests = await visited.values
        XCTAssertTrue((2...3).contains(requests.count), "only the selected pages may already have started")
    }

    @MainActor func testFilesReadUTF8AndBoundFindWithoutOpeningAnything() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-tools-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let textFile = folder.appendingPathComponent("Meeting Notes.txt")
        try "Local café ☕".write(to: textFile, atomically: true, encoding: .utf8)
        try Data([0xFF, 0xFE]).write(to: folder.appendingPathComponent("binary"))
        try Data(repeating: 65, count: 1_000_001).write(to: folder.appendingPathComponent("large"))
        for index in 0..<60 { try Data().write(to: folder.appendingPathComponent("match-\(index)")) }
        let read = try decode(try await BuiltinTools.files(["action": "read", "path": textFile.path]))
        XCTAssertEqual(read["text"] as? String, "Local café ☕")
        let found = try decode(try await BuiltinTools.files(["action": "find", "path": folder.path, "query": "match-"]))
        XCTAssertEqual((found["files"] as? [String])?.count, 50)
        XCTAssertEqual(found["bounded"] as? Bool, true)
        for path in [folder.appendingPathComponent("binary").path, folder.path, folder.appendingPathComponent("large").path] {
            do { _ = try await BuiltinTools.files(["action": "read", "path": path]); XCTFail("\(path) must fail") } catch { }
        }
    }

    @MainActor func testClipboardObservesOnlyNewChangesAndPurgesPreviousDay() throws {
        let board = NSPasteboard(name: .init("SayzenTests-\(UUID())")); defer { board.releaseGlobally() }
        board.setString("preexisting item must not import", forType: .string)
        var now = Date(timeIntervalSince1970: 1_792_540_800)
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let history = ClipboardHistory(board: board, calendar: calendar, clock: { now })
        history.observe(); XCTAssertTrue(history.records(query: "").isEmpty)
        board.clearContents(); board.setString("Copied café", forType: .string); history.observe(); history.observe()
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertEqual(history.records(query: "CAFÉ").first?["text"] as? String, "Copied café")
        now.addTimeInterval(86_400)
        XCTAssertTrue(history.records(query: "").isEmpty)
    }

    @MainActor func testClipboardSkipsConcealedAndTransientItems() {
        let board = NSPasteboard(name: .init("SayzenTests-\(UUID())")); defer { board.releaseGlobally() }
        let history = ClipboardHistory(board: board)
        for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"] {
            board.clearContents()
            board.declareTypes([.string, NSPasteboard.PasteboardType(marker)], owner: nil)
            board.setString("hunter2-\(marker)", forType: .string)
            board.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
            history.observe()
        }
        XCTAssertTrue(history.records(query: "").isEmpty, "a password manager's copy never enters history")
        board.clearContents(); board.setString("ordinary text", forType: .string); history.observe()
        XCTAssertEqual(history.records(query: "").count, 1)
    }

    @MainActor func testClipboardKeepsImageSizesAndTextWithinItsBounds() throws {
        let board = NSPasteboard(name: .init("SayzenTests-\(UUID())")); defer { board.releaseGlobally() }
        let history = ClipboardHistory(board: board)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 16, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        if let pixels = bitmap.bitmapData { memset(pixels, 0, bitmap.bytesPerRow * bitmap.pixelsHigh) }
        var large = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        large.append(Data(repeating: 0, count: 5_000_001))
        board.clearContents(); board.setData(large, forType: .png); history.observe()
        let image = try XCTUnwrap(history.records(query: "image").first?["image"] as? [String: Any])
        XCTAssertEqual(image["width"] as? Int, 32); XCTAssertEqual(image["height"] as? Int, 16)
        XCTAssertNil(image["thumbnail_base64"], "a large image keeps its size but no thumbnail")
        for index in 0..<60 { board.clearContents(); board.setString("\(index) " + String(repeating: "é", count: 30_000), forType: .string); history.observe() }
        XCTAssertEqual(history.entries.count, 50)
        let records = history.records(query: "")
        XCTAssertLessThanOrEqual(records.count, 20)
        XCTAssertLessThanOrEqual(BuiltinTools.json(records).utf8.count, 100_000)
        XCTAssertEqual(records.first?["text_truncated"] as? Bool, true)
    }

    /// The clipboard is read only while the model can be given the tool that searches it.
    @MainActor func testTheClipboardIsWatchedOnlyWhileItsToolCanBeUsed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-clipboard-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = NSPasteboard(name: .init("SayzenTests-\(UUID())")); defer { board.releaseGlobally() }
        let history = ClipboardHistory(board: board)
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        let tools = BuiltinTools(model: model, clipboard: history); defer { tools.shutdown() }
        let copy = { (text: String) in board.clearContents(); board.setString(text, forType: .string) }

        copy("before the tools were installed"); tools.observeClipboard()
        XCTAssertFalse(tools.watchesClipboard); XCTAssertTrue(history.entries.isEmpty)

        let runtime = MCPRuntime(directory: directory.appendingPathComponent("MCP")); defer { runtime.shutdown() }
        tools.install(into: runtime)
        XCTAssertTrue(runtime.offersBuiltin(server: "system", name: "clipboard_history"))
        tools.observeClipboard()
        XCTAssertTrue(tools.watchesClipboard)
        XCTAssertTrue(history.entries.isEmpty, "what was on the clipboard when the watch began is not taken")
        copy("first"); tools.observeClipboard()
        XCTAssertEqual(history.entries.map(\.text), ["first"])

        // Set to Never: nothing more is read, and what was kept goes.
        _ = try await runtime.invoke("update_mcp_tool_approval_policy", args: ["serverId": "system", "toolName": "clipboard_history", "policy": "deny"])
        tools.observeClipboard()
        XCTAssertFalse(tools.watchesClipboard); XCTAssertTrue(history.entries.isEmpty)
        copy("copied while the tool was off"); tools.observeClipboard()
        XCTAssertTrue(history.entries.isEmpty)

        // On again: the history starts from now.
        _ = try await runtime.invoke("update_mcp_tool_approval_policy", args: ["serverId": "system", "toolName": "clipboard_history", "policy": "auto"])
        tools.observeClipboard()
        XCTAssertTrue(tools.watchesClipboard); XCTAssertTrue(history.entries.isEmpty, "nothing copied while it was off comes in")
        copy("second"); tools.observeClipboard()
        XCTAssertEqual(history.entries.map(\.text), ["second"])

        // Switched off in Settings is off too.
        _ = try await runtime.invoke("update_mcp_tool_enabled", args: ["serverId": "system", "toolName": "clipboard_history", "enabled": false])
        tools.observeClipboard()
        XCTAssertFalse(tools.watchesClipboard); XCTAssertTrue(history.entries.isEmpty)
    }

    /// A copied picture's size is known at once; its preview is made off the main thread and arrives a moment later.
    @MainActor func testACopiedPicturesPreviewIsMadeAfterTheTick() async throws {
        let board = NSPasteboard(name: .init("SayzenTests-\(UUID())")); defer { board.releaseGlobally() }
        let history = ClipboardHistory(board: board)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        if let pixels = bitmap.bitmapData { memset(pixels, 180, bitmap.bytesPerRow * bitmap.pixelsHigh) }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        board.clearContents(); board.setData(png, forType: .png); board.setString("with words", forType: .string)
        history.observe()
        let atOnce = try XCTUnwrap(history.entries.first?.image)
        XCTAssertEqual(atOnce["width"] as? Int, 320); XCTAssertEqual(atOnce["height"] as? Int, 200)
        XCTAssertEqual(atOnce["source_bytes"] as? Int, png.count); XCTAssertEqual(atOnce["source_type"] as? String, NSPasteboard.PasteboardType.png.rawValue)
        XCTAssertNil(atOnce["thumbnail_base64"], "the tick itself decodes nothing")

        await history.settle()
        let image = try XCTUnwrap(history.records(query: "words").first?["image"] as? [String: Any])
        XCTAssertEqual(image["thumbnail_mime"] as? String, "image/jpeg")
        let preview = try XCTUnwrap((image["thumbnail_base64"] as? String).flatMap { Data(base64Encoded: $0) })
        let source = try XCTUnwrap(CGImageSourceCreateWithData(preview as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 128); XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 80)
        XCTAssertEqual(Set(image.keys), ["width", "height", "source_bytes", "source_type", "thumbnail_mime", "thumbnail_base64"], "the record is what it always was")

        // A preview still on its way when the history is cleared or the picture has left the list changes nothing.
        board.clearContents(); board.setData(png, forType: .png); history.observe()
        history.clear()
        await history.settle()
        XCTAssertTrue(history.entries.isEmpty)
        // A concealed picture is never read, as before.
        board.clearContents()
        board.declareTypes([.png, NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")], owner: nil)
        board.setData(png, forType: .png); board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        history.observe(); await history.settle()
        XCTAssertTrue(history.entries.isEmpty)
    }

    /// With nothing new, a tick doesn't go through the entries; a new day still empties them.
    @MainActor func testEntriesFromAnEarlierDayGoOnTheFirstTickOfTheNext() {
        let board = NSPasteboard(name: .init("SayzenTests-\(UUID())")); defer { board.releaseGlobally() }
        var now = Date(timeIntervalSince1970: 1_792_540_800 + 23 * 3600 + 59 * 60)       // 23:59 UTC
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let history = ClipboardHistory(board: board, calendar: calendar, clock: { now })
        board.clearContents(); board.setString("late", forType: .string); history.observe()
        now.addTimeInterval(30); history.observe()
        XCTAssertEqual(history.entries.count, 1, "still the same day")
        now.addTimeInterval(60); history.observe()
        XCTAssertTrue(history.entries.isEmpty, "past midnight, with nothing new copied")
        board.clearContents(); board.setString("early", forType: .string); history.observe()
        XCTAssertEqual(history.entries.map(\.text), ["early"])
        now.addTimeInterval(-3600); history.observe()
        XCTAssertTrue(history.entries.isEmpty, "the clock set back a day")
    }

    private func decode(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }
    static let resultsHTML = """
    <a href='//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fone%3Fq%3Da%26b%3Dc&amp;rut=abc' class='result__a extra'>First &amp; <b>real</b></a>
    <a class="result__snippet" href="https://example.com">Source text with caf&#233; &#x2615;</a>
    <a href="https://swift.org/documentation/" data-x="a" class="result__a">Swift Documentation</a>
    <a href="https://swift.org/documentation/" class="result__snippet">Official documentation</a>
    <a class="result__a" href="https://swift.org/documentation/">Duplicate ignored</a>
    <a class="result__a" href="javascript:alert(1)">Unsafe ignored</a>
    """
}

private actor URLLog {
    private(set) var values: [URL] = []
    func append(_ url: URL) { values.append(url) }
}

/// Web tools reach only public HTTPS addresses.
final class PublicWebAddressTests: XCTestCase {
    func testNonGlobalAndEmbeddedPrivateIPv6IsNotPublic() throws {
        for literal in ["::a00:1", "::10.0.0.1", "fec0::1", "64:ff9b:1::c0a8:101", "2002:c0a8:101::1", "2002:a00:1::1", "100::1", "64:ff9b::a00:1", "fe80::1", "fd00::1"] {
            XCTAssertFalse(PublicWeb.isPublic(try XCTUnwrap(PublicWeb.ipAddress(literal))), literal)
        }
        for literal in ["2606:4700::1111", "2002:808:808::1", "64:ff9b::808:808", "::ffff:8.8.8.8"] {
            XCTAssertTrue(PublicWeb.isPublic(try XCTUnwrap(PublicWeb.ipAddress(literal))), literal)
        }
    }

    func testIPLiteralAndLocalAddressesAreRefusedAndPublicNamesAllowed() {
        for url in ["https://127.0.0.1/", "https://2130706433/", "https://0x7f.1/", "https://172.16.4.2/", "https://100.64.0.1/",
                    "https://[::1]/", "https://[fd00::1]/", "https://[fe80::1]/", "https://[::ffff:10.0.0.1]/",
                    "https://router/", "https://nas.local/", "https://printer.home.arpa/", "https://localhost./", "http://example.com/",
                    "https://user:pass@example.com/", "https://8.8.8.8/", "https://134744072/", "https://010.010.010.010/",
                    "https://0x08080808/", "https://0x8.010.8.8/", "https://8.8.2056/", "https://8.526344/", "https://8.8.8.8./",
                    "https://93.184.216.34/", "https://172.32.0.1/", "https://[2606:4700::1111]/",
                    "https://[::ffff:8.8.8.8]/", "https://[::ffff:808:808]/", "https://[fe80::1%25en0]/"] {
            XCTAssertFalse(PublicWeb.allowed(URL(string: url)), url)
        }
        for url in ["https://example.com/", "https://EXAMPLE.com./", "https://8.example.com/"] {
            XCTAssertTrue(PublicWeb.allowed(URL(string: url)), url)
        }
        // Names are checked by what they resolve to.
        XCTAssertFalse(PublicWeb.resolvesPublicly("localhost"))
        XCTAssertFalse(PublicWeb.resolvesPublicly("127.0.0.1"))
    }
}
