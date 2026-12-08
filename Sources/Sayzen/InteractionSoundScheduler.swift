import Foundation

/// A delayed cue stays independent of later recording sessions.
/// The caller checks preferences before enqueueing; shutdown cancels all cues.
@MainActor final class InteractionSoundScheduler {
    private let sleep: @Sendable (Duration) async throws -> Void
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var generation = UUID()
    var pendingCount: Int { tasks.count }

    init(sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    @discardableResult func schedule(delayMilliseconds: UInt64, perform: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID(), generation = self.generation
        // UInt64 milliseconds can exceed Int64; converting seconds separately
        // retains the full input range without overflowing milliseconds.
        let delay = Duration.seconds(Int64(delayMilliseconds / 1_000)) + .milliseconds(Int64(delayMilliseconds % 1_000))
        tasks[id] = Task { [weak self, sleep] in
            defer { self?.tasks.removeValue(forKey: id) }
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            perform()
        }
        return id
    }

    func cancelAll() {
        generation = UUID()
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
    }
}
