import Foundation
import Security
import CryptoKit
import os

enum StorageError: LocalizedError, Equatable {
    case keychain(OSStatus), invalidKey, corruptHistory, credentialsUnavailable, credentialsUnreadable, historyKeyNotMoved
    var errorDescription: String? {
        switch self {
        case .keychain(let status): return "Keychain could not be accessed (\(status))."
        case .invalidKey: return "The local encryption key is invalid."
        case .corruptHistory: return "Saved history could not be decrypted. The existing file has been preserved."
        case .credentialsUnavailable: return "Sayzen could not get its key from the Keychain, so saved keys and history are unavailable. Quit and reopen Sayzen to try again."
        case .credentialsUnreadable: return "Saved keys could not be decrypted. The existing file was preserved."
        case .historyKeyNotMoved: return "The history key is still in the old Keychain item. Reopen Sayzen and allow it to read the item."
        }
    }
}

struct LocalStore {
    let directory: URL
    /// Holds the key that seals history and recordings.
    let credentials: CredentialStore
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Sayzen")
    }
    init(directory: URL? = nil, credentials: CredentialStore) throws {
        self.directory = directory ?? Self.defaultDirectory
        self.credentials = credentials
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    /// Moves a saved file that couldn't be read out of the way, beside itself, as `<name>.unreadable-<when>.<ext>`, so
    /// a fresh one can be written without losing it. Nothing is deleted. Returns where it went, or nil if it was gone.
    @discardableResult static func setAside(_ url: URL, at date: Date = Date()) throws -> URL? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stem = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension, folder = url.deletingLastPathComponent()
        for attempt in 0..<100 {
            let name = "\(stem).unreadable-\(formatter.string(from: date))\(attempt == 0 ? "" : "-\(attempt + 1)")" + (ext.isEmpty ? "" : ".\(ext)")
            let target = folder.appendingPathComponent(name)
            guard !FileManager.default.fileExists(atPath: target.path) else { continue }
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        throw CocoaError(.fileWriteFileExists)
    }
    func loadState() throws -> SavedState {
        let url = directory.appendingPathComponent("settings.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return SavedState() }
        return try JSONDecoder().decode(SavedState.self, from: Data(contentsOf: url))
    }
    func saveState(_ state: SavedState) throws {
        let data = try JSONEncoder().encode(state)
        try data.write(to: directory.appendingPathComponent("settings.json"), options: [.atomic, .completeFileProtectionUnlessOpen])
    }
    func loadHistory() throws -> [HistoryEntry] {
        let url = directory.appendingPathComponent("history.enc")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        // Never create a replacement key when an encrypted file already exists.
        guard let key = try credentials.historyKey(create: false) else { throw StorageError.corruptHistory }
        do {
            return try HistoryCipher.open(Data(contentsOf: url), key: key)
        } catch { throw StorageError.corruptHistory }
    }
    func saveHistory(_ history: [HistoryEntry]) throws {
        let combined = try HistoryCipher.seal(history, key: historyKey())
        try combined.write(to: directory.appendingPathComponent("history.enc"), options: .atomic)
    }
    func saveAudio(from url: URL, id: UUID) throws -> String {
        let folder = directory.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // AAC when it converts (about a tenth of the size), otherwise the recording as it was.
        return try saveAudio(prepared: RecordingAudio.compressed(url) ?? Data(contentsOf: url), id: id)
    }
    /// A recording already made small (`PreparedRecording`): sealed and written, which takes no time to speak of.
    func saveAudio(prepared audio: Data, id: UUID) throws -> String {
        let folder = directory.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = id.uuidString + ".enc"
        let box = try AES.GCM.seal(audio, using: historyKey())
        guard let data = box.combined else { throw StorageError.corruptHistory }
        try data.write(to: folder.appendingPathComponent(name), options: .atomic)
        return name
    }
    func audioData(path: String) throws -> Data {
        guard path == URL(fileURLWithPath: path).lastPathComponent, path.hasSuffix(".enc"), UUID(uuidString: String(path.dropLast(4))) != nil,
              let key = try credentials.historyKey(create: false) else { throw StorageError.corruptHistory }
        let data = try Data(contentsOf: directory.appendingPathComponent("Recordings").appendingPathComponent(path))
        return try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key)
    }
    private func historyKey() throws -> SymmetricKey {
        guard let key = try credentials.historyKey(create: true) else { throw StorageError.invalidKey }
        return key
    }
    func removeAudio(path: String) {
        guard path == URL(fileURLWithPath: path).lastPathComponent, path.hasSuffix(".enc"), UUID(uuidString: String(path.dropLast(4))) != nil else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("Recordings").appendingPathComponent(path))
    }
    func removeAllAudio() {
        let folder = directory.appendingPathComponent("Recordings", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files { removeAudio(path: file.lastPathComponent) }
    }
}

enum HistoryCipher {
    static func seal(_ history: [HistoryEntry], key: SymmetricKey) throws -> Data {
        let box = try AES.GCM.seal(encoded(history), using: key)
        guard let combined = box.combined else { throw StorageError.corruptHistory }
        return combined
    }

    /// The entries as one JSON array, the same array `JSONEncoder().encode(history)` gives. A long History is encoded
    /// in slices on several cores at once and the slices joined: it is saved whole after every dictation, on the
    /// main thread, and the encoding was most of that time.
    static func encoded(_ history: [HistoryEntry]) throws -> Data {
        let slices = min(8, ProcessInfo.processInfo.activeProcessorCount, history.count / 256)
        guard slices > 1 else { return try JSONEncoder().encode(history) }
        let size = (history.count + slices - 1) / slices
        let results = OSAllocatedUnfairLock(initialState: [Result<Data, Error>?](repeating: nil, count: slices))
        DispatchQueue.concurrentPerform(iterations: slices) { index in
            let part = history[min(index * size, history.count)..<min((index + 1) * size, history.count)]
            let result = Result { try JSONEncoder().encode(Array(part)) }
            results.withLock { $0[index] = result }
        }
        var joined = Data([UInt8(ascii: "[")])
        for result in results.withLock({ $0 }) {
            // Each slice is "[…]": its brackets go, and a comma joins it to what came before.
            guard let data = try result?.get(), data.count > 2 else { continue }
            if joined.count > 1 { joined.append(UInt8(ascii: ",")) }
            joined.append(data.dropFirst().dropLast())
        }
        joined.append(UInt8(ascii: "]"))
        return joined
    }
    static func open(_ data: Data, key: SymmetricKey) throws -> [HistoryEntry] {
        let box = try AES.GCM.SealedBox(combined: data)
        return try JSONDecoder().decode([HistoryEntry].self, from: AES.GCM.open(box, using: key))
    }
}

enum TextRules {
    static func applyRawStyle(_ text: String, style: String) -> String { style == "lowercase" ? text.lowercased() : text }
    struct DynamicContext {
        let clipboard: String
        let date: Date
        let timezone: TimeZone
        init(clipboard: String = "", date: Date = Date(), timezone: TimeZone = .current) {
            self.clipboard = clipboard; self.date = date; self.timezone = timezone
        }
        private var timezoneOffset: String {
            let seconds = timezone.secondsFromGMT(for: date), absolute = abs(seconds)
            return String(format: "%@%02ld:%02ld", seconds < 0 ? "-" : "+", absolute / 3_600, absolute / 60 % 60)
        }
        func expand(_ content: String) -> String {
            let formatter = DateFormatter(); formatter.dateStyle = .medium; formatter.timeStyle = .short; formatter.timeZone = timezone
            return content.replacingOccurrences(of: "{sz.clipboard}", with: clipboard)
                .replacingOccurrences(of: "{sz.datetime}", with: formatter.string(from: date))
                .replacingOccurrences(of: "{sz.timezone}", with: timezoneOffset)
        }
    }
    /// Sayzen 1.0.0 to 2.1.2 saved a snippet's tags as {gl.clipboard}, {gl.datetime} and {gl.timezone}; they are read
    /// as the {sz.…} tags they meant. Idempotent, and an unknown tag stays as written.
    static func currentSnippetTags(_ content: String) -> String {
        guard content.contains("{gl.") else { return content }
        return ["clipboard", "datetime", "timezone"].reduce(content) { $0.replacingOccurrences(of: "{gl.\($1)}", with: "{sz.\($1)}") }
    }
    static func apply(_ text: String, vocabulary: [VocabularyEntry], snippets: [SnippetEntry], context: DynamicContext = .init(), english: Bool = true) -> String {
        prepare(text, vocabulary: vocabulary, snippets: snippets, context: context, english: english).text
    }

    /// Whisper's text before the AI cleanup (DictationVocabulary): snippets expanded wherever their phrase is said,
    /// then, around the inserted text, Dictionary words and spelled letters put right. `cleanupInput` is the same
    /// text with the snippet phrases marked instead, for the cleanup to decide. `english` is whether the dictation is
    /// known to be English: spelled letters are an English rule ("plan b" is "plan B"), and in another language a
    /// lone letter is a word ("Juan y María").
    static func prepare(_ text: String, vocabulary: [VocabularyEntry], snippets: [SnippetEntry], context: DynamicContext = .init(), english: Bool = true) -> DictationVocabulary.Prepared {
        var prepared = DictationVocabulary.expandSnippets(text, snippets: snippets, context: context)
        guard !prepared.isWholeSnippet else { return prepared }
        prepared.text = DictationVocabulary.outside(prepared.inserted.map(\.content), in: prepared.text) { local($0, vocabulary: vocabulary, english: english) }
        prepared.cleanupInput = DictationVocabulary.mapMarkers(prepared.cleanupInput, words: { local($0, vocabulary: vocabulary, english: english) }, marker: { number, phrase, _ in
            DictationVocabulary.marker(number, spoken: phrase ?? "")
        })
        return prepared
    }

    /// The cleaned text after the AI cleanup: each snippet marker becomes its saved text, exactly, and the
    /// Dictionary's spellings and capitals are applied again around it, so a word the model changed back still comes
    /// out as the Dictionary has it.
    static func finish(_ text: String, prepared: DictationVocabulary.Prepared, vocabulary: [VocabularyEntry], english: Bool = true) -> String {
        DictationVocabulary.fillMarkers(text.trimmingCharacters(in: .whitespacesAndNewlines), offered: prepared.offered) { local($0, vocabulary: vocabulary, english: english) }
    }

    private static func local(_ text: String, vocabulary: [VocabularyEntry], english: Bool) -> String {
        let spelled = DictationVocabulary.applyDictionary(text, vocabulary: vocabulary)
        return english ? SpelledLetters.apply(spelled) : spelled
    }
}
