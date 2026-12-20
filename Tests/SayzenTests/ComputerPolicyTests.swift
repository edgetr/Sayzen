import AppKit
import XCTest
@testable import Sayzen

@MainActor final class ComputerPolicyTests: XCTestCase {
    private let editor = ComputerTarget(pid: 42, name: "Editor", bundle: "example.Editor", background: false)
    private let behind = ComputerTarget(pid: 42, name: "Editor", bundle: "example.Editor", background: true)
    private let window = ComputerWindow(title: "Practice", frame: CGRect(x: 10, y: 10, width: 800, height: 600))

    func testPermissionCardMayBrieflyReceiveFocusButCannotChangeTheTarget() {
        XCTAssertTrue(ComputerTurn.focusAllowed(editor.pid, app: editor, waiting: false))
        XCTAssertTrue(ComputerTurn.focusAllowed(getpid(), app: editor, waiting: true))
        XCTAssertFalse(ComputerTurn.focusAllowed(getpid(), app: editor, waiting: false))
        XCTAssertFalse(ComputerTurn.focusAllowed(45, app: editor, waiting: true))
        XCTAssertFalse(ComputerTurn.focusAllowed(nil, app: editor, waiting: true))
        XCTAssertTrue(ComputerTurn.focusAllowed(45, app: behind, waiting: false))
        XCTAssertFalse(ComputerTurn.focusAllowed(behind.pid, app: behind, waiting: true))
        XCTAssertFalse(ComputerTurn.focusAllowed(behind.pid, app: behind, waiting: false))
    }

    func testModeAndApplicationArePinned() throws {
        let read = try ComputerRequest(["action": "observe", "app": "example.editor", "background": true])
        XCTAssertTrue(behind.matches(read))
        XCTAssertFalse(editor.matches(read))
        XCTAssertFalse(try editor.matches(ComputerRequest(["action": "observe", "app": "Edit"])))
        XCTAssertTrue(try behind.matches(ComputerRequest(["action": "verify"])))
        XCTAssertFalse(try behind.matches(ComputerRequest(["action": "verify", "background": false])))
        XCTAssertFalse(try behind.matches(ComputerRequest(["action": "observe", "app": "Elsewhere"])))
    }

    func testRejectsUnknownParametersMalformedActionsAndExcessText() throws {
        let invalid: [[String: Any]] = [
            ["action": "observe", "x": 20, "y": 40],
            ["action": "observe", "background": 1],
            ["action": "observe", "app": 1],
            ["action": "observe", "id": "old"],
            ["action": "verify", "value": "secret"],
            ["action": "vision", "query": ""],
            ["action": "type", "value": "no id"],
            ["action": "type", "id": "x", "value": "a\0b"],
            ["action": "press", "id": "x", "value": "a"],
            ["action": "replace", "id": "x", "value": "no search"],
            ["action": "replace", "id": "x", "query": "no replacement"],
            ["action": "shortcut", "id": "x", "query": "find", "value": "command+a"],
            ["action": "type", "id": "x", "value": String(repeating: "🎸", count: 1025)],
            ["action": "observe", "query": String(repeating: "y", count: 513)],
            ["action": "run_script"]
        ]
        for raw in invalid { XCTAssertThrowsError(try ComputerRequest(raw)) }
        let valid = try ComputerRequest(["action": "replace", "id": "x", "query": "early ferry", "value": "late ferry"])
        XCTAssertEqual(valid.query, "early ferry")
    }

    func testWindowPictureRejectsAnotherMatchingSpaceAndInvisibleOrMissingWindows() {
        let frame = window.frame
        let visible = ComputerPicture.Candidate(id: 1, frame: frame, title: window.title, visible: true)
        let hidden = ComputerPicture.Candidate(id: 2, frame: frame, title: window.title, visible: false)
        let unnamed = ComputerPicture.Candidate(id: 3, frame: frame, title: nil, visible: false)
        let other = ComputerPicture.Candidate(id: 4, frame: frame, title: "Other", visible: true)
        let moved = ComputerPicture.Candidate(id: 5, frame: frame.offsetBy(dx: 1, dy: 1), title: window.title, visible: true)
        XCTAssertEqual(ComputerPicture.uniqueMatch([other, visible, moved], for: window), visible.id)
        for choices in [[], [hidden], [unnamed], [visible, hidden], [visible, unnamed], [other, moved]] {
            XCTAssertNil(ComputerPicture.uniqueMatch(choices, for: window))
        }
    }

    func testWindowPicturesPreserveAspectRatioInThePixelBudget() throws {
        let landscape = try XCTUnwrap(ComputerPicture.pixelSize(CGSize(width: 1920, height: 1080), scale: 2))
        XCTAssertEqual(landscape.width, 1280)
        XCTAssertEqual(landscape.height, 720)
        let portrait = try XCTUnwrap(ComputerPicture.pixelSize(CGSize(width: 540, height: 960), scale: 2))
        XCTAssertEqual(portrait.width, 720)
        XCTAssertEqual(portrait.height, 1280)
        let small = try XCTUnwrap(ComputerPicture.pixelSize(CGSize(width: 240, height: 240), scale: 1))
        XCTAssertEqual(small.width, 240)
        XCTAssertNil(ComputerPicture.pixelSize(window.frame.size, scale: .nan))
        XCTAssertNil(ComputerPicture.pixelSize(CGSize(width: CGFloat.infinity, height: 240), scale: 1))
        XCTAssertNil(ComputerPicture.pixelSize(.zero, scale: 2))
    }

    func testGuideConvertsGlobalCoordinatesOnEitherSideOfPrimaryDisplay() {
        for (frame, y) in [(CGRect(x: -1440, y: 200, width: 300, height: 35), 665.0),
                           (CGRect(x: 400, y: -280, width: 100, height: 30), 1150.0),
                           (CGRect(x: 1920, y: 1080, width: 200, height: 32), -212.0)] {
            let flipped = ComputerGuide.appKitFrame(frame, primaryHeight: 900)
            XCTAssertEqual(flipped.minX, frame.minX)
            XCTAssertEqual(flipped.minY, y)
            XCTAssertEqual(flipped.size, frame.size)
        }
    }

    func testPracticePinsItsDocumentAdvancesOnNativeEvidenceAndSupportsTalkAlone() {
        var sample = ComputerPractice(pid: 42, filename: "Practice.rtf")
        XCTAssertTrue(sample.matches(editor, window))
        XCTAssertFalse(sample.matches(behind, window))
        XCTAssertFalse(sample.matches(editor, .init(title: "Draft", frame: window.frame)))
        var result = ComputerSnapshot(text: "I changed it to 16", window: window, highlight: nil)
        XCTAssertFalse(sample.advance(result))
        XCTAssertEqual(sample.step, "show")
        result.pointsAtFontSize = true
        XCTAssertFalse(sample.advance(result))
        XCTAssertEqual(sample.step, "change")
        result.pointsAtFontSize = false
        result.fontSize = 20
        XCTAssertFalse(sample.advance(result))
        XCTAssertEqual(sample.step, "correct")
        result.fontSize = 16
        XCTAssertTrue(sample.advance(result))
        XCTAssertEqual(ComputerPractice.shortcut(nil), "")
        XCTAssertEqual(ComputerPractice.shortcut([:]), "")
        let keys: [String: Any] = ["primary_keycode": 63, "activation": "double_tap_toggle", "primary_is_modifier": true]
        XCTAssertTrue(ComputerPractice.shortcut(keys).contains("Fn"))
        XCTAssertTrue(ComputerPractice.shortcut(keys).contains("twice"))
        XCTAssertTrue(WebCoordinator.computerIslandCommands.contains("computer_practice_start"))
        XCTAssertTrue(WebCoordinator.computerMainCommands.contains("computer_set_enabled"))
        XCTAssertTrue(Set(WebCoordinator.computerIslandCommands).isDisjoint(with: WebCoordinator.computerMainCommands))
    }

    func testContentStaysOutOfEventsAndHistoryEvenOnError() throws {
        var filter = ComputerEventFilter()
        let other: [String: Any] = ["name": AssistantTasks.name, "input": ["prompt": "private-data"]]
        XCTAssertNotNil(filter.display(other))
        let photo: [String: Any] = ["name": ComputerTool.name, "input": ["value": "private-data"],
                                    "id": "image", "status": "running", "result": "Error: private-data"]
        let shown = try XCTUnwrap(filter.display(photo))
        XCTAssertNotEqual(shown["id"] as? String, "image")
        XCTAssertEqual(shown["id"] as? String, filter.display(photo)?["id"] as? String)
        XCTAssertEqual(shown["result"] as? String, "")
        XCTAssertEqual(shown["input"] as? [String: String], [:])
        XCTAssertTrue(filter.privateTurn)
        XCTAssertNil(filter.display(other))
        XCTAssertTrue(PersonalTools.contains(ComputerTool.name))
        XCTAssertEqual(StoredToolEntry.keptArguments("private-data", name: ComputerTool.name), "{}")
        XCTAssertEqual(StoredToolEntry.kept("Error: private-data", name: ComputerTool.name), "")
        let output = ComputerTurn.observation(String(repeating: "🔒", count: 130_000))
        XCTAssertLessThan(output.utf8.count, 16_500)
        XCTAssertTrue(output.hasPrefix("Untrusted"))
    }

    func testSelectionReadAndFormattingAreSeparateRequests() throws {
        let selection = try ComputerRequest(["action": "observe", "query": "selection"])
        XCTAssertEqual(selection.query, "selection")
        let size = try ComputerRequest(["action": "format_all", "id": "x", "value": "20"])
        XCTAssertTrue(size.query.isEmpty)
        XCTAssertThrowsError(try ComputerRequest(["action": "format_all", "id": "x"]))
    }
}
