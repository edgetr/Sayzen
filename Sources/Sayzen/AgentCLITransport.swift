import Darwin
import Foundation

enum AgentRuntimeError: LocalizedError {
    case failure(String, String)
    var code: String { switch self { case .failure(let code, _): return code } }
    var errorDescription: String? { switch self { case .failure(_, let message): return message } }
    var payload: [String: Any] { ["kind": "agent", "code": code, "message": errorDescription ?? "Agent operation failed.", "retryable": !["invalid_request", "unsupported", "folder_refused"].contains(code)] }
}

struct AgentLaunchSpecification {
    var executable: URL
    var arguments: [String]
    var directory: URL?
    var removedEnvironmentKeys: Set<String> = []
    var outputFormat: AgentOutputFormat = .jsonLines
    /// The agent's own configuration variables (CLAUDE_…, CODEX_…) that pass through besides the base allowlist.
    var environmentPrefixes: [String] = []
}

/// What an agent process inherits from Sayzen's environment: what a shell and the CLIs need to run, and nothing
/// else. Sayzen started from a terminal would otherwise hand every token in that shell (cloud keys, other
/// providers' API keys) to the agent and to every tool it runs.
enum AgentEnvironment {
    static let allowedKeys: Set<String> = [
        "HOME", "USER", "LOGNAME", "PATH", "SHELL", "TMPDIR", "LANG", "TERM", "TZ", "__CF_USER_TEXT_ENCODING",
        "SSH_AUTH_SOCK", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS",
    ]
    static let allowedPrefixes = ["LC_", "XDG_"]

    static func filtered(_ environment: [String: String], extraPrefixes: [String], removing removed: Set<String>) -> [String: String] {
        environment.filter { key, _ in
            !removed.contains(key) && (allowedKeys.contains(key) || (allowedPrefixes + extraPrefixes).contains { key.hasPrefix($0) })
        }
    }
}
enum AgentOutputFormat { case jsonLines, jsonDocument }

/// One JSON value per line. Bounds apply to incomplete frames as well as complete
/// messages; a malicious/broken child cannot grow an unterminated buffer forever.
struct AgentJSONLineDecoder {
    let limit: Int
    private var buffer = Data()
    init(limit: Int = 4 * 1024 * 1024) { self.limit = limit }
    mutating func append(_ data: Data) throws -> [[String: Any]] {
        var messages: [[String: Any]] = []
        for byte in data {
            if byte == 10 {
                if buffer.last == 13 { buffer.removeLast() }
                if !buffer.isEmpty {
                    guard let value = try? JSONSerialization.jsonObject(with: buffer) as? [String: Any] else {
                        throw AgentRuntimeError.failure("protocol", "The agent returned invalid JSON.")
                    }
                    messages.append(value)
                }
                buffer.removeAll(keepingCapacity: true)
            } else {
                guard buffer.count < limit else { throw AgentRuntimeError.failure("output_limit", "The agent response exceeded the local limit.") }
                buffer.append(byte)
            }
        }
        return messages
    }
    mutating func finish() throws -> [[String: Any]] {
        if buffer.isEmpty { return [] }
        return try append(Data([10]))
    }
}

/// Pipe framing and the exit/EOF race have one serial owner. A child can leave a
/// descendant holding stdout open, so parent exit has a bounded drain deadline.
final class AgentPipeReader: @unchecked Sendable {
    var onMessages: (@Sendable ([[String: Any]]) -> Void)?
    var onFinished: (@Sendable (Int32) -> Void)?
    var onFailure: (@Sendable (Error) -> Void)?
    private let queue = DispatchQueue(label: "com.sayzen.agent.stdout")
    private var decoder = AgentJSONLineDecoder()
    private var status: Int32?
    private var eof = false
    private var finished = false
    private let format: AgentOutputFormat
    private var document = Data()
    init(format: AgentOutputFormat) { self.format = format }
    func consume(_ data: Data) {
        queue.async { [self] in
            guard !finished else { return }
            do {
                // A stream of lines is bounded line by line (the decoder's limit), not in total: a long task's output
                // adds up. A single document is bounded as a whole.
                if format == .jsonDocument {
                    guard document.count + data.count <= 4 * 1024 * 1024 else { throw AgentRuntimeError.failure("output_limit", "The agent status exceeded the local limit.") }
                    document.append(data)
                    if data.isEmpty { eof = true }
                } else if data.isEmpty { eof = true; onMessages?(try decoder.finish()) }
                else { onMessages?(try decoder.append(data)) }
                if eof, let status { finish(status) }
            } catch { finished = true; onFailure?(error) }
        }
    }
    func parentExited(_ code: Int32) {
        queue.async { [self] in
            guard !finished else { return }; status = code
            if eof { finish(code) }
            else { queue.asyncAfter(deadline: .now() + .milliseconds(500)) { [self] in if !finished { finish(code) } } }
        }
    }
    func cancel() { queue.async { [self] in finished = true } }
    private func finish(_ code: Int32) {
        guard !finished else { return }
        do {
            if format == .jsonDocument {
                guard let value = try JSONSerialization.jsonObject(with: document) as? [String: Any] else { throw AgentRuntimeError.failure("protocol", "The agent returned invalid status JSON.") }
                onMessages?([value]); document.removeAll()
            } else if !eof { onMessages?(try decoder.finish()) }
            finished = true; onFinished?(code)
        }
        catch { finished = true; onFailure?(error) }
    }
}

@MainActor
protocol AgentCLITransport: AnyObject {
    var onMessage: (([String: Any]) -> Void)? { get set }
    var onExit: ((Int32) -> Void)? { get set }
    var onFailure: ((Error) -> Void)? { get set }
    func start(_ specification: AgentLaunchSpecification) throws
    func send(_ message: [String: Any]) async throws
    func stop()
    func waitUntilStopped() async
}
extension AgentCLITransport { func waitUntilStopped() async {} }

@MainActor
private final class AgentProcessExitWaiter {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var settled = false
    func wait() async {
        guard !settled else { return }
        await withCheckedContinuation { continuation in
            if settled { continuation.resume() } else { continuations.append(continuation) }
        }
    }
    func settle() {
        guard !settled else { return }; settled = true
        let pending = continuations; continuations.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

/// No shell for tasks/status. Child stderr is drained and discarded: it can
/// contain auth URLs, tokens or private tool output and must never become a log.
@MainActor
final class ProcessAgentCLITransport: AgentCLITransport {
    var onMessage: (([String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onFailure: ((Error) -> Void)?
    private var processID: pid_t?
    private var processExit: AgentProcessExitWaiter?
    private var input: Pipe?
    private var output: Pipe?
    private var errors: Pipe?
    private var reader: AgentPipeReader?
    private var generation = UUID()
    private var ended = false
    private let writer = DispatchQueue(label: "com.sayzen.agent.stdin")

    func start(_ specification: AgentLaunchSpecification) throws {
        guard processID == nil else { throw AgentRuntimeError.failure("invalid_request", "An agent process is already running.") }
        guard specification.executable.isFileURL, FileManager.default.isExecutableFile(atPath: specification.executable.path) else {
            throw AgentRuntimeError.failure("not_installed", "The agent executable is unavailable.")
        }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        let reader = AgentPipeReader(format: specification.outputFormat)
        let owner = generation
        var environment = AgentEnvironment.filtered(ProcessInfo.processInfo.environment, extraPrefixes: specification.environmentPrefixes, removing: specification.removedEnvironmentKeys)
        // The PATH their terminal has, so the agent finds the tools (node, git, bun…) the person uses.
        environment["PATH"] = LoginShellPath.current
        input = stdin; output = stdout; errors = stderr; self.reader = reader
        reader.onMessages = { [weak self] messages in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == owner, !self.ended else { return }
                for message in messages { guard self.generation == owner, !self.ended else { break }; self.onMessage?(message) }
            }
        }
        reader.onFinished = { [weak self] status in
            DispatchQueue.main.async { [weak self] in self?.exited(status, owner: owner) }
        }
        reader.onFailure = { [weak self] error in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == owner, !self.ended else { return }
                self.onFailure?(error); self.stop()
            }
        }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            reader.consume(data)
            if data.isEmpty { handle.readabilityHandler = nil }
        }
        // At end of file the handler would be called again and again with nothing: it stops there.
        stderr.fileHandleForReading.readabilityHandler = { handle in if handle.availableData.isEmpty { handle.readabilityHandler = nil } }
        do {
            let pid = try spawn(specification, environment: environment, stdin: stdin, stdout: stdout, stderr: stderr)
            processID = pid
            let exited = AgentProcessExitWaiter(); processExit = exited
            // Only the child's copies remain open for these pipe ends.
            try? stdin.fileHandleForReading.close()
            try? stdout.fileHandleForWriting.close()
            try? stderr.fileHandleForWriting.close()
            DispatchQueue.global(qos: .utility).async {
                var status: Int32 = 0
                var result: pid_t
                repeat { result = waitpid(pid, &status, 0) } while result == -1 && errno == EINTR
                // Atomic spawn group ownership survives natural parent exit.
                // Clean its remaining tools before announcing retirement/exit.
                if pid > 1, pid != getpgrp() { _ = killpg(pid, SIGKILL) }
                let code = result == pid ? ((status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)) : -1
                reader.parentExited(code)
                Task { @MainActor in exited.settle() }
            }
        } catch {
            detach(); ended = true
            throw AgentRuntimeError.failure("start_failed", "The agent process could not start.")
        }
    }

    func send(_ message: [String: Any]) async throws {
        try Task.checkCancellation()
        guard !ended, processID != nil, let handle = input?.fileHandleForWriting,
              JSONSerialization.isValidJSONObject(message) else { throw AgentRuntimeError.failure("crashed", "The agent process is unavailable.") }
        var data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
        guard data.count <= 4 * 1024 * 1024 else { throw AgentRuntimeError.failure("invalid_request", "The agent input exceeded the local limit.") }
        data.append(10)
        let payload = data
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writer.async {
                do { try handle.write(contentsOf: payload); continuation.resume() }
                catch { continuation.resume(throwing: AgentRuntimeError.failure("crashed", "The agent input stream closed.")) }
            }
        }
        try Task.checkCancellation()
    }

    private func exited(_ status: Int32, owner: UUID) {
        guard owner == generation, !ended else { return }
        ended = true; detach(); onExit?(status)
    }

    func stop() {
        guard !ended else { return }
        ended = true; generation = UUID()
        terminateOwnedProcesses()
        detach()
    }

    private func terminateOwnedProcesses() {
        guard let pid = processID, pid > 1, pid != getpgrp() else { return }
        // POSIX_SPAWN_SETPGROUP(group0) atomically created this child's group.
        // An inherited/shared group is never a possible target.
        _ = killpg(pid, SIGKILL)
    }

    func waitUntilStopped() async { await processExit?.wait() }

    private func spawn(_ specification: AgentLaunchSpecification, environment: [String: String],
                       stdin: Pipe, stdout: Pipe, stderr: Pipe) throws -> pid_t {
        do {
            return try OwnedProcess.spawn(executable: specification.executable.path, arguments: specification.arguments,
                                          directory: specification.directory?.path, environment: environment, stdin: stdin, stdout: stdout, stderr: stderr)
        } catch OwnedProcess.SpawnError.directory {
            throw AgentRuntimeError.failure("start_failed", "Could not open the agent working folder.")
        } catch OwnedProcess.SpawnError.start {
            throw AgentRuntimeError.failure("start_failed", "The agent process could not start.")
        } catch {
            throw AgentRuntimeError.failure("start_failed", "Could not prepare agent process ownership.")
        }
    }

    private func detach() {
        reader?.cancel(); reader = nil
        output?.fileHandleForReading.readabilityHandler = nil
        errors?.fileHandleForReading.readabilityHandler = nil
        try? input?.fileHandleForWriting.close()
        try? output?.fileHandleForReading.close()
        try? errors?.fileHandleForReading.close()
        input = nil; output = nil; errors = nil
    }
}

/// Shared request correlation for Codex JSON-RPC; Claude uses the same channel's
/// unsolicited JSON event callback. Cancellation owns one pending request only.
@MainActor
final class AgentCLIChannel {
    let transport: any AgentCLITransport
    var onMessage: (([String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onFailure: ((Error) -> Void)?
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var deadlines: [Int: Task<Void, Never>] = [:]
    private var nextID = 1
    private var closed = false
    init(transport: any AgentCLITransport) {
        self.transport = transport
        transport.onMessage = { [weak self] message in self?.receive(message) }
        transport.onExit = { [weak self] code in
            guard let self, !self.closed else { return }
            self.finish(AgentRuntimeError.failure("crashed", "The agent process exited.")); self.onExit?(code)
        }
        transport.onFailure = { [weak self] error in
            guard let self, !self.closed else { return }
            self.finish(error); self.onFailure?(error)
        }
    }
    func start(_ specification: AgentLaunchSpecification) throws { try transport.start(specification) }
    func send(_ message: [String: Any]) async throws { guard !closed else { throw AgentRuntimeError.failure("crashed", "The agent session is closed.") }; try await transport.send(message) }
    func request(_ method: String, params: [String: Any] = [:], timeout: Duration = .seconds(12)) async throws -> [String: Any] {
        try Task.checkCancellation()
        let id = nextID; nextID += 1
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !closed, !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                pending[id] = continuation
                deadlines[id] = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self?.resolve(id, result: .failure(AgentRuntimeError.failure("timedOut", "The agent request timed out.")))
                }
                Task { [weak self] in
                    do { try await self?.send(["id": id, "method": method, "params": params]) }
                    catch { self?.resolve(id, result: .failure(error)) }
                }
            }
        } onCancel: { Task { @MainActor [weak self] in self?.resolve(id, result: .failure(CancellationError())) } }
    }
    private func receive(_ message: [String: Any]) {
        guard !closed else { return }
        // Server requests have their own ID namespace. An id-bearing method is
        // not a response to our request even when those numeric IDs collide.
        if message["method"] as? String != nil { onMessage?(message); return }
        if let id = message["id"] as? Int, pending[id] != nil {
            if message["error"] != nil { resolve(id, result: .failure(AgentRuntimeError.failure("agent", "The agent rejected the request."))) }
            else if let result = message["result"] as? [String: Any] { resolve(id, result: .success(result)) }
            else { resolve(id, result: .failure(AgentRuntimeError.failure("protocol", "The agent response was incomplete."))) }
        } else { onMessage?(message) }
    }
    private func resolve(_ id: Int, result: Result<[String: Any], Error>) {
        deadlines.removeValue(forKey: id)?.cancel()
        pending.removeValue(forKey: id)?.resume(with: result)
    }
    private func finish(_ error: Error) {
        guard !closed else { return }; closed = true
        for id in Array(pending.keys) { resolve(id, result: .failure(error)) }
    }
    func close() { finish(CancellationError()); transport.stop() }
    func waitUntilStopped() async { await transport.waitUntilStopped() }
}
