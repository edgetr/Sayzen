import Foundation
import os

/// Runs a program for one of Sayzen's own tools: in its own process group (stopping it stops everything it started),
/// with the PATH the person's terminal has and only the environment a shell needs (`AgentEnvironment`), a time limit,
/// and bounded output.
enum LocalProcess {
    struct Result: Sendable { var status: Int32; var output: String; var errors: String; var timedOut: Bool }

    /// `extraEnvironment` is set on top of that (git's own settings for a program that runs git, say).
    static func run(_ executable: String, _ arguments: [String], input: String? = nil, directory: String? = nil,
                    timeout: TimeInterval = 60, outputLimit: Int = 64_000, environmentPrefixes: [String] = [],
                    extraEnvironment: [String: String] = [:]) async throws -> Result {
        try Task.checkCancellation()
        var environment = AgentEnvironment.filtered(ProcessInfo.processInfo.environment, extraPrefixes: environmentPrefixes, removing: [])
        environment["PATH"] = LoginShellPath.current
        environment.merge(extraEnvironment) { _, set in set }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        let pid: pid_t
        do { pid = try OwnedProcess.spawn(executable: executable, arguments: arguments, directory: directory, environment: environment, stdin: stdin, stdout: stdout, stderr: stderr) }
        catch OwnedProcess.SpawnError.directory { throw LocalCommandError(message: "That folder can't be opened.") }
        catch { throw LocalCommandError(message: "The program could not be started.") }
        try? stdout.fileHandleForWriting.close(); try? stderr.fileHandleForWriting.close(); try? stdin.fileHandleForReading.close()
        // Written alongside the run, so a program that reads slowly can't stall Sayzen on a full pipe.
        let writer = stdin.fileHandleForWriting, bytes = Data((input ?? "").utf8)
        Task.detached { if !bytes.isEmpty { try? writer.write(contentsOf: bytes) }; try? writer.close() }
        let output = PipeOutput(stdout.fileHandleForReading, limit: outputLimit)
        let errors = PipeOutput(stderr.fileHandleForReading, limit: outputLimit)
        let waiter = Task.detached { () -> Int32 in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            return status
        }
        let expired = OSAllocatedUnfairLock(initialState: false)
        let deadline = Task {
            try await Task.sleep(for: .seconds(timeout))
            expired.withLock { $0 = true }
            OwnedProcess.signalGroup(pid, SIGTERM)
            try await Task.sleep(for: .seconds(2))
            OwnedProcess.signalGroup(pid, SIGKILL)
        }
        let status = await withTaskCancellationHandler { await waiter.value } onCancel: {
            OwnedProcess.signalGroup(pid, SIGTERM)
            Task.detached { try? await Task.sleep(for: .seconds(2)); OwnedProcess.signalGroup(pid, SIGKILL) }
        }
        deadline.cancel()
        // Anything the command left running in its group goes with it.
        OwnedProcess.signalGroup(pid, SIGKILL)
        // Something the command started outside its group can keep the output open after it; what was printed by
        // then is the answer, and the tool doesn't wait for that program to end.
        let out = await output.collected(), err = await errors.collected()
        try Task.checkCancellation()
        let exit = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return Result(status: exit, output: String(decoding: out, as: UTF8.self), errors: String(decoding: err, as: UTF8.self), timedOut: expired.withLock { $0 })
    }

    /// Reads a pipe on a thread of its own, keeping at most `limit` bytes.
    private final class PipeOutput: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var ended = false

        init(_ handle: FileHandle, limit: Int) {
            // Not a Swift task: the read blocks for as long as anything holds the pipe open.
            DispatchQueue.global(qos: .utility).async { [self] in
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    lock.withLock { if data.count < limit { data.append(chunk.prefix(limit - data.count)) } }
                }
                lock.withLock { ended = true }
            }
        }

        /// What was read: once the pipe closed, or half a second after the program ended if something still holds it.
        func collected() async -> Data {
            for _ in 0..<50 {
                if lock.withLock({ ended }) { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return lock.withLock { data }
        }
    }
}

/// Sayzen's own hands on the Mac: a shell command, an AppleScript or JavaScript for Automation script (Mail,
/// Calendar, Reminders, Notes, Music, Finder and any scriptable app), and the person's Shortcuts. Each asks first by
/// default; the approval shows the exact command, script or shortcut.
enum MacActions {
    static func shell(_ arguments: [String: Any]) async throws -> String {
        let command = (arguments["command"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { throw LocalCommandError(message: "Give the command to run.") }
        guard command.utf8.count <= 16_000 else { throw LocalCommandError(message: "The command is too long.") }
        let folder = try folder(arguments["folder"])
        let shell = LoginShellPath.shell() ?? "/bin/zsh"
        let result = try await LocalProcess.run(shell, ["-c", command], directory: folder, timeout: timeout(arguments, default: 120))
        return report(result)
    }

    static func script(_ arguments: [String: Any]) async throws -> String {
        let source = arguments["script"] as? String ?? ""
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LocalCommandError(message: "Give the script to run.") }
        guard source.utf8.count <= 64_000 else { throw LocalCommandError(message: "The script is too long.") }
        let language = (arguments["language"] as? String)?.lowercased() == "javascript" ? ["-l", "JavaScript"] : []
        // The script arrives on standard input, so nothing of it lands in a temporary file.
        let result = try await LocalProcess.run("/usr/bin/osascript", language + ["-"], input: source, timeout: timeout(arguments, default: 60))
        return report(result)
    }

    static func shortcuts(_ arguments: [String: Any]) async throws -> String {
        switch arguments["action"] as? String ?? "run" {
        case "list":
            let result = try await LocalProcess.run("/usr/bin/shortcuts", ["list"], timeout: 30)
            let names = result.output.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
            return json(["shortcuts": Array(names.prefix(500))])
        case "run":
            let name = (arguments["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw LocalCommandError(message: "Name the shortcut to run.") }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-shortcut-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            var call = ["run", name, "--output-path", folder.appendingPathComponent("output").path]
            if let input = arguments["input"] as? String, !input.isEmpty {
                let path = folder.appendingPathComponent("input.txt")
                try Data(input.utf8).write(to: path)
                call += ["--input-path", path.path]
            }
            let result = try await LocalProcess.run("/usr/bin/shortcuts", call, timeout: timeout(arguments, default: 120))
            var value = reportObject(result)
            // Only the start of what it returned is read: a shortcut can hand back a whole video.
            if let handle = try? FileHandle(forReadingFrom: folder.appendingPathComponent("output")) {
                defer { try? handle.close() }
                if let output = try? handle.read(upToCount: 32_001), !output.isEmpty {
                    value["shortcut_output"] = String(decoding: output.prefix(32_000), as: UTF8.self)
                    if output.count > 32_000 { value["shortcut_output_truncated"] = true }
                }
            }
            return json(value)
        default: throw LocalCommandError(message: "Use action list or run.")
        }
    }

    private static func folder(_ value: Any?) throws -> String? {
        guard let raw = value as? String, !raw.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let path = (raw as NSString).expandingTildeInPath
        var directory: ObjCBool = false
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else { throw LocalCommandError(message: "That folder doesn't exist.") }
        return path
    }
    private static func timeout(_ arguments: [String: Any], default value: TimeInterval) -> TimeInterval {
        min(600, max(1, (arguments["timeout_seconds"] as? Double) ?? (arguments["timeout_seconds"] as? Int).map(Double.init) ?? value))
    }
    private static func reportObject(_ result: LocalProcess.Result) -> [String: Any] {
        var value: [String: Any] = ["exit_code": result.status, "output": String(result.output.suffix(32_000))]
        if !result.errors.isEmpty { value["errors"] = String(result.errors.suffix(8_000)) }
        if result.timedOut { value["timed_out"] = true }
        return value
    }
    private static func report(_ result: LocalProcess.Result) -> String { json(reportObject(result)) }
    private static func json(_ value: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}
