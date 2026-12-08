import Foundation

/// Which approval in the island Return and Esc answer.
///
/// Only the held-key Commands turn's own approval, while that turn's island is on screen, is answered by key: the
/// person has just asked and is looking at its answer. Every other approval (a task worker's, Home's or a note's chat,
/// a conversation's) and a coding agent's request are answered by clicking, so a key typed into another app never
/// answers a card the person didn't choose to look at. The island names the card it shows (`set_island_confirmation`),
/// native checks that card itself, and Return and Esc carry its id back (`island-confirm`, `island-decline`), so a
/// key can't answer a card that replaced it. Return also waits until the card has been on screen long enough to be
/// read; Esc, which only declines, doesn't.
struct IslandConfirmation {
    /// How long a card is on screen before Return answers it.
    static let readingTime: TimeInterval = 0.6

    /// The approval the island shows whose Return and Esc it takes, and since when (system uptime).
    private(set) var request: String?
    private(set) var shownSince: TimeInterval = 0
    var armed: Bool { request != nil }

    /// Native's own check of a card the island shows: the approval was asked by the Commands turn under way, and
    /// that turn's island is on screen.
    static func answersByKey(owner: UUID?, commandTurn: UUID?, commandOnScreen: Bool) -> Bool {
        guard commandOnScreen, let owner, let commandTurn else { return false }
        return owner == commandTurn
    }

    /// The island shows `request` (nil: no card it asks keys for). A different card, or one shown again, starts
    /// its reading time again.
    mutating func show(_ request: String?, answersByKey: Bool, at now: TimeInterval) {
        let taken = answersByKey ? request : nil
        if taken != self.request { self.request = taken; shownSince = now }
    }

    mutating func end() { request = nil }

    /// What Return pressed at `now` answers: the card on screen, once it has been there for the reading time.
    func confirms(at now: TimeInterval) -> String? {
        guard let request, now - shownSince >= Self.readingTime else { return nil }
        return request
    }

    /// What Esc answers: the card on screen.
    var declines: String? { request }
}
