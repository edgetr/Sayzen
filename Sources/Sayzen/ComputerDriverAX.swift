import AppKit

/// No system-wide element, synthetic clicks, clipboard or activation. Every control must come from the pinned
/// process and window. The actor owns these references and performs the synchronous IPC off the main actor.
struct ComputerAX: Equatable, @unchecked Sendable {
    // An immutable CF reference. Only identity is compared by the main actor between voice turns.
    private let element: AXUIElement

    init(_ element: AXUIElement) {
        self.element = element
        AXUIElementSetMessagingTimeout(element, 0.15)
    }

    init?(_ raw: AnyObject?) {
        guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        self.init(raw as! AXUIElement)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }

    func belongs(to pid: pid_t) -> Bool {
        var owner: pid_t = 0
        return AXUIElementGetPid(element, &owner) == .success && owner == pid
    }

    /// Unsupported attributes are ordinary on AX. An app that stopped answering halfway through a security
    /// check must never look like an app reporting the field isn't protected.
    func attributes(_ names: [String]) throws -> [String: AnyObject] {
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &raw) == .success,
              let values = raw as? [AnyObject], values.count == names.count else { throw ComputerDriverError.unavailable }
        var result: [String: AnyObject] = [:]
        for (name, object) in zip(names, values) {
            if CFGetTypeID(object) == AXValueGetTypeID(), AXValueGetType(object as! AXValue) == .axError {
                var error = AXError.failure
                guard AXValueGetValue(object as! AXValue, .axError, &error), error == .attributeUnsupported || error == .noValue else {
                    throw ComputerDriverError.unavailable
                }
            } else if !(object is NSNull) { result[name] = object }
        }
        return result
    }

    func children(limit: Int) throws -> (items: [ComputerAX], complete: Bool) {
        var count = 0
        let error = AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count)
        if error == .attributeUnsupported || error == .noValue { return ([], true) }
        guard error == .success, count >= 0 else { throw ComputerDriverError.unavailable }
        guard count > 0, limit > 0 else { return ([], count == 0) }
        var raw: CFArray?
        guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, min(count, limit), &raw) == .success,
              let values = raw as? [AnyObject] else { throw ComputerDriverError.unavailable }
        let children = values.compactMap { ComputerAX($0) }
        return (children, children.count == count)
    }

    static func frame(_ attrs: [String: AnyObject]) -> CGRect? {
        var point = CGPoint.zero, size = CGSize.zero
        guard let origin = attrs[kAXPositionAttribute], let extent = attrs[kAXSizeAttribute],
              CFGetTypeID(origin) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
              AXValueGetValue(origin as! AXValue, .cgPoint, &point), AXValueGetValue(extent as! AXValue, .cgSize, &size),
              abs(point.x) < 1_000_000, abs(point.y) < 1_000_000, size.width > 0, size.height > 0,
              size.width < 1_000_000, size.height < 1_000_000 else { return nil }
        return CGRect(origin: point, size: size)
    }

    private static func selection(_ raw: AnyObject?, count: Int) -> NSRange? {
        var range = CFRange()
        guard let raw, CFGetTypeID(raw) == AXValueGetTypeID(), AXValueGetValue(raw as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0, range.location <= count, range.length <= count - range.location else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    /// NSTextView can retain multiple disjoint selections. The singular attribute alone describes only
    /// one range, while an edit may affect all of them. Never show or act on an incomplete selection.
    static func singleSelection(_ attrs: [String: AnyObject], count: Int) throws -> NSRange? {
        let range = selection(attrs["AXSelectedTextRange"], count: count)
        if attrs["AXSelectedTextRange"] != nil && range == nil { throw ComputerDriverError.unsupported }
        guard let raw = attrs["AXSelectedTextRanges"] else { return range }
        guard let ranges = raw as? [AnyObject] else { throw ComputerDriverError.unsupported }
        if ranges.isEmpty && (range?.length ?? 0) == 0 { return range }
        guard ranges.count == 1, let range, selection(ranges[0], count: count) == range else {
            throw ComputerDriverError.unsupported
        }
        return range
    }

    private func settable(_ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    func set(_ name: String, _ value: CFTypeRef) throws {
        guard AXUIElementSetAttributeValue(element, name as CFString, value) == .success else { throw ComputerDriverError.unverified }
    }

    func select(_ range: NSRange) throws {
        var span = CFRange(location: range.location, length: range.length)
        guard let raw = AXValueCreate(.cfRange, &span) else { throw ComputerDriverError.unsupported }
        try set("AXSelectedTextRange", raw)
    }

    func confirmsSelection(_ expected: ComputerControl, in window: Self) throws -> Bool {
        guard expected.supportsRangeEdits || expected.isTextEditDocument, try role(in: window) == "AXTextArea" else { return false }
        let attrs = try attributes(["AXWindow", "AXValue", "AXSelectedTextRange", "AXSelectedTextRanges", "AXSelectedText"])
        guard ComputerAX(attrs["AXWindow"]) == window else { return false }
        return try Self.matchesSelection(expected, attributes: attrs)
    }

    static func matchesSelection(_ expected: ComputerControl, attributes attrs: [String: AnyObject]) throws -> Bool {
        guard let value = expected.value, let phrase = expected.selectedText, let actual = attrs["AXValue"] as? String,
              try Self.singleSelection(attrs, count: value.utf16.count) == expected.selection,
              actual.utf8.elementsEqual(value.utf8) else { return false }
        // AppKit may report no selected text at a caret. Only the verified, empty
        // range at the end of this unchanged document permits that for an append.
        if attrs["AXSelectedText"] == nil {
            return expected.selection == NSRange(location: value.utf16.count, length: 0)
        }
        guard let selected = attrs["AXSelectedText"] as? String else { return false }
        return selected.utf8.elementsEqual(phrase.utf8)
    }

    func perform(_ name: String) throws {
        guard AXUIElementPerformAction(element, name as CFString) == .success else { throw ComputerDriverError.unverified }
    }

    /// AppKit exposes NSAccessibilityContainsProtectedContentAttribute. Honor either spelling, including
    /// on a container, and don't treat a malformed flag as permission to inspect its children.
    static func protectedContent(_ attrs: [String: AnyObject]) -> Bool {
        ["AXContainsProtectedContent", "AXProtectedContent"].contains { name in
            guard let value = attrs[name] else { return false }
            return (value as? Bool) != false
        }
    }

    /// No AXValue, selected text, help or children are requested from a protected field.
    func role(in window: Self? = nil) throws -> String {
        let attrs = try attributes(["AXRole", "AXSubrole", "AXContainsProtectedContent", "AXProtectedContent", "AXHidden", "AXWindow"])
        guard let role = attrs["AXRole"] as? String else { throw ComputerDriverError.unavailable }
        if let window, let reported = ComputerAX(attrs["AXWindow"]), reported != window { throw ComputerDriverError.window }
        if ComputerControl.protected(role: role, subrole: attrs["AXSubrole"] as? String,
                                     protectedContent: Self.protectedContent(attrs), label: "") {
            throw ComputerDriverError.protected
        }
        if attrs["AXHidden"] as? Bool == true { return "AXHidden" }
        return role
    }

    private static let roles = Set(ComputerControl.textRoles + ["AXComboBox", "AXButton", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXMenuButton", "AXSlider", "AXIncrementor", "AXLink", "AXDisclosureTriangle", "AXScrollArea", "AXStaticText"])

    func control(role: String, window: Self, bounds: CGRect, textEdit: Bool, selectionOnly: Bool = false) throws -> ComputerControl? {
        guard Self.roles.contains(role) else { return nil }
        // TextEdit returns kAXErrorFailure for the document's optional AXDescription.
        // Omit just that attribute on this known role. Security checks remain mandatory.
        var metadata = ["AXTitle", "AXHelp", "AXPlaceholderValue", "AXIdentifier", "AXPosition", "AXSize",
                        "AXWindow", "AXEnabled", "AXFocused", "AXHidden"]
        if !textEdit || role != "AXTextArea" { metadata.append("AXDescription") }
        let attrs = try attributes(metadata)
        guard ComputerAX(attrs["AXWindow"]) == window, attrs["AXHidden"] as? Bool != true,
              let frame = Self.frame(attrs), frame.intersects(bounds) else { return nil }
        let names = ["AXTitle", "AXDescription", "AXHelp", "AXPlaceholderValue"].compactMap { attrs[$0] as? String }.filter { !$0.isEmpty }
        guard names.allSatisfy({ $0.utf8.count <= 512 }) else { throw ComputerDriverError.unavailable }
        let identifier = attrs["AXIdentifier"] as? String ?? ""
        guard identifier.utf8.count <= 512 else { throw ComputerDriverError.unavailable }
        let sizeLabel = textEdit ? ComputerControl.sizeLabel(names: names, identifier: identifier) : nil
        let label = sizeLabel ?? names.first ?? ""
        // Its unlabeled arrow inherits the combo's name. Only offer the combo itself for a size request.
        if role == "AXButton" && sizeLabel != nil { return nil }
        if ComputerControl.protected(role: role, subrole: nil, protectedContent: false,
                                     label: names.joined(separator: " "), identifier: identifier) {
            throw ComputerDriverError.protected
        }
        var result = ComputerControl(role: role, label: label, frame: frame)
        result.nativeIdentifier = identifier
        result.isTextEditDocument = textEdit && role == "AXTextArea"
        result.enabled = attrs["AXEnabled"] as? Bool != false
        result.focused = attrs["AXFocused"] as? Bool == true
        if selectionOnly {
            // No AXValue, even for a small document. A missing character count need not
            // hide a valid range. The bounded parameterized read must confirm its length.
            let meta = try attributes(["AXNumberOfCharacters", "AXSelectedTextRange", "AXSelectedTextRanges"])
            let count = meta["AXNumberOfCharacters"] as? Int ?? Int.max
            do { result.selection = try Self.singleSelection(meta, count: count) }
            catch { throw ComputerDriverError.selection }
            return result
        }
        var actions: CFArray?
        let actionStatus = AXUIElementCopyActionNames(element, &actions)
        let supported = actions as? [String] ?? []
        result.canPress = supported.contains("AXPress")
        result.canIncrement = supported.contains("AXIncrement")
        result.canDecrement = supported.contains("AXDecrement")
        if role == "AXScrollArea" {
            var pid: pid_t = 0
            if actionStatus == .success, actions as? [String] != nil, AXUIElementGetPid(element, &pid) == .success,
               let bar = ComputerAX(try attributes(["AXVerticalScrollBar"])["AXVerticalScrollBar"]), bar.belongs(to: pid),
               try bar.role(in: window) == "AXScrollBar" {
                let state = try bar.attributes(["AXWindow", "AXOrientation", "AXEnabled", "AXValue", "AXMinValue", "AXMaxValue"])
                guard ComputerAX(state["AXWindow"]) == window,
                      state["AXOrientation"] as? String == "AXVerticalOrientation" else { return result }
                // TextEdit's NSScroller uses a normalized value but omits both bounds.
                // Do not infer the scale for other apps or override any declared range.
                let normalized = textEdit && state["AXMinValue"] == nil && state["AXMaxValue"] == nil
                result.scrollBar = bar
                result.configureScroll(actions: supported, position: state["AXValue"] as? Double,
                                       minimum: normalized ? 0 : state["AXMinValue"] as? Double,
                                       maximum: normalized ? 1 : state["AXMaxValue"] as? Double,
                                       barEnabled: state["AXEnabled"] as? Bool == true, writable: bar.settable("AXValue"))
            }
        } else if ComputerControl.textRoles.contains(role) || role == "AXComboBox" || role == "AXStaticText" {
            if role == "AXComboBox" && sizeLabel != nil {
                // An identifiable size control can still be pointed out in a read-only document.
                result.isFontSize = true
                let raw = try attributes(["AXValue"])["AXValue"]
                if let text = raw as? String ?? (raw as? NSNumber)?.stringValue ?? (raw == nil ? "" : nil), text.utf8.count <= 32 {
                    result.value = text
                    result.canSet = actionStatus == .success && supported.contains("AXConfirm") && settable("AXValue")
                }
                return result
            }
            guard let count = try attributes(["AXNumberOfCharacters"])["AXNumberOfCharacters"] as? Int,
                  (0...ComputerControl.valueLimit).contains(count) else {
                return result
            }
            let meta = try attributes(["AXValue", "AXSelectedTextRange", "AXSelectedTextRanges"])
            if let text = meta["AXValue"] as? String, text.utf8.count <= ComputerControl.valueLimit, text.utf16.count == count {
                result.value = text
                if ComputerControl.textRoles.contains(role) {
                    result.selection = try Self.singleSelection(meta, count: count)
                    result.canSet = settable("AXValue")
                    result.canType = settable("AXSelectedText")
                    result.canSelect = settable("AXSelectedTextRange")
                }
            }
        } else {
            let value = try attributes(["AXValue"])["AXValue"]
            if let number = value as? NSNumber { result.value = number.stringValue }
            else if let text = value as? String, text.utf8.count <= 512 { result.value = text }
        }
        return result
    }

    func selectedExcerpt(_ control: ComputerControl, in window: Self) throws -> String {
        guard try role(in: window) == control.role else { throw ComputerDriverError.stale }
        return try control.selectionDescription { range in
            var span = CFRange(location: range.location, length: range.length)
            var raw: CFTypeRef?
            guard let parameter = AXValueCreate(.cfRange, &span),
                  AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                              parameter, &raw) == .success,
                  let text = raw as? String else { throw ComputerDriverError.selection }
            return text
        }
    }

    func fontSizes(in range: NSRange, expected: String) throws -> [Double] {
        var selected = CFRange(location: range.location, length: range.length)
        var result: CFTypeRef?
        guard try role() == "AXTextArea", range.length > 0, let parameter = AXValueCreate(.cfRange, &selected),
              AXUIElementCopyParameterizedAttributeValue(element, kAXAttributedStringForRangeParameterizedAttribute as CFString,
                                                           parameter, &result) == .success,
              let text = result as? NSAttributedString, text.length == range.length,
              text.string.utf8.elementsEqual(expected.utf8), let sizes = Self.fontSizes(text) else {
            throw ComputerDriverError.font_unverified
        }
        return sizes
    }

    /// Record the original sizes by UTF-16 position so a changed, incorrect size cannot be mistaken for an
    /// app which hasn't applied the requested change yet. Adjacent style runs may merge after formatting.
    static func fontSizes(_ text: NSAttributedString) -> [Double]? {
        guard (1...ComputerControl.valueLimit).contains(text.length) else { return nil }
        var sizes = [Double]()
        text.enumerateAttribute(.init("AXFont"), in: NSRange(location: 0, length: text.length)) { value, range, stop in
            guard let size = (value as? [String: Any])?["AXFontSize"] as? Double, size.isFinite, size > 0 else {
                stop.pointee = true
                return
            }
            sizes.append(contentsOf: repeatElement(size, count: range.length))
        }
        return sizes.count == text.length ? sizes : nil
    }

    static func hasFontSize(_ size: Int, text: NSAttributedString) -> Bool {
        fontSizes(text)?.allSatisfy { $0 == Double(size) } == true
    }

    static func sizeReadback(_ size: Int, original: [Double], after: [Double]) throws -> Bool {
        guard !original.isEmpty, original.count == after.count else { throw ComputerDriverError.font_unverified }
        if after.allSatisfy({ $0 == Double(size) }) { return true }
        guard after == original else { throw ComputerDriverError.font_unverified }
        return false
    }
}
