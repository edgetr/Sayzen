import AppKit

/// The model selects an action, never the text, target or screen. These actions belong
/// to the current voice session only and never enter a worker's or connector's catalog.
enum VoiceAction: String, CaseIterable {
    case annotate, pasteLast = "paste_last"
    static let name = "mcp__sayzen__voice_action"
    static let definition: [String: Any] = [
        "name": name,
        "description": """
        For the speaker's direct request to start annotating their screen (record narration and draw by hand), use annotate. \
        For their request to paste or repeat their last dictation into the focused field, use paste_last. \
        Use this tool directly, never delegate either action. It asks for confirmation. The dictation is private and isn't returned. \
        For drawing a specific diagram or marking a control yourself, use computer instead.
        """,
        "input_schema": ["type": "object", "properties": ["action": ["type": "string", "enum": allCases.map(\.rawValue)]],
                         "required": ["action"], "additionalProperties": false] as [String: Any],
    ]

    init?(arguments: [String: Any]) {
        guard arguments.count == 1, let value = arguments["action"] as? String else { return nil }
        self.init(rawValue: value)
    }

    /// Why an action didn't run, in words the island can show as the answer.
    enum Refusal: String, LocalizedError {
        /// Something else has the island: a meeting's card, an agent's question or another task's approval.
        case busy
        /// What the card named no longer holds.
        case changed
        var errorDescription: String? { MenuStrings(language: "en")["voice_action." + rawValue] }
    }
}

extension WebCoordinator {
    /// The same operation must still own the island when the answer comes back.
    func voiceAction(_ arguments: [String: Any], operation: UUID, handsFree: Bool) async throws -> String {
        func current() -> Bool {
            guard !Task.isCancelled, computerAttended(operation), !model.voiceSession.capturing else { return false }
            if handsFree {
                return conversation?.currentTurn == operation && conversation?.isListening == true && !model.phase.isBusy
            }
            return model.mode == .assistant && model.phase == .thinking && model.voiceSession.active &&
                model.voiceSession.turnID == operation && model.currentTurnID == operation.uuidString
        }
        try Task.checkCancellation()
        guard current() else { throw VoiceAction.Refusal.busy }
        guard let action = VoiceAction(arguments: arguments) else { return "Error: Choose one supported voice action." }
        let words = MenuStrings(language: "en")
        switch action {
        case .annotate:
            guard AnnotateSettings(settings: backend.settings).enabled else { return "Error: Turn on Annotate in Settings first." }
            guard meetings?.isRecording != true else { return "Error: A meeting recording is using the microphone." }
            let display = AnnotateScreenStream.displayUnderPointer()
            try await mcp.authorizeVoiceAction(operation, title: words["voice_action.annotate"],
                                               detail: display.screen?.localizedName ?? words["voice_action.display"])
            try Task.checkCancellation()
            // The display the card named, wherever the pointer went to answer it. Never another one in its place.
            guard current(), meetings?.isRecording != true, AnnotateSettings(settings: backend.settings).enabled,
                  let approved = AnnotateScreenStream.display(display.id) else { throw VoiceAction.Refusal.changed }
            // Hand the microphone and island over before opening either stream. The controller
            // checks Screen Recording access and presents any failure on the island itself.
            conversation?.dismiss()
            model.cancel()
            toggleAnnotate(on: approved)
            throw CancellationError()
        case .pasteLast:
            guard let text = model.lastDictation, !text.isEmpty else { return "Error: No dictation yet in this session." }
            let target = DesktopInsertion.captureTarget(readSelection: false)
            guard target?.secureField != true else { return "Error: This field is protected." }
            let field = target.flatMap { $0.acceptsText && $0.focusedElement != nil ? $0 : nil }
            let title = field == nil ? words["voice_action.copy"] : words["voice_action.paste"]
            let destination = field.map { target in
                target.application.localizedName ?? target.application.bundleIdentifier ?? "PID \(target.application.processIdentifier)"
            } ?? words["voice_action.clipboard"]
            try await mcp.authorizeVoiceAction(operation, title: title, detail: destination)
            try Task.checkCancellation()
            guard current(), model.lastDictation == text else { throw VoiceAction.Refusal.changed }
            return await model.pasteLastDictation(text, into: field)
        }
    }
}
