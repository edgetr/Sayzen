import AppKit
import Combine
import SwiftUI

private final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor final class OverlayController {
    private unowned let model: AppModel
    private let recording: FloatingPanel
    private let island: FloatingPanel
    private var subscriptions = Set<AnyCancellable>()
    private var preview: VoiceMode?
    private var screenObserver: NSObjectProtocol?

    init(model: AppModel) {
        self.model = model
        recording = Self.panel(); island = Self.panel()
        model.$phase.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.preview = nil; self?.update() }
        }.store(in: &subscriptions)
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.update() }
        }
    }
    private static func panel() -> FloatingPanel {
        let panel = FloatingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
        panel.worksWhenModal = true
        panel.isMovableByWindowBackground = false
        return panel
    }
    private var screen: NSScreen {
        NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens[0]
    }
    func update() {
        guard preview == nil else { return }
        let phase = model.phase
        let showRecording = model.preferences.showRecordingOverlay && [.listening, .transcribing].contains(phase)
        if showRecording {
            recording.contentView = NSHostingView(rootView: SpeakingOverlay(model: model, preview: false, dismiss: { [weak self] in self?.model.cancel() }))
            positionRecording(); recording.orderFrontRegardless()
        } else { recording.orderOut(nil) }
        let showIsland = model.preferences.showNotch && (model.mode == .assistant && [.thinking, .answer, .error].contains(phase))
        if showIsland { showAnswer(preview: false) } else { island.orderOut(nil) }
    }
    private func positionRecording() {
        let frame = screen.visibleFrame
        recording.setFrame(NSRect(x: frame.midX - 112, y: frame.minY + 30, width: 224, height: 68), display: true)
    }
    private func showAnswer(preview: Bool) {
        let screen = screen
        let band = max(12, screen.safeAreaInsets.top)
        let width = min(600, screen.frame.width - 40)
        let height = min(400 + band, screen.visibleFrame.height - 40)
        island.contentView = NSHostingView(rootView: AnswerIsland(model: model, preview: preview, notchBand: band, dismiss: { [weak self] in
            guard let self else { return }
            if self.preview != nil { self.hide() } else { self.model.cancel() }
        }, onCompact: { [weak self] in self?.resizeAnswer(compact: $0) }))
        island.setFrame(NSRect(x: screen.frame.midX - width / 2, y: screen.frame.maxY - height, width: width, height: height), display: true)
        island.orderFrontRegardless()
        if preview { island.makeKeyAndOrderFront(nil) }
    }
    private func resizeAnswer(compact: Bool) {
        let display = island.screen ?? screen
        let band = max(12, display.safeAreaInsets.top)
        let width = min(compact ? 480 : 600, display.frame.width - 40)
        let height = min((compact ? 150 : 400) + band, display.visibleFrame.height - 40)
        let frame = NSRect(x: display.frame.midX - width / 2, y: display.frame.maxY - height, width: width, height: height)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            island.animator().setFrame(frame, display: true)
        }
    }
    func previewRecording() {
        guard !model.phase.isBusy else { return }
        hide(); preview = .dictation
        recording.contentView = NSHostingView(rootView: SpeakingOverlay(model: model, preview: true, dismiss: { [weak self] in self?.hide() }))
        positionRecording(); recording.makeKeyAndOrderFront(nil)
    }
    func previewAnswer() {
        guard !model.phase.isBusy else { return }
        hide(); preview = .assistant; showAnswer(preview: true)
    }
    func hide() { preview = nil; recording.orderOut(nil); island.orderOut(nil) }
}

private struct SpeakingOverlay: View {
    @ObservedObject var model: AppModel
    let preview: Bool
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 5) {
            if preview {
                Text("OVERLAY PREVIEW").font(.system(size: 8, weight: .medium, design: .monospaced)).foregroundStyle(.white.opacity(0.55))
            } else if model.phase == .transcribing {
                Text("Transcribing locally").font(.system(size: 9)).foregroundStyle(.white.opacity(0.7))
            }
            HStack(spacing: 9) {
                SayzenBrandMark(model: model, size: 19)
                TimelineView(.animation(minimumInterval: 0.05, paused: reduceMotion || (!preview && model.phase != .listening))) { context in
                    HStack(alignment: .center, spacing: 4) {
                        ForEach(0..<10) { index in
                            let amplitude = preview ? 0.45 : Double(model.audioLevel)
                            let wave = abs(sin(context.date.timeIntervalSinceReferenceDate * 8 + Double(index) * 0.8))
                            Capsule().fill(model.accent).frame(width: 3, height: 3 + 15 * amplitude * (0.2 + wave * 0.8))
                        }
                    }.frame(width: 66, height: 20)
                }
                if !preview && model.phase == .transcribing {
                    ProgressView().controlSize(.mini).tint(model.accent)
                } else if !preview {
                    Button { model.toggleRecording(mode: model.mode) } label: {
                        Image(systemName: "stop.fill").font(.system(size: 9)).foregroundStyle(model.accent).frame(width: 20, height: 20)
                    }.buttonStyle(.plain).help("Finish recording (Return)")
                }
                Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 10)).foregroundStyle(.white.opacity(0.7)).frame(width: 20, height: 20) }
                    .buttonStyle(.plain).help(preview ? "Close preview" : "Cancel (Escape)")
            }
            .padding(.horizontal, 12).frame(height: 38)
            .background(Color(hex: "171717"), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.15), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
    }
}

private struct IslandShape: Shape {
    func path(in rect: CGRect) -> Path {
        let shoulder: CGFloat = 8, corner: CGFloat = 28
        var path = Path()
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: rect.maxX, y: 0))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - shoulder, y: shoulder), control: CGPoint(x: rect.maxX - shoulder, y: 0))
        path.addLine(to: CGPoint(x: rect.maxX - shoulder, y: rect.maxY - corner))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - shoulder - corner, y: rect.maxY), control: CGPoint(x: rect.maxX - shoulder, y: rect.maxY))
        path.addLine(to: CGPoint(x: shoulder + corner, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: shoulder, y: rect.maxY - corner), control: CGPoint(x: shoulder, y: rect.maxY))
        path.addLine(to: CGPoint(x: shoulder, y: shoulder))
        path.addQuadCurve(to: .zero, control: CGPoint(x: shoulder, y: 0))
        path.closeSubpath(); return path
    }
}

private struct AnswerIsland: View {
    @ObservedObject var model: AppModel
    let preview: Bool
    let notchBand: CGFloat
    let dismiss: () -> Void
    let onCompact: (Bool) -> Void
    @State private var compact = false
    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: notchBand + 5)
            HStack {
                Button(action: dismiss) { Image(systemName: "xmark").frame(width: 28, height: 28) }.help("Close answer")
                Spacer()
                Text(preview ? "NOTCH PREVIEW" : model.phase == .thinking ? "THINKING" : model.phase == .error ? "ATTENTION" : model.brand.name.uppercased())
                    .font(.system(size: 10, weight: .medium, design: .monospaced)).tracking(1).foregroundStyle(.white.opacity(0.55))
                Spacer()
                Button { withAnimation(.easeInOut(duration: 0.18)) { compact.toggle() } } label: {
                    Image(systemName: compact ? "chevron.down" : "chevron.up").frame(width: 28, height: 28)
                }.help(compact ? "Expand answer" : "Collapse answer")
            }.font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).padding(.horizontal, 17).padding(.bottom, 9)
            if !compact {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(preview ? "What can you help me with?" : model.transcript)
                            .font(.system(size: 12)).foregroundStyle(.white.opacity(0.5)).textSelection(.enabled)
                        if !preview && model.phase == .error {
                            Text(model.errorMessage ?? "Please try again.").foregroundStyle(.orange).textSelection(.enabled)
                        } else if !preview && model.answer.isEmpty {
                            HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Thinking…").foregroundStyle(.secondary) }
                        } else {
                            Text(.init(preview ? "Your answers appear here as they arrive.\n\n**Local Whisper** transcribes your voice on this Mac. Your chosen **Anthropic model** answers your questions.\n\nThis is a preview — no microphone or API request is active." : model.answer))
                                .font(.system(size: 15)).lineSpacing(5).foregroundStyle(.white.opacity(0.94)).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 28).padding(.top, 6).padding(.bottom, 20)
                }.scrollIndicators(.hidden)
            } else {
                Text(preview ? "Your answer, right at the notch." : model.answer.isEmpty ? model.phase.label : model.answer)
                    .font(.system(size: 13)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 28)
                Spacer()
            }
            HStack(spacing: 12) {
                if preview { Text("Preview").foregroundStyle(.secondary).font(.system(size: 11)) }
                else {
                    Button { model.copyText(model.answer) } label: { Label("Copy", systemImage: "doc.on.doc") }.disabled(model.answer.isEmpty)
                    Button { model.pasteAnswer() } label: { Label("Paste", systemImage: "arrow.up.doc") }.disabled(model.answer.isEmpty || model.phase == .thinking)
                }
                Spacer()
                if !preview && model.phase.isBusy {
                    Button { model.cancel() } label: { Image(systemName: "stop.fill").foregroundStyle(model.accent) }.help("Stop answer")
                }
                Button {
                    if preview { dismiss() } else { model.toggleRecording(mode: .assistant, followUp: true) }
                } label: { SayzenBrandMark(model: model, size: 30) }.disabled(!preview && model.phase.isBusy).help("Ask a follow-up")
            }.font(.system(size: 11)).foregroundStyle(.white.opacity(0.65)).padding(.horizontal, 28).frame(height: 56)
        }
        .buttonStyle(.plain).frame(maxWidth: .infinity, maxHeight: .infinity).background(.black).clipShape(IslandShape())
        .overlay(IslandShape().stroke(.white.opacity(0.08), lineWidth: 1))
        .preferredColorScheme(.dark)
        .onExitCommand(perform: dismiss)
        .onChange(of: compact) { _, value in onCompact(value) }
    }
}
