import Foundation

/// The menu bar's Recent Dictations: the newest few dictations that typed something, each titled by its first line.
enum RecentDictations {
    static let count = 5
    static let titleLength = 48
    struct Item: Equatable { let id: UUID; let title: String; let text: String }

    static func items(_ history: [HistoryEntry], limit: Int = count) -> [Item] {
        history.filter { $0.mode == .dictation && $0.error == nil && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.date > $1.date }.prefix(limit)
            .map { Item(id: $0.id, title: title($0.text), text: $0.text) }
    }
    /// The first line with its spaces collapsed, cut at a word near `titleLength` characters.
    static func title(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let words = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard words.count > titleLength else { return words }
        let cut = words.prefix(titleLength)
        let atWord = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return atWord.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }
}
