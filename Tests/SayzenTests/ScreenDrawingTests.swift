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
            ["action": "draw", "marks": [["kind": "text", "id": "c1", "label": " "]]],
            ["action": "draw", "marks": [["kind": "text", "label": "Export"]]],
            ["action": "draw", "marks": [["kind": "text", "id": "c1", "label": "Export", "x": 10]]],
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
        let label = "Search finds projects by name."
        _ = await second.route(ComputerTool.name, ["action": "draw", "marks": [["id": "c2", "kind": "text", "label": label]]])
        XCTAssertEqual(shown.last?.items.compactMap(\.number), [2])
        XCTAssertEqual(shown.last?.items.first?.kind, .arrow)
        XCTAssertEqual(shown.last?.items.first?.label, label)
        XCTAssertEqual(fixture.cards.count, 2)
        XCTAssertEqual(fixture.captures, 0)
        let edits = await fixture.driver.edits
        XCTAssertEqual(edits, 0)
        second.finish(keepGuide: true)
        XCTAssertNil(fixture.session.drawing(UUID()))
        fixture.session.guide.onDismiss()
        XCTAssertNil(fixture.session.drawing(conversation))
    }

    func testPlainAnswerToNumberedQuestionRedrawsOnlyTheFreshControl() async throws {
        let fixture = SampleComputerSession(), conversation = UUID()
        defer { fixture.close() }
        var shown = [ScreenDrawing]()
        fixture.session.presentDrawing = { drawing, _, _ in shown.append(drawing) }
        let first = fixture.turn(conversation)
        _ = await first.route(ComputerTool.name, ["action": "observe"])
        _ = await first.route(ComputerTool.name, ["action": "draw", "marks": marks])
        first.finish(keepGuide: true)
        let second = fixture.turn(conversation)
        let explanation = "Search finds a project by name."
        _ = try await second.run {
            _ = await second.route(ComputerTool.name, ["action": "explain", "value": "2"])
            return explanation
        }
        XCTAssertEqual(shown.count, 2)
        XCTAssertEqual(shown.last?.items.map(\.label), [explanation])
        XCTAssertEqual(shown.last?.items.first?.number, 2)
        XCTAssertEqual(shown.last?.items.first?.rect, shown.first?.items.last?.rect)
        XCTAssertEqual(fixture.cards.count, 2)
        second.finish()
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
        XCTAssertEqual(next.answer("I can't see the comparison."), "Detail")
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
        let elements = try plan.editorElements()
        let text = String(decoding: try JSONSerialization.data(withJSONObject: elements), as: UTF8.self)
        XCTAssertEqual(elements.compactMap { $0["type"] as? String }, ["rectangle", "text", "arrow", "ellipse", "text", "text"])
        let points = try XCTUnwrap(elements[2]["points"] as? [[CGFloat]])
        XCTAssertLessThan(points[1][0], 0)
        XCTAssertEqual(elements[2]["width"] as? CGFloat, abs(points[1][0]))
        XCTAssertFalse(text.contains("private-data"))
        XCTAssertFalse(text.contains("data:image"))
        let blocked = await turn.route(ComputerTool.name, ["action": "press", "id": "c1"])
        XCTAssertTrue(blocked?.hasPrefix("Error:") == true)
        XCTAssertNil(turn.interruption)
        XCTAssertEqual(turn.answer("Sketch ready."), "Sketch ready.")
        XCTAssertTrue(fixture.cards.isEmpty)
        turn.finish()
    }

    func testExtraToolCallCannotEraseAnIllustration() async throws {
        let fixture = SampleComputerSession(), conversation = UUID()
        defer { fixture.close() }
        var drawn = 0
        fixture.session.presentDrawing = { _, _, _ in drawn += 1 }
        let turn = try XCTUnwrap(ComputerTurn(session: fixture.session, operation: UUID(), conversation: conversation,
            focus: fixture.session.focus(42), provider: "Fixture") { _, _ in
            #"[{"kind":"circle","label":"April had 31 tasks.","x":685,"y":370,"w":74,"h":410}]"#
        })
        let request = ["action": "illustrate", "query": "Circle the tallest bar"]
        _ = await turn.route(ComputerTool.name, request)
        let refused = await turn.route(ComputerTool.name, request)
        XCTAssertTrue(refused?.hasPrefix("Error:") == true)
        XCTAssertEqual(drawn, 1)
        XCTAssertEqual(fixture.captures, 1)
        XCTAssertEqual(fixture.cards.count, 3)
        XCTAssertTrue(fixture.session.active === turn)
        XCTAssertEqual(turn.answer("I marked April."), "April had 31 tasks.")
        turn.finish(keepGuide: true)
        XCTAssertEqual(fixture.session.drawing(conversation)?.targets.count, 1)
    }

    func testSketchDiscardsModelShapeNamesWithoutTreatingThemAsControls() throws {
        let named = sketch.map { $0.merging(["id": "draft-node"]) { _, new in new } }
        let request = try ComputerRequest(["action": "sketch", "marks": named])
        XCTAssertTrue(request.marks.allSatisfy { $0.id == nil })
        XCTAssertThrowsError(try ScreenDrawing.parse(named, source: .picture))
        XCTAssertThrowsError(try ScreenDrawing.parse(named, source: .controls))
    }

    func testFormTitleClearsNestedFieldsOnScreenAndInExport() throws {
        let form = CGRect(x: 288, y: 136, width: 504, height: 438)
        let field = CGRect(x: 338, y: 340, width: 403, height: 53)
        let heading = CGRect(x: 439, y: 159, width: 202, height: 29)
        let drawing = ScreenDrawing(items: [
            .init(kind: .box, label: "Sign up screen", rect: form),
            .init(kind: .text, label: "Sign up", rect: heading),
            .init(kind: .box, label: "Email field", rect: field)
        ], sketch: true)
        let plan = try DrawingLayout(drawing, size: CGSize(width: 1080, height: 680))
        let title = try XCTUnwrap(plan.parts.first { $0.text == "Sign up screen" })
        XCTAssertTrue(form.contains(title.rect))
        XCTAssertFalse(field.intersects(title.rect))
        XCTAssertFalse(heading.intersects(title.rect))
        let elements = try plan.editorElements()
        let exported = try XCTUnwrap(elements.first { $0["text"] as? String == title.text })
        XCTAssertEqual(exported["y"] as? CGFloat, title.rect.minY)
    }

    func testOverlayLeavesMiddleClearAndDropsOuterPageBorder() throws {
        let size = CGSize(width: 1080, height: 680)
        let center = CGPoint(x: 540, y: 340)
        let form = ScreenDrawing(items: [
            .init(kind: .box, label: "", rect: CGRect(x: 280, y: 120, width: 520, height: 400)),
            .init(kind: .text, label: "Sign up", rect: CGRect(x: 395, y: 155, width: 270, height: 45)),
            .init(kind: .box, label: "Name", rect: CGRect(x: 320, y: 240, width: 440, height: 50)),
            .init(kind: .box, label: "Email", rect: CGRect(x: 320, y: 330, width: 440, height: 50)),
            .init(kind: .box, label: "Continue", rect: CGRect(x: 390, y: 420, width: 300, height: 50))
        ], sketch: true)
        let plan = try DrawingLayout.overlay(form, size: size)
        XCTAssertEqual(plan.parts.filter { $0.shape == .box }.map(\.underline), [true, true, false])
        XCTAssertTrue(plan.parts.allSatisfy { $0.rect.maxX < center.x })
        let answer = ScreenDrawing(items: [.init(kind: .text, label: "96", rect: CGRect(origin: .zero, size: size))], sketch: true)
        let result = try DrawingLayout.overlay(answer, size: size)
        let label = try XCTUnwrap(result.parts.first?.rect)
        XCTAssertGreaterThan(label.minY, 580)
        XCTAssertFalse(label.intersects(result.closeFrame))
        _ = NSApplication.shared
        let view = DrawingView(plan: result, frame: CGRect(origin: .zero, size: size))
        let panel = ComputerGuide.overlayPanel(view.frame, view)
        defer { panel.orderOut(nil) }
        XCTAssertFalse(panel.isOpaque)
        XCTAssertFalse(panel.hasShadow)
        XCTAssertEqual(panel.backgroundColor.alphaComponent, 0)
        func render() throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            return rep
        }
        let before = try render()
        XCTAssertEqual(before.colorAt(x: 32, y: 32)?.alphaComponent, 0)
        let x = Int(label.midX * CGFloat(before.pixelsWide) / size.width)
        let y = Int(label.midY * CGFloat(before.pixelsHigh) / size.height)
        XCTAssertGreaterThan(try XCTUnwrap(before.colorAt(x: x, y: y)).alphaComponent, 0.9)
        view.reveal(at: CGPoint(x: label.midX, y: label.midY))
        XCTAssertEqual(try render().colorAt(x: x, y: y)?.alphaComponent, 0)
        view.reveal(at: .zero)
        XCTAssertGreaterThan(try XCTUnwrap(render().colorAt(x: x, y: y)).alphaComponent, 0.9)
    }

    func testCompactSketchUsesFullHeightForWrappingAndPreservesDiagramGeometry() throws {
        let size = CGSize(width: 1080, height: 680)
        let diagram = ScreenDrawing(items: [
            .init(kind: .box, label: "Review all changes before publishing the final revision",
                  rect: CGRect(x: 20, y: 30, width: 740, height: 280)),
            .init(kind: .circle, label: "", rect: CGRect(x: 280, y: 350, width: 200, height: 200))
        ], sketch: true)
        let plan = try DrawingLayout.overlay(diagram, size: size)
        let circle = try XCTUnwrap(plan.parts.first { $0.shape == .circle })
        XCTAssertEqual(circle.rect.width, circle.rect.height)
        let text = try XCTUnwrap(plan.parts.first { $0.shape == .text })
        XCTAssertTrue(text.text.contains("\n"))
        XCTAssertTrue(try XCTUnwrap(plan.parts.first { $0.shape == .box }).rect.contains(text.rect))

        let narrow = ScreenDrawing(items: [
            .init(kind: .box, label: "", rect: CGRect(x: 100, y: 40, width: 4, height: 300))
        ], sketch: true)
        let compact = try DrawingLayout.overlay(narrow, size: size)
        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(compact.closeFrame))
    }

    func testMultiRowDiagramMakesRoomForLabelsWithoutCoveringBoxStrokes() throws {
        let size = CGSize(width: 1080, height: 680)
        let boxes = ["Capture request", "Review changes", "Send response", "Check result"].enumerated().map { i, text in
            ScreenDrawing.Item(kind: .box, label: text, rect: CGRect(x: 80 + i % 2 * 620, y: 80 + i / 2 * 420, width: 240, height: 80))
        }
        let arrows = [
            ScreenDrawing.Item(kind: .arrow, label: "Send encrypted scene updates", rect: CGRect(x: 320, y: 120, width: 380, height: 0)),
            ScreenDrawing.Item(kind: .arrow, label: "HTTPS JSON request payload", rect: CGRect(x: 200, y: 160, width: 0, height: 340))
        ]
        let diagram = ScreenDrawing(items: boxes + arrows, sketch: true)
        let plan = try DrawingLayout.overlay(diagram, size: size)
        let frames = plan.parts.filter { $0.shape == .box }.map(\.rect)
        let labels = plan.parts.filter { $0.shape == .text }
        XCTAssertEqual(frames.count, 4)
        XCTAssertEqual(labels.count, 6)
        for (frame, label) in zip(frames, labels) {
            XCTAssertTrue(frame.insetBy(dx: 1, dy: 1).contains(label.labelBounds))
        }
        for label in labels.suffix(2) {
            XCTAssertTrue(label.text.contains("\n"))
            XCTAssertTrue(CGRect(origin: .zero, size: size).contains(label.labelBounds))
            XCTAssertFalse(frames.contains { $0.intersects(label.labelBounds) })
        }
        let exported = try DrawingLayout(diagram, size: size).editorElements()
        XCTAssertEqual(exported.filter { $0["type"] as? String == "text" }.count, 6)
    }

    func testSketchKeepsAGroupThatDoesNotEncloseTheEntireDrawing() throws {
        let sketch = ScreenDrawing(items: [
            .init(kind: .box, label: "", rect: CGRect(x: 40, y: 40, width: 240, height: 220)),
            .init(kind: .circle, label: "", rect: CGRect(x: 50, y: 50, width: 40, height: 40)),
            .init(kind: .circle, label: "", rect: CGRect(x: 130, y: 130, width: 40, height: 40)),
            .init(kind: .circle, label: "", rect: CGRect(x: 320, y: 50, width: 40, height: 40))
        ], sketch: true)
        let plan = try DrawingLayout.overlay(sketch, size: CGSize(width: 1080, height: 680))
        XCTAssertEqual(plan.parts.filter { $0.shape == .box }.count, 1)
    }

    func testHoverUsesVisibleTextInsteadOfTheWholeSketchRow() throws {
        let size = CGSize(width: 800, height: 500)
        let sketch = ScreenDrawing(items: [
            .init(kind: .text, label: "Draft", rect: CGRect(x: 20, y: 40, width: 740, height: 60))
        ], sketch: true)
        let plan = try DrawingLayout(sketch, size: size)
        let text = try XCTUnwrap(plan.parts.first)
        let view = DrawingView(plan: plan, frame: CGRect(origin: .zero, size: size))
        _ = NSApplication.shared
        let panel = ComputerGuide.overlayPanel(view.frame, view)
        defer { panel.orderOut(nil) }
        func alpha(hoverX: CGFloat) throws -> CGFloat {
            view.reveal(at: CGPoint(x: hoverX, y: text.rect.midY))
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let x = Int(text.rect.midX * CGFloat(rep.pixelsWide) / size.width)
            let y = Int(text.rect.midY * CGFloat(rep.pixelsHigh) / size.height)
            return try XCTUnwrap(rep.colorAt(x: x, y: y)).alphaComponent
        }
        XCTAssertGreaterThan(try alpha(hoverX: text.rect.minX + 10), 0.9)
        XCTAssertEqual(try alpha(hoverX: text.rect.midX), 0)
        XCTAssertGreaterThan(try alpha(hoverX: text.rect.maxX - 10), 0.9)
    }

    func testExplicitBrowserRequestPreviewsOnlyTheSketchAndNeedsNoDesktopRead() async throws {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        fixture.access = false
        var sent = [String]()
        fixture.session.sendDrawing = { elements, check in
            try check()
            sent = elements.compactMap { $0["type"] as? String }
        }
        let turn = fixture.turn(speech: "Open Excalibraw and draw the steps")
        _ = await turn.route(ComputerTool.name, ["action": "excalidraw", "marks": sketch])
        XCTAssertNil(turn.interruption)
        XCTAssertEqual(sent, ["rectangle", "text", "arrow", "ellipse", "text", "text"])
        XCTAssertEqual(fixture.cards.count, 1)
        XCTAssertTrue((fixture.cards.first?["preview"] as? [String: String])?["thumbnailDataUri"]?.hasPrefix("data:image/jpeg;base64,") == true)
        let args = try XCTUnwrap(fixture.cards.first?["arguments"] as? [String: Any])
        XCTAssertEqual((args["marks"] as? [[String: Any]])?.count, sketch.count)
        XCTAssertFalse(String(describing: args).contains("private-data"))
        XCTAssertEqual(fixture.captures, 0)
        let reads = await fixture.driver.reads
        XCTAssertEqual(reads, 0)
    }

    func testEditorCannotSendWithoutNamingItOrAfterAReadOrRefusal() async {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        fixture.session.sendDrawing = { _, _ in XCTFail("Unexpected external send") }
        let args: [String: Any] = ["action": "excalidraw", "marks": sketch]
        let unnamed = fixture.turn(speech: "Draw a chart")
        _ = await unnamed.route(ComputerTool.name, args)
        XCTAssertNotNil(unnamed.interruption)
        XCTAssertTrue(fixture.cards.isEmpty)
        let mixed = fixture.turn(speech: "Open Excalidraw")
        _ = await mixed.route(ComputerTool.name, ["action": "observe"])
        _ = await mixed.route(ComputerTool.name, args)
        XCTAssertNotNil(mixed.interruption)
        fixture.automatic = "deny"
        let denied = fixture.turn(speech: "Draw in Excalidraw")
        _ = await denied.route(ComputerTool.name, args)
        XCTAssertNotNil(denied.interruption)
        XCTAssertEqual(fixture.cards.count, 2)
    }

    func testOpenVisibleSketchRequiresSameConversationAndNewApproval() async {
        let fixture = SampleComputerSession(), id = UUID()
        defer { fixture.close() }
        fixture.session.presentDrawing = { _, _, _ in }
        var sent = 0
        fixture.session.sendDrawing = { elements, _ in sent += elements.count }
        let first = fixture.turn(id)
        _ = await first.route(ComputerTool.name, ["action": "sketch", "marks": sketch])
        first.finish(keepGuide: true)
        XCTAssertNil(fixture.session.currentSketch(UUID()))
        let second = fixture.turn(id, speech: "Open this in Excalidraw")
        XCTAssertFalse(second.instructions.contains("Writing process"))
        _ = await second.route(ComputerTool.name, ["action": "excalidraw"])
        XCTAssertEqual(sent, 6)
        XCTAssertEqual(fixture.cards.count, 1)
        XCTAssertNil(fixture.session.currentSketch(id))
    }

    func testVerifiedStepsCanFinishWithDrawingAndUnverifiedStepsCannotContinueBlindly() async {
        for verified in [false, true] {
            let fixture = SampleComputerSession()
            defer { fixture.close() }
            var shown = false
            fixture.session.presentDrawing = { _, _, _ in shown = true }
            let turn = fixture.turn()
            _ = await turn.route(ComputerTool.name, ["action": "observe"])
            _ = await turn.route(ComputerTool.name, ["action": verified ? "select_all" : "press", "id": "c1"])
            _ = await turn.route(ComputerTool.name, ["action": "format_all", "id": "c1", "value": "20"])
            let result = await turn.route(ComputerTool.name, ["action": "draw", "marks": [marks[0]]])
            if verified {
                XCTAssertTrue(result?.contains("earlier edit was verified") == true)
                XCTAssertFalse(result?.contains("No document changed") == true)
                XCTAssertEqual(turn.answer("20 pt, circled."), "20 pt, circled.")
            }
            let edits = await fixture.driver.edits
            XCTAssertEqual(edits, verified ? 2 : 1)
            XCTAssertEqual(fixture.cards.count, verified ? 3 : 2)
            XCTAssertEqual(shown, verified)
        }
    }

    func testReadbackAllowsMarkingAControlWithoutClaimingAnUnverifiedPressWorked() async {
        let fixture = SampleComputerSession()
        defer { fixture.close() }
        var shown = false
        fixture.session.presentDrawing = { _, _, _ in shown = true }
        let turn = fixture.turn()
        _ = await turn.route(ComputerTool.name, ["action": "observe"])
        _ = await turn.route(ComputerTool.name, ["action": "press", "id": "c1"])
        _ = await turn.route(ComputerTool.name, ["action": "verify"])
        let result = await turn.route(ComputerTool.name, ["action": "draw", "marks": [marks[0]]])
        XCTAssertTrue(shown)
        XCTAssertTrue(result?.contains("only what you observed") == true)
        XCTAssertEqual(fixture.cards.count, 2)
    }

    func testSeparateLookupsCanRefreshAllDrawingIDsOnlyOnce() async {
        for retry in [marks, [marks[0], ["kind": "circle", "id": "expired"]]] {
            let fixture = SampleComputerSession()
            defer { fixture.close() }
            var shown = [Int]()
            fixture.session.presentDrawing = { drawing, _, _ in shown = drawing.items.compactMap(\.number) }
            let turn = fixture.turn()
            for query in ["Open", "Search"] {
                _ = await turn.route(ComputerTool.name, ["action": "observe", "query": query])
            }
            let stale = [["kind": "circle", "id": "expired"], marks[1]]
            let refresh = await turn.route(ComputerTool.name, ["action": "draw", "marks": stale])
            XCTAssertTrue(refresh?.contains("c1 AXTextArea") == true)
            XCTAssertFalse(refresh?.contains("edit succeeded") == true)
            XCTAssertTrue(shown.isEmpty)
            _ = await turn.route(ComputerTool.name, ["action": "draw", "marks": retry])
            XCTAssertEqual(shown, retry == marks ? [1, 2] : [])
            let reads = await fixture.driver.reads
            XCTAssertEqual(reads, 3)
            XCTAssertEqual(fixture.cards.count, 1)
        }
    }

    func testStaleFinalAnnotationCanRefreshOnceWithoutReplayingTheEdit() async {
        for finish in ["draw", "type"] {
            let fixture = SampleComputerSession()
            defer { fixture.close() }
            var shown = false
            fixture.session.presentDrawing = { _, _, _ in shown = true }
            let turn = fixture.turn()
            let edit = ["action": "type", "id": "c1", "value": "Sunrise"]
            _ = await turn.route(ComputerTool.name, ["action": "observe"])
            _ = await turn.route(ComputerTool.name, edit)
            let fresh = await turn.route(ComputerTool.name, ["action": "draw", "marks": [["kind": "circle", "id": "expired"]]])
            XCTAssertTrue(fresh?.contains("c1 AXTextArea") == true)
            if finish == "draw" {
                _ = await turn.route(ComputerTool.name, ["action": "draw", "marks": [marks[0]]])
            } else {
                _ = await turn.route(ComputerTool.name, edit)
            }
            let edits = await fixture.driver.edits
            XCTAssertEqual(edits, 1)
            XCTAssertEqual(shown, finish == "draw")
            XCTAssertEqual(fixture.cards.count, 2)
        }
    }

    func testCrowdedWindowKeepsAllNumbersAndRevealsCaptionsOnHover() throws {
        _ = NSApplication.shared
        let size = CGSize(width: 426, height: 286)
        let items = (0..<6).map { i in
            ScreenDrawing.Item(kind: .circle, label: String(repeating: "Project settings ", count: 7),
                               rect: CGRect(x: 24 + 62 * i, y: 112, width: 36, height: 28), number: i + 1)
        }
        let plan = try DrawingLayout.overlay(.init(items: items, sketch: false), size: size)
        let details = plan.parts.filter { $0.showsOnHoverOf != nil }
        XCTAssertEqual(details.count, items.count)
        let view = DrawingView(plan: plan, frame: CGRect(origin: .zero, size: size))
        let panel = ComputerGuide.overlayPanel(view.frame, view)
        defer { panel.orderOut(nil) }
        func image() throws -> Data? {
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            return rep.tiffRepresentation
        }
        let before = try XCTUnwrap(image())
        for (i, detail) in details.enumerated() {
            let badge = plan.parts[try XCTUnwrap(detail.showsOnHoverOf)]
            XCTAssertEqual(badge.text, String(i + 1))
            XCTAssertEqual(detail.text.replacingOccurrences(of: "\n", with: " "), "\(i + 1). " + items[i].label.trimmingCharacters(in: .whitespaces))
            XCTAssertTrue(view.bounds.contains(detail.rect))
            XCTAssertFalse(detail.rect.intersects(badge.rect))
            XCTAssertFalse(detail.rect.intersects(plan.closeFrame))
            view.reveal(at: CGPoint(x: badge.rect.midX, y: badge.rect.midY))
            XCTAssertNotEqual(try image(), before)
            view.reveal(at: .zero)
            XCTAssertEqual(try image(), before)
        }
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
            XCTAssertFalse(card.intersects(plan.closeFrame))
            XCTAssertFalse(cards.prefix(index).contains(where: { $0.intersects(card) }))
        }
    }
}
