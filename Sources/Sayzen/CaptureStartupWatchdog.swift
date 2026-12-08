import Foundation

/// Waits for capture to start in three steps (0.8 s, 0.7 s, 4.5 s), then admits a
/// timeout stop of its own. A stream that has started is not yet the first input callback.
@MainActor final class CaptureStartupWatchdog {
    typealias Sleeper = @MainActor (Duration) async throws -> Void
    typealias Admission = @MainActor (UUID) async -> Bool
    typealias Timeout = @MainActor (UUID) -> Void

    nonisolated static let intervals: [Duration] = [.milliseconds(800), .milliseconds(700), .milliseconds(4_500)]
    nonisolated static let errorCode = "capture_start_timeout"
    nonisolated static let errorMessage = "Microphone activation timed out. Please try again."

    private enum Phase { case waiting, admitting }
    private struct Run { let operation: UUID; let generation: UUID; var phase: Phase }
    private let sleep: Sleeper
    private var run: Run?
    private var timer: Task<Void, Never>?

    init(sleep: @escaping Sleeper = { try await Task.sleep(for: $0) }) { self.sleep = sleep }

    func start(operation: UUID, admitTimeout: @escaping Admission, timedOut: @escaping Timeout) {
        cancel()
        let generation = UUID(), sleep = self.sleep
        run = Run(operation: operation, generation: generation, phase: .waiting)
        timer = Task { @MainActor [weak self] in
            for interval in Self.intervals {
                do {
                    try Task.checkCancellation()
                    try await sleep(interval)
                    try Task.checkCancellation()
                } catch {
                    self?.retire(generation: generation)
                    return
                }
                guard self?.isCurrent(operation: operation, generation: generation, phase: .waiting) == true else { return }
            }
            guard self?.isCurrent(operation: operation, generation: generation, phase: .waiting) == true else { return }
            self?.run?.phase = .admitting
            let admitted = await admitTimeout(operation)
            guard !Task.isCancelled,
                  self?.isCurrent(operation: operation, generation: generation, phase: .admitting) == true else { return }
            self?.retire(generation: generation)
            // A stop already admitted wins over a callback arriving while its
            // one-shot reply is pending. Do not resurrect that timed-out run.
            if admitted { timedOut(operation) }
        }
    }

    func receivedInputCallback(operation: UUID) {
        guard let run, run.operation == operation, run.phase == .waiting else { return }
        cancel(operation: operation)
    }

    func cancel(operation: UUID? = nil) {
        if let operation, run?.operation != operation { return }
        timer?.cancel(); timer = nil; run = nil
    }

    private func isCurrent(operation: UUID, generation: UUID, phase: Phase) -> Bool {
        run?.operation == operation && run?.generation == generation && run?.phase == phase
    }

    private func retire(generation: UUID) {
        guard run?.generation == generation else { return }
        run = nil; timer = nil
    }
}

/// A tap is a real input callback even when it contains only zero samples, or
/// no frames. Notify once before conversion; sample validity remains the sink's
/// independent responsibility. Each new graph owns a new signal instance.
/// It also keeps when the last callback came, so a recording can tell its input stopped (`MicrophoneWatch`).
final class CaptureInputCallbackSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var received = false
    private var last: TimeInterval = 0
    private let notify: @Sendable () -> Void
    private let now: @Sendable () -> TimeInterval

    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, notify: @escaping @Sendable () -> Void) {
        self.now = now; self.notify = notify
    }

    func receive() {
        let time = now()
        lock.lock()
        let first = !received
        received = true; last = time
        lock.unlock()
        if first { notify() }
    }

    /// Seconds since the last callback, or nil before the first.
    var secondsSinceLast: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return received ? max(0, now() - last) : nil
    }
}
