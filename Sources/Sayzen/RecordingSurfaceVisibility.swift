import Foundation

/// The web interface always presents its voice surfaces (pill and island). The stored
/// show-overlay/show-notch preferences apply only to the earlier SwiftUI interface.
struct RecordingSurfaceVisibility {
    private let webInterface: Bool
    let speakingEnabled: Bool
    let commandEnabled: Bool

    init(webInterface: Bool, nativePreferences: Preferences) {
        self.webInterface = webInterface
        speakingEnabled = webInterface || nativePreferences.showRecordingOverlay
        commandEnabled = webInterface || nativePreferences.showNotch
    }

    func showsSpeaking(visualPhase: String, mode: VoiceMode = .dictation, recordingInIsland: Bool = false) -> Bool {
        if webInterface && mode == .assistant {
            return speakingEnabled && visualPhase == "recording" && !recordingInIsland
        }
        return speakingEnabled && visualPhase != "idle"
    }

    func showsCommandResponse(mode: VoiceMode, phase: VoicePhase, modelPreparation: Bool, recordingInIsland: Bool = false) -> Bool {
        guard commandEnabled && mode == .assistant && phase != .idle && !modelPreparation else { return false }
        if webInterface && (phase == .preparing || phase == .listening) { return recordingInIsland }
        return true
    }

    func commandSurfaceReady(webviewReady: Bool) -> Bool {
        commandEnabled && webviewReady
    }
}
