import Foundation
import XCTest
@testable import Sayzen

/// What a finished tool round leaves for later turns: bounded, without binary or private data, and pairable on any provider.
final class CommandToolContextTests: XCTestCase {
    func testRoundsKeepIDsAndArgumentBytesAndPairOnEveryProviderWithoutPrivateThinking() throws {
        var context = CommandToolContext()
        context.append(round: [call("a", arguments: " { \"q\" : \"☕\" } "), call("b")])
        XCTAssertEqual(context.rounds[0].calls[0].arguments, " { \"q\" : \"☕\" } ")
        XCTAssertEqual(try JSONDecoder().decode(CommandToolContext.self, from: JSONEncoder().encode(context)), context)
        let wire = try CommandToolContext.anthropicMessages(context.messages + [["role": "assistant", "content": "Answer"]])
        XCTAssertEqual(wire.count, 3)
        XCTAssertEqual((wire[0]["content"] as? [[String: Any]])?.map { $0["id"] as? String }, ["a", "b"])
        XCTAssertEqual((wire[1]["content"] as? [[String: Any]])?.map { $0["tool_use_id"] as? String }, ["a", "b"])
        XCTAssertThrowsError(try CommandToolContext.canonicalMessages([context.messages[1]]), "a result without its call")
        XCTAssertThrowsError(try CommandToolContext.canonicalMessages([context.messages[0]]), "a call without its results")
        XCTAssertThrowsError(try CommandToolContext.canonicalMessages([["role": "assistant", "content": [["type": "thinking", "thinking": "private", "signature": "private"]]]]))
    }

    func testArgumentsAreKeptUpTo1000ScalarsThenReducedOrDropped() throws {
        var context = CommandToolContext()
        let exact = "{\"q\":\"" + String(repeating: "z", count: 992) + "\"}"
        let long = String(repeating: "👩", count: 1100)
        context.append(round: [call("exact", arguments: exact), call("reduce", arguments: "{\"q\":\"" + String(repeating: "z", count: 993) + "\"}"), call("invalid", arguments: "[]")])
        XCTAssertEqual(context.rounds[0].calls[0].arguments, exact)
        let reduced = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(context.rounds[0].calls[1].arguments.utf8)) as? [String: String])
        XCTAssertEqual(reduced["q"], String(repeating: "z", count: 200) + "...")
        XCTAssertEqual(context.rounds[0].calls[2].arguments, "{}")
        var nested = CommandToolContext()
        nested.append(round: [call("nested", arguments: CommandToolContext.json(["array": [["keepKey": long]]]))])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(nested.rounds[0].calls[0].arguments.utf8)) as? [String: Any])
        XCTAssertEqual((object["array"] as? [[String: String]])?.first?["keepKey"], String(repeating: "👩", count: 200) + "...")
    }

    func testTheBudgetIsChargedToArgumentsBeforeResultsAndKeepsBothEndsOfALongResult() {
        var context = CommandToolContext()
        let args = "{\"q\":\"" + String(repeating: "x", count: 992) + "\"}"
        context.append(round: [call("a", arguments: args), call("b", arguments: args), call("c", arguments: args), call("d", arguments: args)])
        XCTAssertTrue(context.rounds[0].calls.allSatisfy { $0.arguments == args && $0.result == CommandToolContext.resultOmitted })
        context.append(round: [call("e")])
        XCTAssertEqual(context.rounds[1].calls[0].arguments, "{}")
        var results = CommandToolContext()
        results.append(round: [call("a", result: CommandToolContext.json(String(repeating: "😀", count: 5000))), call("b", result: "1")])
        let first = results.rounds[0].calls[0].result
        XCTAssertEqual(first.unicodeScalars.count, 3996) // two {} arguments first
        XCTAssertTrue(first.hasPrefix("\"😀") && first.hasSuffix("😀\"") && first.contains(CommandToolContext.truncationSeparator))
        XCTAssertEqual(results.rounds[0].calls[1].result, CommandToolContext.resultOmitted)
    }

    func testBinaryFieldsAndPrivateResultsAreNotRetained() throws {
        var context = CommandToolContext()
        context.append(round: [call("a", result: #"{"content":[{"type":"image","data":"secretimage"},{"type":"audio","data":"secretaudio"},{"type":"text","data":"keep"}],"nested":{"blob":"secretblob","blobNumber":2}}"#)])
        let text = context.rounds[0].calls[0].result
        XCTAssertFalse(text.contains("secret")); XCTAssertTrue(text.contains("keep"))
        XCTAssertEqual(text.components(separatedBy: "[omitted]").count - 1, 3)

        var known = CommandToolContext()
        known.append(round: [call("image", name: "mcp__sayzen__analyze_image", arguments: #"{"question":"private"}"#, result: #"{"status":"success","data":"private"}"#),
                             call("clipboard", name: "mcp__system__clipboard_history", arguments: #"{"limit":5,"query":"private"}"#, result: #"{"status":"ok","items":["private","content"]}"#),
                             call("local", name: "mcp__system__clipboard_history", result: #"[{"type":"text","text":"owned private fixture"},{"type":"image","data":"owned fixture"}]"#),
                             call("custom", name: "mcp__custom__clipboard_history", result: #"{"items":["actual"]}"#)])
        XCTAssertEqual(known.rounds[0].calls[0].result, #"{"status":"success"}"#)
        XCTAssertEqual(known.rounds[0].calls[1].arguments, #"{"limit":5}"#)
        XCTAssertEqual(known.rounds[0].calls[2].result, #"{"itemCount":2,"status":"success"}"#)
        XCTAssertTrue(known.rounds[0].calls[3].result.contains("actual"), "another server's tool keeps its result")
        XCTAssertFalse(CommandToolContext.json(known.messages).contains("private"))
    }

    func testImageResultsNeverInferSuccessFromExternalOrFailureShapes() {
        var context = CommandToolContext()
        let shape = #"{"description":"owned","image_identity":"owned"}"#
        context.append(round: [call("external", name: "mcp__external__analyze_image", result: shape),
                               call("no-image", name: "mcp__sayzen__analyze_image", result: #"{"code":"no_image","message":"No picture"}"#),
                               call("source-error", name: "mcp__sayzen__analyze_image", result: #"{"description":"owned","image_identity":"owned","status":"error"}"#),
                               CommandToolCall(id: "failed", name: "mcp__sayzen__analyze_image", argumentsJSON: "{}", resultJSON: shape, isError: true)])
        XCTAssertTrue(context.rounds[0].calls.allSatisfy { $0.result == #"{"status":"error"}"# })
    }

    private func call(_ id: String, name: String = "mcp__fixture__lookup", arguments: String = "{}", result: String = "1") -> CommandToolCall {
        CommandToolCall(id: id, name: name, argumentsJSON: arguments, resultJSON: result)
    }
}

/// Which earlier turns replay their tool rounds: the latest two answers, or the latest one that carried captured context.
final class CommandToolConversationTests: XCTestCase {
    func testOnlyTheLatestTwoAnswersReplayTheirToolRoundsInOrder() {
        let turns = [turn("old", tools: true), turn("middle", tools: true), turn("blank", answer: " \n", tools: true)]
        let messages = CommandConversationContext.messages(priorTurns: turns, currentContent: [["type": "text", "text": "next"]])
        XCTAssertEqual(toolIDs(messages), ["middle", "blank"], "a whitespace answer still counts as a turn")
        XCTAssertEqual(messages[1]["content"] as? String, "answer old", "older answers keep their words")
        var tools = CommandToolContext()
        tools.append(round: [.init(id: "a", name: "first", argumentsJSON: "{}", resultJSON: "1"), .init(id: "b", name: "second", argumentsJSON: "{}", resultJSON: "2")])
        tools.append(round: [.init(id: "c", name: "third", argumentsJSON: "{}", resultJSON: "3")])
        let ordered = CommandConversationContext.messages(priorTurns: [CommandConversationTurn(question: "Q", answer: "A", toolContext: tools)], currentContent: [])
        XCTAssertEqual(ordered.map { $0["role"] as? String }, ["user", "assistant", "tool", "tool", "assistant", "tool", "assistant", "user"], "rounds precede the answer")
    }

    func testTheLatestContextTurnSurvivesOrdinaryAnswersButAnEarlierOneDoesNot() {
        let turns = [turn("old-mark", tools: true, marked: true), turn("latest-mark", tools: true, marked: true), turn("plain-a"), turn("plain-b")]
        XCTAssertEqual(toolIDs(CommandConversationContext.messages(priorTurns: turns, currentContent: [])), ["latest-mark"])
        let pruned = CommandConversationContext.appending(turn("new-mark", tools: true, marked: true), to: [turn("first", tools: true, marked: true), turn("second", tools: true), turn("third")])
        XCTAssertEqual(toolIDs(CommandConversationContext.messages(priorTurns: pruned, currentContent: [])), ["new-mark"])
    }

    func testACancelledApprovalAgesOldRoundsWithoutLosingTheirWords() {
        let cancelled = CommandConversationTurn(question: "cancelled request", answer: PendingApprovalRefinementContext.explanation)
        let after = CommandConversationContext.appending(cancelled, to: [turn("one", tools: true), turn("two", tools: true)])
        let messages = CommandConversationContext.messages(priorTurns: after, currentContent: [])
        XCTAssertEqual(toolIDs(messages), ["two"])
        XCTAssertEqual(messages[1]["content"] as? String, "answer one")
    }

    private func turn(_ id: String, answer: String? = nil, tools: Bool = false, marked: Bool = false) -> CommandConversationTurn {
        var context = CommandToolContext()
        if tools { context.append(round: [.init(id: id, name: "lookup", argumentsJSON: "{}", resultJSON: "{\"fact\":1}")]) }
        return .init(question: "question \(id)", answer: answer ?? "answer \(id)", toolContext: context, contextPresent: marked)
    }
    private func toolIDs(_ messages: [[String: Any]]) -> [String] { messages.compactMap { $0["tool_call_id"] as? String } }
}
