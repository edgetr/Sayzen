import AppKit
import SwiftUI

@main struct SayzenApp: App {
    @NSApplicationDelegateAdaptor(SayzenDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    var body: some Scene {
        Window("Sayzen", id: "main") {
            MainView(model: model)
                .onAppear { model.attachOverlays(); delegate.model = model }
                .sheet(isPresented: $model.showCommandPalette) { CommandPaletteView(model: model) }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1240, height: 800)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.showSettings = true }.keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("Voice") {
                Button("Command palette…") { model.showSettings = false; model.showCommandPalette = true }.keyboardShortcut("k", modifiers: .command)
                Divider()
                Button("Dictate") { model.toggleRecording(mode: .dictation) }
                Button("Ask a question") { model.toggleRecording(mode: .assistant) }
                Button("Cancel") { model.cancel() }
                Divider()
                Button("Preview speaking overlay") { model.previewOverlay() }
                Button("Preview notch answer") { model.previewNotch() }
            }
        }
        MenuBarExtra { SayzenMenu(model: model) } label: { Image(systemName: model.phase == .listening ? "mic.fill" : model.brand.symbol) }
    }
}

private struct SayzenMenu: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Open \(model.brand.name)") { openMain() }
        Divider()
        Button(model.phase == .listening ? "Finish dictation" : "Dictate") { model.toggleRecording(mode: .dictation) }
        Button("Ask a question") { model.toggleRecording(mode: .assistant) }
        Button("Settings…") {
            openMain()
            DispatchQueue.main.async { model.showSettings = true }
        }
        Divider()
        Button("Quit \(model.brand.name)") { model.shutdown(); NSApplication.shared.terminate(nil) }
    }
    private func openMain() { openWindow(id: "main"); NSApplication.shared.activate(ignoringOtherApps: true) }
}

@MainActor final class SayzenDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    func applicationDidBecomeActive(_ notification: Notification) { model?.refreshPermissions() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { model?.shutdown() }
}
