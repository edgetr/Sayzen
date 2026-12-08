import XCTest
@testable import Sayzen
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Where the time of an on-device cleanup goes, asked of Apple's model itself: does it matter which session answers
/// after the key press prepared one, and can a long dictation's pieces be cleaned at once? The ways are run in turns,
/// several rounds each, so that whatever else the Mac is doing weighs on all of them alike. Needs Apple Intelligence;
/// skipped unless SAYZEN_ON_DEVICE_EVAL=latency.
final class OnDeviceCleanupLatencyTests: XCTestCase {
    func testWhichSessionAnswersAndWhetherPiecesCanGoTogether() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SAYZEN_ON_DEVICE_EVAL"] == "latency", "Set SAYZEN_ON_DEVICE_EVAL=latency to time the on-device model.")
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { throw XCTSkip("needs macOS 26") }
        try XCTSkipUnless(OnDeviceModel.system.availability().available, "Apple Intelligence is not available here")
        func model() -> SystemLanguageModel { SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations) }
        let instructions = OnDeviceCleanupPrompt.instructions(look: CleanupLook(), vocabulary: [], snippets: [])
        let inputs = [
            "I'll be there in about ten minutes so go ahead and start without me",
            "So um I was thinking that uh we could maybe move the meeting to Thursday because like Sarah is out on Wednesday and uh you know the client wants everyone there",
            "The doctor switched me from sertraline to escitalopram ten milligrams and said I should stop the ibuprofen while I'm on warfarin",
        ]
        func options(_ text: String) -> GenerationOptions { GenerationOptions(samplingMode: .greedy, maximumResponseTokens: text.count / 3 * 2 + 64) }
        func timed(_ body: () async throws -> String) async throws -> (Double, String) {
            let started = ContinuousClock.now
            let text = try await body()
            let elapsed = ContinuousClock.now - started
            return (Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15, text)
        }
        let ways: [(String, (String) async throws -> (Double, String))] = [
            ("another session prepared, a new one answers", { text in
                let prepared = LanguageModelSession(model: model(), instructions: instructions); prepared.prewarm()
                try await Task.sleep(for: .milliseconds(1_500))
                return try await timed { try await LanguageModelSession(model: model(), instructions: instructions).respond(to: OnDeviceCleanup.prompt(text), options: options(text)).content }
            }),
            ("the prepared session answers", { text in
                let prepared = LanguageModelSession(model: model(), instructions: instructions); prepared.prewarm()
                try await Task.sleep(for: .milliseconds(1_500))
                return try await timed { try await prepared.respond(to: OnDeviceCleanup.prompt(text), options: options(text)).content }
            }),
            ("nothing prepared", { text in
                try await Task.sleep(for: .milliseconds(1_500))
                return try await timed { try await LanguageModelSession(model: model(), instructions: instructions).respond(to: OnDeviceCleanup.prompt(text), options: options(text)).content }
            }),
        ]
        var times = [String: [Double]](), replies = [String: Set<String>]()
        for round in 0..<4 {
            for (index, text) in inputs.enumerated() {
                for offset in 0..<ways.count {
                    let (name, run) = ways[(offset + round + index) % ways.count]
                    let (milliseconds, reply) = try await run(text)
                    times[name, default: []].append(milliseconds)
                    replies[text, default: []].insert(reply)
                }
            }
        }
        func median(_ values: [Double]) -> Double { let sorted = values.sorted(); return sorted[sorted.count / 2] }
        for (name, _) in ways { print(String(format: "LATENCY %@: median %.0f ms over %d", name, median(times[name] ?? [0]), times[name]?.count ?? 0)) }
        print("LATENCY the same words whichever session answered: \(replies.values.allSatisfy { $0.count == 1 })")

        // A long dictation: its pieces one after another, as now, or all at once.
        let long = OnDeviceCleanupEvalTests.long
        let pieces = OnDeviceCleanup.split(long, maximumTokens: 240, tokens: { Int((Double($0.count) / 3.2).rounded(.up)) })
        func clean(_ piece: String) async throws -> String {
            try await LanguageModelSession(model: model(), instructions: instructions).respond(to: OnDeviceCleanup.prompt(piece), options: options(piece)).content
        }
        var inTurn: [Double] = [], together: [Double] = [], same = true
        for _ in 0..<2 {
            var first: [String] = []
            let (serial, _) = try await timed { for piece in pieces { first.append(try await clean(piece)) }; return "" }
            var second = [String](repeating: "", count: pieces.count)
            let (parallel, _) = try await timed {
                try await withThrowingTaskGroup(of: (Int, String).self) { group in
                    for (index, piece) in pieces.enumerated() { group.addTask { (index, try await clean(piece)) } }
                    for try await (index, reply) in group { second[index] = reply }
                }
                return ""
            }
            inTurn.append(serial); together.append(parallel); same = same && first == second
        }
        print(String(format: "LATENCY %d pieces in turn: %.0f ms; together: %.0f ms; the same words: %@", pieces.count, median(inTurn), median(together), "\(same)"))
        #else
        throw XCTSkip("no FoundationModels in this SDK")
        #endif
    }
}
