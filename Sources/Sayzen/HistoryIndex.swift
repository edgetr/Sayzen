import Foundation

/// History by conversation: which entries belong together, newest conversation first. The commands behind the History
/// screen, search and Insights all start from it. Worked out once for each state of History (`AppModel.historyIndex`),
/// it holds places in that array and no words.
struct HistoryIndex {
    struct Session {
        let id: UUID
        /// Places in History, in History's order. Never empty.
        fileprivate(set) var entries: [Int]
        fileprivate(set) var latest: Date
        /// The entry that began it.
        fileprivate(set) var first: Int
        fileprivate(set) var kind = "dictation"
    }
    private(set) var sessions: [Session] = []
    private var places: [UUID: Int] = [:]

    init(_ history: [HistoryEntry]) {
        sessions.reserveCapacity(history.count)
        for (index, entry) in history.enumerated() {
            let id = entry.sessionID ?? entry.id
            if let place = places[id] {
                sessions[place].entries.append(index)
                if entry.date > sessions[place].latest { sessions[place].latest = entry.date }
                if entry.date < history[sessions[place].first].date { sessions[place].first = index }
            } else {
                places[id] = sessions.count
                sessions.append(Session(id: id, entries: [index], latest: entry.date, first: index))
            }
        }
        for place in sessions.indices { sessions[place].kind = Self.kind(sessions[place], in: history) }
        // Conversations of the same moment keep History's order, so a page never repeats or skips one.
        let order = sessions.indices.sorted { sessions[$0].latest != sessions[$1].latest ? sessions[$0].latest > sessions[$1].latest : $0 < $1 }
        sessions = order.map { sessions[$0] }
        for (place, session) in sessions.enumerated() { places[session.id] = place }
    }

    func session(_ id: UUID) -> Session? { places[id].map { sessions[$0] } }

    /// History's three kinds: dictation, Commands (a held-key question and its follow-ups) and Assistant (a hands-free
    /// conversation).
    static let kinds: Set<String> = ["dictation", "command", "assistant"]
    private static func kind(_ session: Session, in history: [HistoryEntry]) -> String {
        if history[session.first].mode == .dictation { return "dictation" }
        return session.entries.contains { history[$0].conversation == true } ? "assistant" : "command"
    }
}
