import AppKit

struct ComputerWindow: Equatable, Sendable {
    let title: String
    let frame: CGRect
    var safeForCapture = false
    var identity: ComputerAX?
}

struct ComputerSnapshot: Sendable {
    let text: String
    let window: ComputerWindow
    let highlight: CGRect?
    var fontSize: Int?
    var pointsAtFontSize = false
    var changeVerified: Bool? = nil
    var highlightReference: ComputerAX?
    var calloutID: String?
}

/// Only the driver retains a reference to the actual control, the value and the approved selection.
struct ComputerPlan: Sendable {
    let token = UUID()
    let action: String
    let detail: String
}

struct ComputerFontChange {
    let start: Int
    let end: Int
    var step: Int { start < end ? 1 : -1 }
    var command: String { step == 1 ? "Bigger" : "Smaller" }

    init(sizes: [Double], to requested: Int) throws {
        guard let first = sizes.first, let initial = Int(exactly: first),
              (6...144).contains(initial), (6...144).contains(requested),
              abs(initial - requested) <= 24, sizes.allSatisfy({ $0 == first }) else {
            throw ComputerDriverError.font_range
        }
        start = initial
        end = requested
    }

    func matches(_ sizes: [Double], at point: Int) -> Bool {
        !sizes.isEmpty && sizes.allSatisfy { $0 == Double(point) }
    }
}

enum ComputerDriverError: String, LocalizedError {
    case permission, app, window, foreground, background, protected, stale, unsupported, unavailable, unverified, size, font_unverified
    case font_menu, font_range, phrase, match, entire_document, selection
    var errorDescription: String? { Self.words["computer_driver." + rawValue] }
    static let words = MenuStrings(language: "en")
}

/// A read returns nil only for the unchanged, approved state. A different state or a missing target throws
/// immediately. This helper receives no action to retry. The cutoff bounds additional work on a slow app.
enum ComputerReadback {
    static func wait<Result>(isolation: isolated (any Actor)? = #isolation, failure: ComputerDriverError = .unverified,
                             delay: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                             read: () throws -> Result?) async throws -> Result {
        let deadline = ContinuousClock.now + .milliseconds(600)
        for milliseconds in [0, 35, 80, 150, 210] {
            try Task.checkCancellation()
            if milliseconds > 0 {
                let pause = Duration.milliseconds(milliseconds)
                guard ContinuousClock.now + pause <= deadline else { break }
                try await delay(pause)
                try Task.checkCancellation()
                guard ContinuousClock.now <= deadline else { break }
            }
            if let result = try read() {
                try Task.checkCancellation()
                return result
            }
        }
        throw failure
    }
}

/// One bounded control read from the window. Keep the full old value locally for exact approval, comparison
/// and readback. The model only sees the excerpt, and its ID is for this observation alone.
struct ComputerControl: Equatable {
    let role: String
    let label: String
    var frame: CGRect
    var value: String?
    var selection: NSRange?
    var enabled = true
    var focused = false
    var canSet = false
    var canType = false
    var canSelect = false
    var canPress = false
    var canScrollUp = false
    var canScrollDown = false
    var scrollByValue = false
    var scrollBar: ComputerAX?
    var canIncrement = false
    var canDecrement = false
    var isFontSize = false
    var webContent = false
    var isTextEditDocument = false
    // Used for stale-control and sensitive-field checks only. Never sent to the provider.
    var nativeIdentifier = ""

    static let shortcuts = ["command+a", "command+b", "command+i", "command+u", "command+f"]
    static let textRoles = ["AXTextArea", "AXTextField", "AXSearchField"]
    static let valueLimit = 8_192
    private static let navigation = ["show sidebar", "hide sidebar", "expand", "collapse", "zoom in", "zoom out",
                                     "find next", "find previous", "go back", "go forward"]
    private static let formatting = ["bold", "italic", "underline", "strikethrough", "align left", "align center",
                                     "align right", "fully justify", "wrap text"]

    static func protected(role: String, subrole: String?, protectedContent: Bool, label: String, identifier: String = "") -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" || protectedContent { return true }
        guard textRoles.contains(role) || role == "AXComboBox" else { return false }
        // Identifiers often remain stable when the displayed label is localized. Match field identifiers
        // such as "verificationCode" and "new_password" before asking for any value.
        let metadata = label + " " + identifier
        if metadata.contains("パスワード") { return true }
        let name = metadata.folding(options: [.widthInsensitive, .diacriticInsensitive, .caseInsensitive],
                                    locale: Locale(identifier: "en_US_POSIX"))
        if name.split(whereSeparator: { !$0.isLetter }).contains(where: { ["pin", "otp", "cvv", "cvc"].contains($0) }) { return true }
        if ["otpfield", "cvvfield", "cvcfield", "pinfield"].contains(identifier.lowercased().filter(\.isLetter)) { return true }
        let compact = name.filter(\.isLetter)
        return ["password", "passcode", "passphrase", "securitycode", "verificationcode", "onetimecode", "creditcard",
                "cardnumber", "apikey", "secretkey", "privatekey", "recoveryphrase", "seedphrase",
                "passwort", "contrasena", "motdepasse", "sifre", "senha", "密码", "密碼"].contains(where: compact.contains)
    }

    /// The title can be a number even when AXDescription names the control. A stable TextEdit identifier
    /// can also identify the field on a localized system. Never guess from a number or screen position.
    static func sizeLabel(names: [String], identifier: String) -> String? {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":."))
        if let label = names.first(where: {
            ["font size", "text size", "set the font size", "yazı tipi boyutu", "schriftgröße", "taille de la police",
             "tamaño de fuente"].contains($0.trimmingCharacters(in: trim).lowercased())
        }) { return label }
        let key = identifier.lowercased().filter { !" _-".contains($0) }
        guard ["fontsize", "fontsizefield", "fontsizecombobox"].contains(key) else { return nil }
        return names.first(where: { $0.contains(where: \.isLetter) }) ?? "font size"
    }

    /// Some size boxes normalize 18 to "18.0" or "18,0". Accept a whole displayed point size only.
    var displayedPointSize: Int? {
        guard isFontSize, let value else { return nil }
        let parts = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," || $0 == "٫" }
        guard parts.count == 1 || parts.count == 2, (1...3).contains(parts[0].count),
              parts.allSatisfy({ $0.unicodeScalars.allSatisfy { $0.properties.generalCategory == .decimalNumber } }) else { return nil }
        if parts.count == 2 {
            guard (1...2).contains(parts[1].count), parts[1].allSatisfy({ $0.wholeNumberValue == 0 }) else { return nil }
        }
        var size = 0
        for digit in parts[0] {
            guard let number = digit.wholeNumberValue, (0...9).contains(number) else { return nil }
            size = size * 10 + number
        }
        return size
    }

    // AX offsets count UTF-16 units. Foundation can bridge a range that bisects a
    // surrogate or a composed character. An edit must start and end at actual characters.
    private static func characters(_ span: NSRange, in text: String) -> Range<String.Index>? {
        guard span.location >= 0, span.length >= 0, span.location <= text.utf16.count,
              span.length <= text.utf16.count - span.location else { return nil }
        var start: String.Index?
        var offset = 0
        var index = text.startIndex
        while true {
            if offset == span.location { start = index }
            if offset == NSMaxRange(span) { return start.map { $0..<index } }
            guard index < text.endIndex, offset < NSMaxRange(span) else { return nil }
            let next = text.index(after: index)
            offset += text[index..<next].utf16.count
            index = next
        }
    }

    var selectedText: String? {
        guard let value, let selection, let range = Self.characters(selection, in: value) else { return nil }
        return String(value[range])
    }

    /// Swift string equality deliberately accepts canonically equivalent spellings. A card approves the
    /// original bytes and selection, including composition, even if a changed spelling looks the same.
    func matches(_ other: Self) -> Bool {
        guard self == other, label.utf8.elementsEqual(other.label.utf8), nativeIdentifier.utf8.elementsEqual(other.nativeIdentifier.utf8) else { return false }
        if let value, let actual = other.value { return value.utf8.elementsEqual(actual.utf8) }
        return true
    }

    /// Native editable text areas can expose the same exact range operations in any app.
    /// A web view, search field or missing selection never qualifies.
    var supportsRangeEdits: Bool {
        role == "AXTextArea" && enabled && !webContent && canSelect && canType && selectedText != nil
    }

    /// Selecting a phrase or the end of an overflowing TextEdit document may scroll
    /// it into view. Only the vertical offset can change before the exact recheck.
    func matchesAfterSelectionScroll(_ current: Self, in window: CGRect) -> Bool {
        guard isTextEditDocument, role == "AXTextArea", enabled, !webContent, canSelect, canType,
              selectedText != nil, frame.height > window.height,
              frame.intersects(window), current.frame.intersects(window) else { return false }
        var expected = self
        expected.frame.origin.y = current.frame.origin.y
        return expected.matches(current)
    }

    /// TextEdit reports the entire document's height and scroll offset. After a Font
    /// menu step only those two dimensions may change. The window stays fixed.
    func matchesAfterFontStep(_ current: Self, in window: CGRect) -> Bool {
        guard isTextEditDocument, role == "AXTextArea", focused, enabled, !webContent,
              let selection, selection.length > 0, selectedText != nil,
              frame.minX == current.frame.minX, frame.width == current.frame.width,
              frame.intersects(window), current.frame.intersects(window) else { return false }
        var expected = self
        expected.frame = current.frame
        return expected.matches(current)
    }

    /// TextEdit can show a blank size when a selection covers several styles. Only the displayed value may
    /// change on selection. The caller also compares the native AX reference.
    func matchesSizeField(_ current: Self, allowingValueChange: Bool) -> Bool {
        guard isFontSize, enabled, canSet, role == "AXComboBox", !webContent else { return false }
        var expected = self
        if allowingValueChange { expected.value = current.value }
        return expected.matches(current)
    }

    static func sizeFieldIndex(in controls: [Self], complete: Bool) -> Int? {
        let documents = controls.filter(\.isTextEditDocument)
        guard complete, documents.count == 1, let document = documents.first,
              document.enabled, document.focused, !document.webContent, document.role == "AXTextArea" else { return nil }
        let indices = controls.indices.filter { controls[$0].isFontSize }
        guard indices.count == 1, let index = indices.first,
              controls[index].enabled, controls[index].canSet, !controls[index].webContent,
              controls[index].role == "AXComboBox" else { return nil }
        return index
    }

    /// An arbitrary button can submit a form, transfer money or consent to a prompt. Its label alone can't
    /// describe that effect on a card. Only offer these narrow AX roles and literal, ordinary control names.
    private func pressAllowed(background: Bool) -> Bool {
        guard canPress else { return false }
        if role == "AXCheckBox" {
            return (value == "0" || value == "1") && Self.formatting.contains(label.lowercased())
        }
        return !background && (role == "AXButton" || role == "AXDisclosureTriangle") && Self.navigation.contains(label.lowercased())
    }

    var number: Double? {
        guard let value, let number = Double(value), number.isFinite else { return nil }
        return number
    }

    /// AppKit advertises page actions even on a disabled scroller. Only offer a direction we can verify.
    /// A normalized value step is chosen before asking and never used as a retry after a page action.
    mutating func configureScroll(actions: [String], position: Double?, minimum: Double?, maximum: Double?,
                                  barEnabled: Bool, writable: Bool) {
        guard barEnabled, let position, position.isFinite,
              minimum.map({ $0.isFinite && position >= $0 }) ?? true,
              maximum.map({ $0.isFinite && position <= $0 }) ?? true else { return }
        value = String(position)
        let pageUp = actions.contains("AXScrollUpByPage"), pageDown = actions.contains("AXScrollDownByPage")
        // TextEdit advertises page actions that return an AX error. Prefer the exact,
        // previewable scrollbar position whenever that control really is writable.
        if writable && minimum == 0 && maximum == 1 {
            scrollByValue = true
            canScrollUp = scrollPosition("up") != nil
            canScrollDown = scrollPosition("down") != nil
        } else if pageUp || pageDown {
            canScrollUp = pageUp && (minimum.map { position > $0 } ?? true)
            canScrollDown = pageDown && (maximum.map { position < $0 } ?? true)
        }
    }

    func scrollPosition(_ direction: String) -> Double? {
        guard scrollByValue, let number, (0...1).contains(number) else { return nil }
        let next = min(1, max(0, number + (direction == "up" ? -0.15 : 0.15)))
        return next == number ? nil : next
    }

    func actions(background: Bool, hasSizeField: Bool = false) -> [String] {
        var result = background ? [] : ["point"]
        guard enabled else { return result }
        // A website can attach any effect to a friendly label. Never authorize an
        // edit, click or key in a web view by its app-supplied name.
        if webContent {
            if role == "AXScrollArea", canScrollUp || canScrollDown { result.append("scroll") }
            return result
        }
        if pressAllowed(background: background) { result.append("press") }
        if ["AXSlider", "AXIncrementor"].contains(role), number != nil, !label.isEmpty {
            if canIncrement { result.append("increment") }
            if canDecrement { result.append("decrement") }
        }
        if canScrollUp || canScrollDown { result.append("scroll") }
        if isFontSize && !background && canSet && hasSizeField { result.append("set") }
        if Self.textRoles.contains(role), let value {
            // The same keys build or run tests in other editors. A focused text role
            // alone says nothing about which app command will receive a shortcut.
            if !background && isTextEditDocument && role == "AXTextArea" && focused && canType && selectedText != nil {
                result.append("shortcut")
            }
            if canSelect && !value.isEmpty { result.append("select_all") }
            if !background && hasSizeField && isTextEditDocument && role == "AXTextArea" && focused &&
                canSelect && selectedText != nil && !value.isEmpty && value.utf8.count <= Self.valueLimit {
                result.append("format_all")
            }
            if canType, let selectedText {
                if !isTextEditDocument || value.isEmpty || selectedText.utf8.count != value.utf8.count { result.append("type") }
                if supportsRangeEdits {
                    if !value.isEmpty { result += ["select", "replace"] }
                    if value.utf8.count < Self.valueLimit { result.append("append") }
                }
            }
            // Setting AXValue can strip the styling of an entire rich document.
            if canSet && !isTextEditDocument { result.append("set") }
        }
        return result
    }

    /// A phrase edit or document-wide format has an intermediate selection to check before the next step.
    @discardableResult
    func validate(_ action: String, input: String, background: Bool, query: String = "", hasSizeField: Bool = false) throws -> Self? {
        guard actions(background: background, hasSizeField: hasSizeField).contains(action) else { throw ComputerDriverError.unsupported }
        guard action == "replace" || action == "select" || query.isEmpty else { throw ComputerDriverError.unsupported }
        if action == "format_all" || (action == "set" && isFontSize) {
            guard let number = Int(input), String(number) == input, (6...144).contains(number) else { throw ComputerDriverError.size }
            guard action == "format_all", let value else { return nil }
            var selected = self
            selected.selection = NSRange(location: 0, length: value.utf16.count)
            return selected
        }
        switch action {
        case "select":
            guard input.isEmpty else { throw ComputerDriverError.unsupported }
            return try selecting(query: query, replacement: nil)
        case "replace":
            return try selecting(query: query, replacement: input)
        case "append":
            // An append can never replace the current selection, including a whole document
            // selected by an earlier formatting step. Validate the new boundary as a grapheme.
            guard let value, input.utf8.count <= 4096, value.utf8.count + input.utf8.count <= Self.valueLimit,
                  !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !input.unicodeScalars.contains(where: {
                      $0 != "\n" && (CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format)
                  }) else { throw ComputerDriverError.unsupported }
            let end = NSRange(location: value.utf16.count, length: 0)
            guard Self.characters(end, in: value + input) != nil else { throw ComputerDriverError.unsupported }
            var selected = self
            selected.selection = end
            return selected
        case "scroll":
            guard (input == "up" && canScrollUp) || (input == "down" && canScrollDown) else { throw ComputerDriverError.unsupported }
            if scrollByValue && scrollPosition(input) == nil { throw ComputerDriverError.unsupported }
        case "shortcut":
            guard Self.shortcuts.contains(input) else { throw ComputerDriverError.unsupported }
            if !["command+a", "command+f"].contains(input), selectedText?.isEmpty != false {
                throw ComputerDriverError.selection
            }
        case "set", "type":
            guard !input.isEmpty, input.utf8.count <= 4096, !input.utf8.contains(0),
                  let result = editedValue(action, input: input), result.utf8.count <= Self.valueLimit,
                  action != "type" || selection.map({ Self.characters(NSRange(location: $0.location, length: input.utf16.count), in: result) != nil }) == true else {
                throw ComputerDriverError.unsupported
            }
        default:
            guard input.isEmpty else { throw ComputerDriverError.unsupported }
        }
        return nil
    }

    private func selecting(query: String, replacement: String?) throws -> Self {
        func plain(_ phrase: String) -> Bool {
            !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !phrase.unicodeScalars.contains {
                    CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ||
                        $0.properties.generalCategory == .format
                }
        }
        guard let value, query.utf8.count <= 512, plain(query) else { throw ComputerDriverError.phrase }

        // Literal bytes, no case folding or regex. Start the second search one byte after the first start
        // so that "ana" in "banana" is ambiguous too. Never split a visible character at either boundary.
        let bytes = Data(value.utf8), needle = Data(query.utf8)
        guard let match = bytes.range(of: needle),
              bytes.range(of: needle, in: (match.lowerBound + 1)..<bytes.endIndex) == nil,
              let lower = value.utf8.index(value.utf8.startIndex, offsetBy: match.lowerBound).samePosition(in: value),
              let upper = value.utf8.index(value.utf8.startIndex, offsetBy: match.upperBound).samePosition(in: value) else {
            throw ComputerDriverError.match
        }
        let span = NSRange(lower..<upper, in: value)
        var selected = self
        selected.selection = span
        guard selected.selectedText?.utf8.elementsEqual(query.utf8) == true else { throw ComputerDriverError.match }
        guard let replacement else { return selected }
        guard match.count < bytes.count else { throw ComputerDriverError.entire_document }
        guard replacement.utf8.count <= 4096, query != replacement, plain(replacement),
              let edited = selected.editedValue("replace", input: replacement), edited.utf8.count <= Self.valueLimit,
              Self.characters(NSRange(location: span.location, length: replacement.utf16.count), in: edited) != nil else {
            throw ComputerDriverError.phrase
        }
        return selected
    }

    func editedValue(_ action: String, input: String) -> String? {
        if action == "set" { return input }
        guard action == "type" || action == "replace" || action == "append", let value, let selection, let range = Self.characters(selection, in: value) else { return nil }
        return value.replacingCharacters(in: range, with: input)
    }

    /// An AX call returning success only means the message was received. In particular, setting TextEdit's size
    /// box can change its display without formatting the selection. Its document must be checked separately.
    func verified(_ action: String, input: String, after: Self) -> Bool {
        guard role == after.role, webContent == after.webContent, nativeIdentifier.utf8.elementsEqual(after.nativeIdentifier.utf8),
              label.utf8.elementsEqual(after.label.utf8),
              isTextEditDocument == after.isTextEditDocument, !isFontSize else { return false }
        switch action {
        case "type", "set", "replace", "append":
            guard let expected = editedValue(action, input: input), let received = after.value else { return false }
            return expected.utf8.elementsEqual(received.utf8)
        case "select":
            guard let value, let received = after.value else { return false }
            return supportsRangeEdits && after.supportsRangeEdits && selection == after.selection &&
                value.utf8.elementsEqual(received.utf8)
        case "select_all", "shortcut":
            guard action == "select_all" || input == "command+a" else { return false }
            guard let value, after.value?.utf8.elementsEqual(value.utf8) == true else { return false }
            return after.selection == NSRange(location: 0, length: value.utf16.count)
        case "scroll", "increment", "decrement":
            guard let old = number, let new = after.number, scrollBar == after.scrollBar else { return false }
            if let position = scrollPosition(input), abs(new - position) > 0.01 { return false }
            return input == "up" || action == "decrement" ? new < old : new > old
        case "press":
            return role == "AXCheckBox" && ((value == "0" && after.value == "1") || (value == "1" && after.value == "0"))
        default: return false
        }
    }

    func readback(_ action: String, input: String, after: Self) throws -> Bool {
        if verified(action, input: input, after: after) { return true }
        guard matches(after) else { throw ComputerDriverError.unverified }
        return false
    }

    func approval(action: String, input: String, document: Self?) -> String {
        let words = ComputerDriverError.words
        var verb = action
        if action == "set" && isFontSize { verb = "font" }
        if action == "press" && role == "AXCheckBox" { verb = value == "0" ? "on" : "off" }
        if action == "scroll" && scrollByValue { verb = "position" }
        // Escape embedded line breaks and quotes in app-supplied titles. The island reveals hidden characters.
        let name = words["computer_driver.roles." + role] + (label.isEmpty ? "" : " " + label.debugDescription)
        var lines = [words["computer_driver." + verb, values: ["size": input]], "\(name) (\(Int(frame.minX)), \(Int(frame.minY)))"]
        if action == "format_all" {
            if let value, !value.isEmpty { lines.append("\(words["computer_driver.current"]) \(value.debugDescription)") }
        }
        if action == "format_all" || verb == "font" { lines.append(words["computer_driver.font_steps"]) }
        if let target = document ?? (["type", "select", "replace", "append", "shortcut"].contains(action) ? self : nil),
           let value = target.value, let selection = target.selection, let range = Self.characters(selection, in: value) {
            // AX counts UTF-16 code units. Count what the person sees, so an emoji occupies one place.
            let offset = value[..<range.lowerBound].count
            let length = value[range].count
            if range.isEmpty {
                lines.append(offset == 0 ? words["computer_driver.start"]
                             : words["computer_driver.after", values: ["offset": String(offset)]])
            } else {
                let bounds = ["first": String(offset + 1), "last": String(offset + length)]
                lines.append(words[length == 1 ? "computer_driver.character" : "computer_driver.range", values: bounds])
                let key = action == "replace" ? "computer_driver.was" : "computer_driver.selected"
                lines.append("\(words[key]) \(target.selectedText?.debugDescription ?? "")")
            }
        }
        if action == "set", let value { lines.append("\(words["computer_driver.was"]) \(value.debugDescription)") }
        if let value, ["increment", "decrement", "scroll"].contains(action) {
            lines.append("\(words["computer_driver.current"]) \(value)")
            if let position = scrollPosition(input) { lines.append("\(words["computer_driver.to"]) \(position)") }
        }
        if action == "replace" { lines.append("\(words["computer_driver.to"]) \(input.debugDescription)") }
        else if !input.isEmpty && action != "format_all" && verb != "font" { lines.append(input.debugDescription) }
        return lines.joined(separator: "\n")
    }

    static func selectionQuery(_ query: String) -> Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("selection") == .orderedSame
    }

    /// A nil range is unknown. Only a reported zero length is evidence of an empty selection.
    /// In the background, a retained search selection must never win by default when the
    /// app cannot tell us whether its document has a selection.
    static func selectionIndex(in controls: [Self], background: Bool, complete: Bool) -> Int? {
        let fields = controls.indices.filter { textRoles.contains(controls[$0].role) }
        if !background {
            let focused = fields.filter { controls[$0].focused }
            guard focused.count == 1, let index = focused.first, let range = controls[index].selection,
                  range.length > 0 else { return nil }
            return index
        }
        guard complete, fields.allSatisfy({ controls[$0].selection != nil }) else { return nil }
        let selected = fields.filter { (controls[$0].selection?.length ?? 0) > 0 }
        guard selected.count == 1, let index = selected.first,
              !fields.contains(where: { $0 != index && controls[$0].focused }) else { return nil }
        return index
    }

    /// AX ranges count UTF-16 units. Ask only for a bounded prefix of the selection,
    /// then limit UTF-8 at a full grapheme. Never return a field label, edit ID or other text.
    func selectionDescription(read: (NSRange) throws -> String) throws -> String {
        guard Self.textRoles.contains(role), let selection, selection.location >= 0, selection.length > 0,
              selection.length <= Int.max - selection.location else { throw ComputerDriverError.selection }
        let limit = 2_048
        let requested = NSRange(location: selection.location, length: min(selection.length, limit + 1))
        let text = try read(requested)
        guard text.utf16.count == requested.length else { throw ComputerDriverError.selection }
        // A prefix ending in the middle of a character can include an unpaired surrogate
        // or part of a combining sequence. Only the preceding clusters are known complete.
        let partial = requested.length < selection.length
        let safe = partial ? text.dropLast() : text[...]
        var remaining = limit
        let excerpt = safe.prefix { character in
            let length = String(character).utf8.count
            guard length <= remaining else { return false }
            remaining -= length
            return true
        }
        guard !excerpt.isEmpty else { throw ComputerDriverError.selection }
        let suffix = partial || excerpt.endIndex != text.endIndex ? " (truncated)" : ""
        return "\(role) selected=\(String(excerpt).debugDescription)\(suffix) (read only)"
    }

    func description(id: String?, background: Bool, includeText: Bool, hasSizeField: Bool = false) -> String {
        var fields = [role, label.debugDescription]
        if let id { fields.insert(id, at: 0) }
        if isFontSize { fields.append("TextEdit font size (text size in points), select text before setting") }
        if let value, !includeText && (Self.textRoles.contains(role) || role == "AXComboBox" && !isFontSize) {
            fields.append("length=\(value.utf16.count)")
        } else if let value {
            let sample = String(decoding: value.utf8.prefix(220), as: UTF8.self)
            fields.append("value=" + sample.debugDescription + (value.utf8.count > 220 ? "…" : ""))
        }
        if let selection { fields.append("selection=\(selection.location)..<\(NSMaxRange(selection))") }
        if focused { fields.append("focused") }
        if !enabled { fields.append("disabled") }
        if id != nil {
            let offered = actions(background: background, hasSizeField: hasSizeField)
            fields.append("actions=" + offered.joined(separator: ","))
            if offered.contains("scroll") {
                fields.append("directions=" + [canScrollUp ? "up" : nil, canScrollDown ? "down" : nil].compactMap { $0 }.joined(separator: ","))
            }
        }
        return fields.joined(separator: " ")
    }
}
