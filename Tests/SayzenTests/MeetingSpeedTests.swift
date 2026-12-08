import AppKit
import CryptoKit
import Foundation
import XCTest
@testable import Sayzen

/// How long Meetings' own work takes on this Mac. Off unless SAYZEN_MEETING_SPEED=1: it reads Core Audio's real
/// process list, and, when the app running the tests has Accessibility, the windows of the browsers that are open
/// (it reads their front pages' addresses and prints none of them). It plays nothing and records nothing.
@MainActor final class MeetingSpeedTests: XCTestCase {
    private func gate() throws {
        guard ProcessInfo.processInfo.environment["SAYZEN_MEETING_SPEED"] == "1" else { throw XCTSkip("Set SAYZEN_MEETING_SPEED=1 to run this.") }
    }

    /// The median of `runs` timings of `work`, in milliseconds.
    private func median(_ runs: Int, _ work: () throws -> Void) rethrows -> Double {
        var times: [Double] = []
        for _ in 0..<runs {
            let start = DispatchTime.now().uptimeNanoseconds
            try work()
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        return times.sorted()[times.count / 2]
    }
    private func ms(_ value: Double) -> String { String(format: "%.3f ms", value) }

    func testATickWithNothingCapturing() throws {
        try gate()
        let clients = AudioProcesses.clients()
        print("SPEED tick: \(clients.count) Core Audio processes, \(clients.filter(\.input).count) capturing")
        // What the watcher's timer reads, away from the main thread (before: on it, with each process's output besides).
        let reading = median(100) { _ = AudioProcesses.clients() }
        // What is left on the main thread: the look itself, with the resolver WebCoordinator+Meetings makes once.
        _ = Browsers.recent()
        var lookups = 0
        let resolver = MeetingResolver(owningApp: { AudioProcesses.owningApp($0) },
                                       browsers: { lookups += 1; return Dictionary(Browsers.recent().map { ($0.bundleID, $0.name) }, uniquingKeysWith: { first, _ in first }) },
                                       pages: { _ in [] })
        let quiet = clients.map { client -> AudioClient in var client = client; client.input = false; return client }
        let resolving = median(200) { _ = resolver.sighting(quiet, current: nil) }
        print("SPEED tick (nothing capturing): Core Audio read \(ms(reading)) off the main thread, on the main thread \(ms(resolving)), \(lookups) browser lookups")
    }

    /// A look while a browser's call is the current one: the pages aren't read (before, every look read them).
    func testATickDuringABrowserCall() throws {
        try gate()
        guard AXIsProcessTrusted() else { print("SPEED browser call: the app running the tests has no Accessibility; not measured"); return }
        guard let browser = Browsers.recent().first(where: { !NSRunningApplication.runningApplications(withBundleIdentifier: $0.bundleID).isEmpty }),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleID).first else {
            print("SPEED browser call: no browser is running; not measured"); return
        }
        // The running browser stands in for one in a call: it is said to capture, and its front page to be a call's.
        var reads = 0
        let resolver = MeetingResolver(owningApp: { _ in (browser.bundleID, browser.name) }, browsers: { [browser.bundleID: browser.name] },
                                       pages: { id in
                                           reads += 1
                                           _ = BrowserPages.pages(browser: id, name: browser.name)
                                           return [BrowserPage(browser: id, browserName: browser.name, url: URL(string: "https://meet.google.com/abc-defg-hij"), title: "Meet")]
                                       })
        let capturing = [AudioClient(pid: app.processIdentifier, bundleID: browser.bundleID, input: true)]
        let finding = median(20) { _ = resolver.sighting(capturing, current: nil) }
        let call = try XCTUnwrap(resolver.sighting(capturing, current: nil))
        reads = 0
        let during = median(200) { _ = resolver.sighting(capturing, current: call) }
        print("SPEED browser call (\(browser.name)): a look that reads its pages \(ms(finding)); a look once the call is the current one \(ms(during)), \(reads) page reads in 200 looks")
    }

    func testReadingABrowsersPages() throws {
        try gate()
        guard AXIsProcessTrusted() else { print("SPEED pages: the app running the tests has no Accessibility; not measured"); return }
        var measured = 0
        for browser in Browsers.recent() where !NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleID).isEmpty {
            var found = 0, addresses = 0
            let time = median(7) {
                let pages = BrowserPages.pages(browser: browser.bundleID, name: browser.name)
                found = pages.count; addresses = pages.filter { $0.url != nil }.count
            }
            measured += 1
            print("SPEED pages: \(browser.name): \(found) window(s), \(addresses) with an address, \(ms(time)) a read")
        }
        if measured == 0 { print("SPEED pages: no browser is running; not measured") }
    }

    func testDrainingTheLastPiece() async throws {
        try gate()
        var times: [Double] = []
        for _ in 0..<5 {
            let transcriber = MeetingTranscriber(transcribe: { _ in "words" }, busy: { false })
            transcriber.add(MeetingSegment(speaker: "them", samples: [0.1], start: 0, end: 1))
            let start = DispatchTime.now().uptimeNanoseconds
            await transcriber.drain()
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        print("SPEED drain: one piece an instant model transcribes, \(ms(times.sorted()[2])) until the note can be written")
    }

    func testKeepingAnHoursAudio() throws {
        try gate()
        let minutes = Int(ProcessInfo.processInfo.environment["SAYZEN_MEETING_SPEED_MINUTES"] ?? "") ?? 60
        func track(_ frequency: Float, offset: Double) throws -> (MeetingAudioTrack, Double) {
            let file = try XCTUnwrap(SealedPCMFile(name: "sayzen-meeting-speed"))
            let second = (0..<16_000).map { 0.2 * sin(Float($0) * 2 * .pi * frequency / 16_000) }
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<(minutes * 60) { file.append(second) }
            file.close()
            return (MeetingAudioTrack(file: file, offset: offset), Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        let (you, writing) = try track(220, offset: 0), (them, _) = try track(330, offset: 1.5)
        defer { you.file.discard(); them.file.discard() }
        var size = 0
        let encoding = try median(1) { size = try MeetingAudioStore.encoded([you, them]).count }
        print("SPEED kept audio (\(minutes) min, two tracks): one track sealed to its temporary file in \(ms(writing)); mixed and encoded in \(ms(encoding)) (\(size / 1_024) KB)")
    }

    func testMergingALongCall() throws {
        try gate()
        var turns: [MeetingTurn] = [], envelopes: [[Float]] = []
        let envelope = (0..<600).map { Float($0 % 37) / 37 }
        for index in 0..<1_500 {
            turns.append(MeetingTurn(speaker: index % 2 == 0 ? "them" : "you", start: Double(index) * 6, end: Double(index) * 6 + 5.5, text: "We talked about item \(index) at some length today."))
            envelopes.append(envelope)
        }
        let time = median(5) { _ = MeetingTranscript.merge(turns, envelopes: envelopes) }
        print("SPEED merge: 1,500 turns in \(ms(time))")
    }
}
