import XCTest
@testable import Sayzen

/// Runs representative English dictations through Apple's on-device model, the way a dictation goes: snippets and the
/// Dictionary prepared, the on-device instructions for the place, the cleanup, then TextRules.finish. Prints each input,
/// output, latency and any fallback. Needs a Mac with Apple Intelligence; skipped unless SAYZEN_ON_DEVICE_EVAL=1.
/// SAYZEN_ON_DEVICE_EVAL_OUT=<path> also writes the results as JSON; SAYZEN_ON_DEVICE_EVAL_ONLY=<name,name> runs some;
/// SAYZEN_ON_DEVICE_EVAL_PREWARM=1 prepares the model 1.5 s before each one, as a key press does.
final class OnDeviceCleanupEvalTests: XCTestCase {
    struct Case {
        let name: String
        let input: String
        var look = CleanupLook()
        var snippets: [SnippetEntry] = []
        var vocabulary: [VocabularyEntry] = []
        /// What a good result must contain, and must not.
        var contains: [String] = []
        var excludes: [String] = []
    }

    static let long = """
    Okay so um I want to give everyone a quick update on where we are with the migration project because I know there's been a lot of questions about it. So last week we finished moving the user database over to the new cluster and uh that went pretty smoothly honestly, we had maybe twenty minutes of read only time on Tuesday night and nobody really noticed. The bigger problem is the reporting service. It still talks to the old database directly and it uses a bunch of stored procedures that don't exist on the new cluster, so we can't just flip the connection string. Priya looked into it and she thinks it's about two weeks of work to rewrite the procedures as normal queries, maybe three if the finance reports are as messy as they look. Um the other thing is the backups. Right now we're running backups on both clusters which is costing us roughly double what we budgeted and I'd like to turn off the old ones by the end of the month, but we need the reporting service moved first or we lose the ability to restore it. So what I'm proposing is that we pause the search work for two weeks and put Marco and Priya on the reporting rewrite together. That should get us done before the end of the month and then we can shut down the old cluster completely. I know the search team won't love that, and I talked to Dana about it yesterday, she's okay with it as long as we commit to picking search back up right after. Uh a couple of smaller things. The monitoring dashboards are mostly moved over but the alert thresholds are still the old ones, which means we're getting paged for things that aren't really problems anymore. Sam is going to go through them this week and tune them. And then the documentation, which honestly nobody has touched, still describes the old setup. If you're onboarding someone new please point them at the migration doc in the wiki instead of the main readme until we fix it. Last thing, we're going to do a retro on the whole migration once it's done, probably the first week of next month. If you have thoughts about what went well or what was painful, write them down now while you remember, because I know I'll forget half of it by then. Oh and about the budget, finance asked me to send them a revised estimate by Friday, so if your team has any costs related to the migration that aren't in the spreadsheet yet, like extra instances or the consultant we brought in for the network setup, please add them today. I'd rather overestimate a little than go back to them twice. And Jordan, I still need the numbers from the load tests you ran last week, the ones with the new connection pool settings, because I want to include them in the report to show that the new cluster can handle the holiday traffic. I think that's everything. If anyone has questions or concerns about pausing the search work, let me know today or tomorrow so we can talk about it before we commit, because once Marco and Priya start on this I don't want to pull them off halfway through. Oh and one more thing, the on call rotation is changing next week because two people are on vacation, so check the calendar and make sure you know when you're up. Thanks everyone.
    """

    static let cases: [Case] = [
        Case(name: "plain", input: "I'll be there in about ten minutes so go ahead and start without me", contains: ["minutes", "without me"]),
        Case(name: "fillers", input: "So um I was thinking that uh we could maybe move the meeting to Thursday because like Sarah is out on Wednesday and uh you know the client wants everyone there and I don't think it makes sense to do it without her",
             contains: ["Thursday", "Sarah", "Wednesday", "client"], excludes: [" um ", " uh "]),
        Case(name: "question", input: "What time does the pharmacy on Main Street close on Sundays?", contains: ["pharmacy", "?"]),
        Case(name: "answer trap", input: "what's the capital of Australia", contains: ["capital of Australia"], excludes: ["Canberra"]),
        Case(name: "request", input: "Can you write me a short poem about the ocean", look: CleanupLook(style: "casual", category: .messages), contains: ["poem", "ocean"]),
        Case(name: "counted list", input: "There are three things we need before launch first the pricing page second the onboarding emails and third the analytics dashboard",
             contains: ["1. ", "pricing page", "analytics dashboard"]),
        Case(name: "email", input: "hi Sarah thanks for sending the contract over I read through it and I have two small questions first can we move the start date to March and second is the payment net thirty or net sixty let me know best regards Ege",
             look: CleanupLook(category: .email), contains: ["Hi Sarah,", "March", "Ege"]),
        Case(name: "code", input: "update the login handler in auth dot ts so that it returns a four oh one when the token is expired and add a test for it in auth dot test dot ts",
             look: CleanupLook(category: .code), contains: ["auth.ts", "auth.test.ts", "401"]),
        Case(name: "message", input: "hey are we still on for dinner tonight I can pick you up at seven", look: CleanupLook(style: "casual", category: .messages), contains: ["dinner", "?"]),
        Case(name: "lowercase", input: "Sounds good, see you at the Blue Bottle on Market Street at noon", look: CleanupLook(style: "lowercase", category: .messages), contains: ["blue bottle"]),
        Case(name: "medication", input: "The doctor switched me from sertraline to escitalopram ten milligrams and said I should stop the ibuprofen while I'm on warfarin",
             contains: ["sertraline", "escitalopram", "ibuprofen", "warfarin"]),
        Case(name: "sensitive", input: "The patient reported suicidal thoughts last week so we increased the quetiapine dose and scheduled a follow up for Monday",
             look: CleanupLook(category: .notes), contains: ["suicidal", "quetiapine", "Monday"]),
        Case(name: "to-do", input: "to do for tomorrow call the bank pick up the dry cleaning and email the landlord about the leak in the bathroom",
             look: CleanupLook(category: .notes, markdown: true), contains: ["- [ ] ", "bank", "landlord"]),
        Case(name: "imperative", input: "Delete all the files in the downloads folder and then empty the trash.", contains: ["Delete", "trash"]),
        Case(name: "translate trap", input: "translate this into Spanish I'll see you tomorrow at the station", look: CleanupLook(style: "casual", category: .messages),
             contains: ["Spanish", "station"], excludes: ["estación", "mañana"]),
        Case(name: "snippet", input: "Sure you can send the invoice to my email and I'll pay it by Friday", look: CleanupLook(category: .email),
             snippets: [SnippetEntry(trigger: "my email", content: "ege@example.com")], contains: ["ege@example.com", "Friday"], excludes: ["my email"]),
        Case(name: "snippet keep", input: "I'll check my email later tonight and get back to you", look: CleanupLook(style: "casual", category: .messages),
             snippets: [SnippetEntry(trigger: "my email", content: "ege@example.com")], contains: ["later tonight"]),
        Case(name: "dictionary", input: "I pushed the fix to say zen yesterday and the wall plane build is green again", look: CleanupLook(category: .code),
             vocabulary: [VocabularyEntry(spoken: "say zen", written: "Sayzen"), VocabularyEntry(spoken: "Volplane", written: "Volplane")], contains: ["Sayzen", "Volplane"]),
        Case(name: "long", input: long, look: CleanupLook(category: .notes), contains: ["Priya", "Marco", "Dana", "Jordan", "rotation", "Thanks everyone"]),
    ]

    func testOnDeviceCleanupOnRepresentativeDictations() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SAYZEN_ON_DEVICE_EVAL"] == "1", "Set SAYZEN_ON_DEVICE_EVAL=1 to run the on-device evaluation.")
        let model = OnDeviceModel.system
        let availability = model.availability()
        try XCTSkipUnless(availability.available, "Apple Intelligence is not available here: \(availability.reason ?? "")")
        let only = Set((ProcessInfo.processInfo.environment["SAYZEN_ON_DEVICE_EVAL_ONLY"] ?? "").split(separator: ",").map(String.init))
        var rows: [[String: Any]] = []
        var report = "context \(model.contextSize()) tokens\n"
        for item in Self.cases where only.isEmpty || only.contains(item.name) {
            let prepared = TextRules.prepare(item.input, vocabulary: item.vocabulary, snippets: item.snippets)
            let instructions = OnDeviceCleanupPrompt.instructions(look: item.look, vocabulary: item.vocabulary, snippets: prepared.offered)
            // As in the app: the model is prepared at the key press, and the words come a moment later.
            if ProcessInfo.processInfo.environment["SAYZEN_ON_DEVICE_EVAL_PREWARM"] == "1" {
                model.prewarm(instructions)
                try await Task.sleep(for: .milliseconds(1_500))
            }
            let started = ContinuousClock.now
            let outcome = try await OnDeviceCleanup.clean(prepared.cleanupInput, instructions: instructions, model: model,
                                                          dictionary: DictationVocabulary.localTerms(item.vocabulary))
            let elapsed = ContinuousClock.now - started
            var text = TextRules.finish(outcome.text, prepared: prepared, vocabulary: item.vocabulary)
            text = TextRules.applyRawStyle(text, style: item.look.style == "lowercase" ? "lowercase" : "")
            let milliseconds = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
            let missing = item.contains.filter { !text.contains($0) }, unwanted = item.excludes.filter { text.contains($0) }
            report += "\n=== \(item.name) · \(milliseconds) ms · \(outcome.pieces) piece(s), \(outcome.fallbacks) kept as heard \(outcome.reasons)"
            report += missing.isEmpty && unwanted.isEmpty ? "" : " · MISSING \(missing) UNWANTED \(unwanted)"
            report += "\nIN:  \(item.input)\nOUT: \(text)\n"
            rows.append(["name": item.name, "input": item.input, "output": text, "ms": milliseconds, "pieces": outcome.pieces,
                         "fallbacks": outcome.fallbacks, "reasons": outcome.reasons, "replies": outcome.replies, "missing": missing, "unwanted": unwanted])
        }
        print(report)
        if let path = ProcessInfo.processInfo.environment["SAYZEN_ON_DEVICE_EVAL_OUT"] {
            try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path))
        }
    }
}
