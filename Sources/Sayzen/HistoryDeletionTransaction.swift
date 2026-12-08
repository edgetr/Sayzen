import Foundation

/// A history deletion becomes visible only after its replacement is durable.
/// Audio cleanup follows persistence so a failed write cannot strand old rows.
enum HistoryDeletionTransaction {
    static func perform(history: [HistoryEntry], clearAll: Bool, matching: (HistoryEntry) -> Bool,
                        persist: ([HistoryEntry]) throws -> Void, commit: ([HistoryEntry]) -> Void,
                        removeAudio: (String) -> Void, removeAllAudio: () -> Void) throws {
        let removed = history.filter(matching)
        guard clearAll || !removed.isEmpty else { return }
        let remaining = clearAll ? [] : history.filter { !matching($0) }
        try persist(remaining)
        commit(remaining)
        if clearAll { removeAllAudio() }
        else {
            let retained = Set(remaining.compactMap(\.audioPath))
            for path in Set(removed.compactMap(\.audioPath)).subtracting(retained) { removeAudio(path) }
        }
    }
}
