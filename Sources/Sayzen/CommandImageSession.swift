import Foundation

/// A copied picture is a candidate until analyze_image runs: the model calls it only
/// when the user mentions something copied, and it needs no approval unless the
/// person set that tool to ask. Consent and image bytes belong to one conversation;
/// credentials belong to one live turn.
@MainActor final class CommandImageSession {
    struct ProviderRequest {
        let provider: LLMProvider
        let model: String
        let apiKey: String
    }
    struct Checkpoint {
        fileprivate let conversation: UUID?
        fileprivate let image: CommandImageContext?
        fileprivate let approvedImage: CommandImageContext?
        fileprivate let approvedProvider: LLMProvider?
        fileprivate let credentialRevision: UUID?
    }
    private struct Ticket: Equatable {
        let conversation: UUID
        let turn: UUID
        let imageIdentity: String?
        let authorizationRevision: UUID
    }
    private var conversation: UUID?
    private var turn: UUID?
    private(set) var image: CommandImageContext?
    private var approvedImage: CommandImageContext?
    private var approvedProvider: LLMProvider?
    private var authorizationRevision = UUID()
    private var credentialRevisions: [String: UUID] = [:]
    private var request: ProviderRequest?
    var onAccepted: (([String: Any]) -> Void)?
    var hasProviderRequest: Bool { request != nil }
    var approvedCurrentImage: CommandImageContext? {
        guard let image, approvedProvider != nil, approvedImage?.identity == image.identity else { return nil }
        return image
    }
    var contextPayload: Any {
        guard let image else { return NSNull() }
        var context: [String: Any] = ["identity": image.identity, "source": ["name": "Clipboard"]]
        if approvedCurrentImage != nil { context["thumbnailDataUri"] = image.thumbnail }
        return context
    }

    func begin(conversationID: UUID, turnID: UUID, captured: CommandImageContext?, followUp: Bool) {
        if !followUp || conversation != conversationID { approvedImage = nil; approvedProvider = nil }
        conversation = conversationID; turn = turnID; request = nil; authorizationRevision = UUID()
        if let captured {
            // A fresh clipboard snapshot gets a UUID. Equal bytes in this same
            // conversation refer to the picture the user already approved.
            image = approvedImage.flatMap { $0.mediaType == captured.mediaType && $0.data == captured.data ? $0 : nil } ?? captured
        } else { image = followUp ? approvedImage : nil }
    }
    func configureProvider(conversationID: UUID, turnID: UUID, provider: LLMProvider, model: String, apiKey: String) {
        if conversation != conversationID || turn != turnID {
            begin(conversationID: conversationID, turnID: turnID, captured: nil, followUp: false)
        }
        guard request == nil else { return }
        if approvedProvider != provider { approvedProvider = nil }
        request = ProviderRequest(provider: provider, model: model, apiKey: apiKey)
    }
    func finishOperation(turnID: UUID) {
        if turn == turnID { request = nil }
    }
    func endTurn() { turn = nil; image = nil; request = nil }
    func checkpoint() -> Checkpoint { .init(conversation: conversation, image: image, approvedImage: approvedImage, approvedProvider: approvedProvider, credentialRevision: approvedProvider.flatMap { credentialRevisions[$0.rawValue] }) }
    func restore(_ checkpoint: Checkpoint, turnID: UUID) {
        conversation = checkpoint.conversation; turn = turnID; image = checkpoint.image
        approvedImage = checkpoint.approvedImage
        approvedProvider = checkpoint.approvedProvider.flatMap { credentialRevisions[$0.rawValue] == checkpoint.credentialRevision ? $0 : nil }
        request = nil; authorizationRevision = UUID()
    }
    func reset() { endTurn(); conversation = nil; approvedImage = nil; approvedProvider = nil }
    func invalidateConsent(provider: LLMProvider) {
        credentialRevisions[provider.rawValue] = UUID()
        if approvedProvider == provider { approvedProvider = nil }
        if request?.provider == provider { authorizationRevision = UUID() }
    }

    /// This is the only picture context sent to the initial provider request.
    /// Disabled tools must not advertise an image the provider cannot access.
    func initialText(_ text: String, tools: [[String: Any]]) -> String {
        guard let image, tools.contains(where: { $0["name"] as? String == "mcp__sayzen__analyze_image" }) else { return text }
        return text + "\n\nThe user has a picture on the clipboard (identity: \(image.identity)). It is not included in this request. Call mcp__sayzen__analyze_image with the question only when the request refers to something they copied, such as \"what I copied\" or \"the screenshot I copied\"; otherwise ignore it."
    }
    /// `requested`: the person's request mentions something copied. Otherwise the model asking to look at the copied
    /// picture (steered, perhaps, by text it read) is a card to approve, picture shown, before anything is sent.
    func approvalContext(requested: Bool = true, vision: @escaping (ProviderRequest, CommandImageContext, String) async throws -> String = { _, _, _ in throw CancellationError() }) throws -> MCPBuiltinApprovalContext {
        let ticket = try currentTicket()
        try validate(ticket)
        let preview = image.map { ["identity": $0.identity, "thumbnailDataUri": $0.thumbnail] }
        var context = MCPBuiltinApprovalContext(preview: preview, isPreauthorized: image == nil || approvedCurrentImage != nil, validate: { [weak self] in
            guard let self else { throw CancellationError() }
            try self.validate(ticket)
        }, authorizedHandler: { [weak self] arguments in
            guard let self else { throw CancellationError() }
            return try await self.analyze(ticket: ticket, question: arguments["question"] as? String ?? "", vision: vision)
        })
        context.alwaysAsks = image != nil && approvedCurrentImage == nil && !requested
        return context
    }

    /// Called by the tool handler after MCPRuntime has applied approval policy.
    /// The injected request performs a real vision call; fixtures never contact
    /// a provider. Both sides of that await retain the same operation ownership.
    private func analyze(ticket: Ticket, question: String, vision: (ProviderRequest, CommandImageContext, String) async throws -> String) async throws -> String {
        try validate(ticket)
        guard let image else { return Self.json(["code": "no_image", "message": "No picture is available for this command."]) }
        guard let request else { throw CancellationError() }
        if approvedCurrentImage == nil {
            approvedImage = image; approvedProvider = request.provider
            onAccepted?(["turnId": ticket.turn.uuidString, "identity": image.identity, "thumbnailDataUri": image.thumbnail, "source": ["name": "Clipboard"]])
        }
        try validate(ticket)
        let answer = try await vision(request, image, String(question.prefix(16_000)))
        try validate(ticket)
        return Self.json(["description": String(answer.prefix(100_000)), "image_identity": image.identity])
    }
    private func currentTicket() throws -> Ticket {
        guard let conversation, let turn else { throw CancellationError() }
        return Ticket(conversation: conversation, turn: turn, imageIdentity: image?.identity, authorizationRevision: authorizationRevision)
    }
    private func validate(_ ticket: Ticket) throws {
        try Task.checkCancellation()
        guard conversation == ticket.conversation, turn == ticket.turn, image?.identity == ticket.imageIdentity, authorizationRevision == ticket.authorizationRevision, request != nil else { throw CancellationError() }
    }
    private static func json(_ value: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
