import AppKit

extension DrawingLayout {
    /// Render only the outgoing shapes onto a blank canvas for the approval island.
    @MainActor func editorPreview(size: CGSize) async throws -> CommandImageContext {
        let bounds = CGRect(origin: .zero, size: size)
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor.white.setFill()
            bounds.fill()
            DrawingView(plan: self, frame: bounds).render(editor: true)
            return true
        }
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw ComputerError.drawing }
        return try await Self.encodePreview(pixels)
    }

    @concurrent private static func encodePreview(_ pixels: CGImage) async throws -> CommandImageContext {
        try Task.checkCancellation()
        guard let preview = CommandImageContext.screen(pixels) else { throw ComputerError.drawing }
        return preview
    }

    /// Only validated sketch primitives. Never pass a model dictionary or a window reference to the editor.
    func editorElements() throws -> [[String: Any]] {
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
            case .caption: throw ComputerError.drawing
            case .arrow:
                element["type"] = "arrow"
                element["points"] = [[0, 0], [rect.size.width, rect.size.height]]
                element["endArrowhead"] = "arrow"
            case .text:
                element["type"] = "text"
                element["strokeColor"] = "#212529"
                element["text"] = part.text
                element["originalText"] = part.text
                element["fontSize"] = part.size
                element["fontFamily"] = 2
                element["lineHeight"] = 1.32
                element["textAlign"] = "center"
                element["verticalAlign"] = "top"
            }
            elements.append(element)
        }
        return elements
    }
}
