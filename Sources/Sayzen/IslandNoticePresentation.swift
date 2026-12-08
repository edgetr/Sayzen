import Foundation

/// Owns native presentation identity, not the island page's timer,
/// hover pause, or leave animation. Queue/preemption are local scheduling policy.
@MainActor final class IslandNoticePresentation {
    enum Phase: Equatable { case preparing, shown, leaving }

    var eventSink: ((String, [String: Any]) -> Void)? { didSet { drain() } }
    var onShow: (([String: Any], Double) -> Void)? { didSet { drain() } }
    var onHide: ((Double) -> Void)?
    var payloadContext: (() -> [String: Any])?
    /// The Mac is locked or asleep: queued notices wait for the person to come back. One still being prepared goes
    /// back to the front of the queue rather than appearing on the locked screen; one already shown stays.
    var holding = false {
        didSet {
            if holding, !oldValue, phase == .preparing, let id = currentID, var notice = activeNotice, lastIssuedID < Self.maximumID {
                // Back in the queue under a new id: a late acknowledgement of this presentation can't end the next.
                lastIssuedID += 1; notice["id"] = Double(lastIssuedID)
                queue.insert(notice, at: 0); _ = dismiss(id: id)
            }
            if oldValue && !holding { drain() }
        }
    }

    private(set) var phase: Phase?
    private(set) var currentID: Double?
    private(set) var currentHeight: Double?
    private(set) var isInvalidated = false
    var currentNotice: [String: Any]? { activeNotice }
    var isPresenting: Bool { currentID != nil }
    var queuedCount: Int { queue.count }

    private static let maximumID: UInt64 = 9_007_199_254_740_991
    private let initialHeight: Double
    private var lastIssuedID: UInt64
    private var activeNotice: [String: Any]?
    private var queue: [[String: Any]] = []
    private var voiceBusy = true
    private var surfaceReady = false
    private var continuing = false
    private var continuationPending = false

    init(initialHeight: Double = Double(CommandPlacement.initialHeight), lastIssuedID: UInt64 = 0) {
        self.initialHeight = initialHeight.isFinite && initialHeight > 0 ? initialHeight : Double(CommandPlacement.initialHeight)
        self.lastIssuedID = lastIssuedID
    }

    /// Root must publish availability before a voice operation takes the panel.
    /// Losing availability discards the visible notice, but preserves queued ones.
    func setAvailability(voiceBusy: Bool, surfaceReady: Bool) {
        guard !isInvalidated else { return }
        self.voiceBusy = voiceBusy; self.surfaceReady = surfaceReady
        continuationPending = false
        if !available, isPresenting, !continuing { _ = preempt() }
        drain()
    }

    /// The owner assigns a unique JS-safe number; caller-supplied id is ignored.
    /// Returned IDs identify queued notices as well as the active presentation.
    @discardableResult func submit(_ notice: [String: Any]) -> Double? {
        guard !isInvalidated, lastIssuedID < Self.maximumID,
              // An agent's finished task, or one of Sayzen's own notes (the pulse, a schedule).
              let agent = notice["agent"] as? String, AgentKind.ids.contains(agent) || agent == "sayzen",
              let taskID = notice["taskId"] as? String, !taskID.isEmpty, taskID.utf8.count <= 256,
              taskID.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              notice["line"] is String,
              let outcome = notice["outcome"] as? String, ["finished", "error"].contains(outcome) else { return nil }
        let id = Double(lastIssuedID + 1)
        var candidate = notice; candidate["id"] = id
        // Snapshot nested reference containers so later caller edits cannot retarget a notice.
        guard JSONSerialization.isValidJSONObject(candidate),
              let data = try? JSONSerialization.data(withJSONObject: candidate),
              let snapshot = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        lastIssuedID += 1
        queue.append(snapshot)
        drain()
        return id
    }

    /// Preparing has already been shown at initialHeight so WebKit can measure.
    @discardableResult func ready(id: Double, height: Double) -> Bool {
        guard matches(id), available, !holding, !continuing, phase == .preparing, valid(height), let notice = activeNotice else { return false }
        phase = .shown; currentHeight = height
        onShow?(notice, height)
        return matches(id) && available && phase == .shown
    }

    @discardableResult func resize(id: Double, height: Double) -> Bool {
        guard matches(id), available, !holding, !continuing, phase == .shown, valid(height), let notice = activeNotice else { return false }
        currentHeight = height
        onShow?(notice, height)
        return matches(id) && available && phase == .shown
    }

    /// A native request may start the frontend's existing leave animation.
    /// Frontend timer/Close can also leave locally and call ended directly.
    @discardableResult func leave(id: Double) -> Bool {
        guard matches(id), !continuing, phase == .shown else { return false }
        phase = .leaving
        eventSink?("island-notice-leave", ["id": id])
        return true
    }

    @discardableResult func ended(id: Double) -> Bool {
        guard matches(id), !continuing else { return false }
        clearActive()
        onHide?(id)
        drain()
        return true
    }

    /// Immediate removal, distinct from requesting the animated leave.
    @discardableResult func dismiss(id: Double) -> Bool {
        guard matches(id), !continuing else { return false }
        clearActive()
        // Hide before emitting/draining: a synchronous event callback may show a successor.
        onHide?(id)
        eventSink?("island-notice-dismiss", ["id": id])
        drain()
        return true
    }

    /// Drops the active notice without requeueing it. Queued completions wait
    /// for the next availability update rather than immediately stealing focus.
    @discardableResult func preempt() -> Bool {
        guard let id = currentID, matches(id), !continuing else { return false }
        continuationPending = true
        return dismiss(id: id)
    }

    /// Transfers the visible panel to the command conversation, without hiding.
    /// Root can use the returned notice's taskId to start the actual follow-up.
    /// At least the current card is included even if caller history has no card.
    @discardableResult func continueCurrent(id: Double, turns: [[String: Any]]? = nil) -> [String: Any]? {
        guard matches(id), phase == .shown, !continuing, let notice = activeNotice else { return nil }
        var history = turns ?? []
        var containsCurrent = false
        for index in history.indices {
            guard let card = history[index]["card"] as? [String: Any], let value = card["id"] as? Double, value == id else { continue }
            history[index]["card"] = notice
            containsCurrent = true
        }
        if !containsCurrent { history.append(["answer": "", "card": notice]) }
        let payload: [String: Any] = ["id": id, "turns": history]
        guard JSONSerialization.isValidJSONObject(payload) else { return nil }
        continuing = true
        continuationPending = true
        eventSink?("island-notice-continue", payload)
        continuing = false
        guard !isInvalidated else { return nil }
        if currentID == id { clearActive() }
        // No onHide and no drain: ownership has moved to a recording/conversation.
        // A fresh setAvailability call is required before another notice can show.
        continuationPending = true
        return notice
    }

    /// Terminal shutdown fence. Late callbacks and future submissions are inert.
    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        let id = currentID
        clearActive(); queue.removeAll(); continuationPending = true
        if let id {
            onHide?(id)
            eventSink?("island-notice-dismiss", ["id": id])
        }
    }

    private var available: Bool { !isInvalidated && !voiceBusy && surfaceReady && !continuationPending }
    private func matches(_ id: Double) -> Bool { !isInvalidated && id.isFinite && id > 0 && id.rounded(.towardZero) == id && currentID == id }
    private func valid(_ height: Double) -> Bool { height.isFinite && height > 0 }
    private func clearActive() { currentID = nil; activeNotice = nil; phase = nil; currentHeight = nil }

    private func drain() {
        guard available, !holding, currentID == nil, !queue.isEmpty, onShow != nil, eventSink != nil else { return }
        let notice = queue.removeFirst()
        guard let id = notice["id"] as? Double else { return }
        currentID = id; activeNotice = notice; phase = .preparing; currentHeight = initialHeight
        onShow?(notice, initialHeight)
        guard matches(id), available else { return }
        // Retain only JSON-safe context. Notice identity always wins over context.
        var payload: [String: Any] = [:]
        for (key, value) in payloadContext?() ?? [:] where JSONSerialization.isValidJSONObject(["value": value]) { payload[key] = value }
        payload["notice"] = notice
        guard matches(id), available else { return }
        eventSink?("island-notice-show", payload)
    }
}
