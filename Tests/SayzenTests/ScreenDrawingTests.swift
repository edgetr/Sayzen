import AppKit
import XCTest
@testable import Sayzen

@MainActor final class ScreenDrawingTests: XCTestCase {
    private let marks = [["kind": "circle", "id": "c1", "label": "Open a document."],
                         ["kind": "arrow", "id": "c2", "label": "Search this window."]]
    private let sketch: [[String: Any]] = [
        ["kind": "box", "x": 40, "y": 300, "w": 250, "h": 200, "label": "Draft"],
        ["kind": "arrow", "x": 700, "y": 400, "w": -390, "h": 0],
        ["kind": "circle", "x": 720, "y": 300, "w": 240, "h": 200, "label": "Idea"],
        ["kind": "text", "x": 50, "y": 60, "w": 900, "h": 120, "label": "Writing process"]
    ]

    func testRejectsInvalidDrawingInputsBeforeReading() throws {
        let invalid: [[String: Any]] = [
            ["action": "draw", "marks": []], ["action": "draw", "marks": marks + marks],
            ["action": "draw", "marks": sketch], ["action": "sketch", "marks": marks],
            ["action": "draw", "marks": marks, "background": true], ["action": "observe", "marks": marks],
            ["action": "draw", "marks": [["kind": "box", "id": "c1", "label": "text\u{202E}"]]],
            ["action": "sketch", "marks": [["kind": "box", "x": true, "y": 12, "w": 5, "h": 20]]],
            ["action": "sketch", "marks": [["kind": "arrow", "x": 4, "y": 0, "w": -5, "h": 20]]],
            ["action": "sketch", "marks": [["kind": "box", "x": 2, "y": 0, "w": 999, "h": 10]]],
            ["action": "sketch", "marks": Array(repeating: sketch[0], count: 25)],
            ["action": "explain", "value": "0"], ["action": "explain", "value": "2", "id": "c1"]
        ]
        for row in invalid { XCTAssertThrowsError(try ComputerRequest(row)) }
        XCTAssertThrowsError(try ScreenDrawing.fromPicture("I have no targets"))
        XCTAssertThrowsError(try ScreenDrawing.fromPicture(#"[{"kind":"circle","id":"c1"}]"#))
    }

    func testVisibleControlNumbersNeedFreshApprovalAndStayOutOfNextPrompt() async throws {
        let fixture = SampleComputerSession(), conversation = UUID()
        defer { fixture.close() }
        var shown = [ScreenDrawing]()
        fixture.session.presentDrawing = { drawing, _, _ in shown.append(drawing) }
        let first = fixture.turn(conversation)
        _ = await first.route(ComputerTool.name, ["action": "observe"])
        let output = await first.route(ComputerTool.name, ["action": "draw", "marks": marks])
        XCTAssertEqual(shown.first?.items.compactMap(\.number), [1, 2])
        XCTAssertFalse(output?.contains("Search") ?? true)
        first.finish(keepGuide: true)
        let second = fixture.turn(conversation)
        XCTAssertTrue(second.instructions.contains("callouts 1, 2"))
        XCTAssertFalse(second.instructions.contains("Search this window"))
        let detail = await second.route(ComputerTool.name, ["action": "explain", "value": "2"])
        XCTAssertTrue(detail?.contains("c2 AXButton") == true)
        _ = await second.route(ComputerTool.name, ["action": "draw", "marks": [marks[1]]])
        XCTAssertEqual(shown.last?.items.compactMap(\.number), [2])
        XCTAssertEqual(fixture.cards.count, 2)
        XCTAssertEqual(fixture.captures, 0)
        let edits = await fixture.driver.edits
        XCTAssertEqual(edits, 0)
        second.finish(keepGuide: true)
        XCTAssertNil(fixture.session.drawing(UUID()))
        fixture.session.guide.onDismiss()
        XCTAssertNil(fixture.session.drawing(conversation))
    }

    func testVisualFollowUpUsesNewPreviewAndOnlyTheRequestedRegion() async throws {
        let fixture = SampleComputerSession(), conversation = UUID()
        defer { fixture.close() }
        var questions = [String](), shown = [ScreenDrawing]()
        fixture.session.presentDrawing = { drawing, _, _ in shown.append(drawing) }
        func makeTurn() -> ComputerTurn {
            ComputerTurn(session: fixture.session, operation: UUID(), conversation: conversation,
                         focus: fixture.session.focus(42), provider: "Fixture") { _, question in
                questions.append(question)
                return questions.count == 1
                    ? #"[{"kind":"box","label":"First","x":40,"y":40,"w":50,"h":50},{"kind":"arrow","label":"Private second caption","x":500,"y":250,"w":200,"h":100}]"#
                    : #"[{"kind":"circle","label":"Detail","x":500,"y":250,"w":200,"h":100}]"#
            }!
        }
        let first = makeTurn()
        _ = await first.route(ComputerTool.name, ["action": "illustrate", "query": "Explain the chart"])
        XCTAssertEqual(shown.first?.items.last?.rect.minX, 320)
        first.finish(keepGuide: true)
        let next = makeTurn()
        _ = await next.route(ComputerTool.name, ["action": "explain", "value": "2", "query": "More detail"])
        XCTAssertEqual(shown.last?.items.first?.number, 2)
        XCTAssertEqual(fixture.cards.count, 6)
        XCTAssertEqual(fixture.captures, 2)
        XCTAssertTrue(questions.last?.contains("x 500, y 250") == true)
        XCTAssertFalse(questions.last?.contains("Private second") ?? true)
        next.finish()
    }

    func testNoDrawingOnDeclinedReadOrWrongWindow() async throws {
        let fixture = SampleComputerSession(), id = UUID()
        defer { fixture.close() }
        fixture.session.presentDrawing = { _, _, _ in XCTFail("No drawing authorized") }
        fixture.automatic = "deny"
        let turn = fixture.turn(id)
        _ = await turn.route(ComputerTool.name, ["action": "illustrate", "query": "Where?"])
        XCTAssertEqual(fixture.captures, 0)
        XCTAssertEqual(fixture.cards.count, 1)
        XCTAssertNil(fixture.session.drawing(id))
        let area = CGRect(x: 0, y: 0, width: 500, height: 400)
        let item = ScreenDrawing.Item(kind: .box, label: "private", rect: area, number: 1)
        let map = DrawingReference(.init(items: [item], sketch: false), frame: area)
        XCTAssertThrowsError(try map.target(1, window: .init(title: "Moved", frame: area.offsetBy(dx: 1, dy: 0))))
        XCTAssertThrowsError(try map.target(1, window: .init(title: "Old", frame: area), now: map.expires))
    }

    func testSketchNeverReadsContentsAndExportIsEditable() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        var result: ScreenDrawing?
        fixture.session.presentDrawing = { drawing, _, _ in result = drawing }
        let turn = fixture.turn()
        _ = await turn.route(ComputerTool.name, ["action": "sketch", "marks": sketch])
        let drawing = try XCTUnwrap(result)
        let reads = await fixture.driver.reads
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(fixture.captures, 0)
        XCTAssertTrue(fixture.cards.isEmpty)
        let plan = try DrawingLayout(drawing, size: CGSize(width: 640, height: 480))
        let text = try plan.excalidraw()
        let data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(data["type"] as? String, "excalidraw/clipboard")
        let elements = try XCTUnwrap(data["elements"] as? [[String: Any]])
        XCTAssertEqual(elements.compactMap { $0["type"] as? String }, ["rectangle", "text", "arrow", "ellipse", "text", "text"])
        let points = try XCTUnwrap(elements[2]["points"] as? [[Double]])
        XCTAssertLessThan(points[1][0], 0)
        XCTAssertFalse(text.contains("private-data"))
        XCTAssertFalse(text.contains("data:image"))
        let blocked = await turn.route(ComputerTool.name, ["action": "press", "id": "c1"])
        XCTAssertTrue(blocked?.hasPrefix("Error:") == true)
    }

    func testNearbyTargetsHaveDistinctReadableLabels() throws {
        let items = (1...5).map { index in
            ScreenDrawing.Item(kind: .circle, label: "Find all related files in this project.", rect: CGRect(x: 220 + index * 32, y: 30, width: 28, height: 25), number: index)
        }
        let size = CGSize(width: 800, height: 620)
        let plan = try DrawingLayout(.init(items: items, sketch: false), size: size)
        let cards = plan.parts.filter { $0.shape == .caption }.map(\.rect)
        XCTAssertEqual(cards.count, 5)
        for (index, card) in cards.enumerated() {
            XCTAssertTrue(CGRect(origin: .zero, size: size).contains(card))
            XCTAssertFalse(card.intersects(plan.toolbar))
            XCTAssertFalse(cards.prefix(index).contains(where: { $0.intersects(card) }))
        }
    }
}
