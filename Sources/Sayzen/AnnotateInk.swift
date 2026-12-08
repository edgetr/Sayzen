import AppKit
import QuartzCore

// Annotate, part four: the ink window. A transparent window over the whole recorded display that lets every click
// through until the pen is on (the dictation key held, or Pen in the island); then a drag draws a line in the accent.
// A finished line stays a moment and fades, so it never covers what is pointed at next; the recording keeps it (the
// strokes are drawn into the frames from AnnotateController's copy, not captured from this window, which the stream
// leaves out like every Sayzen window).

@MainActor final class AnnotateInkWindow: AnnotateInkSurface {
    var onStroke: ((InkStroke) -> Void)?
    private(set) var pen = false
    private let panel: NSPanel
    private let view: InkView

    /// `clock`: seconds since the recording began, so each point carries its time.
    init(screen: NSScreen, color: NSColor, clock: @escaping () -> Double) {
        panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        // Over every app, under the island (the status bar level), so the island's buttons stay in reach with the pen on.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        // Kept out of every screen capture (the recording draws ink from the strokes).
        panel.sharingType = .none
        view = InkView(frame: NSRect(origin: .zero, size: screen.frame.size), color: color, clock: clock)
        panel.contentView = view
        panel.setFrame(screen.frame, display: false)
        view.onStroke = { [weak self] in self?.onStroke?($0) }
        panel.orderFrontRegardless()
    }

    func setPen(_ on: Bool) {
        pen = on
        panel.ignoresMouseEvents = !on
        // A line still being drawn when the pen goes off ends there.
        if !on { view.finishStroke() }
        if on { NSCursor.crosshair.set() } else { NSCursor.arrow.set() }
    }

    func close() {
        view.stop()
        panel.orderOut(nil)
        panel.close()
    }
}

/// Draws the strokes and their fading with Core Animation: one shape layer per stroke.
private final class InkView: NSView {
    var onStroke: ((InkStroke) -> Void)?
    private let color: NSColor
    private let clock: () -> Double
    private var current: (points: [InkPoint], layer: CAShapeLayer)?
    private var finished: [(stroke: InkStroke, layer: CAShapeLayer)] = []
    private var timer: Timer?

    init(frame: NSRect, color: NSColor, clock: @escaping () -> Double) {
        self.color = color; self.clock = clock
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func normalized(_ event: NSEvent) -> InkPoint {
        let point = convert(event.locationInWindow, from: nil)
        return InkPoint(x: Double(point.x / max(1, bounds.width)), y: Double(1 - point.y / max(1, bounds.height)), t: clock())
    }

    private func newLayer() -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.frame = bounds
        shape.strokeColor = color.cgColor
        shape.fillColor = nil
        shape.lineWidth = InkTiming.width
        shape.lineCap = .round; shape.lineJoin = .round
        shape.shadowColor = NSColor.black.cgColor; shape.shadowOpacity = 0.35; shape.shadowRadius = 1.5; shape.shadowOffset = .zero
        layer?.addSublayer(shape)
        return shape
    }

    private func path(_ points: [InkPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        let place = { (p: InkPoint) in CGPoint(x: p.x * Double(self.bounds.width), y: (1 - p.y) * Double(self.bounds.height)) }
        path.move(to: place(first))
        if points.count == 1 { path.addLine(to: place(first)) }
        for point in points.dropFirst() { path.addLine(to: place(point)) }
        return path
    }

    override func mouseDown(with event: NSEvent) {
        finishStroke()
        let layer = newLayer()
        current = ([normalized(event)], layer)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.path = path(current!.points)
        CATransaction.commit()
    }

    override func mouseDragged(with event: NSEvent) {
        guard var drawing = current else { return }
        drawing.points.append(normalized(event))
        current = drawing
        CATransaction.begin(); CATransaction.setDisableActions(true)
        drawing.layer.path = path(drawing.points)
        CATransaction.commit()
    }

    override func mouseUp(with event: NSEvent) {
        if var drawing = current { drawing.points.append(normalized(event)); current = drawing }
        finishStroke()
    }

    /// Ends the line being drawn: it is handed over and starts its fade.
    func finishStroke() {
        guard let drawing = current else { return }
        current = nil
        let stroke = InkStroke(points: drawing.points)
        finished.append((stroke, drawing.layer))
        onStroke?(stroke)
        startFading()
    }

    private func startFading() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.fade() }
        }
    }

    private func fade() {
        let now = clock()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for item in finished { item.layer.opacity = Float(InkTiming.screenOpacity(item.stroke, at: now)) }
        CATransaction.commit()
        let gone = finished.filter { InkTiming.goneFromScreen($0.stroke, at: now) }
        gone.forEach { $0.layer.removeFromSuperlayer() }
        finished.removeAll { InkTiming.goneFromScreen($0.stroke, at: now) }
        if finished.isEmpty { timer?.invalidate(); timer = nil }
    }

    func stop() { timer?.invalidate(); timer = nil }
}
