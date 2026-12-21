import AppKit

/// Window-local coordinates throughout, measured from the top left. The board and callouts
/// share the same shapes so a copy remains editable rather than becoming a screenshot.
struct DrawingLayout {
    enum Shape { case circle, box, arrow, text, caption, badge }
    struct Part {
        let shape: Shape
        let rect: CGRect
        var text = ""
        var size: CGFloat = 14
        var index = 0
        var end: CGPoint { CGPoint(x: rect.origin.x + rect.size.width, y: rect.origin.y + rect.size.height) }
    }
    var parts = [Part]()
    let board: CGRect?
    let toolbar: CGRect

    init(_ drawing: ScreenDrawing, size: CGSize) throws {
        let bounds = CGRect(origin: .zero, size: size)
        toolbar = CGRect(x: (size.width - 342) / 2, y: size.height - 48, width: 342, height: 40).integral
        board = drawing.sketch ? bounds.insetBy(dx: 12, dy: 12) : nil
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
            let width = min(222, safe.width - 50)
            let lines = Self.wrap(item.label, width: width, font: 14)
            let w = item.label.isEmpty ? 34 : min(width + 50, lines.width + 50)
            let h = max(34, lines.height + 18)
            let center = CGPoint(x: target.midX, y: target.midY)
            let x = center.x - w / 2, y = center.y - h / 2
            var choices = [CGPoint(x: target.maxX + 34, y: y), CGPoint(x: target.minX - w - 34, y: y),
                           CGPoint(x: x, y: target.maxY + 34), CGPoint(x: x, y: target.minY - h - 34)]
            for edge in [safe.minX, safe.maxX - w] {
                for row in stride(from: safe.minY, through: safe.maxY - h, by: 12) {
                    choices.append(CGPoint(x: edge, y: row))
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
                return CGFloat(overlaps) * 10_000 + (tooClose ? 2_000 : 0) + hypot(center.x - box.midX, center.y - box.midY)
            }
            guard let box = candidates.min(by: { cost($0) < cost($1) }) else { throw ComputerError.drawing }
            occupied.append(box.insetBy(dx: -6, dy: -6))
            if item.kind != .arrow {
                parts.append(.init(shape: item.kind == .circle ? .circle : .box, rect: target, index: number))
            }
            let a = Self.edge(of: box, toward: center)
            let b = Self.edge(of: target, toward: CGPoint(x: box.midX, y: box.midY))
            if item.kind == .arrow, target.intersects(box) || hypot(b.x-a.x, b.y-a.y) <= 8 {
                parts.append(.init(shape: .box, rect: target, index: number))
            } else if hypot(b.x-a.x, b.y-a.y) > 8 {
                parts.append(.init(shape: .arrow, rect: CGRect(origin: a, size: CGSize(width: b.x-a.x, height: b.y-a.y)), index: number))
            }
            parts.append(.init(shape: .caption, rect: box, index: number))
            parts.append(.init(shape: .badge, rect: CGRect(x: box.minX + 6, y: box.midY - 11, width: 22, height: 22),
                               text: String(number), index: number))
            if !item.label.isEmpty {
                parts.append(.init(shape: .text, rect: CGRect(x: box.minX + 36, y: box.midY - lines.height / 2,
                                                             width: box.width - 45, height: lines.height),
                                   text: lines.text, index: number))
            }
        }
    }

    private static func edge(of box: CGRect, toward p: CGPoint) -> CGPoint {
        let dx = p.x - box.midX, dy = p.y - box.midY
        let scale = max(0.001, max(abs(dx) / box.width, abs(dy) / box.height) * 2)
        return CGPoint(x: box.midX + dx / scale, y: box.midY + dy / scale)
    }

    static func font(_ size: CGFloat) -> NSFont { .systemFont(ofSize: size, weight: .medium) }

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
    // A click on the opaque sketch must never hit a control that it hides.
    var dismissSketch: () -> Void = {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { dismissSketch() }
    override func rightMouseDown(with event: NSEvent) { dismissSketch() }
    override func otherMouseDown(with event: NSEvent) { dismissSketch() }
    override func scrollWheel(with event: NSEvent) { dismissSketch() }
    let layoutPlan: DrawingLayout
    init(plan: DrawingLayout, frame: CGRect) {
        layoutPlan = plan
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let dark = NSColor(srgbRed: 0.085, green: 0.091, blue: 0.11, alpha: 1)
        let colors = [NSColor.systemYellow, .systemMint, .systemOrange, .systemPink, .systemCyan, .systemGreen]
        if let board = layoutPlan.board {
            dark.withAlphaComponent(0.97).setFill()
            NSBezierPath(roundedRect: board, xRadius: 18, yRadius: 18).fill()
            NSColor.white.withAlphaComponent(0.1).setFill()
            for x in stride(from: 32, to: board.maxX - 12, by: 22) {
                for y in stride(from: 32, to: board.maxY - 12, by: 22) {
                    NSBezierPath(ovalIn: CGRect(x: x, y: y, width: 1.5, height: 1.5)).fill()
                }
            }
        }
        for part in layoutPlan.parts {
            let r = part.rect
            let color = part.index == 0 ? NSColor.systemMint : colors[(part.index - 1) % colors.count]
            let path: NSBezierPath
            switch part.shape {
            case .circle: path = NSBezierPath(ovalIn: r)
            case .box: path = NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10)
            case .caption:
                dark.setFill()
                let card = NSBezierPath(roundedRect: r, xRadius: 12, yRadius: 12)
                card.fill()
                NSColor.white.withAlphaComponent(0.32).setStroke()
                card.stroke()
                continue
            case .arrow:
                path = NSBezierPath()
                path.move(to: r.origin)
                path.line(to: part.end)
                let angle = atan2(r.size.height, r.size.width)
                for offset in [-0.52, 0.52] {
                    path.move(to: part.end)
                    path.relativeLine(to: CGPoint(x: -9 * cos(angle + offset), y: -9 * sin(angle + offset)))
                }
            case .badge, .text:
                let badge = part.shape == .badge
                if badge { color.setFill(); NSBezierPath(ovalIn: r).fill() }
                let style = NSMutableParagraphStyle()
                style.alignment = badge || part.index == 0 ? .center : .left
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: badge ? NSFont.boldSystemFont(ofSize: 13) : DrawingLayout.font(part.size),
                    .foregroundColor: badge ? dark : NSColor.white, .paragraphStyle: style
                ]
                (part.text as NSString).draw(in: badge ? r.insetBy(dx: 0, dy: 3) : r, withAttributes: attributes)
                continue
            }
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            dark.withAlphaComponent(0.82).setStroke()
            path.lineWidth = 5
            path.stroke()
            color.setStroke()
            path.lineWidth = 2.6
            path.stroke()
        }
    }
}
