/// First explicit presentation request per native operation, including a new
/// turn on an island already visible from its prior answer. Audio snapshots do
/// not keep resetting the minimum short-discard sound interval.
struct RecordingPresentationAnchors {
    enum Surface: Hashable { case speaking, command }
    private var turnID: String?
    private var shown: [Surface: ContinuousClock.Instant] = [:]

    @discardableResult
    mutating func presented(_ surface: Surface, turnID: String, at instant: ContinuousClock.Instant) -> Bool {
        if self.turnID != turnID { self.turnID = turnID; shown.removeAll() }
        guard shown[surface] == nil else { return false }
        shown[surface] = instant
        return true
    }

    func shownAt(_ surface: Surface, turnID: String) -> ContinuousClock.Instant? {
        self.turnID == turnID ? shown[surface] : nil
    }
}
