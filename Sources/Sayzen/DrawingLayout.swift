import AppKit

/// Window-local coordinates, measured from the top left.
struct DrawingLayout {
    enum Shape { case circle, box, arrow, text, caption }
    struct Part {
        let shape: Shape
        let rect: CGRect
        var text = ""
        var size: CGFloat = 14
        var underline = false
        var showsOnHoverOf: Int?

        // Keep the hover target and backing tight even if the model supplied
        // an entire row for a single word.
        var labelBounds: CGRect {
            guard shape == .text else { return rect }
            let measured = (text as NSString).size(withAttributes: [.font: DrawingLayout.font(size)])
            let width = min(rect.width, ceil(measured.width) + 2)
            // The text frame inside a shape is only six points from its stroke.
            let padding = min(8, (rect.width - width) / 2 + 4)
            return CGRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: rect.height)
                .insetBy(dx: -padding, dy: -4)
        }

        var end: CGPoint { CGPoint(x: rect.origin.x + rect.size.width, y: rect.origin.y + rect.size.height) }
    }
    var parts = [Part]()
    var closeFrame: CGRect

    // Leave editor coordinates intact. On the desktop, a sketch lives beside
    // the work. A surrounding model-generated page frame adds no information.
    static func overlay(_ drawing: ScreenDrawing, size: CGSize) throws -> Self {
        if !drawing.sketch {
            do { return try Self(drawing, size: size) }
            catch ComputerError.drawing where drawing.items.count > 1 {
                return try numberedOverlay(drawing, size: size)
            }
        }
        if drawing.items.count == 1, let answer = drawing.items.first, answer.kind == .text {
            let lines = wrap(answer.label, width: min(360, size.width - 88), font: 17)
            guard lines.height + 44 <= size.height else { throw ComputerError.drawing }
            let frame = CGRect(x: size.width - lines.width - 44, y: size.height - lines.height - 36,
                               width: lines.width + 24, height: lines.height + 14)
            var plan = try Self(.init(items: [], sketch: true), size: size)
            plan.parts = [.init(shape: .caption, rect: frame, text: lines.text, size: 17)]
            plan.closeFrame = CGRect(x: frame.minX - 38, y: frame.midY - 15, width: 30, height: 30).integral
            return plan
        }
        // Only the whole page is decorative. Keep containers that group
        // individual parts of a diagram and keep a page title if present.
        let page = drawing.items.first { item in
            item.kind == .box && drawing.items.count >= 3 &&
                drawing.items.allSatisfy { item.rect.contains($0.rect.standardized) }
        }
        let items = drawing.items.filter { $0.rect != page?.rect || !$0.label.isEmpty }
        let bounds = items.reduce(CGRect.null) { $0.union($1.rect.standardized) }
        guard !bounds.isNull else { throw ComputerError.drawing }
        let horizontal = bounds.width > 2 * bounds.height && page == nil
        let width = horizontal ? min(size.width - 80, max(500, size.width * 0.6)) : min(size.width - 64, max(260, size.width * 0.24))
        let limit = min(1, (size.width - 80) / max(1, bounds.width), (size.height - 100) / max(1, bounds.height))
        var scale = min(limit, width / max(1, bounds.width))
        guard scale > 0 else { throw ComputerError.drawing }
        // Stay at the edge and use only as much room as the labels need.
        while true {
            do {
                return try placedSketch(items, page: page, bounds: bounds, size: size, horizontal: horizontal, scale: scale)
            } catch ComputerError.drawing where scale < limit {
                scale = min(limit, scale * 1.5)
            }
        }
    }

    private static func placedSketch(_ items: [ScreenDrawing.Item], page: ScreenDrawing.Item?, bounds: CGRect,
                                     size: CGSize, horizontal: Bool, scale: CGFloat) throws -> Self {
        // Give stacked form rows enough height to stay legible. Keep diagrams
        // proportional so circles and arrow endpoints retain their geometry.
        let form = !horizontal && !items.contains { $0.kind == .arrow || $0.kind == .circle }
        let scaleY = form ? min((size.height - 100) / max(1, bounds.height), max(0.85, scale)) : scale
        let origin = CGPoint(x: horizontal ? (size.width - bounds.width * scale) / 2 : 20,
                             y: horizontal ? size.height - bounds.height * scaleY - 22 : (size.height - bounds.height * scaleY) / 2)
        // Fit the text after scaling its full container.
        func placed(_ rect: CGRect) -> CGRect {
            CGRect(x: origin.x + (rect.origin.x - bounds.minX) * scale,
                   y: origin.y + (rect.origin.y - bounds.minY) * scaleY,
                   width: rect.size.width * scale, height: rect.size.height * scaleY)
        }
        let scaled = items.map { ScreenDrawing.Item(kind: $0.kind, label: $0.label, rect: placed($0.rect)) }
        var plan = try Self(.init(items: scaled, sketch: true), size: size)
        if let page { plan.parts.removeAll { $0.shape == .box && $0.rect == placed(page.rect) } }
        // Only a repeated column of input rows reads as a form. Leave a
        // smaller centered button or an unrelated diagram box intact.
        if form {
            let boxes = plan.parts.indices.filter { plan.parts[$0].shape == .box }
            for i in boxes {
                let row = plan.parts[i].rect
                guard row.width >= row.height * 3, boxes.contains(where: { j in
                    let other = plan.parts[j].rect
                    return i != j && !row.intersects(other) && abs(row.minX - other.minX) < 2
                        && abs(row.maxX - other.maxX) < 2 && abs(row.height - other.height) < 2
                }) else { continue }
                plan.parts[i].underline = true
            }
        }
        if horizontal {
            plan.closeFrame = CGRect(x: origin.x + bounds.width * scale + 8,
                                     y: origin.y + bounds.height * scaleY / 2 - 15, width: 30, height: 30).integral
        } else {
            plan.closeFrame = CGRect(x: max(8, origin.x + bounds.width * scale - 30), y: origin.y - 40, width: 30, height: 30).integral
        }
        return plan
    }

    // When the explanations cannot all fit, keep every number in place.
    // Hovering a number reveals its explanation on the opposite side of the
    // window. Nothing intercepts a click or covers the pointer.
    private static func numberedOverlay(_ drawing: ScreenDrawing, size: CGSize) throws -> Self {
        let numbers = drawing.items.map { ScreenDrawing.Item(kind: $0.kind, label: "", rect: $0.rect, number: $0.number) }
        var plan = try Self(.init(items: numbers, sketch: false, detail: drawing.detail), size: size)
        let badges = plan.parts.indices.filter { plan.parts[$0].shape == .caption }
        let width = min(360, size.width - 44)
        for (item, index) in zip(drawing.items, badges) where !item.label.isEmpty {
            let badge = plan.parts[index]
            let above = badge.rect.midY > plan.closeFrame.minY / 2
            let room = above ? badge.rect.minY - 20 : plan.closeFrame.minY - badge.rect.maxY - 18
            let label = "\(badge.text). \(item.label)"
            let lines = try fit(label, in: CGRect(x: 0, y: 0, width: width, height: room - 14), maxSize: 15)
            let w = lines.width + 24, h = lines.rect.height + 14
            let x = min(max(10, badge.rect.midX - w / 2), size.width - w - 10)
            let y = above ? 10 : plan.closeFrame.minY - h - 8
            plan.parts.append(.init(shape: .caption, rect: CGRect(x: x, y: y, width: w, height: h),
                                    text: lines.text, size: lines.font, showsOnHoverOf: index))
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
                        // Leave room for two lines beside a vertical arrow or
                        // above a horizontal one, including the text insets.
                        let vertical = box.height > box.width
                        let x = vertical ? (box.midX + 176 <= size.width ? box.midX + 8 : box.midX - 168) : box.midX - 80
                        let y = vertical ? box.midY - 28 : (box.midY > 68 ? box.midY - 62 : box.midY + 6)
                        frame = CGRect(x: min(max(8, x), size.width - 168), y: min(max(8, y), size.height - 64),
                                       width: 160, height: 56)
                    }
                    let inset = item.kind == .text ? 0.0 : 6.0
                    let available = frame.insetBy(dx: inset, dy: inset)
                    let (rect, text, font, _) = try Self.fit(item.label, in: available, maxSize: item.kind == .text ? 21 : 16)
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
            var best: CGRect?
            var bestCost = CGFloat.infinity
            let nearTarget = target.insetBy(dx: -22, dy: -22)
            func consider(_ left: CGFloat, _ top: CGFloat) {
                let box = CGRect(x: min(max(left, safe.minX), safe.maxX - w),
                                 y: min(max(top, safe.minY), safe.maxY - h), width: w, height: h).integral
                // All penalties are positive. A more distant position can never
                // improve on a nearby unobstructed one.
                var cost = hypot(center.x - box.midX, center.y - box.midY)
                guard cost < bestCost, safe.contains(box), !occupied.contains(where: { $0.intersects(box) }) else { return }
                if nearTarget.intersects(box) { cost += 2_000 }
                for other in targets where other.intersects(box) { cost += 100_000 }
                if let detail = drawing.detail, cost < bestCost {
                    let edges = detail.edges(in: box.insetBy(dx: -4, dy: -4), size: size)
                    cost += min(10_000, CGFloat(edges) * 18)
                }
                if cost < bestCost {
                    best = box
                    bestCost = cost
                }
            }
            consider(target.maxX + 34, y)
            consider(target.minX - w - 34, y)
            consider(x, target.maxY + 34)
            consider(x, target.minY - h - 34)
            for left in [safe.minX, safe.maxX - w] where abs(left + w / 2 - center.x) <= bestCost + 1 {
                for row in stride(from: safe.minY, through: safe.maxY - h, by: 12) { consider(left, row) }
            }
            if drawing.detail != nil {
                for top in [safe.minY, safe.maxY - h] where abs(top + h / 2 - center.y) <= bestCost + 1 {
                    for col in stride(from: safe.minX, through: safe.maxX - w, by: 24) { consider(col, top) }
                }
            }
            guard let box = best else { throw ComputerError.drawing }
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
            if measure(String(word)) <= width { line = String(word); continue }
            for letter in word {
                if !line.isEmpty, measure(line + String(letter)) > width { lines.append(line); line = "" }
                line.append(letter)
            }
        }
        if !line.isEmpty { lines.append(line) }
        return (lines.joined(separator: "\n"), lines.map(measure).max() ?? 0, CGFloat(lines.count) * ceil(size * 1.32))
    }

    private static func fit(_ text: String, in box: CGRect, maxSize: Int) throws -> (rect: CGRect, text: String, font: CGFloat, width: CGFloat) {
        for size in stride(from: maxSize, through: 11, by: -1) {
            let result = wrap(text, width: box.width, font: CGFloat(size))
            if result.height <= box.height, result.width <= box.width {
                let rect = CGRect(x: box.minX, y: box.midY - result.height / 2, width: box.width, height: result.height)
                return (rect, result.text, CGFloat(size), result.width)
            }
        }
        throw ComputerError.drawing
    }
}

@MainActor final class DrawingView: NSView {
    override var isFlipped: Bool { true }
    // Only the close button accepts clicks. Reveal content underneath a
    // label as the pointer approaches, without moving the target or connector.
    private var labelBounds = [Int: CGRect]()
    private var hiddenLabels = Set<Int>()
    private var hoverLabels = [Int: Int]()
    private let ink: NSColor
    let layoutPlan: DrawingLayout

    init(plan: DrawingLayout, frame: CGRect, ink: NSColor = .controlAccentColor) {
        layoutPlan = plan
        self.ink = ink
        for (index, part) in plan.parts.enumerated() where part.shape == .text || part.shape == .caption {
            if let badge = part.showsOnHoverOf {
                hoverLabels[badge] = index
                hiddenLabels.insert(index)
                continue
            }
            labelBounds[index] = part.labelBounds
        }
        super.init(frame: frame)
    }

    func reveal(at point: CGPoint) {
        for (index, rect) in labelBounds {
            // Only expand a number under the pointer, never two adjacent ones.
            let inside = hoverLabels[index] == nil ? rect.insetBy(dx: -6, dy: -6).contains(point) : rect.contains(point)
            guard inside != hiddenLabels.contains(index) else { continue }
            if inside { hiddenLabels.insert(index) } else { hiddenLabels.remove(index) }
            setNeedsDisplay(rect.insetBy(dx: -12, dy: -12))
            if let detail = hoverLabels[index] {
                if inside { hiddenLabels.remove(detail) } else { hiddenLabels.insert(detail) }
                setNeedsDisplay(layoutPlan.parts[detail].rect.insetBy(dx: -12, dy: -12))
            }
        }
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        render(editor: false, dirtyRect: dirtyRect)
    }

    func render(editor: Bool, dirtyRect: CGRect = .infinite) {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.2)
        shadow.shadowBlurRadius = 5
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        for (index, part) in layoutPlan.parts.enumerated() {
            let r = part.rect
            let bounds = labelBounds[index] ?? r.standardized
            guard editor || (!hiddenLabels.contains(index) && dirtyRect.intersects(bounds.insetBy(dx: -12, dy: -12))) else { continue }
            let path: NSBezierPath
            switch part.shape {
            case .circle: path = NSBezierPath(ovalIn: r)
            case .box:
                if part.underline && !editor {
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
                    .font: DrawingLayout.font(part.size), .foregroundColor: editor ? NSColor.black : NSColor.labelColor,
                    .paragraphStyle: style
                ]
                let text = part.text as NSString
                if editor {
                    text.draw(in: r, withAttributes: attributes)
                    continue
                }
                NSGraphicsContext.saveGraphicsState()
                shadow.set()
                NSColor.controlBackgroundColor.setFill()
                NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
                NSGraphicsContext.restoreGraphicsState()
                text.draw(in: part.shape == .caption ? r.insetBy(dx: 12, dy: 7) : r, withAttributes: attributes)
                continue
            }
            NSGraphicsContext.saveGraphicsState()
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.lineWidth = editor ? 2 : 1.8
            (editor ? NSColor(srgbRed: 8/255, green: 127/255, blue: 91/255, alpha: 1) : ink).setStroke()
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
        image = NSImage(systemSymbolName: "xmark", accessibilityDescription: title)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        imagePosition = .imageOnly
        isBordered = false
        contentTintColor = .labelColor
        toolTip = title
        target = self
        action = #selector(clearDrawing)
    }

    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(ovalIn: bounds).fill()
        super.draw(dirtyRect)
    }
    @objc private func clearDrawing() { dismiss() }
}
