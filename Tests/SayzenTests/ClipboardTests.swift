import AppKit
import XCTest
@testable import Sayzen

/// Pasting borrows the clipboard and gives the person's copy back, never over something they copied since.
final class ClipboardTests: XCTestCase {
    @MainActor private func board(_ contents: String) -> NSPasteboard {
        let board = NSPasteboard(name: .init("SayzenTests-\(UUID())"))
        board.setString(contents, forType: .string)
        return board
    }

    @MainActor func testCancellationPreservesPasteGracePeriodBeforeRestoringPreviousClipboard() async throws {
        let board = board("previous contents"); defer { board.releaseGlobally() }
        let lease = ClipboardLease(inserting: "new dictation", pasteboard: board)
        let start = Date()
        let task = Task { await lease.restoreAfterPaste(retain: false) }
        task.cancel()
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(board.string(forType: .string), "new dictation")
        await task.value
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.35)
        XCTAssertEqual(board.string(forType: .string), "previous contents")
    }

    /// A dictation only passing through the clipboard says so, so clipboard managers and Sayzen's own clipboard
    /// history leave it out; one the person keeps there is an ordinary copy.
    @MainActor func testAPassingDictationIsMarkedTransientAndAKeptOneIsNot() async {
        let board = board("previous contents"); defer { board.releaseGlobally() }
        let passing = ClipboardLease(inserting: "dictation", pasteboard: board, transient: true)
        XCTAssertEqual(board.string(forType: .string), "dictation")
        for marker in ClipboardLease.passingMarkers { XCTAssertTrue(board.types?.contains(marker) == true, marker.rawValue) }
        await passing.restoreAfterPaste(retain: false)
        XCTAssertEqual(board.string(forType: .string), "previous contents")
        XCTAssertFalse(board.types?.contains(ClipboardLease.passingMarkers[0]) == true)
        let kept = ClipboardLease(inserting: "kept", pasteboard: board)
        XCTAssertFalse(board.types?.contains(ClipboardLease.passingMarkers[0]) == true)
        await kept.restoreAfterPaste(retain: true)
        XCTAssertEqual(board.string(forType: .string), "kept")
    }

    /// A paste is over once the keys are sent: what was on the clipboard comes back a moment later without the
    /// dictation waiting for it.
    @MainActor func testThePasteDoesNotWaitForTheClipboardToComeBack() async {
        let board = board("previous contents"); defer { board.releaseGlobally() }
        let lease = ClipboardLease(inserting: "dictation", pasteboard: board, transient: true)
        let started = Date()
        let restore = lease.scheduleRestore(retain: false)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.1)
        XCTAssertEqual(board.string(forType: .string), "dictation", "still there for the app to read")
        await restore.value
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.35)
        XCTAssertEqual(board.string(forType: .string), "previous contents")
    }

    @MainActor func testRestorationDoesNotOverwriteNewerClipboardWrite() async {
        let board = board("previous contents"); defer { board.releaseGlobally() }
        let lease = ClipboardLease(inserting: "dictation", pasteboard: board)
        board.clearContents(); board.setString("copied while processing", forType: .string)
        await lease.restoreAfterPaste(retain: false)
        XCTAssertEqual(board.string(forType: .string), "copied while processing")
    }

    /// Two pastes that overlap: the first one's original comes back, unless one was kept on purpose or the person copied.
    @MainActor func testOverlappingPastesRestoreTheRightCopy() async throws {
        for (firstRetained, userCopies, expected) in [(false, false, "original"), (true, false, "first"), (false, true, "new user copy")] {
            let board = board("original"); defer { board.releaseGlobally() }
            let first = ClipboardLease(inserting: "first", pasteboard: board)
            let firstRestore = Task { await first.restoreAfterPaste(retain: firstRetained) }
            try await Task.sleep(for: .milliseconds(30))
            if userCopies { board.clearContents(); board.setString("new user copy", forType: .string) }
            let second = ClipboardLease(inserting: "second", pasteboard: board)
            let secondRestore = Task { await second.restoreAfterPaste(retain: false) }
            await firstRestore.value; await secondRestore.value
            XCTAssertEqual(board.string(forType: .string), expected)
        }
    }
}
