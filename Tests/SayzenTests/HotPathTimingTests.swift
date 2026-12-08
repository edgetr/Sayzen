import AppKit
import XCTest
@testable import Sayzen

/// Answers a Codex app-server's requests at once, so a task starts without a process.
@MainActor
private final class TimingAgentTransport: AgentCLITransport {
    var onMessage: (([String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onFailure: ((Error) -> Void)?
    func start(_ specification: AgentLaunchSpecification) throws {}
    func send(_ message: [String: Any]) async throws {
        guard let id = message["id"] as? Int, let method = message["method"] as? String else { return }
        let result: [String: Any]
        switch method {
        case "thread/start", "thread/resume": result = ["thread": ["id": "timing-thread"]]
        case "turn/start": result = ["turn": ["id": "timing-turn"]]
        default: result = [:]
        }
        onMessage?(["id": id, "result": result])
    }
    func stop() {}
    func deliver(_ value: [String: Any]) { onMessage?(value) }
}

/// How long the paths the audit named take, printed as `TIMING <name>: …` lines. Skipped unless
/// SAYZEN_HOT_PATH_TIMING=1; nothing here asserts a duration, so a slow machine can't fail it.
@MainActor final class HotPathTimingTests: XCTestCase {
    private func gate() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SAYZEN_HOT_PATH_TIMING"] == "1", "set SAYZEN_HOT_PATH_TIMING=1 to time the hot paths")
    }
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-timing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    private func milliseconds(_ work: () async throws -> Void) async rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        try await work()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
    private func report(_ name: String, _ text: String) { print("TIMING \(name): \(text)") }
    private func format(_ value: Double) -> String { String(format: value < 10 ? "%.3f" : "%.1f", value) }

    private func runtime(_ transport: TimingAgentTransport, directory: URL) async throws -> AgentRuntime {
        let runtime = AgentRuntime(directory: directory, transportFactory: { transport },
                                   executableOverrides: ["codex": URL(fileURLWithPath: "/fixture/codex")], projectRoot: directory.appendingPathComponent("Projects"))
        _ = try await runtime.invoke("update_agent_config", args: ["agent": "codex", "patch": ["connected": true, "askBeforeStart": false]])
        return runtime
    }

    /// 200 saved tasks, each with a 20 kB result, as a long-time user's tasks.json holds.
    private func saveTasks(in directory: URL, rows: Int = 200, bytes: Int = 20_000) throws {
        let text = String(repeating: "The agent changed the parser — and ran its tests. ", count: bytes / 52)
        let saved: [[String: Any]] = (0..<rows).map { index in
            ["id": "saved-\(index)", "agent": "codex", "title": "Saved task \(index)", "project": directory.path, "status": "done", "canOpen": true,
             "createdAtMs": Double(index), "updatedAtMs": Double(index), "runStartedAtMs": Double(index), "finishedAtMs": Double(index + 1),
             "threadId": "thread-\(index)", "openUrl": "codex://threads/thread-\(index)", "model": NSNull(), "reasoning": NSNull(), "activity": NSNull(),
             "permissionMode": "ask", "finalText": text + String(index)]
        }
        try JSONSerialization.data(withJSONObject: saved, options: [.sortedKeys]).write(to: directory.appendingPathComponent("tasks.json"))
    }

    /// Ten task runs, start to finish. Each run changes its row five times (the row, the thread, the turn, working,
    /// done), so this is 50 task mutations beside 200 saved rows.
    func testFiftyTaskMutationsBesideTwoHundredSavedRows() async throws {
        try gate()
        let directory = try temporary(), transport = TimingAgentTransport()
        try saveTasks(in: directory)
        let runtime = try await runtime(transport, directory: directory)
        var finished = 0
        runtime.completionSink = { _ in finished += 1 }
        let spent = try await milliseconds {
            for _ in 0..<10 {
                _ = try await runtime.runTask(arguments: ["op": "start", "agent": "codex", "task": "Timing"], sessionID: nil)
                transport.deliver(["method": "turn/completed", "params": ["threadId": "timing-thread", "turn": ["id": "timing-turn", "status": "completed"]]])
            }
        }
        XCTAssertEqual(finished, 10)
        let closing = await milliseconds { runtime.shutdown() }
        let size = (try? Data(contentsOf: directory.appendingPathComponent("tasks.json")).count) ?? 0
        report("task mutations", "50 mutations (10 runs) beside 200 saved rows took \(format(spent)) ms on the main actor, \(format(spent / 50)) ms each; shutdown \(format(closing)) ms; tasks.json is \(size) bytes")
    }

    /// The two kinds of save by themselves, beside the same 200 rows: 50 of a running task's progress (saved within a
    /// moment, off the main actor) and 50 that are on disk before the call returns.
    func testFiftySavesOfEachKind() async throws {
        try gate()
        let directory = try temporary()
        try saveTasks(in: directory)
        let url = directory.appendingPathComponent("tasks.json")
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        rows.append(["id": "running", "agent": "codex", "title": "Running", "status": "working", "updatedAtMs": 0.5])
        let file = AgentTaskFile(url: url)
        let first = try await milliseconds { try file.write(rows) }
        let soon = await milliseconds { for index in 0..<50 { rows[200]["updatedAtMs"] = Double(index) + 0.25; file.writeSoon(rows) } }
        let flushed = await milliseconds { file.flush() }
        let before = file.counts
        let durable = try await milliseconds { for index in 0..<50 { rows[200]["updatedAtMs"] = Double(index) + 0.75; try file.write(rows) } }
        let after = file.counts
        report("task saves", "first save of a launch \(format(first)) ms (every row put into JSON); 50 progress saves \(format(soon)) ms on the caller, \(format(soon * 20)) µs each, then \(format(flushed)) ms off it for \(before.writes - 1) write(s); 50 saves that are on disk before returning \(format(durable)) ms, \(format(durable / 50)) ms each, \(after.rowsEncoded - before.rowsEncoded) rows put into JSON")
    }

    /// A 200 kB Codex answer arriving as 2,000 deltas. Every `agent-task-updated` is serialised once here; the app does
    /// it for each page that is loaded (the main window, the pill and the island).
    func testATwoHundredKilobyteCodexAnswerInTwoThousandDeltas() async throws {
        try gate()
        let directory = try temporary(), transport = TimingAgentTransport()
        let runtime = try await runtime(transport, directory: directory)
        _ = try await runtime.runTask(arguments: ["op": "start", "agent": "codex", "task": "Timing"], sessionID: nil)
        var events = 0, bytes = 0
        runtime.eventSink = { event, payload in
            guard event == "agent-task-updated" else { return }
            events += 1; bytes += WebSurface.json(payload).utf8.count
        }
        let delta = String(repeating: "word ", count: 20)
        let spent = await milliseconds {
            for _ in 0..<2_000 { transport.deliver(["method": "item/agentMessage/delta", "params": ["threadId": "timing-thread", "delta": delta]]) }
        }
        // Whatever is emitted late (a throttled last state) is counted too.
        try await Task.sleep(for: .milliseconds(400))
        let streamed = (events: events, bytes: bytes)
        var answer = ""
        runtime.completionSink = { answer = $0["answer"] as? String ?? "" }
        transport.deliver(["method": "turn/completed", "params": ["threadId": "timing-thread", "turn": ["id": "timing-turn", "status": "completed"]]])
        XCTAssertEqual(answer.utf8.count, 200_000, "the whole answer arrives")
        runtime.shutdown()
        report("codex stream", "2,000 deltas (200 kB) took \(format(spent)) ms on the main actor; while it streamed \(streamed.events) task events, \(streamed.bytes) bytes serialised for one page (then the end: \(events - streamed.events) event, \(bytes - streamed.bytes) bytes with the answer)")
    }

    /// The first `get_installed_app_options` of a launch: every installed app's icon is drawn. The longest stretch the
    /// main actor was held is measured by a task that only yields.
    func testInstalledAppOptionsFirstCall() async throws {
        try gate()
        let directory = try temporary()
        let backend = AppBackend(model: AppModel(storageDirectory: directory, enableSystemIntegration: false))
        let registry = LocalAssetRegistry()
        backend.applicationIcon = { registry.applicationIcon(bundleIdentifier: $0) }
        var done = false, longest = 0.0, held = 0.0
        let watcher = Task { @MainActor in
            var last = DispatchTime.now().uptimeNanoseconds
            while !done {
                await Task.yield()
                let now = DispatchTime.now().uptimeNanoseconds, gap = Double(now - last) / 1_000_000
                longest = max(longest, gap); if gap > 2 { held += gap }
                last = now
            }
        }
        await Task.yield()
        var count = 0, icons = 0, first = 0.0
        let work = Task { @MainActor in
            first = try await self.milliseconds {
                let rows = try await backend.invoke("get_installed_app_options", [:]) as? [[String: Any]] ?? []
                count = rows.count; icons = rows.filter { $0["icon_url"] is String }.count
            }
        }
        try await work.value
        done = true; await watcher.value
        let second = try await milliseconds { _ = try await backend.invoke("get_installed_app_options", [:]) }
        report("installed apps", "first call \(format(first)) ms for \(count) apps (\(icons) icons), main actor held \(format(held)) ms in all, \(format(longest)) ms at the longest; second call \(format(second)) ms")
    }

    /// Choosing the newest 60 of 1,200 messages, as the Mail script did it and as it does now. Plain AppleScript on
    /// numbers: Mail is not asked, and not opened.
    func testChoosingTheNewestMail() async throws {
        try gate()
        var seed: UInt64 = 7
        let dates = (0..<1_200).map { _ -> String in seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return String((seed >> 33) % 1_000_000) }
        let list = "{" + dates.joined(separator: ", ") + "}"
        func run(_ handler: String, _ call: String) async throws -> (Double, String) {
            var output = ""
            let spent = try await milliseconds {
                let result = try await LocalProcess.run("/usr/bin/osascript", ["-"], input: handler + "\nset AppleScript's text item delimiters to \",\"\nreturn (\(call)(\(list), 1200, 60)) as text\n", timeout: 300, outputLimit: 100_000)
                XCTAssertEqual(result.status, 0, result.errors); output = result.output
            }
            return (spent, output)
        }
        let before = try await run(MacInfoTests.selectionAsItWas, "asItWas"), after = try await run(MacInfo.mailSelection, "newestFirst")
        XCTAssertEqual(before.1, after.1, "the same messages in the same order")
        report("mail choosing", "the newest 60 of 1,200 took \(format(before.0)) ms as it was and \(format(after.0)) ms now (each with osascript's own start)")
    }

    func testAMenuStringsLookup() async throws {
        try gate()
        var found = ""
        let spent = await milliseconds { for _ in 0..<1_000 { found = MenuStrings(language: "en")["assistant_tasks.choose"] } }
        XCTAssertNotEqual(found, "assistant_tasks.choose")
        report("menu strings", "one lookup takes \(format(spent)) µs (1,000 took \(format(spent)) ms)")
    }

    /// One tick of the clipboard watch: with nothing new, and after a picture was copied (a 2400 × 1600 PNG, and one
    /// too large for a thumbnail).
    func testOneClipboardTick() async throws {
        try gate()
        let board = NSPasteboard(name: .init("SayzenTiming-\(UUID())")); defer { board.releaseGlobally() }
        let history = ClipboardHistory(board: board)
        for index in 0..<50 { board.clearContents(); board.setString("copied \(index)", forType: .string); history.observe() }
        let idle = await milliseconds { for _ in 0..<1_000 { history.observe() } }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2400, pixelsHigh: 1600, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        if let pixels = bitmap.bitmapData {
            // Noise in a sixth of the bytes, so the PNG is a few megabytes, as a screenshot is.
            for offset in 0..<(bitmap.bytesPerRow * bitmap.pixelsHigh) { pixels[offset] = offset % 6 == 0 ? UInt8.random(in: 0...255) : 200 }
        }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        board.clearContents(); board.setData(png, forType: .png)
        let picture = await milliseconds { history.observe() }
        var large = png; large.append(Data(repeating: 0, count: max(0, 5_000_001 - png.count)))
        board.clearContents(); board.setData(large, forType: .png)
        let tooLarge = await milliseconds { history.observe() }
        report("clipboard tick", "nothing new \(format(idle)) µs; a \(png.count)-byte picture \(format(picture)) ms; a \(large.count)-byte picture \(format(tooLarge)) ms, all on the main actor")
    }
}
