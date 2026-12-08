import AppKit
import Foundation
import IOKit.ps

/// "Hey Sayzen" at the start of what was said: what follows it, or nil when it isn't there. Whisper hears the name in
/// several ways ("Hey, Saizen", "hey say zen", "Hey Sason"), so the name is matched by sound, not spelling.
enum WakePhrase {
    static let greetings: Set<String> = ["hey", "hi", "hay", "ok", "okay", "hei", "hej"]

    static func remainder(after text: String) -> String? {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let bare = words.map { $0.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter } }
        guard let greeting = bare.prefix(3).firstIndex(where: { greetings.contains($0) }) else { return nil }
        let after = greeting + 1
        for length in [1, 2] where after + length <= bare.count {
            let name = bare[after..<(after + length)].joined()
            guard sounds(name) else { continue }
            let rest = words.dropFirst(after + length).joined(separator: " ")
            return rest.trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
        }
        return nil
    }

    /// Real words that sound close to the name: "Hey, season…" isn't a call.
    static let lookalikes: Set<String> = ["season", "seasons", "saying", "sayings", "seizing", "sizing", "sizes", "raisin", "mason", "jason", "nissan", "sasin", "sessions", "session", "seasonal"]

    /// Whether a word sounds like "Sayzen": s or z, a vowel sound, z or s, an e-ish ending.
    static func sounds(_ word: String) -> Bool {
        guard !lookalikes.contains(word) else { return false }
        var spoken = word
        for (from, to) in [("ai", "ay"), ("ei", "ay"), ("ey", "ay"), ("a", "ay"), ("ayy", "ay"), ("ss", "s"), ("z", "s"), ("on", "en"), ("in", "en"), ("an", "en"), ("yn", "en")] {
            spoken = spoken.replacingOccurrences(of: from, with: to)
        }
        spoken = spoken.replacingOccurrences(of: "ayy", with: "ay")
        return distance(spoken, "saysen") <= 2 && spoken.hasPrefix("s") && spoken.count >= 4
    }

    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        var previous = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var current = [i + 1]
            for (j, y) in b.enumerated() { current.append(min(previous[j + 1] + 1, current[j] + 1, previous[j] + (x == y ? 0 : 1))) }
            previous = current
        }
        return previous[b.count]
    }
}

/// Listens for "Hey Sayzen" while it is armed. Speech is cut into short utterances (`ConversationCapture`); one that
/// could hold the phrase is transcribed on this Mac and checked; nothing is kept or sent, and anything else is dropped.
@MainActor final class WakeWordListener {
    var onWake: ((String) -> Void)?
    var transcribe: ((URL) async throws -> String)?
    /// The same from the audio in memory, which Sayzen uses: what is heard while waiting for the name then never
    /// touches the disk. Without it, `transcribe` gets a temporary file that is deleted once it has answered.
    var transcribeSamples: (([Float]) async throws -> String)?
    private let capture: ConversationCapture
    private(set) var armed = false
    private var checking = false
    /// Which arming an open belongs to: a stale open can neither keep the microphone nor disarm a newer one.
    private var arming = UUID()

    init() {
        let capture = ConversationCapture()
        self.capture = capture
        capture.onUtterance = { [weak self] utterance in self?.heard(utterance) }
        capture.onFailure = { [weak self] in self?.armed = false; self?.capture.close() }
    }

    func update(armed wanted: Bool, selection: MicrophoneSelection) {
        // Another microphone chosen while armed: it listens on that one from now on.
        if wanted, armed, capture.selection != selection {
            arming = UUID(); armed = false; capture.close()
        }
        if wanted, !armed {
            armed = true
            let token = UUID(); arming = token
            capture.selection = selection
            Task { [weak self] in
                guard let self, self.arming == token, self.armed else { return }
                do {
                    try await self.capture.open()
                    // Disarmed while the microphone was opening: close it again.
                    if self.arming != token || !self.armed { self.capture.close() }
                } catch {
                    if self.arming == token { self.armed = false }
                }
            }
        } else if !wanted {
            arming = UUID()
            armed = false; capture.close()
        }
    }

    /// The system's microphones changed (a headset plugged in or out, a new default input): an armed listener opens
    /// again on the microphone that is current now.
    func reopen(selection: MicrophoneSelection) {
        guard armed else { return }
        arming = UUID(); armed = false; capture.close()
        update(armed: true, selection: selection)
    }

    private func heard(_ utterance: UtteranceSegmenter.Utterance) {
        // The phrase alone is short; with a question after it, a few seconds. Longer speech is a conversation in
        // the room, not someone talking to Sayzen.
        guard armed, !checking, utterance.duration <= 8, transcribe != nil || transcribeSamples != nil else { return }
        checking = true
        // Heard under this arming only: disarmed (or re-armed) meanwhile, the phrase is stale.
        let token = arming
        let transcribe = transcribe, transcribeSamples = transcribeSamples
        Task { [weak self] in
            var text = ""
            do {
                if let transcribeSamples { text = try await transcribeSamples(utterance.samples) }
                else if let transcribe {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-wake-\(UUID().uuidString).wav")
                    defer { try? FileManager.default.removeItem(at: url) }
                    try WAVFile.write(utterance.samples, to: url); text = try await transcribe(url)
                }
            } catch {}
            guard let self else { return }
            self.checking = false
            guard self.armed, self.arming == token, let rest = WakePhrase.remainder(after: text) else { return }
            self.onWake?(rest)
        }
    }
}

/// When the Mac shouldn't be listened to: its screen locked or asleep, or its battery low.
@MainActor final class ListeningConditions {
    private(set) var screenLocked = false
    private(set) var screensAsleep = false
    var onChange: (() -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var powerSource: CFRunLoopSource?
    private var wasBatteryLow = false

    init() {
        // The battery: told on every change of the power sources, passed on only when "low" flips.
        if let source = IOPSNotificationCreateRunLoopSource({ _ in NotificationCenter.default.post(name: ListeningConditions.powerChanged, object: nil) }, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            powerSource = source
        }
        wasBatteryLow = batteryLow
        observers.append(NotificationCenter.default.addObserver(forName: Self.powerChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.batteryLow != self.wasBatteryLow else { return }
                self.wasBatteryLow.toggle(); self.onChange?()
            }
        })
        let distributed = DistributedNotificationCenter.default()
        observers.append(distributed.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenLocked = true; self?.onChange?() }
        })
        observers.append(distributed.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenLocked = false; self?.onChange?() }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false),
                               (NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false)] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screensAsleep = asleep; self?.onChange?() }
            })
        }
    }

    nonisolated static let powerChanged = Notification.Name("SayzenPowerSourcesChanged")

    /// On battery below a fifth.
    var batteryLow: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return false }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
                  let current = description[kIOPSCurrentCapacityKey] as? Int, let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            if Double(current) / Double(maximum) < 0.2 { return true }
        }
        return false
    }

    var allowsListening: Bool { !screenLocked && !screensAsleep && !batteryLow }
}

/// Sayzen now hears "Hey Sayzen" and conversations from memory. Earlier builds passed each utterance through a
/// temporary sound file, and a turn kept in History still passes through one on its way to being sealed; a crash or a
/// force quit in between leaves it. Dictation, AAC conversion and decrypted retries also use temporary files;
/// their leftovers go at the next launch.
enum HeardSpeechFiles {
    static func isOne(_ name: String) -> Bool {
        if ["sayzen-wake-", "sayzen-said-", "sayzen-turn-"].contains(where: name.hasPrefix) && name.hasSuffix(".wav") { return true }
        for (prefix, extensions) in [("sayzen-", ["wav"]), ("sayzen-aac-", ["m4a"]), ("sayzen-retry-", ["wav", "m4a"])] {
            for ext in extensions where name.hasPrefix(prefix) && name.hasSuffix("." + ext) {
                let body = name.dropFirst(prefix.count).dropLast(ext.count + 1)
                if UUID(uuidString: String(body)) != nil { return true }
            }
        }
        return false
    }

    /// Removes the leftovers in `directory`, leaving anything written in the last minute (it may be in use).
    @discardableResult static func removeLeftovers(in directory: URL, now: Date = Date()) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter(isOne).reduce(0) { count, name in
            let file = directory.appendingPathComponent(name)
            let written = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            guard now.timeIntervalSince(written) > 60 else { return count }
            return (try? FileManager.default.removeItem(at: file)) != nil ? count + 1 : count
        }
    }
}
