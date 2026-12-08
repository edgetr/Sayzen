import Foundation

// Meetings, part three: from what was said to a note (docs/NOTES.md, "Meetings"). The transcript is two tracks' turns
// put in order; the note is written by the person's provider when a key is saved, otherwise by Apple's on-device
// model, otherwise it says what would write it. The transcript is kept whatever happens to the summary.

/// One stretch of one person speaking. Times are seconds from the start of the recording.
struct MeetingTurn: Codable, Equatable, Sendable {
    /// "you": the person's microphone. "them": the call's sound.
    var speaker: String
    var start: Double
    var end: Double
    var text: String

    var payload: [String: Any] { ["speaker": speaker, "start": start, "end": end, "text": text] }
    init(speaker: String, start: Double, end: Double, text: String) {
        self.speaker = speaker; self.start = start; self.end = end; self.text = text
    }
    init?(_ value: Any) {
        guard let object = value as? [String: Any], let speaker = object["speaker"] as? String, let text = object["text"] as? String else { return nil }
        self.init(speaker: speaker, start: (object["start"] as? NSNumber)?.doubleValue ?? 0, end: (object["end"] as? NSNumber)?.doubleValue ?? 0, text: text)
    }
}

enum MeetingTranscript {
    /// Turns from both tracks in the order they were said, with each speaker's back-to-back pieces joined (a pause
    /// cut them, not a change of speaker). On a Mac without headphones the microphone also hears the call: a piece of
    /// "you" that is that echo goes (`isEcho`). `envelopes`, beside `turns` when given, are each piece's loudness
    /// (`MeetingEcho.envelope`), which tells the echo from a reply by sound as well as by words.
    static func merge(_ turns: [MeetingTurn], envelopes: [[Float]] = [], joinGap: Double = 2.0) -> [MeetingTurn] {
        let cleaned = turns.enumerated().map { index, turn -> (turn: MeetingTurn, envelope: [Float]?) in
            var turn = turn; turn.text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines); turn.start = rounded(turn.start); turn.end = rounded(max(turn.end, turn.start))
            return (turn, index < envelopes.count ? envelopes[index] : nil)
        }.filter { !$0.turn.text.isEmpty && !isNoise($0.turn.text) }
        let them = cleaned.filter { $0.turn.speaker == "them" }
        let kept = cleaned.filter { mine in
            mine.turn.speaker != "you" || !them.contains { theirs in
                // The moment is checked first: comparing the sound of every pair is what makes a long call slow.
                guard sameMoment(mine.turn, theirs.turn) else { return false }
                let acoustic = mine.envelope.flatMap { a in theirs.envelope.flatMap { b in MeetingEcho.correlation(a, at: mine.turn.start, b, at: theirs.turn.start) } }
                return isEcho(mine.turn, of: theirs.turn, acoustic: acoustic)
            }
        }.map(\.turn)
        let ordered = kept.enumerated().sorted { $0.element.start != $1.element.start ? $0.element.start < $1.element.start : $0.offset < $1.offset }.map(\.element)
        var merged: [MeetingTurn] = []
        for turn in ordered {
            if var last = merged.last, last.speaker == turn.speaker, turn.start - last.end <= joinGap, last.text.count + turn.text.count < 1_200 {
                last.text += " " + turn.text; last.end = max(last.end, turn.end)
                merged[merged.count - 1] = last
            } else { merged.append(turn) }
        }
        return merged
    }

    private static func rounded(_ value: Double) -> Double { (max(0, value) * 100).rounded() / 100 }

    /// What a speech model writes for silence or a sound: "[BLANK_AUDIO]", "(music)", or punctuation alone.
    static func isNoise(_ text: String) -> Bool {
        let bare = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if bare.isEmpty { return true }
        if (text.hasPrefix("[") && text.hasSuffix("]")) || (text.hasPrefix("(") && text.hasSuffix(")")) { return true }
        return false
    }

    private static func sameMoment(_ mine: MeetingTurn, _ theirs: MeetingTurn) -> Bool {
        abs(mine.start - theirs.start) <= 1.0 && mine.end <= theirs.end + 1.0 && mine.end > theirs.start
    }

    /// The microphone hearing the call, and only that: a reply can say nearly the same words a moment later, and
    /// dropping it would lose what the person said. So all of these must hold:
    /// - the same moment: it starts within a second of the call's piece and ends with it;
    /// - the same no's and numbers ("We should not ship on Friday" answers "We should ship on Friday");
    /// - nearly the same words both ways (90% of its words are the call's, 75% of the call's are in it);
    /// - the same sound, when both pieces' loudness is known: the speakers heard again rise and fall with the call
    ///   (`acoustic` at least 0.6); without it, only a near-repeat of three words or more counts.
    static func isEcho(_ mine: MeetingTurn, of theirs: MeetingTurn, acoustic: Double? = nil) -> Bool {
        guard sameMoment(mine, theirs) else { return false }
        guard OnDeviceCleanup.negations(in: mine.text) == OnDeviceCleanup.negations(in: theirs.text),
              OnDeviceCleanup.numbers(in: mine.text, written: false).values == OnDeviceCleanup.numbers(in: theirs.text, written: false).values else { return false }
        let a = words(mine.text), b = words(theirs.text)
        guard !a.isEmpty, !b.isEmpty else { return false }
        let mineSet = Set(a), theirSet = Set(b)
        let precision = Double(a.filter(theirSet.contains).count) / Double(a.count)
        let recall = Double(b.filter(mineSet.contains).count) / Double(b.count)
        guard precision >= 0.9, recall >= 0.75 else { return false }
        if let acoustic { return acoustic >= 0.6 }
        return a.count >= 3
    }

    static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// "[12:05] You: …", one line a turn, for a model or a reader.
    static func text(_ turns: [MeetingTurn], names: (you: String, them: String) = ("You", "Them")) -> String {
        turns.map { "[\(clock($0.start))] \($0.speaker == "you" ? names.you : names.them): \($0.text)" }.joined(separator: "\n")
    }

    /// 0:42, 12:05, 1:02:07.
    static func clock(_ seconds: Double) -> String {
        let total = Int(max(0, seconds)), hours = total / 3600, minutes = (total % 3600) / 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

    /// The transcript in pieces of at most `limit` characters, cut between turns (a turn longer than that is cut
    /// between words).
    static func pieces(_ turns: [MeetingTurn], limit: Int) -> [String] {
        var pieces: [String] = [], current = ""
        for line in text(turns).components(separatedBy: "\n") {
            var line = line
            while line.count > limit {
                let cut = line.prefix(limit).lastIndex(of: " ") ?? line.index(line.startIndex, offsetBy: limit)
                if !current.isEmpty { pieces.append(current); current = "" }
                pieces.append(String(line[..<cut])); line = String(line[cut...]).trimmingCharacters(in: .whitespaces)
            }
            if !current.isEmpty, current.count + line.count + 1 > limit { pieces.append(current); current = "" }
            current = current.isEmpty ? line : current + "\n" + line
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }
}

/// The sound side of telling the microphone's echo of the call from a reply.
enum MeetingEcho {
    /// Samples in 10 ms at 16 kHz.
    static let frame = 160

    /// A piece's loudness every 10 ms (root mean square): a few hundred numbers a piece, kept in place of its audio.
    static func envelope(_ samples: [Float]) -> [Float] {
        stride(from: 0, to: samples.count, by: frame).map { start in
            let end = min(samples.count, start + frame)
            var sum: Float = 0
            for index in start..<end { sum += samples[index] * samples[index] }
            return (sum / Float(max(1, end - start))).squareRoot()
        }
    }

    /// How alike two pieces' loudness is over the time they share, at the best lag of the microphone behind the call
    /// (-0.2 to +0.8 s): near 1 for the speakers heard again, low for someone else speaking. nil when they share less
    /// than half a second or one of them doesn't vary.
    static func correlation(_ mine: [Float], at mineStart: Double, _ theirs: [Float], at theirsStart: Double) -> Double? {
        let shift = Int(((mineStart - theirsStart) * 100).rounded())
        var best: Double?
        for lag in -20...80 {
            var pairs: [(Double, Double)] = []
            for index in mine.indices {
                let other = index + shift - lag
                if other >= 0, other < theirs.count { pairs.append((Double(mine[index]), Double(theirs[other]))) }
            }
            guard pairs.count >= 50 else { continue }
            let n = Double(pairs.count)
            let meanA = pairs.reduce(0) { $0 + $1.0 } / n, meanB = pairs.reduce(0) { $0 + $1.1 } / n
            var covariance = 0.0, varianceA = 0.0, varianceB = 0.0
            for (a, b) in pairs { covariance += (a - meanA) * (b - meanB); varianceA += (a - meanA) * (a - meanA); varianceB += (b - meanB) * (b - meanB) }
            guard varianceA > 1e-12, varianceB > 1e-12 else { continue }
            let value = covariance / (varianceA * varianceB).squareRoot()
            best = max(best ?? -1, value)
        }
        return best
    }
}

/// What is known about the meeting besides what was said.
struct MeetingContext: Equatable, Sendable {
    var serviceName: String
    var started: Date
    var ended: Date
    var eventTitle: String?
    var attendees: [String] = []
    /// The call's sound was silent all along: macOS didn't let Sayzen hear it (System Audio Recording), or no one spoke.
    var themSilent = false
    /// Pieces of the call whose transcription failed even when tried again.
    var failedPieces = 0
    /// The audio was kept (Settings › Meetings › Keep the audio).
    var audioKept = false
}

/// Writes the meeting note. Each engine is a closure, so tests give one that fails.
struct MeetingSummarizer {
    /// One request to the person's provider: instructions and the text; the reply is Markdown.
    typealias Respond = @Sendable (_ system: String, _ prompt: String) async throws -> String
    enum Engine: Sendable {
        case provider(name: String, respond: Respond)
        case onDevice(OnDeviceModel)
    }
    struct Result: Equatable, Sendable {
        var body: String
        /// "provider", "on_device" or "none".
        var engine: String
        /// Why the summary is missing, when it is: "no_engine", "failed".
        var problem: String?
        var detail: String?
    }

    /// The most transcript a provider gets in one request (about 40,000 tokens); a longer one goes in pieces.
    var providerPiece = 150_000
    /// Room the on-device model's reply and wrapping need, in tokens.
    var onDeviceReply = 700

    static let noteInstructions = """
    You write meeting notes from a transcript. "You" is the person whose notes these are; "Them" is everyone else on \
    the call (use people's names where the transcript says them). Write the note in Markdown, in the language the \
    meeting was held in, with exactly these sections:
    ## Summary
    Two to five sentences: what the meeting was about and where it ended.
    ## Decisions
    One bullet per decision made. "None recorded." when there were none.
    ## Action items
    One checklist line per task: "- [ ] Who: what (by when)". Name an owner or a date only when it was said.
    ## Open questions
    Bullets for what was left unanswered. Leave this section out when there were none.
    Never invent anything that wasn't said. No preamble, no closing remarks: only the note.
    """

    static let pieceInstructions = """
    You are taking notes on one part of a longer meeting's transcript. "You" is the person whose notes these are; \
    "Them" is everyone else. Write short bullet points of what was discussed, every decision, every task (with who \
    and when, if said) and every open question, in the language the meeting was held in. Never invent anything.
    """

    static func header(_ context: MeetingContext) -> String {
        var lines = ["Meeting: \(context.eventTitle ?? "\(context.serviceName) call")"]
        if !context.attendees.isEmpty { lines.append("Invited: " + context.attendees.joined(separator: ", ")) }
        let minutes = max(1, Int((context.ended.timeIntervalSince(context.started) / 60).rounded()))
        lines.append("Length: \(minutes) min, on \(context.serviceName)")
        return lines.joined(separator: "\n")
    }

    /// The note, from the first engine that writes one. A transcript with no words, or no engine, gives a note that
    /// says so; nothing here throws.
    func write(_ turns: [MeetingTurn], context: MeetingContext, engines: [Engine]) async -> Result {
        guard !turns.isEmpty else { return Result(body: Self.nothingHeard(context), engine: "none", problem: "empty") }
        var failure: String?
        for engine in engines {
            do {
                switch engine {
                case .provider(_, let respond):
                    let body = try await provider(turns, context: context, respond: respond)
                    if let body = Self.cleaned(body) { return Result(body: body + Self.footnote(context), engine: "provider") }
                    failure = "The model wrote nothing."
                case .onDevice(let model):
                    guard model.availability().available else { continue }
                    let body = try await onDevice(turns, context: context, model: model)
                    if let body = Self.cleaned(body) { return Result(body: body + Self.footnote(context), engine: "on_device") }
                    failure = "The on-device model wrote nothing."
                }
            } catch is CancellationError {
                failure = "Stopped."
            } catch {
                failure = error.localizedDescription
            }
        }
        if let failure {
            return Result(body: "_Sayzen couldn't write this meeting's notes (\(failure)). The transcript is below; ask Sayzen at the foot of this note to try again._" + Self.footnote(context),
                          engine: "none", problem: "failed", detail: failure)
        }
        return Result(body: "_Add an API key in Settings › AI, or turn on Apple Intelligence, and Sayzen will write notes like these from the transcript below. Until then, ask Sayzen at the foot of this note once one is set up._" + Self.footnote(context),
                      engine: "none", problem: "no_engine")
    }

    static func nothingHeard(_ context: MeetingContext) -> String {
        "_Sayzen heard no words in this call.\(context.audioKept ? " The recording is kept with this note." : "")_" + footnote(context)
    }

    /// Every piece's transcription failed: the note says so, and why, instead of "nothing heard".
    static func transcriptionFailed(_ context: MeetingContext, detail: String?) -> String {
        let why = detail.map { " (\($0))" } ?? ""
        let audio = context.audioKept ? " The recording is kept with this note." : " The audio wasn't kept (Settings › Meetings › Keep the audio), so it can't be transcribed again."
        return "_Sayzen couldn't transcribe this call\(why).\(audio)_" + silentNote(context)
    }

    /// Written in the note while its summary is being written, so the transcript is saved first.
    static func writing(_ context: MeetingContext) -> String {
        "_Sayzen is writing this meeting's notes. The transcript is below._" + footnote(context)
    }

    /// Sayzen quit before the notes were written (`MeetingController.shutdown`): the note says so above what was
    /// transcribed by then. `complete`: the whole call was transcribed and only the summary is missing. `audioLost`:
    /// the person asked for the audio, and the quit came before it could be kept.
    static func closed(_ context: MeetingContext, complete: Bool, audioLost: Bool) -> String {
        let what = complete
            ? "_Sayzen was closed before it wrote this meeting's notes. The transcript is below; ask Sayzen at the foot of this note to write them._"
            : "_Sayzen was closed before this call was fully transcribed, so its notes weren't written and the transcript below may stop early. Ask Sayzen at the foot of this note to write notes from what is there._"
        return what + (audioLost ? "\n\n_The recording wasn't kept: Sayzen was closed before it could be saved._" : "") + footnote(context)
    }
    /// The stored summary's `detail` for such a note.
    static let closedDetail = "Sayzen was closed."

    /// What the note says under its text: the call's sound never reached Sayzen, or part of it couldn't be transcribed.
    static func footnote(_ context: MeetingContext) -> String {
        silentNote(context) + (context.failedPieces > 0 ? "\n\n_Part of this call couldn't be transcribed (\(context.failedPieces == 1 ? "one piece" : "\(context.failedPieces) pieces"))._" : "")
    }

    /// Said when the call's sound never reached Sayzen.
    static func silentNote(_ context: MeetingContext) -> String {
        context.themSilent ? "\n\n_Only your microphone was heard. To hear the others too, allow Sayzen in System Settings › Privacy & Security › Screen & System Audio Recording._" : ""
    }

    /// A reply worth keeping: trimmed, without a code fence around it.
    static func cleaned(_ reply: String) -> String? {
        var text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            text = text.components(separatedBy: "\n").dropFirst().joined(separator: "\n")
            if text.hasSuffix("```") { text = String(text.dropLast(3)) }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty ? nil : tidy(text)
    }

    /// What small models do to lists, undone: a bullet character after the dash ("- • Ship"), "•" as the marker, and
    /// action items written as plain bullets, which become a checklist as the instructions asked.
    static func tidy(_ markdown: String) -> String {
        var inActions = false
        return markdown.components(separatedBy: "\n").map { raw -> String in
            var line = raw.replacingOccurrences(of: #"^(\s*)[-*]\s+[•·▪◦]\s*"#, with: "$1- ", options: .regularExpression)
            line = line.replacingOccurrences(of: #"^(\s*)[•·▪◦]\s*"#, with: "$1- ", options: .regularExpression)
            if line.hasPrefix("#") { inActions = line.lowercased().contains("action item") }
            else if inActions { line = line.replacingOccurrences(of: #"^(\s*)[-*]\s+(?!\[[ xX]\])"#, with: "$1- [ ] ", options: .regularExpression) }
            return line
        }.joined(separator: "\n")
    }

    /// One request when the transcript fits; otherwise notes on each piece, then the note from those notes.
    func provider(_ turns: [MeetingTurn], context: MeetingContext, respond: @escaping Respond) async throws -> String {
        let header = Self.header(context)
        let pieces = MeetingTranscript.pieces(turns, limit: providerPiece)
        if pieces.count == 1 {
            return try await respond(Self.noteInstructions, header + "\n\nTranscript:\n<transcript>\n\(pieces[0])\n</transcript>")
        }
        let notes = try await AsyncWork.map(Array(pieces.enumerated()), limit: 3) { index, piece in
            try Task.checkCancellation()
            let reply = try await respond(Self.pieceInstructions, header + "\n\nPart \(index + 1) of \(pieces.count):\n<transcript>\n\(piece)\n</transcript>")
            return "Part \(index + 1):\n" + reply.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return try await respond(Self.noteInstructions, header + "\n\nThe transcript was long, so here are notes on each part of it, in order:\n<notes>\n\(notes.joined(separator: "\n\n"))\n</notes>")
    }

    /// Apple's model has a small context: the transcript goes in pieces that fit, each becomes short notes, notes are
    /// combined until they fit one request, and that request writes the note.
    func onDevice(_ turns: [MeetingTurn], context: MeetingContext, model: OnDeviceModel) async throws -> String {
        let header = Self.header(context)
        let room = max(400, model.contextSize() - OnDeviceCleanup.estimate(Self.noteInstructions) - OnDeviceCleanup.estimate(header) - onDeviceReply - OnDeviceCleanup.reserve)
        // About three characters a token, as OnDeviceCleanup estimates where the system can't count.
        let limit = room * 3
        func ask(_ instructions: String, _ prompt: String) async throws -> String {
            try await OnDeviceCleanup.withTimeout(seconds: 90) { try await model.respond(instructions, prompt, onDeviceReply) }
        }
        var material = MeetingTranscript.pieces(turns, limit: limit)
        var label = "Transcript"
        var rounds = 0
        while material.count > 1 || material.joined().count > limit {
            rounds += 1
            guard rounds <= 4 else { break }
            var notes: [String] = []
            for piece in material {
                try Task.checkCancellation()
                notes.append(try await ask(Self.pieceInstructions, "<\(label.lowercased())>\n\(piece)\n</\(label.lowercased())>").trimmingCharacters(in: .whitespacesAndNewlines))
            }
            label = "Notes"
            material = Self.group(notes, limit: limit)
        }
        let body = String(material.joined(separator: "\n\n").prefix(limit))
        return try await ask(Self.noteInstructions, header + "\n\n\(label):\n<\(label.lowercased())>\n\(body)\n</\(label.lowercased())>")
    }

    /// Notes joined into as few pieces of at most `limit` characters as they fit in.
    static func group(_ notes: [String], limit: Int) -> [String] {
        var groups: [String] = [], current = ""
        for note in notes {
            let note = String(note.prefix(limit))
            if !current.isEmpty, current.count + note.count + 2 > limit { groups.append(current); current = "" }
            current = current.isEmpty ? note : current + "\n\n" + note
        }
        if !current.isEmpty { groups.append(current) }
        return groups
    }
}

/// The meeting's stored details, the note's `meeting` field (docs/NOTES.md).
struct MeetingRecord: Equatable, Sendable {
    var service: String
    var serviceName: String
    /// The app the call was in (the service's app or the browser) and the page, for a site.
    var app: String
    var appName: String
    var page: String?
    var started: Date
    var ended: Date
    var eventTitle: String?
    var attendees: [String]
    var transcript: [MeetingTurn]
    var summary: MeetingSummarizer.Result
    var model: String?
    var endedBy: String
    var audioFile: String?
    var themHeard: Bool
    var failedPieces = 0

    var value: JSONValue {
        func ms(_ date: Date) -> JSONValue { .number((date.timeIntervalSince1970 * 1000).rounded()) }
        var summaryValue: [String: JSONValue] = ["engine": .string(summary.engine)]
        if let model, summary.engine == "provider" { summaryValue["model"] = .string(model) }
        if let problem = summary.problem { summaryValue["problem"] = .string(problem) }
        if let detail = summary.detail { summaryValue["detail"] = .string(String(detail.prefix(300))) }
        let object: [String: JSONValue] = [
            "version": .number(1),
            "service": .string(service), "service_name": .string(serviceName),
            "app": .string(app), "app_name": .string(appName), "page": page.map(JSONValue.string) ?? .null,
            "started_at": ms(started), "ended_at": ms(ended), "duration_ms": .number((ended.timeIntervalSince(started) * 1000).rounded()),
            "event_title": eventTitle.map(JSONValue.string) ?? .null,
            "attendees": .array(attendees.map(JSONValue.string)),
            "ended_by": .string(endedBy),
            "summary": .object(summaryValue),
            "audio": .object(["kept": .bool(audioFile != nil), "file": audioFile.map(JSONValue.string) ?? .null]),
            "them_heard": .bool(themHeard),
            "failed_pieces": .number(Double(failedPieces)),
            "transcript": .array(transcript.map { turn in
                .object(["speaker": .string(turn.speaker), "start": .number(turn.start), "end": .number(turn.end), "text": .string(turn.text)])
            }),
        ]
        return .object(object)
    }

    /// The note's title: the calendar event's, or "Zoom call, 14:05".
    static func title(eventTitle: String?, serviceName: String, started: Date, calendar: Calendar = .current) -> String {
        if let eventTitle = eventTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !eventTitle.isEmpty { return String(eventTitle.prefix(200)) }
        let formatter = DateFormatter(); formatter.calendar = calendar; formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_GB"); formatter.dateFormat = "HH:mm"
        return "\(serviceName) call, \(formatter.string(from: started))"
    }
}

/// A meeting note's transcript as tools and agents read it: the turns from a stored note, in pages.
enum MeetingNoteAccess {
    static func turns(_ meeting: JSONValue?) -> [MeetingTurn] {
        guard case .object(let object)? = meeting, case .array(let items)? = object["transcript"] else { return [] }
        return items.compactMap { MeetingTurn($0.any) }
    }

    /// The meeting's details without its transcript.
    static func details(_ meeting: JSONValue?) -> [String: Any]? {
        guard case .object(var object)? = meeting else { return nil }
        object["transcript"] = nil
        return object.mapValues(\.any)
    }

    /// The kept recording's file name in Meetings/, if the meeting's audio was kept.
    static func audioFile(_ meeting: JSONValue?) -> String? {
        guard case .object(let object)? = meeting, case .object(let audio)? = object["audio"], case .string(let file)? = audio["file"],
              MeetingAudioStore.valid(file) else { return nil }
        return file
    }

    /// The transcript's words, for search.
    static func searchableText(_ meeting: JSONValue?) -> String {
        turns(meeting).map(\.text).joined(separator: " ")
    }

    /// Turns from `offset` (a turn's index) while they fit in `budget` characters of text.
    static func page(_ turns: [MeetingTurn], offset: Int, budget: Int) -> (turns: [MeetingTurn], next: Int?) {
        let start = min(max(0, offset), turns.count)
        var used = 0, end = start
        while end < turns.count {
            let size = turns[end].text.count + 40
            if end > start, used + size > budget { break }
            used += size; end += 1
        }
        return (Array(turns[start..<end]), end < turns.count ? end : nil)
    }
}
