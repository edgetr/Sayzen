import Foundation
import XCTest
@testable import Sayzen

/// Conversations replayed with a scripted model: what was said, when, and what reaches the model in which turn.
@MainActor final class AssistantConversationTests: XCTestCase {
    final class Host: ConversationHost {
        var turns: [(system: String, messages: [[String: Any]])] = []
        /// The part before the cache marker: the same every turn.
        var stableSystems: [String] = []
        var recorded: [(said: String, reply: String)] = []
        var executed: [(String, [String: Any])] = []
        var ended = 0
        /// Each turn: the tool calls the model makes, then its reply.
        var script: [(calls: [(String, [String: Any])], reply: String)] = []
        var turnDelay: Duration = .zero
        var transcriptionText = ""
        func conversationTranscribe(_ url: URL) async throws -> String { transcriptionText }
        func conversationRespond(system: String, systemContext: String, messages: [[String: Any]], tools: [[String: Any]],
                                 onText: @escaping @MainActor (String) -> Void, onTool: @escaping @MainActor ([String: Any]) -> Void,
                                 execute: @escaping @MainActor (String, [String: Any]) async -> String) async throws -> String {
            turns.append((system + systemContext, messages)); stableSystems.append(system)
            if turnDelay > .zero { try await Task.sleep(for: turnDelay) }
            let step = script.isEmpty ? (calls: [], reply: "OK.") : script.removeFirst()
            for (index, call) in step.calls.enumerated() {
                onTool(["id": "\(turns.count)-\(index)", "name": call.0, "input": call.1, "status": "running"])
                let result = await execute(call.0, call.1)
                onTool(["id": "\(turns.count)-\(index)", "name": call.0, "input": call.1, "status": "completed", "result": result])
            }
            return step.reply
        }
        func conversationTools() async -> [[String: Any]] { [["name": "mcp__sayzen__agent_task"]] }
        func conversationExecute(name: String, arguments: [String: Any], conversation: UUID, turn: UUID) async -> String {
            executed.append((name, arguments))
            return name == "mcp__sayzen__agent_task" ? "{\"taskId\":\"t\(executed.count)\"}" : "{}"
        }
        func conversationContext(conversation: UUID) -> String { "Tasks: none." }
        func conversationRecord(conversation: UUID, said: String, reply: String, error: String?, audio: [Float], tools: [[String: Any]]) { recorded.append((said, reply)) }
        func conversationChanged() {}
        func conversationEnded() { ended += 1 }
    }

    private let quick = AssistantConversation.Timing(settle: .milliseconds(150), silence: .seconds(30), linger: .seconds(30))

    /// A host that hears from memory is given the samples, and no file is made for what was said.
    final class MemoryHost: ConversationHost {
        var heardSamples: [Int] = [], files = 0, turns = 0
        func conversationTranscribe(_ url: URL) async throws -> String { files += 1; return "" }
        func conversationTranscribe(samples: [Float]) async throws -> String { heardSamples.append(samples.count); return "What's on my calendar?" }
        func conversationRespond(system: String, systemContext: String, messages: [[String: Any]], tools: [[String: Any]],
                                 onText: @escaping @MainActor (String) -> Void, onTool: @escaping @MainActor ([String: Any]) -> Void,
                                 execute: @escaping @MainActor (String, [String: Any]) async -> String) async throws -> String { turns += 1; return "OK." }
        func conversationTools() async -> [[String: Any]] { [] }
        func conversationExecute(name: String, arguments: [String: Any], conversation: UUID, turn: UUID) async -> String { "{}" }
        func conversationContext(conversation: UUID) -> String { "" }
        func conversationRecord(conversation: UUID, said: String, reply: String, error: String?, audio: [Float], tools: [[String: Any]]) {}
        func conversationChanged() {}
        func conversationEnded() {}
    }

    func testWhatIsSaidIsHeardFromMemoryNotFromAFile() async throws {
        let host = MemoryHost()
        let conversation = AssistantConversation(host: host, timing: quick, listens: false)
        let before = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?.filter(HeardSpeechFiles.isOne) ?? [])
        conversation.speechStarted()
        conversation.receive(.init(samples: Array(repeating: 0.1, count: 16_000), start: 0, end: 1))
        await waitUntil(host.turns == 1)
        XCTAssertEqual(host.heardSamples, [16_000])
        XCTAssertEqual(host.files, 0)
        let after = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?.filter(HeardSpeechFiles.isOne) ?? [])
        XCTAssertEqual(after, before, "nothing was written for it")
        conversation.dismiss()
    }

    func testOwnSpokenStopIsIgnoredWithoutAnIsolatedHeadsetInput() async throws {
        let host = Host(); host.transcriptionText = "Stop."
        let conversation = AssistantConversation(host: host, timing: quick, listens: false)
        conversation.ignoresSpeech = { true }
        conversation.speechStarted()
        conversation.receive(.init(samples: Array(repeating: 0.1, count: 16_000), start: 0, end: 1))
        await waitUntil(conversation.heard.isEmpty)
        XCTAssertTrue(conversation.isListening)
        XCTAssertTrue(host.turns.isEmpty)
        conversation.dismiss()
    }

    func testAnIsolatedHeadsetCanInterruptSpeechWithStop() async throws {
        let host = Host(); host.transcriptionText = "Stop."
        let conversation = AssistantConversation(host: host, timing: quick, listens: false)
        var interrupted = false
        conversation.ignoresSpeech = { true }
        conversation.allowsSpeechInterruption = { true }
        conversation.onSpokenStop = { interrupted = true }
        conversation.speechStarted()
        conversation.receive(.init(samples: Array(repeating: 0.1, count: 16_000), start: 0, end: 1))
        await waitUntil(!conversation.isListening)
        XCTAssertTrue(interrupted)
        XCTAssertFalse(conversation.isListening)
        XCTAssertTrue(host.turns.isEmpty)
        conversation.dismiss()
    }

    private func waitUntil(_ condition: @autoclosure () -> Bool, timeout: Double = 3) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }
    private func lastUser(_ host: Host) -> String { host.turns.last?.messages.last?["content"] as? String ?? "" }

    func testTaskRoutingNotesDoNotBecomeAssistantProseInLaterPrompts() async {
        let host = Host()
        host.script = [(calls: [(AssistantTasks.name, ["op": "start", "title": "Draft"])], reply: "I'll draft it."), (calls: [], reply: "Sure.")]
        let conversation = AssistantConversation(host: host, timing: quick, listens: false)
        try? await conversation.start(selection: .system)
        conversation.receive(text: "Draft an announcement.")
        await waitUntil(host.recorded.count == 1)
        conversation.receive(text: "Make it Turkish.")
        await waitUntil(host.turns.count == 2)
        XCTAssertEqual(host.turns[1].messages[1]["content"] as? String, "I'll draft it.")
        conversation.dismiss()
    }

    func testTheVolplaneMonologueReachesTheModelWhole() async {
        let host = Host(), conversation = AssistantConversation(host: host, timing: quick, listens: false)
        try? await conversation.start(selection: .system)
        let said = ["Can you do some work in Sayzen and some work in Volplane?", "And I think Edgetr requires some changes.",
                    "I'm not sure about Volplane.", "Let's rework the changes in Volplane.", "Don't do it.", "Yeah I think these are enough."]
        for (index, sentence) in said.enumerated() {
            conversation.receive(text: sentence)
            if index < said.count - 1 { conversation.speechStarted(); try? await Task.sleep(for: .milliseconds(40)) }
        }
        await waitUntil(host.turns.count == 1)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(host.turns.count, 1)
        XCTAssertEqual(lastUser(host), said.joined(separator: " "))
        XCTAssertTrue(host.turns[0].system.contains("Tasks: none."), "each turn carries the tasks' state")
        XCTAssertEqual(host.stableSystems.first, AssistantConversation.system(for: .voice), "the tasks' state comes after the cached instructions")
    }

    func testWhatIsSaidDuringAReplyGoesInTheNextTurnWithTheEarlierOne() async {
        let host = Host(); host.turnDelay = .milliseconds(300)
        host.script = [(calls: [("mcp__sayzen__agent_task", ["op": "start", "project": "Sayzen", "title": "Fix the island"])], reply: "Started it."), (calls: [], reply: "Sure.")]
        let conversation = AssistantConversation(host: host, timing: quick, listens: false)
        try? await conversation.start(selection: .system)
        conversation.receive(text: "Fix the island in Sayzen.")
        await waitUntil(host.turns.count == 1)
        conversation.receive(text: "Also check the website.")
        await waitUntil(host.turns.count == 2, timeout: 4)
        XCTAssertEqual(host.turns.count, 2)
        let messages = host.turns[1].messages
        XCTAssertEqual(messages.count, 3, "the earlier thought and its answer, then the new one")
        XCTAssertTrue((messages[1]["content"] as? String ?? "").contains("agent_task start \"Fix the island\" in Sayzen task t1"), "what the turn did is remembered")
        XCTAssertEqual(messages[2]["content"] as? String, "Also check the website.")
        await waitUntil(host.recorded.count == 2)
        XCTAssertEqual(host.recorded.map(\.said), ["Fix the island in Sayzen.", "Also check the website."])
    }

    func testSayingYouAreDoneStopsListeningAfterTheLastThought() async {
        let host = Host(); host.turnDelay = .milliseconds(200)
        let conversation = AssistantConversation(host: host, timing: quick, listens: false)
        try? await conversation.start(selection: .system)
        conversation.receive(text: "Play some music.")
        await waitUntil(host.turns.count == 1)
        conversation.receive(text: "That's all, thanks!")
        XCTAssertFalse(conversation.isListening, "listening stops at once")
        await waitUntil(conversation.phase == .ended)
        XCTAssertEqual(conversation.phase, .ended)
        XCTAssertEqual(host.turns.count, 1, "\"that's all\" is not sent as a request")
        XCTAssertEqual(host.ended, 1)
    }

    func testAFinalEnterSendsWhatCameBeforeAndStopsListening() async {
        let host = Host(), conversation = AssistantConversation(host: host, timing: quick, listens: false)
        try? await conversation.start(selection: .system)
        conversation.receive(text: "What time is it, enter.")
        XCTAssertFalse(conversation.isListening, "like letting go of the key")
        await waitUntil(conversation.phase == .ended)
        XCTAssertEqual(lastUser(host), "What time is it.")
    }

    func testTheModelCanEndTheConversation() async {
        let host = Host(); host.script = [(calls: [("end_conversation", [:])], reply: "Done. Sayzen is still being worked on.")]
        let conversation = AssistantConversation(host: host, timing: quick, listens: false)
        try? await conversation.start(selection: .system)
        conversation.receive(text: "Okay, I think we're good for today.")
        await waitUntil(conversation.phase == .ended)
        XCTAssertEqual(conversation.phase, .ended)
        XCTAssertEqual(conversation.reply, "Done. Sayzen is still being worked on.")
        XCTAssertTrue(host.executed.isEmpty, "ending is the conversation's own tool")
    }

    func testStopPhrasesAndWhisperPhantomsCountOnlyOnTheirOwn() {
        for said in ["That's all.", "We're done!", "Okay, that's all, thanks!"] { XCTAssertTrue(StopPhrase.matches(said), said) }
        for said in ["That's all I need for the email", "Stop the Volplane task"] { XCTAssertFalse(StopPhrase.matches(said), said) }
        XCTAssertTrue(AssistantConversation.isNoise("Thank you.", seconds: 0.6))
        XCTAssertFalse(AssistantConversation.isNoise("Thank you.", seconds: 2))
        XCTAssertFalse(AssistantConversation.isNoise("Open Safari", seconds: 0.6))
    }
}

/// What the review found: a cough mid-conversation, noise right before Esc, and Close with things still pending.
@MainActor final class AssistantConversationEdgeTests: XCTestCase {
    private func started(settle: Duration = .milliseconds(100), silence: Duration = .milliseconds(400)) async -> (AssistantConversationTests.Host, AssistantConversation) {
        let host = AssistantConversationTests.Host()
        let conversation = AssistantConversation(host: host, timing: .init(settle: settle, silence: silence, linger: .seconds(30)), listens: false)
        try? await conversation.start(selection: .system)
        return (host, conversation)
    }
    private func waitUntil(_ condition: @autoclosure () -> Bool, timeout: Double = 3) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testACoughDoesNotHoldTheRequestOrTheMicrophone() async {
        let (host, conversation) = await started()
        conversation.receive(text: "Fix the login bug in Sayzen.")
        conversation.speechStarted()          // a cough begins like speech…
        conversation.speechDiscarded()        // …and is dropped as too short
        await waitUntil(host.turns.count == 1)
        XCTAssertEqual(host.turns.count, 1, "the request still goes")
        await waitUntil(conversation.phase == .ended, timeout: 3)
        XCTAssertEqual(conversation.phase, .ended, "and quiet still ends the conversation")
    }

    func testNoiseJustBeforeStoppingStillEnds() async {
        let (_, conversation) = await started()
        conversation.receive(text: "um")      // Whisper's noise, dropped
        conversation.end()
        await waitUntil(conversation.phase == .ended)
        XCTAssertEqual(conversation.phase, .ended)
        conversation.end()
        XCTAssertTrue(conversation.dismissed)
    }

    func testClosingDropsWhatWasStillWaiting() async {
        let (host, conversation) = await started(settle: .milliseconds(300), silence: .seconds(30))
        conversation.receive(text: "Delete the old branches.")
        conversation.dismiss()
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(host.turns.isEmpty, "nothing is sent after Close")
    }

    func testWhatIsSaidAfterThatsAllIsNotSent() async {
        let (host, conversation) = await started()
        conversation.receive(text: "That's all.")
        await waitUntil(conversation.phase == .ended)
        XCTAssertTrue(host.turns.isEmpty)
    }
}

/// "Hey Sayzen", however Whisper writes it, and what follows it.
final class WakePhraseTests: XCTestCase {
    func testTheNameIsHeardInItsUsualSpellingsAndWhatFollowsIsTheFirstThought() {
        for heard in ["Hey Sayzen", "Hey, Sayzen!", "hey saizen", "Hey say zen", "Okay Sayzen", "Hey Sazen"] {
            XCTAssertEqual(WakePhrase.remainder(after: heard), "", heard)
        }
        XCTAssertEqual(WakePhrase.remainder(after: "Hey Sayzen, how is the Volplane task going?"), "how is the Volplane task going")
        for heard in ["Hey Siri", "Hey, Jason", "Hey sister", "Say zen", "Hey season of the year", "Sayzen is great", "They said zen"] {
            XCTAssertNil(WakePhrase.remainder(after: heard), heard)
        }
    }
}

/// Speech that waited in a temporary file when Sayzen was stopped short doesn't stay on disk.
final class HeardSpeechFilesTests: XCTestCase {
    func testDictationRetryAndConversionLeftoversGo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let removed = ["sayzen-\(UUID()).wav", "sayzen-aac-\(UUID()).m4a", "sayzen-retry-\(UUID()).wav", "sayzen-retry-\(UUID()).m4a"]
        let kept = ["sayzen-notes.wav", "sayzen-meeting-\(UUID()).sealed", "sayzen-aac-notes.m4a", "sayzen-\(UUID()).txt", "other.wav"]
        for name in removed + kept { try Data([1, 2]).write(to: folder.appendingPathComponent(name)) }
        XCTAssertEqual(HeardSpeechFiles.removeLeftovers(in: folder), 0)
        XCTAssertEqual(HeardSpeechFiles.removeLeftovers(in: folder, now: Date().addingTimeInterval(120)), 4)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), Set(kept))
    }

    func testLeftoversOfEarlierLaunchesGoAndWhatIsInUseStays() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-heard-cleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = ["sayzen-wake-\(UUID().uuidString).wav", "sayzen-said-\(UUID().uuidString).wav"]
        let kept = ["sayzen-said-notes.txt", "sayzen-meeting-\(UUID().uuidString).wav", "other.wav"]
        for name in old + kept { try Data([1, 2]).write(to: folder.appendingPathComponent(name)) }
        XCTAssertEqual(HeardSpeechFiles.removeLeftovers(in: folder), 0, "written a moment ago: it may be in use")
        XCTAssertEqual(HeardSpeechFiles.removeLeftovers(in: folder, now: Date().addingTimeInterval(120)), 2)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), Set(kept))
    }
}
