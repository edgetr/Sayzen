import AppKit

/// Window-local coordinates, measured from the top left.
struct DrawingLayout {
    enum Shape { case circle, box, arrow, text, caption }
    struct Part {
        let shape: Shape
        let rect: CGRect
        var text = ""
        var size: CGFloat = 14
        var end: CGPoint { CGPoint(x: rect.origin.x + rect.size.width, y: rect.origin.y + rect.size.height) }
    }
    var parts = [Part]()
    var closeFrame: CGRect
    fileprivate var fieldLines = false

    // Leave editor coordinates intact. On the desktop, a sketch lives beside
    // the work. A surrounding model-generated page frame adds no information.
    static func overlay(_ drawing: ScreenDrawing, size: CGSize) throws -> Self {
        guard drawing.sketch else { return try Self(drawing, size: size) }
        if drawing.items.count == 1, let answer = drawing.items.first, answer.kind == .text {
            let lines = wrap(answer.label, width: min(360, size.width - 88), font: 17)
            let frame = CGRect(x: size.width - lines.width - 44, y: size.height - lines.height - 36,
                               width: lines.width + 24, height: lines.height + 14)
            var plan = try Self(.init(items: [], sketch: true), size: size)
            plan.parts = [.init(shape: .caption, rect: frame, text: lines.text, size: 17)]
            plan.closeFrame = CGRect(x: frame.minX - 38, y: frame.midY - 15, width: 30, height: 30).integral
            return plan
        }
        let frames = drawing.items.filter { item in
            item.kind == .box && drawing.items.filter { $0.rect != item.rect && item.rect.contains($0.rect) }.count >= 2
        }.map(\.rect)
        var plan = try Self(drawing, size: size)
        plan.parts.removeAll { $0.shape == .box && frames.contains($0.rect) }
        let bounds = plan.parts.reduce(CGRect.null) { $0.union($1.rect.standardized) }
        guard !bounds.isEmpty else { return plan }
        let horizontal = bounds.width > 2 * bounds.height && frames.isEmpty
        plan.fieldLines = !horizontal && !plan.parts.contains { $0.shape == .arrow || $0.shape == .circle }
            && plan.parts.filter { $0.shape == .box }.count >= 2
        let width = horizontal ? min(size.width - 80, max(500, size.width * 0.6)) : min(size.width - 64, max(260, size.width * 0.24))
        let scaleX = min(1, width / bounds.width)
        let scaleY = min(1, (size.height - 100) / bounds.height, max(horizontal ? 0.62 : 0.85, scaleX))
        let origin = CGPoint(x: horizontal ? (size.width - bounds.width * scaleX) / 2 : 20,
                             y: horizontal ? size.height - bounds.height * scaleY - 22 : (size.height - bounds.height * scaleY) / 2)
        let moved = try plan.parts.map { part -> Part in
            let r = part.rect
            var frame = CGRect(x: origin.x + (r.origin.x - bounds.minX) * scaleX,
                               y: origin.y + (r.origin.y - bounds.minY) * scaleY,
                               width: r.size.width * scaleX, height: r.size.height * scaleY)
            guard part.shape == .text else { return Part(shape: part.shape, rect: frame) }
            frame = frame.insetBy(dx: 0, dy: -max(0, r.height - frame.height) / 2)
            let (rect, text, font) = try fit(part.text.replacingOccurrences(of: "\n", with: " "), in: frame, maxSize: Int(part.size))
            return Part(shape: .text, rect: rect, text: text, size: font)
        }
        plan.parts = moved
        if horizontal {
            plan.closeFrame = CGRect(x: origin.x + bounds.width * scaleX + 8,
                                     y: origin.y + bounds.height * scaleY / 2 - 15, width: 30, height: 30).integral
        } else {
            plan.closeFrame = CGRect(x: origin.x + bounds.width * scaleX - 30, y: origin.y - 40, width: 30, height: 30).integral
        }
        return plan
    }

    init(_ drawing: ScreenDrawing, size: CGSize) throws {
        closeFrame = CGRect(x: floor((size.width - 30) / 2), y: size.height - 40, width: 30, height: 30).integral
        if drawing.sketch {
            for item in drawing.items {
                let box = item.rect
                switch item.kind {
                case .circle: parts.append(.init(shape: .circle, rect: box))
                case .box: parts.append(.init(shape: .box, rect: box))
                case .arrow: parts.append(.init(shape: .arrow, rect: box))
                case .text: break
                }
                if !item.label.isEmpty {
                    var frame = box
                    if item.kind == .arrow {
                        let x = min(max(24, box.midX - 80), size.width - 184)
                        let y = box.midY > 80 ? box.midY - 46 : box.midY + 6
                        frame = CGRect(x: x, y: y, width: 160, height: 40)
                    }
                    let inset = item.kind == .text ? 0.0 : 6.0
                    let available = frame.insetBy(dx: inset, dy: inset)
                    let (rect, text, font) = try Self.fit(item.label, in: available, maxSize: item.kind == .text ? 21 : 16)
                    var label = rect
                    if item.kind == .box {
                        // A model may label the entire form as well as the fields inside it.
                        // Give the title a free row instead of writing over the middle field.
                        let children = drawing.items.map(\.rect).filter { $0 != box && box.contains($0) }
                        if !children.isEmpty {
                            let rows = [available.minY] + children.map { $0.maxY + 6 }.sorted()
                            guard let row = rows.first(where: { y in
                                let candidate = CGRect(x: rect.minX, y: y, width: rect.width, height: rect.height)
                                return available.contains(candidate) && !children.contains { $0.insetBy(dx: 0, dy: -4).intersects(candidate) }
                            }) else { throw ComputerError.drawing }
                            label.origin.y = row
                        }
                    }
                    parts.append(.init(shape: .text, rect: label, text: text, size: font))
                }
            }
            return
        }

        // Prefer the closest free side. Penalize covering a different target, and never
        // stack two labels on top of one another, even when controls are adjacent.
        let safe = CGRect(x: 10, y: 10, width: size.width - 20, height: size.height - 70)
        let targets = drawing.items.map { $0.rect.insetBy(dx: -5, dy: -5) }
        var occupied = [CGRect]()
        for (i, item) in drawing.items.enumerated() {
            let target = targets[i]
            let number = item.number ?? i + 1
            let caption = item.label.isEmpty ? String(number) : "\(number). \(item.label)"
            let lines = Self.wrap(caption, width: min(278, safe.width - 24), font: 15)
            let w = max(32, lines.width + 24)
            let h = lines.height + 14
            let center = CGPoint(x: target.midX, y: target.midY)
            let x = center.x - w / 2, y = center.y - h / 2
            var choices = [CGPoint(x: target.maxX + 34, y: y), CGPoint(x: target.minX - w - 34, y: y),
                           CGPoint(x: x, y: target.maxY + 34), CGPoint(x: x, y: target.minY - h - 34)]
            for edge in [safe.minX, safe.maxX - w] {
                for row in stride(from: safe.minY, through: safe.maxY - h, by: 12) {
                    choices.append(CGPoint(x: edge, y: row))
                }
            }
            if drawing.detail != nil {
                // Also try the quiet space above or below adjacent controls.
                for edge in [safe.minY, safe.maxY - h] {
                    for col in stride(from: safe.minX, through: safe.maxX - w, by: 24) {
                        choices.append(CGPoint(x: col, y: edge))
                    }
                }
            }
            let candidates = choices.compactMap { origin -> CGRect? in
                let box = CGRect(x: min(max(origin.x, safe.minX), safe.maxX - w),
                                 y: min(max(origin.y, safe.minY), safe.maxY - h), width: w, height: h).integral
                guard safe.contains(box), !occupied.contains(where: { $0.intersects(box) }) else { return nil }
                return box
            }
            func cost(_ box: CGRect) -> CGFloat {
                let overlaps = targets.filter { $0.intersects(box) }.count
                let tooClose = target.insetBy(dx: -22, dy: -22).intersects(box)
                let detail = drawing.detail?.edges(in: box.insetBy(dx: -4, dy: -4), size: size) ?? 0
                let distance = hypot(center.x - box.midX, center.y - box.midY)
                return CGFloat(overlaps) * 100_000 + (tooClose ? 2_000 : 0) + distance + min(10_000, CGFloat(detail) * 18)
            }
            guard let box = candidates.map({ ($0, cost($0)) }).min(by: { $0.1 < $1.1 })?.0 else { throw ComputerError.drawing }
            occupied.append(box.insetBy(dx: -6, dy: -6))
            if item.kind != .arrow {
                parts.append(.init(shape: item.kind == .circle ? .circle : .box, rect: target))
            }
            let a = Self.edge(of: box, toward: center)
            let b = Self.edge(of: target, toward: CGPoint(x: box.midX, y: box.midY))
            if item.kind == .arrow, target.intersects(box) || hypot(b.x-a.x, b.y-a.y) <= 8 {
                parts.append(.init(shape: .box, rect: target))
            } else if hypot(b.x-a.x, b.y-a.y) > 8,
                      item.kind == .arrow || drawing.detail == nil || hypot(b.x-a.x, b.y-a.y) > 48 {
                parts.append(.init(shape: .arrow, rect: CGRect(origin: a, size: CGSize(width: b.x-a.x, height: b.y-a.y))))
            }
            parts.append(.init(shape: .caption, rect: box, text: lines.text, size: 15))
        }
    }

    private static func edge(of box: CGRect, toward p: CGPoint) -> CGPoint {
        let dx = p.x - box.midX, dy = p.y - box.midY
        let scale = max(0.001, max(abs(dx) / box.width, abs(dy) / box.height) * 2)
        return CGPoint(x: box.midX + dx / scale, y: box.midY + dy / scale)
    }

    static func font(_ size: CGFloat) -> NSFont { .systemFont(ofSize: size, weight: .regular) }

    private static func wrap(_ text: String, width: CGFloat, font size: CGFloat) -> (text: String, width: CGFloat, height: CGFloat) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font(size)]
        func measure(_ string: String) -> CGFloat { ceil((string as NSString).size(withAttributes: attributes).width) }
        var lines = [String](), line = ""
        for word in text.split(separator: " ") {
            let joined = line.isEmpty ? String(word) : line + " " + word
            if measure(joined) <= width { line = joined; continue }
            if !line.isEmpty { lines.append(line); line = "" }
            for letter in word {
                if !line.isEmpty, measure(line + String(letter)) > width { lines.append(line); line = "" }
                line.append(letter)
            }
        }
        if !line.isEmpty { lines.append(line) }
        return (lines.joined(separator: "\n"), lines.map(measure).max() ?? 0, CGFloat(lines.count) * ceil(size * 1.32))
    }

    private static func fit(_ text: String, in box: CGRect, maxSize: Int) throws -> (CGRect, String, CGFloat) {
        for size in stride(from: maxSize, through: 11, by: -1) {
            let result = wrap(text, width: box.width, font: CGFloat(size))
            if result.height <= box.height, result.width <= box.width {
                return (CGRect(x: box.minX, y: box.midY - result.height / 2, width: box.width, height: result.height), result.text, CGFloat(size))
            }
        }
        throw ComputerError.drawing
    }
}

@MainActor final class DrawingView: NSView {
    override var isFlipped: Bool { true }
    // Only the close button accepts clicks. Reveal content underneath a
    // label as the pointer approaches, without moving the target or connector.
    private var hiddenParts = Set<Int>()
    func reveal(at point: CGPoint) {
        let hidden = Set(layoutPlan.parts.indices.filter { index in
            let part = layoutPlan.parts[index]
            return (part.shape == .text || part.shape == .caption) && part.rect.insetBy(dx: -12, dy: -10).contains(point)
        })
        guard hiddenParts != hidden else { return }
        hiddenParts = hidden
        needsDisplay = true
    }
    let layoutPlan: DrawingLayout
    init(plan: DrawingLayout, frame: CGRect) {
        layoutPlan = plan
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        render(editor: false)
    }

    func render(editor: Bool) {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.2)
        shadow.shadowBlurRadius = 5
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        for (index, part) in layoutPlan.parts.enumerated() {
            if !editor && hiddenParts.contains(index) { continue }
            let r = part.rect
            let path: NSBezierPath
            switch part.shape {
            case .circle: path = NSBezierPath(ovalIn: r)
            case .box:
                if layoutPlan.fieldLines && !editor {
                    path = NSBezierPath()
                    path.move(to: CGPoint(x: r.minX, y: r.maxY))
                    path.line(to: CGPoint(x: r.maxX, y: r.maxY))
                } else {
                    path = NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8)
                }
            case .arrow:
                path = NSBezierPath()
                path.move(to: r.origin)
                path.line(to: part.end)
                let angle = atan2(r.size.height, r.size.width)
                for offset in [-0.52, 0.52] {
                    path.move(to: part.end)
                    path.relativeLine(to: CGPoint(x: -9 * cos(angle + offset), y: -9 * sin(angle + offset)))
                }
            case .caption, .text:
                let style = NSMutableParagraphStyle()
                style.alignment = part.shape == .caption ? .left : .center
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: DrawingLayout.font(part.size), .foregroundColor: NSColor.black, .paragraphStyle: style
                ]
                let text = part.text as NSString
                let label: CGRect
                if part.shape == .caption {
                    label = r
                } else {
                    // Only back the words, even when the model gives text a window-wide frame.
                    let width = min(r.width, ceil(text.size(withAttributes: attributes).width) + 2)
                    label = CGRect(x: r.midX - width / 2, y: r.minY, width: width, height: r.height)
                        .insetBy(dx: -7, dy: -3)
                }
                if editor {
                    text.draw(in: r, withAttributes: attributes)
                    continue
                }
                NSGraphicsContext.saveGraphicsState()
                shadow.set()
                NSColor.white.withAlphaComponent(0.96).setFill()
                NSBezierPath(roundedRect: label, xRadius: 10, yRadius: 10).fill()
                NSGraphicsContext.restoreGraphicsState()
                text.draw(in: part.shape == .caption ? r.insetBy(dx: 12, dy: 7) : r, withAttributes: attributes)
                continue
            }
            NSGraphicsContext.saveGraphicsState()
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.lineWidth = editor ? 2 : 1.8
            (editor ? NSColor(srgbRed: 8/255, green: 127/255, blue: 91/255, alpha: 1) : NSColor(srgbRed: 0.93, green: 0.30, blue: 0.51, alpha: 1)).setStroke()
            path.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}

@MainActor final class DrawingCloseButton: NSButton {
    var dismiss: () -> Void = {}

    init(size: CGSize) {
        super.init(frame: CGRect(origin: .zero, size: size))
        let title = MenuStrings(language: "en")["drawing.close"]
        image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: title)
        imageScaling = .scaleProportionallyUpOrDown
        imagePosition = .imageOnly
        isBordered = false
        contentTintColor = .darkGray
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.cornerRadius = size.width / 2
        toolTip = title
        target = self
        action = #selector(clearDrawing)
    }

    required init?(coder: NSCoder) { nil }
    @objc private func clearDrawing() { dismiss() }
}
