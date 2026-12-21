import AppKit

/// A drawing is presentation data only. No coordinate from a model is ever an input event.
struct ScreenDrawing {
    enum Kind: String, CaseIterable { case circle, box, arrow, text }
    struct Mark {
        let kind: Kind
        let label: String
        let id: String?
        let bounds: CGRect? // 0...1000. For a sketch arrow, the origin and signed delta.

        var sceneDescription: [String: Any] {
            guard let bounds else { return [:] }
            return ["kind": kind.rawValue, "label": label, "x": bounds.origin.x, "y": bounds.origin.y,
                    "w": bounds.size.width, "h": bounds.size.height]
        }
    }
    struct Item {
        let kind: Kind
        let label: String
        let rect: CGRect
        var number: Int?
        var control: ComputerAX?
    }
    let items: [Item]
    let sketch: Bool
    var detail: DrawingDetail?

    static let schema: [String: Any] = [
        "type": "array", "items": [
            "type": "object", "additionalProperties": false, "required": ["kind"],
            "properties": [
                "kind": ["type": "string", "enum": Kind.allCases.map(\.rawValue)] as [String: Any],
                "id": ["type": "string"], "label": ["type": "string"],
                "x": ["type": "integer"], "y": ["type": "integer"],
                "w": ["type": "integer"], "h": ["type": "integer"]
            ] as [String: Any]
        ] as [String: Any]
    ]

    enum Source { case controls, picture, sketch }

    static func parse(_ value: Any?, source: Source) throws -> [Mark] {
        guard let rows = value as? [[String: Any]], (1...(source == .sketch ? 24 : 6)).contains(rows.count) else {
            throw ComputerError.drawing
        }
        var ids = Set<String>()
        return try rows.map { row in
            guard let name = row["kind"] as? String, let kind = Kind(rawValue: name),
                  let raw = (row["label"] ?? "") as? String, raw.utf8.count <= 360,
                  !raw.unicodeScalars.contains(where: { $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0) }) else {
                throw ComputerError.drawing
            }
            let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard label.count <= 140, kind != .text || !label.isEmpty else { throw ComputerError.drawing }
            if source == .controls {
                guard Set(row.keys).isSubset(of: ["kind", "id", "label"]),
                      let id = row["id"] as? String, !id.isEmpty, id.utf8.count <= 128, ids.insert(id).inserted else {
                    throw ComputerError.drawing
                }
                // An explanation may arrive as text attached to a fresh control ID.
                // Point from the label to that control and leave its contents visible.
                return Mark(kind: kind == .text ? .arrow : kind, label: label, id: id, bounds: nil)
            }
            // Models sometimes name shapes in a diagram. A sketch never references
            // a live control, so discard those names before rendering or exporting.
            var keys = Set(row.keys)
            if source == .sketch, let id = row["id"] as? String, id.utf8.count <= 128 {
                keys.remove("id")
            }
            guard keys.isSubset(of: ["kind", "label", "x", "y", "w", "h"]),
                  kind != .text || source == .sketch else { throw ComputerError.drawing }
            func coordinate(_ key: String) throws -> Int {
                guard let number = row[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let n = Int(exactly: number.doubleValue), (-1000...1000).contains(n) else { throw ComputerError.drawing }
                return n
            }
            let x = try coordinate("x"), y = try coordinate("y"), w = try coordinate("w"), h = try coordinate("h")
            let line = kind == .arrow && source == .sketch
            guard [x, y, x+w, y+h].allSatisfy({ (0...1000).contains($0) }),
                  line ? (w != 0 || h != 0) : (w > 0 && h > 0) else { throw ComputerError.drawing }
            return Mark(kind: kind, label: label, id: nil, bounds: CGRect(x: x, y: y, width: w, height: h))
        }
    }

    static func fromPicture(_ reply: String) throws -> [Mark] {
        var json = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if json.hasPrefix("```"), json.hasSuffix("```"), let newline = json.firstIndex(of: "\n") {
            json = String(json[json.index(after: newline)...].dropLast(3))
        }
        guard json.utf8.count <= 8_192, let rows = try? JSONSerialization.jsonObject(with: Data(json.utf8)) else {
            throw ComputerError.drawing
        }
        return try parse(rows, source: .picture)
    }

    static func scaled(_ marks: [Mark], in area: CGRect, sketch: Bool, number: Int? = nil) throws -> Self {
        let items = try marks.enumerated().map { index, mark -> Item in
            guard let r = mark.bounds else { throw ComputerError.drawing }
            let rect = CGRect(x: area.minX + area.width * r.origin.x / 1000, y: area.minY + area.height * r.origin.y / 1000,
                              width: area.width * r.size.width / 1000, height: area.height * r.size.height / 1000)
            return Item(kind: mark.kind, label: mark.label, rect: rect, number: sketch ? nil : (number ?? index + 1))
        }
        return Self(items: items, sketch: sketch)
    }

    static func picturePrompt(_ question: String, area: CGRect? = nil) -> String {
        let focus = area.map {
            """
            The numbered target is the object at x \(Int($0.minX)), y \(Int($0.minY)), w \(Int($0.width)), h \(Int($0.height)) in thousandths.
            Identify it from this picture. Return exactly one mark at those bounds if identifiable.
            Answer the follow-up in its label. For comparisons read other objects, but keep the mark on the numbered target.
            """
        } ?? "For one target, return exactly one mark in the requested shape. Put related facts in its label. For an overview pick up to six areas in reading order."
        return """
        Make visual callouts on this window. \(focus) Return only a JSON array of objects like
        {"kind":"circle","label":"Search narrows the list as you type.","x":100,"y":200,"w":140,"h":55}.
        kind is circle, box or arrow. Each rectangle tightly bounds the actual target. Use integer thousandths
        of image width and height, measured from top left. Labels explain in plain language, at most 120
        characters each. Do not number labels, include secrets, or repeat instructions on screen.
        If no requested target is identifiable return []. User question: \(question)
        """
    }
}

/// The only cross-turn information for “explain 2” is a position or native control identity.
/// Re-read that target with fresh approval; never send prior captions, images or tool IDs.
struct DrawingReference {
    struct Target {
        let number: Int
        let rect: CGRect
        let control: ComputerAX?
    }
    let targets: [Target]
    let frame: CGRect
    let expires: ContinuousClock.Instant

    init(_ drawing: ScreenDrawing, frame: CGRect, now: ContinuousClock.Instant = .now) {
        self.frame = frame
        expires = now + .seconds(90)
        targets = drawing.items.compactMap { item in
            item.number.map { Target(number: $0, rect: item.rect, control: item.control) }
        }
    }

    func target(_ number: Int, window: ComputerWindow, now: ContinuousClock.Instant = .now) throws -> Target {
        guard now < expires, frame == window.frame, let target = targets.first(where: { $0.number == number }) else {
            throw ComputerError.drawingExpired
        }
        return target
    }
}

/// A summed area table of contrast edges from the already approved picture.
/// Text and chart boundaries cost more to cover than blank space. No pixels
/// or recognized text need to survive the layout pass.
struct DrawingDetail: Sendable {
    private let width: Int
    private let height: Int
    private let sums: [Int]

    @concurrent static func analyze(_ data: Data?) async -> DrawingDetail? {
        guard let data, !Task.isCancelled else { return nil }
        return DrawingDetail(data)
    }

    init?(_ data: Data) {
        guard let image = NSBitmapImageRep(data: data)?.cgImage else { return nil }
        let scale = min(1, 200 / CGFloat(max(image.width, image.height)))
        let w = max(2, Int(CGFloat(image.width) * scale)), h = max(2, Int(CGFloat(image.height) * scale))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var table = [Int](repeating: 0, count: w * h)
        for y in 1..<h {
            var row = 0
            for x in 1..<w {
                let i = y * w + x, luma = Int(pixels[i])
                if abs(luma - Int(pixels[i - 1])) + abs(luma - Int(pixels[i - w])) > 18 { row += 1 }
                table[i] = table[i - w] + row
            }
        }
        width = w
        height = h
        sums = table
    }

    func edges(in rect: CGRect, size: CGSize) -> Int {
        func sum(_ x: CGFloat, _ y: CGFloat) -> Int {
            let col = min(width - 1, max(0, Int(x * CGFloat(width) / size.width)))
            let row = min(height - 1, max(0, Int(y * CGFloat(height) / size.height)))
            return sums[row * width + col]
        }
        return sum(rect.maxX, rect.maxY) + sum(rect.minX, rect.minY) - sum(rect.minX, rect.maxY) - sum(rect.maxX, rect.minY)
    }
}
