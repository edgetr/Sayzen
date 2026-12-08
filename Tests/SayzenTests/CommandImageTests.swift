import Foundation
import XCTest
@testable import Sayzen

/// A copied picture travels to a provider only with consent for that picture, conversation, provider and key.
@MainActor final class CommandImageTests: XCTestCase {
    private let toolName = "mcp__sayzen__analyze_image"
    private func picture(_ identity: String = "picture-a", bytes: String = "synthetic image a") -> CommandImageContext {
        CommandImageContext(data: Data(bytes.utf8), mediaType: "image/jpeg", thumbnail: "data:image/jpeg;base64," + Data(bytes.utf8).base64EncodedString(), identity: identity)
    }
    private func begin(_ images: CommandImageSession, conversation: UUID, turn: UUID, image: CommandImageContext?, followUp: Bool = false, provider: LLMProvider = .openRouter, model: String = "fixture-model", key: String = "fixture-key") {
        images.begin(conversationID: conversation, turnID: turn, captured: image, followUp: followUp)
        images.configureProvider(conversationID: conversation, turnID: turn, provider: provider, model: model, apiKey: key)
    }
    private func runtime(images: CommandImageSession, timeout: TimeInterval = 2, vision: @escaping (CommandImageSession.ProviderRequest, CommandImageContext, String) async throws -> String) throws -> (MCPRuntime, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-image-tests-\(UUID())")
        let runtime = MCPRuntime(directory: directory, approvalTimeout: timeout)
        runtime.registerBuiltin(server: "sayzen", name: "analyze_image", title: "Analyze image", description: "Synthetic fixture only", inputSchema: ["type": "object", "properties": [:]], approvalContext: { _ in try images.approvalContext(vision: vision) }) { _ in throw CancellationError() }
        return (runtime, directory)
    }
    private func waitForApproval(_ payload: @escaping () -> [String: Any]?) async throws -> [String: Any] {
        for _ in 0..<100 { if let value = payload() { return value }; try await Task.sleep(for: .milliseconds(5)) }
        return try XCTUnwrap(payload(), "Image approval did not arrive")
    }

    /// The model may look at the copied picture by itself only when the request mentions something copied; otherwise
    /// (text it read could have asked it to) the picture is shown on a card first, whatever the tool's own setting.
    func testAPictureTheRequestDidntMentionIsShownBeforeItIsSent() async throws {
        for requested in [false, true] {
            let images = CommandImageSession(), turn = UUID()
            begin(images, conversation: UUID(), turn: turn, image: picture())
            var calls = 0, pending: [String: Any]?
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-image-tests-\(UUID())")
            let runtime = MCPRuntime(directory: directory, approvalTimeout: 2)
            defer { runtime.shutdown(); try? FileManager.default.removeItem(at: directory) }
            runtime.registerBuiltin(server: "sayzen", name: "analyze_image", title: "Analyze image", description: "Synthetic fixture only", inputSchema: ["type": "object", "properties": [:]],
                                    defaultApproval: "auto", approvalContext: { _ in try images.approvalContext(requested: requested) { _, _, _ in calls += 1; return "A label." } }) { _ in throw CancellationError() }
            runtime.eventSink = { event, payload in if event == "command-tool-approval-requested" { pending = payload } }
            let task = Task { try await runtime.callTool(name: toolName, arguments: ["question": "What does it say?"]) }
            if requested {
                _ = try await task.value
                XCTAssertNil(pending, "a request about something copied looks without a card")
                XCTAssertEqual(calls, 1)
            } else {
                let approval = try await waitForApproval { pending }
                XCTAssertEqual(calls, 0, "nothing is sent before the card is answered")
                XCTAssertEqual(approval["allowsAlwaysAllow"] as? Bool, false)
                XCTAssertNotNil((approval["preview"] as? [String: Any])?["thumbnailDataUri"])
                _ = try await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": try XCTUnwrap(approval["requestId"]), "decision": "deny"])
                _ = try? await task.value
                XCTAssertEqual(calls, 0)
            }
            images.finishOperation(turnID: turn)
        }
    }

    func testThePendingPictureIsNamedButItsBytesNeverReachTheProviderText() throws {
        let images = CommandImageSession(), image = picture()
        begin(images, conversation: UUID(), turn: UUID(), image: image)
        XCTAssertNil((images.contextPayload as? [String: Any])?["thumbnailDataUri"])
        let initial = images.initialText("Explain this", tools: [["name": toolName]])
        XCTAssertTrue(initial.contains(image.identity))
        XCTAssertFalse(initial.contains(image.data.base64EncodedString()) || initial.contains(image.thumbnail))
        XCTAssertEqual(images.initialText("Explain this", tools: []), "Explain this", "a disabled image tool is not advertised")
    }

    func testAllowOnceShowsThePictureBeforeVisionRunsWithTheCapturedProvider() async throws {
        let images = CommandImageSession(), turn = UUID(), image = picture()
        begin(images, conversation: UUID(), turn: turn, image: image, provider: .openAI, model: "captured-vision-model", key: "captured-fixture-key")
        var calls = 0, pending: [String: Any]?, accepted: [[String: Any]] = []
        images.onAccepted = { accepted.append($0) }
        let (runtime, directory) = try runtime(images: images) { request, captured, question in
            calls += 1
            XCTAssertEqual(request.provider, .openAI); XCTAssertEqual(request.apiKey, "captured-fixture-key")
            XCTAssertEqual(captured.data, image.data); XCTAssertEqual(question, "Read the label")
            return "The label reads Fixture."
        }
        defer { runtime.shutdown(); try? FileManager.default.removeItem(at: directory) }
        runtime.eventSink = { event, payload in if event == "command-tool-approval-requested" { pending = payload } }
        let task = Task { try await runtime.callTool(name: toolName, arguments: ["question": "Read the label"]) }
        let approval = try await waitForApproval { pending }
        XCTAssertEqual(calls, 0); XCTAssertTrue(accepted.isEmpty)
        XCTAssertEqual((approval["preview"] as? [String: Any])?["thumbnailDataUri"] as? String, image.thumbnail, "the approval shows the picture that travels")
        XCTAssertFalse(String(describing: approval).contains("captured-fixture-key"))
        _ = try await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": try XCTUnwrap(approval["requestId"]), "decision": "allow_once"])
        let result = try await task.value
        XCTAssertEqual(calls, 1); XCTAssertTrue(result.contains("The label reads Fixture."))
        XCTAssertEqual(accepted.first?["identity"] as? String, image.identity)
        images.finishOperation(turnID: turn)
        XCTAssertFalse(images.hasProviderRequest, "the key is released with the operation")
    }

    func testDenyTimeoutAndCancellationNeverInvokeVisionOrAcceptImage() async throws {
        for decision in ["deny", "timeout", "cancel"] {
            let images = CommandImageSession()
            begin(images, conversation: UUID(), turn: UUID(), image: picture())
            var calls = 0, pending: [String: Any]?, accepted = 0
            images.onAccepted = { _ in accepted += 1 }
            let (runtime, directory) = try runtime(images: images, timeout: 0.1) { _, _, _ in calls += 1; return "must not execute" }
            defer { runtime.shutdown(); try? FileManager.default.removeItem(at: directory) }
            runtime.eventSink = { event, payload in if event == "command-tool-approval-requested" { pending = payload } }
            let task = Task { try await runtime.callTool(name: toolName, arguments: [:]) }
            let approval = try await waitForApproval { pending }
            if decision == "deny" { _ = try await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": try XCTUnwrap(approval["requestId"]), "decision": "deny"]) }
            if decision == "cancel" { task.cancel() }
            do { _ = try await task.value; XCTFail("\(decision) must not run image analysis") } catch { }
            XCTAssertEqual(calls, 0, decision); XCTAssertEqual(accepted, 0, decision)
            XCTAssertNil(images.approvedCurrentImage, decision)
        }
    }

    func testAnApprovalForAnEarlierTurnCannotAuthorizeAReplacementPicture() async throws {
        let images = CommandImageSession(), conversation = UUID(), firstTurn = UUID()
        begin(images, conversation: conversation, turn: firstTurn, image: picture())
        var calls = 0, pending: [String: Any]?
        let (runtime, directory) = try runtime(images: images) { _, _, _ in calls += 1; return "must not execute" }
        defer { runtime.shutdown(); try? FileManager.default.removeItem(at: directory) }
        runtime.eventSink = { event, payload in if event == "command-tool-approval-requested" { pending = payload } }
        let task = Task { try await runtime.callTool(name: toolName, arguments: [:]) }
        let approval = try await waitForApproval { pending }
        begin(images, conversation: conversation, turn: UUID(), image: picture("picture-b", bytes: "different picture"), followUp: true)
        _ = try await runtime.invoke("respond_mcp_tool_approval", args: ["requestId": try XCTUnwrap(approval["requestId"]), "decision": "allow_once"])
        do { _ = try await task.value; XCTFail("Prior turn approval accepted a different picture") } catch is CancellationError { }
        XCTAssertEqual(calls, 0); XCTAssertNil(images.approvedCurrentImage)
        images.finishOperation(turnID: firstTurn)
        XCTAssertTrue(images.hasProviderRequest, "an old turn's cleanup does not clear the new turn's request")
    }

    func testConsentFollowsTheSamePictureButNotAnotherPictureOrConversation() async throws {
        let images = CommandImageSession(), conversation = UUID(), turn = UUID(), image = picture()
        begin(images, conversation: conversation, turn: turn, image: image)
        _ = try await images.analyze(question: "Describe") { _, _, _ in "first analysis" }
        images.finishOperation(turnID: turn); images.endTurn()
        // A follow-up with nothing new copied, or the same bytes copied again, keeps the consent.
        for captured in [nil, picture("new-snapshot-uuid")] as [CommandImageContext?] {
            begin(images, conversation: conversation, turn: UUID(), image: captured, followUp: true, key: "new-turn-key")
            XCTAssertTrue(try images.approvalContext().isPreauthorized)
            _ = try await images.analyze(question: "More detail") { request, used, _ in
                XCTAssertEqual(request.apiKey, "new-turn-key"); XCTAssertEqual(used.identity, "picture-a"); return "follow-up analysis"
            }
            images.endTurn()
        }
        begin(images, conversation: conversation, turn: UUID(), image: picture("picture-b", bytes: "different picture"), followUp: true)
        XCTAssertFalse(try images.approvalContext().isPreauthorized, "a different picture asks again")
        begin(images, conversation: UUID(), turn: UUID(), image: image, followUp: true)
        XCTAssertFalse(try images.approvalContext().isPreauthorized, "consent does not cross conversations")
    }

    func testAnotherProviderOrAReplacedKeyNeedsFreshConsentForTheSamePicture() async throws {
        let images = CommandImageSession(), conversation = UUID(), image = picture(), firstTurn = UUID()
        begin(images, conversation: conversation, turn: firstTurn, image: image, provider: .anthropic)
        _ = try await images.analyze(question: "Describe") { _, _, _ in "approved for Anthropic" }
        images.finishOperation(turnID: firstTurn); images.endTurn()
        let secondTurn = UUID()
        begin(images, conversation: conversation, turn: secondTurn, image: nil, followUp: true, provider: .openAI)
        XCTAssertEqual(images.image?.identity, image.identity)
        XCTAssertFalse(try images.approvalContext().isPreauthorized, "consent to one provider does not upload to another")
        _ = try await images.analyze(question: "Describe") { _, _, _ in "approved for OpenAI" }
        images.finishOperation(turnID: secondTurn)
        images.invalidateConsent(provider: .anthropic)
        XCTAssertNotNil(images.approvedCurrentImage, "another provider's key changing does not affect this picture")
        images.invalidateConsent(provider: .openAI)
        XCTAssertNil(images.approvedCurrentImage)
        images.endTurn()
        begin(images, conversation: conversation, turn: UUID(), image: nil, followUp: true, provider: .openAI, key: "replacement-key")
        XCTAssertFalse(try images.approvalContext().isPreauthorized, "new credentials ask again for the retained picture")
    }

    func testConsentStillHonorsToolDisableAndDenyPolicy() async throws {
        let images = CommandImageSession()
        begin(images, conversation: UUID(), turn: UUID(), image: picture())
        _ = try await images.analyze(question: "Describe") { _, _, _ in "approved" }
        var calls = 0
        let (runtime, directory) = try runtime(images: images) { _, _, _ in calls += 1; return "must not execute" }
        defer { runtime.shutdown(); try? FileManager.default.removeItem(at: directory) }
        _ = try await runtime.invoke("update_mcp_tool_approval_policy", args: ["serverId": "sayzen", "toolName": "analyze_image", "policy": "deny"])
        do { _ = try await runtime.callTool(name: toolName, arguments: [:]); XCTFail("Consent bypassed deny") } catch MCPRuntimeError.denied { }
        _ = try await runtime.invoke("update_mcp_tool_approval_policy", args: ["serverId": "sayzen", "toolName": "analyze_image", "policy": "auto"])
        _ = try await runtime.invoke("update_mcp_tool_enabled", args: ["serverId": "sayzen", "toolName": "analyze_image", "enabled": false])
        do { _ = try await runtime.callTool(name: toolName, arguments: [:]); XCTFail("Consent bypassed disable") } catch MCPRuntimeError.unavailable { }
        XCTAssertEqual(calls, 0)
    }

    func testTheCapturedConfigurationIsUsedAndAKeyChangeInvalidatesTheTicket() async throws {
        let images = CommandImageSession(), conversation = UUID(), turn = UUID()
        begin(images, conversation: conversation, turn: turn, image: picture(), provider: .anthropic, model: "captured-model", key: "captured-key")
        let ticket = try images.approvalContext()
        images.configureProvider(conversationID: conversation, turnID: turn, provider: .openRouter, model: "later-selection", apiKey: "later-key")
        _ = try await images.analyze(question: "Describe") { request, _, _ in
            XCTAssertEqual(request.provider, .anthropic); XCTAssertEqual(request.model, "captured-model"); XCTAssertEqual(request.apiKey, "captured-key")
            return "captured configuration"
        }
        images.invalidateConsent(provider: .anthropic)
        XCTAssertThrowsError(try ticket.validate()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(try images.approvalContext().isPreauthorized)
        // Restoring a discarded turn brings the picture back but not the revoked consent.
        let checkpoint = images.checkpoint(), restored = UUID()
        images.restore(checkpoint, turnID: restored)
        XCTAssertNotNil(images.image); XCTAssertNil(images.approvedCurrentImage)
        images.configureProvider(conversationID: conversation, turnID: restored, provider: .anthropic, model: "fixture-model", apiKey: "replacement-key")
        XCTAssertFalse(try images.approvalContext().isPreauthorized)
    }

    func testCancellingOrReplacingTheTurnDuringVisionRejectsTheLateResult() async throws {
        for transition in ["reset", "new-turn", "cancel"] {
            let images = CommandImageSession(), conversation = UUID(), turn = UUID()
            begin(images, conversation: conversation, turn: turn, image: picture())
            var continuation: CheckedContinuation<String, Never>?
            let task = Task {
                defer { images.finishOperation(turnID: turn) }
                return try await images.analyze(question: "Describe") { _, _, _ in await withCheckedContinuation { continuation = $0 } }
            }
            for _ in 0..<100 { if continuation != nil { break }; try await Task.sleep(for: .milliseconds(5)) }
            let result = try XCTUnwrap(continuation)
            switch transition {
            case "reset": images.reset()
            case "new-turn": begin(images, conversation: conversation, turn: UUID(), image: picture("replacement", bytes: "replacement bytes"), followUp: true)
            default: task.cancel()
            }
            result.resume(returning: "late analysis must not escape")
            do { _ = try await task.value; XCTFail("Late result escaped \(transition)") } catch is CancellationError { }
            XCTAssertEqual(images.hasProviderRequest, transition == "new-turn")
            images.reset()
        }
    }
}

/// Ownership tests that do not involve policy exercise the immutable execution closure directly.
/// Production only obtains it through MCPRuntime approval.
@MainActor private extension CommandImageSession {
    func analyze(question: String, vision: @escaping (ProviderRequest, CommandImageContext, String) async throws -> String) async throws -> String {
        let context = try approvalContext(vision: vision)
        try context.validate()
        return try await XCTUnwrap(context.authorizedHandler)(["question": question])
    }
}
