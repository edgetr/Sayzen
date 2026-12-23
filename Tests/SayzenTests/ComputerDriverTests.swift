import AppKit
import XCTest
@testable import Sayzen

/// Pure policy and readback. No windows, contacts with other apps or permission prompts.
final class ComputerDriverTests: XCTestCase {
    private let frame = CGRect(x: 10, y: 20, width: 80, height: 25)

    private var field: ComputerControl {
        ComputerControl(role: "AXTextArea", label: "Draft", frame: frame, value: "A🌳Z",
                        selection: NSRange(location: 1, length: 2), focused: true, canSet: true, canType: true, canSelect: true)
    }

    func testSecureRoleSubroleProtectedContentAndSensitiveLabelsAreRejected() {
        XCTAssertTrue(ComputerControl.protected(role: "AXSecureTextField", subrole: nil, protectedContent: false, label: ""))
        XCTAssertTrue(ComputerControl.protected(role: "AXTextField", subrole: "AXSecureTextField", protectedContent: false, label: ""))
        XCTAssertTrue(ComputerControl.protected(role: "AXGroup", subrole: nil, protectedContent: true, label: ""))
        for label in ["Password", "Your verification code", "API KEY", "card number", "Recovery phrase", "OTP", "My PIN",
                      "one-time code", "Şifre", "Contraseña", "ＰＡＳＳＷＯＲＤ"] {
            XCTAssertTrue(ComputerControl.protected(role: "AXTextField", subrole: nil, protectedContent: false, label: label))
        }
        for identifier in ["verificationCode", "new_password", "API-key", "OTPField"] {
            XCTAssertTrue(ComputerControl.protected(role: "AXTextField", subrole: nil, protectedContent: false,
                                                    label: "Field", identifier: identifier))
        }
        for key in ["AXContainsProtectedContent", "AXProtectedContent"] {
            XCTAssertTrue(ComputerAX.protectedContent([key: NSNumber(value: true)]))
            XCTAssertTrue(ComputerAX.protectedContent([key: "malformed" as NSString]))
            XCTAssertFalse(ComputerAX.protectedContent([key: NSNumber(value: false)]))
        }
        XCTAssertFalse(ComputerControl.protected(role: "AXTextArea", subrole: nil, protectedContent: false, label: "Draft"))
    }

    private func axRange(_ location: Int, _ length: Int) throws -> AXValue {
        var range = CFRange(location: location, length: length)
        return try XCTUnwrap(AXValueCreate(.cfRange, &range))
    }

    func testAnAppendCanAcceptAnEmptyCaretOnlyAtTheUnchangedEnd() throws {
        var area = field
        area.isTextEditDocument = true
        let planned = try XCTUnwrap(area.validate("append", input: " more", background: true))
        var attrs: [String: AnyObject] = ["AXValue": "A🌳Z" as NSString, "AXSelectedTextRange": try axRange(4, 0)]
        XCTAssertTrue(try ComputerAX.matchesSelection(planned, attributes: attrs))
        attrs["AXSelectedText"] = "" as NSString
        XCTAssertTrue(try ComputerAX.matchesSelection(planned, attributes: attrs))
        attrs["AXSelectedText"] = "Z" as NSString
        XCTAssertFalse(try ComputerAX.matchesSelection(planned, attributes: attrs))
        attrs["AXSelectedText"] = nil
        attrs["AXValue"] = "A🌳B" as NSString
        XCTAssertFalse(try ComputerAX.matchesSelection(planned, attributes: attrs))
        attrs["AXValue"] = "A🌳Z" as NSString
        attrs["AXSelectedTextRange"] = try axRange(1, 2)
        XCTAssertFalse(try ComputerAX.matchesSelection(planned, attributes: attrs))
        XCTAssertFalse(try ComputerAX.matchesSelection(area, attributes: attrs))
        attrs["AXSelectedTextRange"] = nil
        XCTAssertFalse(try ComputerAX.matchesSelection(planned, attributes: attrs))
    }

    func testDisjointSelectionsAndConflictingRangeReportsAreNeverApprovedAsOneEdit() throws {
        let first = try axRange(1, 2), other = try axRange(3, 1)
        let expected = NSRange(location: 1, length: 2)
        var attrs: [String: AnyObject] = ["AXSelectedTextRange": first]
        XCTAssertEqual(try ComputerAX.singleSelection(attrs, count: 4), expected)
        attrs["AXSelectedTextRanges"] = [first] as NSArray
        XCTAssertEqual(try ComputerAX.singleSelection(attrs, count: 4), expected)
        for ranges in [[first, other], [other], []] {
            attrs["AXSelectedTextRanges"] = ranges as NSArray
            XCTAssertThrowsError(try ComputerAX.singleSelection(attrs, count: 4))
        }
        attrs["AXSelectedTextRange"] = try axRange(2, 0)
        XCTAssertEqual(try ComputerAX.singleSelection(attrs, count: 4), NSRange(location: 2, length: 0))
        attrs["AXSelectedTextRange"] = try axRange(2, 3)
        XCTAssertThrowsError(try ComputerAX.singleSelection(attrs, count: 4))
    }

    func testBackgroundHasNoForegroundFallbackOrUnverifiableButtonPress() throws {
        XCTAssertEqual(Set(field.actions(background: true)), Set(["select_all", "select", "replace", "append", "type", "set"]))
        XCTAssertThrowsError(try field.validate("shortcut", input: "command+a", background: true))
        XCTAssertThrowsError(try field.validate("point", input: "", background: true))
        let button = ComputerControl(role: "AXButton", label: "Show sidebar", frame: frame, canPress: true)
        XCTAssertThrowsError(try button.validate("press", input: "", background: true))
        try button.validate("press", input: "", background: false)
        XCTAssertFalse(button.verified("press", input: "", after: button))
        var check = ComputerControl(role: "AXCheckBox", label: "Italic", frame: frame, canPress: true)
        XCTAssertThrowsError(try check.validate("press", input: "", background: true))
        check.value = "0"
        try check.validate("press", input: "", background: true)
        XCTAssertFalse(check.verified("press", input: "", after: check))
        var now = check
        now.value = "1"
        XCTAssertTrue(check.verified("press", input: "", after: now))
    }

    func testWebsiteCannotDisguiseAnActionAsNativeNavigation() {
        var back = ComputerControl(role: "AXButton", label: "Go back", frame: frame, canPress: true)
        XCTAssertTrue(back.actions(background: false).contains("press"))
        back.webContent = true
        XCTAssertEqual(back.actions(background: false), ["point"])
        XCTAssertThrowsError(try back.validate("press", input: "", background: false))
        var input = field
        input.webContent = true
        XCTAssertTrue(input.actions(background: true).isEmpty)
        XCTAssertEqual(input.actions(background: false), ["point"])
    }

    func testArbitraryButtonsAndConsentTogglesDoNotReceivePress() {
        for label in ["Send", "Pay", "Allow", "Go back and submit", "", "Confirm", "Sign in", "Approve", "Continue"] {
            for role in ["AXCheckBox", "AXButton", "AXLink", "AXDisclosureTriangle"] {
                let control = ComputerControl(role: role, label: label, frame: frame, value: "0", canPress: true)
                XCTAssertThrowsError(try control.validate("press", input: "", background: false))
                XCTAssertThrowsError(try control.validate("press", input: "", background: true))
            }
        }
    }

    func testNumericStepsAndBoundedScrollbarUseReadback() throws {
        for role in ["AXSlider", "AXIncrementor"] {
            var slider = ComputerControl(role: role, label: "Volume", frame: frame, value: "3", canIncrement: true, canDecrement: true)
            try slider.validate("increment", input: "", background: true)
            try slider.validate("decrement", input: "", background: true)
            XCTAssertThrowsError(try slider.validate("increment", input: "10", background: true))
            var higher = slider
            higher.value = "4"
            XCTAssertTrue(slider.verified("increment", input: "", after: higher))
            XCTAssertTrue(higher.verified("decrement", input: "", after: slider))
            XCTAssertFalse(slider.verified("decrement", input: "", after: higher))
            XCTAssertFalse(slider.verified("increment", input: "", after: slider))
            slider.value = "nan"
            XCTAssertThrowsError(try slider.validate("increment", input: "", background: false))
        }
        let area = ComputerControl(role: "AXScrollArea", label: "Body", frame: frame, value: "0.9",
                                   canScrollUp: true, canScrollDown: true, scrollByValue: true)
        XCTAssertEqual(area.scrollPosition("down"), 1)
        var changed = area
        changed.value = "0.92"
        XCTAssertFalse(area.verified("scroll", input: "down", after: changed))
        changed.value = "1"
        XCTAssertTrue(area.verified("scroll", input: "down", after: changed))
        XCTAssertThrowsError(try changed.validate("scroll", input: "down", background: true))
    }

    func testScrollNeedsAUsablePositionEvenWhenTheAppAdvertisesPageActions() throws {
        func area(_ position: Double?, enabled: Bool = true, page: Bool = true, writable: Bool = true) -> ComputerControl {
            var result = ComputerControl(role: "AXScrollArea", label: "Body", frame: frame)
            result.configureScroll(actions: page ? ["AXScrollUpByPage", "AXScrollDownByPage"] : [],
                                   position: position, minimum: 0, maximum: 1, barEnabled: enabled, writable: writable)
            return result
        }
        for item in [area(nil), area(.nan), area(-1), area(2), area(0.615, enabled: false)] {
            XCTAssertFalse(item.actions(background: false).contains("scroll"))
            XCTAssertThrowsError(try item.validate("scroll", input: "up", background: true))
        }
        let start = area(0), bottom = area(1)
        XCTAssertThrowsError(try start.validate("scroll", input: "up", background: true))
        XCTAssertThrowsError(try bottom.validate("scroll", input: "down", background: true))
        try start.validate("scroll", input: "down", background: true)
        XCTAssertEqual(start.scrollPosition("down"), 0.15)
        XCTAssertTrue(start.description(id: "s", background: true, includeText: false).hasSuffix("directions=down"))
        XCTAssertTrue(bottom.description(id: "s", background: false, includeText: false).hasSuffix("directions=up"))
        XCTAssertFalse(start.verified("scroll", input: "down", after: bottom))
        let page = area(0, writable: false)
        XCTAssertFalse(page.scrollByValue)
        XCTAssertTrue(page.verified("scroll", input: "down", after: bottom))
        XCTAssertEqual(area(0, page: false).scrollPosition("down"), 0.15)
    }

    func testAnEditHasAnExactSelectionAndExactUnicodeReadback() throws {
        try field.validate("type", input: "é", background: true)
        XCTAssertEqual(field.selectedText, "🌳")
        let detail = field.approval(action: "type", input: "é", document: nil)
        for word in ["Draft", "🌳", "é", "Character 2"] { XCTAssertTrue(detail.contains(word)) }
        var after = field
        after.value = "AéZ"
        XCTAssertTrue(field.verified("type", input: "é", after: after))
        after.value = "Ae\u{301}Z"
        XCTAssertFalse(field.verified("type", input: "é", after: after), "Canonical equivalence is not the same byte sequence")
        after.value = "é"
        XCTAssertFalse(field.verified("type", input: "é", after: after), "Overwriting the whole field didn't replace the selection")
        XCTAssertTrue(field.verified("set", input: "é", after: after))
        var half = field
        half.selection = NSRange(location: 1, length: 1)
        XCTAssertThrowsError(try half.validate("type", input: "A", background: false))
        XCTAssertThrowsError(try field.validate("set", input: String(repeating: "x", count: 4097), background: false))
        XCTAssertThrowsError(try field.validate("type", input: "a\0b", background: false))
    }

    private func document(_ text: String) -> ComputerControl {
        var area = field
        area.value = text
        area.selection = NSRange(location: 0, length: 0)
        area.isTextEditDocument = true
        return area
    }

    func testNativeTextAreasCanSelectReplaceAndAppendWithoutAnAppSpecificDriver() throws {
        var area = field
        area.value = "A short draft"
        let selected = try XCTUnwrap(area.validate("select", input: "", background: false, query: "short"))
        XCTAssertEqual(selected.selectedText, "short")
        XCTAssertTrue(selected.approval(action: "select", input: "", document: nil).contains("short"))
        XCTAssertTrue(selected.verified("select", input: "", after: selected))
        XCTAssertFalse(selected.verified("select", input: "", after: area))
        let planned = try XCTUnwrap(area.validate("replace", input: "long", background: false, query: "short"))
        var edited = area
        edited.value = "A long draft"
        XCTAssertTrue(planned.verified("replace", input: "long", after: edited))
        XCTAssertFalse(area.actions(background: false).contains("shortcut"))
        XCTAssertThrowsError(try area.validate("select", input: "", background: false, query: "r"))
        for unavailable in ["web", "readOnly", "field", "unknownSelection"] {
            var unsafe = area
            switch unavailable {
            case "web": unsafe.webContent = true
            case "readOnly": unsafe.canType = false
            case "field": unsafe = ComputerControl(role: "AXTextField", label: "Search", frame: frame, value: "A short draft",
                                                  selection: NSRange(location: 0, length: 0), canType: true, canSelect: true)
            default: unsafe.selection = nil
            }
            for action in ["select", "replace", "append"] {
                XCTAssertFalse(unsafe.actions(background: false).contains(action))
            }
        }
    }

    func testAppendMovesPastTheEntireSelectionAndVerifiesEverythingItPreserves() throws {
        let original = "Pick up 🎒."
        var area = document(original)
        area.selection = NSRange(location: 0, length: original.utf16.count)
        let addition = "\nBring a coat."
        let planned = try XCTUnwrap(area.validate("append", input: addition, background: true))
        XCTAssertEqual(planned.selection, NSRange(location: original.utf16.count, length: 0))
        XCTAssertFalse(area.matches(planned))
        XCTAssertEqual(planned.selectedText, "")
        let detail = planned.approval(action: "append", input: addition, document: nil)
        XCTAssertTrue(detail.contains("After character 10"))
        XCTAssertTrue(detail.contains(addition.debugDescription))
        XCTAssertFalse(detail.contains(original))
        XCTAssertTrue(planned.verified("append", input: addition, after: document(original + addition)))
        XCTAssertFalse(planned.verified("append", input: addition, after: document(addition)))
        XCTAssertFalse(planned.verified("append", input: addition, after: document(original + addition + addition)))
        XCTAssertFalse(planned.verified("append", input: addition, after: document(original)))
        XCTAssertNoThrow(try field.validate("append", input: addition, background: true))
        area.canSelect = false
        XCTAssertThrowsError(try area.validate("append", input: addition, background: false))
    }

    func testAppendRejectsHiddenControlsMergedCharactersAndOversizeResults() {
        let doc = document("Cafe")
        for value in ["", "\n", "hidden\u{202e}text", "null\0", "\u{301} final", String(repeating: "x", count: 4097)] {
            XCTAssertThrowsError(try doc.validate("append", input: value, background: true))
        }
        let full = document(String(repeating: "x", count: ComputerControl.valueLimit))
        XCTAssertFalse(full.actions(background: true).contains("append"))
        let almostFull = document(String(repeating: "x", count: ComputerControl.valueLimit - 2))
        XCTAssertThrowsError(try almostFull.validate("append", input: "🎒", background: true))
    }

    func testReplaceApprovesOneExactRangeAndVerifiesAllSurroundingText() throws {
        let area = document("Meet 🌳 at noon.")
        let selected = try XCTUnwrap(area.validate("replace", input: "six", background: true, query: "noon"))
        XCTAssertEqual(selected.selection, NSRange(location: 11, length: 4))
        XCTAssertEqual(selected.selectedText, "noon")
        let detail = selected.approval(action: "replace", input: "six", document: nil)
        for phrase in ["Characters 11 to 14", "noon", "six"] { XCTAssertTrue(detail.contains(phrase)) }
        XCTAssertFalse(detail.contains("Meet"))
        XCTAssertFalse(selected.matches(area), "An ignored selection cannot be used for the replacement")
        var changed = selected
        changed.selection = NSRange(location: 11, length: 3)
        XCTAssertFalse(selected.matches(changed))
        changed = selected
        changed.value = "Past 🌳 at noon."
        XCTAssertFalse(selected.matches(changed))
        XCTAssertFalse(document("Å short note").matches(document("Å short note")), "Equivalent spelling has different bytes")
        XCTAssertTrue(selected.verified("replace", input: "six", after: document("Meet 🌳 at six.")))
        XCTAssertFalse(selected.verified("replace", input: "six", after: document("Meet 🌳 at six!")))
        XCTAssertFalse(selected.verified("replace", input: "six", after: document("six")))
        XCTAssertFalse(selected.verified("replace", input: "six", after: area))
    }

    func testReplaceRejectsDuplicatesOverlapsMissingWordsAndInvisibleInputs() {
        let area = document("banana and banana today")
        for query in ["", " ", "missing", "TODAY", "banana", "and\n", "\u{202e}today"] {
            XCTAssertThrowsError(try area.validate("replace", input: "tomorrow", background: true, query: query))
        }
        for input in ["today", "", "  ", "new\tword", "two\nlines", "word\u{202e}", "text\u{2028}here"] {
            XCTAssertThrowsError(try area.validate("replace", input: input, background: true, query: "today"))
        }
        XCTAssertThrowsError(try document("banana").validate("replace", input: "x", background: true, query: "ana"))
        XCTAssertThrowsError(try document("Cafe\u{301} now").validate("replace", input: "x", background: true, query: "é"))
        XCTAssertThrowsError(try document("Cafe\u{301} now").validate("replace", input: "x", background: true, query: "e"))
        let long = document(String(repeating: "x", count: ComputerControl.valueLimit - 1) + "z")
        XCTAssertThrowsError(try long.validate("replace", input: "two", background: true, query: "z"))
    }

    func testNoWholeDocumentFallbackAndNoReplacementWithoutSelectionSupport() throws {
        var area = document("Short note")
        area.selection = NSRange(location: 0, length: 10)
        XCTAssertThrowsError(try area.validate("set", input: "New", background: true))
        XCTAssertThrowsError(try area.validate("type", input: "New", background: true))
        XCTAssertThrowsError(try area.validate("replace", input: "New", background: true, query: "Short note"))
        XCTAssertNoThrow(try area.validate("replace", input: "New", background: true, query: "Short"))
        area.canSelect = false
        XCTAssertThrowsError(try area.validate("replace", input: "New", background: true, query: "Short"))
        area.canSelect = true
        area.canType = false
        XCTAssertThrowsError(try area.validate("replace", input: "New", background: false, query: "Short"))
        XCTAssertNoThrow(try field.validate("replace", input: "New", background: false, query: "A"))
    }

    func testFontStepsRequireAUniformStartingSizeAndExactIntermediateResults() throws {
        let up = try ComputerFontChange(sizes: [13, 13], to: 20)
        XCTAssertEqual(up.step, 1)
        XCTAssertEqual(up.command, "Bigger")
        XCTAssertTrue(up.matches([14, 14], at: 14))
        XCTAssertFalse(up.matches([14, 15], at: 14))
        XCTAssertFalse(up.matches([], at: 14))
        let down = try ComputerFontChange(sizes: [20], to: 16)
        XCTAssertEqual(down.step, -1)
        XCTAssertEqual(down.command, "Smaller")
        for sizes: [Double] in [[], [10, 11], [10.5], [Double.infinity], [80], [0]] {
            XCTAssertThrowsError(try ComputerFontChange(sizes: sizes, to: 20))
        }
    }

    func testNoTextDumpByDefaultAndAPreviewStaysBounded() {
        var document = field
        document.value = "Private words" + String(repeating: "a", count: 5_000) + "last word"
        let ordinary = document.description(id: "a", background: false, includeText: false)
        XCTAssertFalse(ordinary.contains("Private words"))
        XCTAssertTrue(ordinary.contains("length="))
        XCTAssertFalse(document.description(id: nil, background: false, includeText: false).contains("actions="))
        let sample = document.description(id: "a", background: true, includeText: true)
        XCTAssertTrue(sample.contains("Private words"))
        XCTAssertFalse(sample.contains("last word"))
        XCTAssertLessThan(sample.utf8.count, 480)
        let detail = document.approval(action: "set", input: "new", document: nil)
        XCTAssertTrue(detail.contains("last word"), "A replacement must show everything removed")
    }

    func testSelectionQueryOmitsTheRestOfTheFieldAndItsLabel() throws {
        XCTAssertTrue(ComputerControl.selectionQuery(" SeLeCtiOn "))
        XCTAssertFalse(ComputerControl.selectionQuery("selection style"))
        let area = ComputerControl(role: "AXTextArea", label: "A secret Z", frame: frame,
                                   value: "A secret Z", selection: NSRange(location: 2, length: 6))
        let line = try area.selectionDescription { range in
            XCTAssertEqual(range, NSRange(location: 2, length: 6))
            return "secret"
        }
        XCTAssertTrue(line.contains("selected=\"secret\""))
        XCTAssertFalse(line.contains("A secret"))
        XCTAssertFalse(line.contains("secret Z"))
        XCTAssertFalse(line.contains("value="))
        XCTAssertThrowsError(try document("No selection").selectionDescription { _ in XCTFail("Read an empty selection"); return "" })
        let button = ComputerControl(role: "AXButton", label: "selection", frame: frame, value: "text", selection: NSRange(location: 0, length: 4))
        XCTAssertThrowsError(try button.selectionDescription { _ in XCTFail("Read a button"); return "" })
    }

    func testASelectionRetainedByAnotherFieldNeverLeaksIntoAnAnswer() {
        let active = field
        var retained = field
        retained.focused = false
        XCTAssertEqual(ComputerControl.selectionIndex(in: [retained, active], background: false, complete: true), 1)
        XCTAssertNil(ComputerControl.selectionIndex(in: [retained], background: false, complete: true))
        XCTAssertNil(ComputerControl.selectionIndex(in: [active, active], background: false, complete: true))
        XCTAssertNil(ComputerControl.selectionIndex(in: [retained, active], background: true, complete: true))
        XCTAssertNil(ComputerControl.selectionIndex(in: [retained], background: true, complete: false))
        XCTAssertEqual(ComputerControl.selectionIndex(in: [retained], background: true, complete: true), 0)

        let search = ComputerControl(role: "AXSearchField", label: "Search", frame: frame,
                                     value: "Earlier search", selection: NSRange(location: 0, length: 7))
        var large = ComputerControl(role: "AXTextArea", label: "Document", frame: frame)
        XCTAssertNil(ComputerControl.selectionIndex(in: [search, large], background: true, complete: true),
                     "A missing selection range on the document is not proof that the search field is the only match")
        large.selection = NSRange(location: 92_000, length: 0)
        XCTAssertEqual(ComputerControl.selectionIndex(in: [search, large], background: true, complete: true), 0)
        large.selection = NSRange(location: 92_000, length: 3)
        XCTAssertNil(ComputerControl.selectionIndex(in: [search, large], background: true, complete: true))
        large.focused = true
        XCTAssertEqual(ComputerControl.selectionIndex(in: [search, large], background: false, complete: true), 1)
    }

    func testShortSelectionInALargeDocumentReadsOnlyThatRangeAndCannotAuthorizeEdits() throws {
        let sentence = "Meet me at the 🌳."
        let location = 1_000_000
        let selected = NSRange(location: location, length: sentence.utf16.count)
        var area = ComputerControl(role: "AXTextArea", label: "Private title", frame: frame, selection: selected,
                                   focused: true, isTextEditDocument: true)
        let line = try area.selectionDescription { range in
            XCTAssertEqual(range, selected)
            return sentence
        }
        XCTAssertNil(area.value)
        XCTAssertEqual(line, "AXTextArea selected=\(sentence.debugDescription) (read only)")
        XCTAssertFalse(line.contains("Private title"))
        XCTAssertEqual(area.actions(background: false, hasSizeField: true), ["point"])
        XCTAssertTrue(area.actions(background: true).isEmpty)
        XCTAssertThrowsError(try area.selectionDescription { _ in "Wrong length" })
        area.selection = NSRange(location: location, length: 300_000)
        let bounded = try area.selectionDescription { range in
            XCTAssertEqual(range, NSRange(location: location, length: 2_049))
            return String(repeating: "x", count: range.length)
        }
        XCTAssertTrue(bounded.contains("(truncated)"))
        XCTAssertTrue(bounded.contains(String(repeating: "x", count: 2048)))
        XCTAssertFalse(bounded.contains(String(repeating: "x", count: 2049)))
    }

    func testLateReadbackWaitsOnlyWhileTheOriginalValueIsIntact() async throws {
        let original = field
        var done = original
        done.value = "AxZ"
        var replies = [original, original, done]
        var waits: [Duration] = []
        let result: ComputerControl = try await ComputerReadback.wait(delay: { waits.append($0) }) {
            let reply = replies.removeFirst()
            return try original.readback("type", input: "x", after: reply) ? reply : nil
        }
        XCTAssertEqual(result, done)
        XCTAssertEqual(waits.count, 2)
        XCTAssertTrue(replies.isEmpty)
    }

    func testConflictingEditStopsBeforeALaterApparentSuccess() async throws {
        let original = field
        var conflict = original
        conflict.value = "Someone else's edit"
        var late = original
        late.value = "AxZ"
        var replies = [original, conflict, late]
        do {
            let _: Bool = try await ComputerReadback.wait(delay: { _ in }) {
                try original.readback("type", input: "x", after: replies.removeFirst()) ? true : nil
            }
            XCTFail("A conflicting change cannot be retried.")
        } catch ComputerDriverError.unverified {}
        XCTAssertEqual(replies, [late])
        var moved = late
        moved.webContent = true
        XCTAssertThrowsError(try original.readback("type", input: "x", after: moved))
        moved = late
        moved.nativeIdentifier = "Other field"
        XCTAssertThrowsError(try original.readback("type", input: "x", after: moved))
        XCTAssertFalse(moved.description(id: "a", background: false, includeText: true).contains("Other field"))
    }

    func testCancellationDuringAReadbackDelayPreventsAnotherRead() async throws {
        let task = Task { () async throws -> Int in
            var reads = 0
            do {
                let _: Bool = try await ComputerReadback.wait(delay: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                }) {
                    reads += 1
                    return reads > 1 ? true : nil
                }
                return -1
            } catch is CancellationError { return reads }
        }
        let reads = try await task.value
        XCTAssertEqual(reads, 1)
    }

    func testUnchangedReadbackIsBoundedAndDenialStopsItImmediately() async throws {
        var reads = 0
        do {
            let _: Bool = try await ComputerReadback.wait(delay: { _ in }) {
                reads += 1
                return nil
            }
            XCTFail("An unchanged control cannot be confirmed.")
        } catch ComputerDriverError.unverified {}
        XCTAssertTrue((2...5).contains(reads))

        reads = 0
        do {
            let _: Bool = try await ComputerReadback.wait(delay: { _ in }) {
                reads += 1
                if reads > 1 { throw ComputerDriverError.permission }
                return nil
            }
            XCTFail("Permission loss must stop the wait.")
        } catch ComputerDriverError.permission {}
        XCTAssertEqual(reads, 2)
    }

    func testMixedFontSizesMayWaitOnlyForTheOriginalRuns() throws {
        let original: [Double] = [12, 12, 16]
        XCTAssertFalse(try ComputerAX.sizeReadback(20, original: original, after: original))
        XCTAssertTrue(try ComputerAX.sizeReadback(20, original: original, after: [20, 20, 20]))
        XCTAssertThrowsError(try ComputerAX.sizeReadback(20, original: original, after: [12, 20, 16]))
        XCTAssertThrowsError(try ComputerAX.sizeReadback(20, original: original, after: [20, 20]))
    }

    func testSelectionExcerptStopsAtAWholeCharacterAndReportsTruncation() throws {
        let text = String(repeating: "🌳", count: 512)
        var area = document(text + "omitted")
        area.selection = NSRange(location: 0, length: text.utf16.count)
        let full = try area.selectionDescription { _ in text }
        XCTAssertTrue(full.contains(text))
        XCTAssertFalse(full.contains("truncated"))
        area.selection = NSRange(location: 0, length: text.utf16.count + 7)
        let limited = try area.selectionDescription { _ in text + "omitted" }
        XCTAssertTrue(limited.contains("truncated"))
        XCTAssertFalse(limited.contains("omitted"))
        let prefix = String(repeating: "a", count: 2047)
        area = document(prefix + "🌳")
        area.selection = NSRange(location: 0, length: 2049)
        let clipped = try area.selectionDescription { _ in prefix + "🌳" }
        XCTAssertTrue(clipped.contains(prefix))
        XCTAssertFalse(clipped.contains("�"))
        XCTAssertFalse(clipped.contains("🌳"))
    }

    func testFormatAllNeedsOneRichDocumentAndOneEditableSizeField() throws {
        let area = document("A short note")
        var combo = ComputerControl(role: "AXComboBox", label: "font size", frame: frame, value: "12", canSet: true, isFontSize: true)
        XCTAssertEqual(ComputerControl.sizeFieldIndex(in: [area, combo], complete: true), 1)
        XCTAssertNil(ComputerControl.sizeFieldIndex(in: [area, combo], complete: false))
        XCTAssertNil(ComputerControl.sizeFieldIndex(in: [area, area, combo], complete: true))
        XCTAssertNil(ComputerControl.sizeFieldIndex(in: [area, combo, combo], complete: true))
        XCTAssertNil(ComputerControl.sizeFieldIndex(in: [area], complete: true))
        XCTAssertNil(ComputerControl.sizeFieldIndex(in: [field, combo], complete: true))
        var unfocused = area
        unfocused.focused = false
        XCTAssertNil(ComputerControl.sizeFieldIndex(in: [unfocused, combo], complete: true))
        XCTAssertThrowsError(try combo.validate("set", input: "18", background: false, hasSizeField: false))
        combo.canSet = false
        XCTAssertNil(ComputerControl.sizeFieldIndex(in: [area, combo], complete: true))
        XCTAssertThrowsError(try area.validate("format_all", input: "20", background: true, hasSizeField: true))
        XCTAssertThrowsError(try area.validate("format_all", input: "20", background: false))
        XCTAssertThrowsError(try field.validate("format_all", input: "20", background: false, hasSizeField: true))
        XCTAssertThrowsError(try document("").validate("format_all", input: "20", background: false, hasSizeField: true))
        for input in ["20pt", "2", "18.5", "020", "145", "20\n"] {
            XCTAssertThrowsError(try area.validate("format_all", input: input, background: false, hasSizeField: true))
        }
    }

    func testSelectingAPhraseCanScrollOnlyAnOverflowingUnchangedTextEditDocument() throws {
        let window = CGRect(x: 0, y: 0, width: 600, height: 400)
        var area = document("A café")
        area.frame = CGRect(x: 10, y: 50, width: 500, height: 900)
        area.focused = false
        let selected = try XCTUnwrap(area.validate("replace", input: "tea", background: true, query: "café"))
        var scrolled = selected
        scrolled.frame.origin.y = -450
        XCTAssertFalse(selected.matches(scrolled), "the ordinary pre-approval and final rechecks stay strict")
        XCTAssertTrue(selected.matchesAfterSelectionScroll(scrolled, in: window))
        XCTAssertFalse(selected.matchesAfterSelectionScroll(scrolled, in: CGRect(x: 0, y: 0, width: 600, height: 1200)))
        let changes: [(inout ComputerControl) -> Void] = [
            { $0.frame.origin.x += 1 }, { $0.frame.size.height += 1 }, { $0.frame.origin.y = window.maxY + 1 },
            { $0.selection?.location = 0 }, { $0.nativeIdentifier = "other" }, { $0.value = "A cafe\u{301}" },
            { $0.focused = true }, { $0.canType = false }, { $0.isTextEditDocument = false }, { $0.webContent = true }
        ]
        for change in changes {
            var changed = scrolled
            change(&changed)
            XCTAssertFalse(selected.matchesAfterSelectionScroll(changed, in: window))
        }
    }

    func testOnlyVerticalDocumentReflowIsAllowedAfterAFontStep() {
        let window = CGRect(x: 0, y: 0, width: 600, height: 400)
        var original = document("A café")
        original.selection = NSRange(location: 0, length: 1)
        original.frame = CGRect(x: 10, y: -100, width: 500, height: 900)
        var reflowed = original
        reflowed.frame = CGRect(x: 10, y: -120, width: 500, height: 1020)
        XCTAssertFalse(original.matches(reflowed), "ordinary approval comparisons must still reject a moved control")
        XCTAssertTrue(original.matchesAfterFontStep(reflowed, in: window))
        XCTAssertTrue(reflowed.matchesAfterFontStep(original, in: window))
        let changes: [(inout ComputerControl) -> Void] = [
            { $0.frame.origin.x += 1 }, { $0.frame.size.width += 1 }, { $0.frame.origin.y = window.maxY + 1 },
            { $0.selection?.location = 1 }, { $0.nativeIdentifier = "other" }, { $0.value = "A cafe\u{301}" },
            { $0.focused = false }, { $0.enabled = false }, { $0.isTextEditDocument = false }, { $0.webContent = true }
        ]
        for change in changes {
            var changed = reflowed
            change(&changed)
            XCTAssertFalse(original.matchesAfterFontStep(changed, in: window))
        }
    }

    func testFormatAllCardNamesAllTextAndOnlySizeDisplayMayChangeOnSelection() throws {
        let text = "First 🌳 " + String(repeating: "a", count: 600) + " last word"
        let area = document(text)
        let all = try XCTUnwrap(area.validate("format_all", input: "20", background: false, hasSizeField: true))
        XCTAssertEqual(all.selection, NSRange(location: 0, length: text.utf16.count))
        XCTAssertEqual(all.selectedText, text)
        XCTAssertFalse(all.matches(area), "TextEdit must really select the full range")
        let combo = ComputerControl(role: "AXComboBox", label: "font size", frame: frame, value: "12", canSet: true, isFontSize: true)
        let detail = combo.approval(action: "format_all", input: "20", document: all)
        for word in ["Select all", "20 points", "12", "font size", "one point at a time", text] {
            XCTAssertTrue(detail.contains(word))
        }
        var mixed = combo
        mixed.value = ""
        XCTAssertFalse(combo.matchesSizeField(mixed, allowingValueChange: false))
        XCTAssertTrue(combo.matchesSizeField(mixed, allowingValueChange: true))
        mixed.enabled = false
        XCTAssertFalse(combo.matchesSizeField(mixed, allowingValueChange: true))
    }

    func testOnlySupportedScrollDirections() throws {
        var area = ComputerControl(role: "AXScrollArea", label: "Body", frame: frame, value: "0.25", canScrollDown: true)
        try area.validate("scroll", input: "down", background: true)
        XCTAssertThrowsError(try area.validate("scroll", input: "up", background: false))
        var scrolled = area
        scrolled.value = "0.5"
        XCTAssertTrue(area.verified("scroll", input: "down", after: scrolled))
        XCTAssertFalse(area.verified("scroll", input: "up", after: scrolled))
        XCTAssertFalse(area.verified("scroll", input: "down", after: area))
        area.enabled = false
        XCTAssertThrowsError(try area.validate("scroll", input: "down", background: true))
    }

    func testOnlyAFocusedTextEditDocumentCanReceiveShortcuts() throws {
        var document = field
        document.isTextEditDocument = true
        XCTAssertFalse(field.actions(background: false).contains("shortcut"))
        for key in ["command+a", "command+f", "command+b", "command+i", "command+u"] {
            try document.validate("shortcut", input: key, background: false)
            XCTAssertThrowsError(try field.validate("shortcut", input: key, background: false))
            XCTAssertThrowsError(try document.validate("shortcut", input: key, background: true))
        }
        for key in ["return", "command+q", "command+v", "command+a\ncommand+q", "command+shift+s", "command++", "command+-", "command+0"] {
            XCTAssertThrowsError(try document.validate("shortcut", input: key, background: false))
        }
        var other = document
        other.selection = NSRange(location: 0, length: 0)
        try other.validate("shortcut", input: "command+a", background: false)
        XCTAssertThrowsError(try other.validate("shortcut", input: "command+b", background: false))
        other.selection = nil
        XCTAssertThrowsError(try other.validate("shortcut", input: "command+a", background: false))
        other = document
        other.focused = false
        XCTAssertThrowsError(try other.validate("shortcut", input: "command+a", background: false))
        other = document
        other.webContent = true
        XCTAssertThrowsError(try other.validate("shortcut", input: "command+u", background: false))
        other = field
        other.selection = NSRange(location: 0, length: 4)
        XCTAssertNotEqual(other, field)
        XCTAssertTrue(field.verified("select_all", input: "", after: other))
        XCTAssertFalse(field.verified("select_all", input: "", after: field))
    }

    func testSizeMetadataAndDisplayReadbackAcceptOnlyUnambiguousPointSizes() {
        XCTAssertEqual(ComputerControl.sizeLabel(names: ["12", "Font size:"], identifier: ""), "Font size:")
        XCTAssertEqual(ComputerControl.sizeLabel(names: ["12", "Yazı tipi boyutu"], identifier: ""), "Yazı tipi boyutu")
        XCTAssertEqual(ComputerControl.sizeLabel(names: ["12", "Punto"], identifier: "FontSizeComboBox"), "Punto")
        XCTAssertNil(ComputerControl.sizeLabel(names: ["12", "Font size preview"], identifier: ""))
        XCTAssertNil(ComputerControl.sizeLabel(names: ["12"], identifier: "FontSize2"))
        var box = ComputerControl(role: "AXComboBox", label: "Punto", frame: frame, canSet: true, isFontSize: true)
        let description = box.description(id: "box", background: false, includeText: false)
        XCTAssertTrue(description.contains("font size"))
        XCTAssertTrue(description.contains("text size"))
        for value in ["18", "18.0", "18,00", " 18 ", "١٨٫٠"] {
            box.value = value
            XCTAssertEqual(box.displayedPointSize, 18)
        }
        for value in ["", "18.", "18.5", "18,000", "18pt", "18e0", "+18", "1⑧"] {
            box.value = value
            XCTAssertNil(box.displayedPointSize)
        }
    }

    func testFontSizeNeedsDocumentEvidenceForTheEntireSelection() throws {
        var combo = ComputerControl(role: "AXComboBox", label: "font size", frame: frame, value: "12", canSet: true, isFontSize: true)
        try combo.validate("set", input: "18", background: false, hasSizeField: true)
        for wrong in ["18pt", "18\n", "0", "145"] {
            XCTAssertThrowsError(try combo.validate("set", input: wrong, background: false, hasSizeField: true))
        }
        XCTAssertThrowsError(try combo.validate("set", input: "18", background: true, hasSizeField: true))
        let detail = combo.approval(action: "set", input: "18", document: field)
        XCTAssertTrue(detail.split(separator: "\n").first?.contains("18 points") == true)
        for word in ["font size", "12", "18", "🌳"] { XCTAssertTrue(detail.contains(word)) }
        let old = combo
        combo.value = "18"
        XCTAssertFalse(old.verified("set", input: "18", after: combo), "Changing the combo display doesn't prove the text changed")
        let sample = NSMutableAttributedString(string: "Example")
        let key = NSAttributedString.Key("AXFont")
        XCTAssertFalse(ComputerAX.hasFontSize(18, text: sample))
        sample.addAttribute(key, value: ["AXFontSize": NSNumber(value: 18)], range: NSRange(location: 0, length: sample.length))
        XCTAssertTrue(ComputerAX.hasFontSize(18, text: sample))
        sample.addAttribute(key, value: ["AXFontSize": NSNumber(value: 12)], range: NSRange(location: 1, length: 1))
        XCTAssertFalse(ComputerAX.hasFontSize(18, text: sample))
    }
}
