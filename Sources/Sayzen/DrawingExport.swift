import AppKit

extension DrawingLayout {
    /// Only the visible drawing primitives go to the clipboard. Never embed the underlying
    /// window, control references, links, assets or model-supplied element metadata.
    func excalidraw() throws -> String {
        var elements = [[String: Any]]()
        for part in parts {
            let rect = part.rect
            var element: [String: Any] = [
                "id": UUID().uuidString, "x": rect.origin.x, "y": rect.origin.y,
                "width": rect.width, "height": rect.height, "angle": 0,
                "strokeColor": "#087f5b", "backgroundColor": "transparent", "fillStyle": "solid",
                "strokeWidth": 2, "strokeStyle": "solid", "roughness": 0, "opacity": 100,
                "groupIds": [String](), "seed": Int.random(in: 1...Int(Int32.max)), "version": 1,
                "versionNonce": Int.random(in: 1...Int(Int32.max)), "isDeleted": false, "locked": false,
                "updated": Int(Date().timeIntervalSince1970 * 1000)
            ]
            switch part.shape {
            case .circle: element["type"] = "ellipse"
            case .box: element["type"] = "rectangle"
            case .caption:
                element["type"] = "rectangle"
                element["backgroundColor"] = "#ffffff"
                element["strokeColor"] = "#adb5bd"
            case .arrow:
                element["type"] = "arrow"
                element["points"] = [[0, 0], [rect.size.width, rect.size.height]]
                element["endArrowhead"] = "arrow"
            case .text, .badge:
                element["type"] = "text"
                element["strokeColor"] = part.shape == .badge ? "#087f5b" : "#212529"
                element["text"] = part.text
                element["originalText"] = part.text
                element["fontSize"] = part.size
                element["fontFamily"] = 2
                element["lineHeight"] = 1.32
                element["textAlign"] = part.shape == .badge || part.index == 0 ? "center" : "left"
                element["verticalAlign"] = "top"
            }
            elements.append(element)
        }
        let payload: [String: Any] = ["type": "excalidraw/clipboard", "elements": elements, "files": [String: Any]()]
        return String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
    }
}

/// Separate from the click-through drawing. A model has no way to invoke either button.
@MainActor final class DrawingControls: NSView {
    private let plan: DrawingLayout
    private let words = MenuStrings(language: "en")
    var dismiss: () -> Void = {}
    var canCopy: () -> Bool = { false }

    init(plan: DrawingLayout) {
        self.plan = plan
        super.init(frame: CGRect(origin: .zero, size: plan.toolbar.size))
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.98).cgColor
        layer?.cornerRadius = 14
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.3).cgColor
        appearance = NSAppearance(named: .darkAqua)
        let title = NSTextField(labelWithString: words["drawing.title"])
        title.textColor = .white
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.frame = CGRect(x: 14, y: 11, width: 110, height: 18)
        let copy = NSButton(title: words["drawing.copy"], target: self, action: #selector(copyShapes))
        copy.bezelStyle = .rounded
        copy.frame = CGRect(x: 125, y: 4, width: 178, height: 32)
        copy.toolTip = words["drawing.paste"]
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: words["drawing.close"])!,
                             target: self, action: #selector(closeDrawing))
        close.isBordered = false
        close.frame = CGRect(x: 306, y: 6, width: 28, height: 28)
        close.toolTip = words["drawing.close"]
        addSubview(title)
        addSubview(copy)
        addSubview(close)
    }
    required init?(coder: NSCoder) { nil }

    @objc private func closeDrawing() { dismiss() }

    @objc private func copyShapes(_ button: NSButton) {
        guard canCopy(), let data = try? plan.excalidraw() else { dismiss(); return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        button.title = words[pasteboard.setString(data, forType: .string) ? "drawing.copied" : "drawing.failed"]
    }
}
