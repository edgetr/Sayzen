import Foundation

/// The native menus' words, from i18n/<language>/menu.json like every other string (scripts/build-app.sh copies them
/// to Contents/Resources/Menus/<language>.json). The interface is in English only.
///
/// A language's file is read and parsed once for the life of the app: making a `MenuStrings` afterwards costs a
/// dictionary lookup, so it can be made wherever a word is needed.
struct MenuStrings {
    let language: String
    /// Every string of the file by its dotted key ("screens.home").
    private let words: [String: String]

    init(language: String) {
        self.language = language
        words = Self.tables.words(for: language)
    }

    /// The interface language: English, whatever the setting or the Mac says.
    static func language(setting: String?) -> String { "en" }

    /// The words for a dotted key ("screens.home"), with `{name}` filled in; the key itself if it is missing.
    subscript(_ key: String, values values: [String: String] = [:]) -> String {
        var text = words[key] ?? words[Self.normalized(key)] ?? key
        for (name, value) in values { text = text.replacingOccurrences(of: "{\(name)}", with: value) }
        return text
    }

    /// How many times a menu file was read from disk since launch (tests look at it).
    static var fileReads: Int { tables.reads }

    /// A key's parts joined by single dots: empty parts ("a..b", ".a") never counted.
    private static func normalized(_ key: String) -> String { key.split(separator: ".").joined(separator: ".") }

    private static let tables = Tables()

    private final class Tables: @unchecked Sendable {
        private let lock = NSLock()
        private var loaded: [String: [String: String]] = [:]
        private var count = 0
        var reads: Int { lock.lock(); defer { lock.unlock() }; return count }

        func words(for language: String) -> [String: String] {
            lock.lock(); defer { lock.unlock() }
            if let known = loaded[language] { return known }
            count += 1
            let words = MenuStrings.read(language)
            // A file that couldn't be read is tried again next time, never remembered as empty.
            if !words.isEmpty { loaded[language] = words }
            return words
        }
    }

    private static func read(_ language: String) -> [String: String] {
        let packaged = Bundle.main.url(forResource: language, withExtension: "json", subdirectory: "Menus")
        // A build run from the repository reads the source files.
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("i18n/\(language)/menu.json")
        let data = [packaged, source].compactMap { $0 }.lazy.compactMap { try? Data(contentsOf: $0) }.first
        let table = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        var words: [String: String] = [:]
        flatten(table, prefix: "", into: &words)
        return words
    }

    /// A name with a dot in it (or none at all) can't be reached by a dotted key, so it is left out.
    private static func flatten(_ node: [String: Any], prefix: String, into words: inout [String: String]) {
        for (name, value) in node where !name.isEmpty && !name.contains(".") {
            let key = prefix.isEmpty ? name : prefix + "." + name
            if let text = value as? String { words[key] = text }
            else if let children = value as? [String: Any] { flatten(children, prefix: key, into: &words) }
        }
    }
}
