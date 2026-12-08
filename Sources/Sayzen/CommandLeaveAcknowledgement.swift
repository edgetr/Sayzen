import Foundation

/// Owns the wait for one command-island close animation. A new
/// presentation invalidates both its old acknowledgment and delayed fallback.
@MainActor final class CommandLeaveAcknowledgement {
    static let timeout: Duration = .milliseconds(250)
    private(set) var pendingID: String?
    private var timeoutTask: Task<Void, Never>?
    private var completion: ((String) -> Void)?
    private let sleep: @Sendable (Duration) async throws -> Void

    init(sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    func begin(completion: @escaping (String) -> Void) -> String {
        if let pendingID { return pendingID }
        let id = UUID().uuidString
        pendingID = id; self.completion = completion
        timeoutTask = Task { [weak self, sleep] in
            do { try await sleep(Self.timeout) } catch { return }
            guard !Task.isCancelled else { return }
            self?.acknowledge(id)
        }
        return id
    }

    @discardableResult func acknowledge(_ id: String) -> Bool {
        guard pendingID == id else { return false }
        let callback = completion
        invalidate()
        callback?(id)
        return true
    }

    func invalidate() {
        timeoutTask?.cancel(); timeoutTask = nil
        pendingID = nil; completion = nil
    }
}
