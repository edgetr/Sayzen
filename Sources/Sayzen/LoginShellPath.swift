import Darwin
import Foundation
import os

/// The PATH the person's terminal has. An app opened from the Dock or at login gets only the system's short PATH,
/// so `claude`, `codex`, `node` or `uvx` installed through npm, bun, Homebrew or a version manager are invisible to
/// it. Like T3 Code and other apps that drive local CLIs, Sayzen asks the person's login shell once
/// (`$SHELL -ilc`, the way Terminal starts it) and adds what `launchctl` holds, then looks for the agents and runs
/// them and MCP servers with that PATH, so they find the same programs they would in Terminal.
enum LoginShellPath {
    /// Where common installs live, searched after the shell's own PATH.
    static let fallbacks = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    static let timeout: TimeInterval = 5
    private static let marker = "__SAYZEN_PATH__"
    private static let state = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// The search path to use now: the login shell's once it has been read, otherwise the app's own plus the usual
    /// install folders.
    static var current: String {
        state.withLock { $0 } ?? combined(login: nil, launchctl: nil, inherited: ProcessInfo.processInfo.environment["PATH"])
    }

    /// Reads the login shell's PATH off the main thread. Later calls read it again (a new install, a changed rc file).
    @discardableResult static func load() async -> String {
        let inherited = ProcessInfo.processInfo.environment["PATH"]
        let value = await Task.detached(priority: .utility) {
            combined(login: shell().flatMap(readLoginShell), launchctl: readLaunchctl(), inherited: inherited)
        }.value
        state.withLock { $0 = value }
        return value
    }

    /// The login shell's entries first, in order, as Terminal would search them; then launchctl's, the app's own
    /// and the usual install folders. Each folder once; only absolute paths.
    static func combined(login: String?, launchctl: String?, inherited: String?) -> String {
        var seen = Set<String>(), folders: [String] = []
        for list: String? in [login, launchctl, inherited, fallbacks.joined(separator: ":")] {
            for part in (list ?? "").split(separator: ":").map(String.init) where part.hasPrefix("/") {
                let folder = part.count > 1 && part.hasSuffix("/") ? String(part.dropLast()) : part
                if seen.insert(folder).inserted { folders.append(folder) }
            }
        }
        return folders.joined(separator: ":")
    }

    /// The first executable called `name` along `path`, as `command -v` would find it.
    static func resolve(_ name: String, in path: String) -> URL? {
        for folder in path.split(separator: ":") {
            let url = URL(fileURLWithPath: String(folder)).appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue,
               FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    /// The person's login shell, from the user database (an app's own SHELL can be missing).
    static func shell() -> String? {
        if let entry = getpwuid(getuid()), let raw = entry.pointee.pw_shell {
            let value = String(cString: raw)
            if value.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: value) { return value }
        }
        let fallback = ProcessInfo.processInfo.environment["SHELL"]
        return fallback.flatMap { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
    }

    /// The command that prints PATH between markers, so whatever the rc files print around it is ignored. fish keeps
    /// PATH as a list.
    static func captureCommand(for shell: String) -> String {
        let value = (shell as NSString).lastPathComponent == "fish" ? "(string join : $PATH)" : "\"$PATH\""
        return "printf '\(marker)%s\(marker)' \(value)"
    }

    /// The text between the markers, if the output has them.
    static func extract(_ output: String) -> String? {
        let parts = output.components(separatedBy: marker)
        guard parts.count >= 3 else { return nil }
        let value = parts[parts.count - 2].trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func readLoginShell(_ shell: String) -> String? {
        run(shell, ["-ilc", captureCommand(for: shell)]).flatMap(extract)
    }

    private static func readLaunchctl() -> String? {
        run("/bin/launchctl", ["getenv", "PATH"])?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    /// Runs a command with no input and a deadline, returning what it printed. A shell that waits for a terminal or
    /// hangs in an rc file is stopped after `timeout`. Something an rc file left running can hold the output open for
    /// as long as it lives, so its end is waited for only briefly: what the shell printed has already arrived.
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = LoginShellPath.timeout) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "dumb"
        process.environment = environment
        let output = OSAllocatedUnfairLock(initialState: Data())
        let drained = DispatchSemaphore(value: 0)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; drained.signal(); return }
            output.withLock { data in if data.count < 1_000_000 { data.append(chunk) } }
        }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { pipe.fileHandleForReading.readabilityHandler = nil; return nil }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 1) == .timedOut { kill(process.processIdentifier, SIGKILL) }
        }
        _ = drained.wait(timeout: .now() + 1)
        pipe.fileHandleForReading.readabilityHandler = nil
        return String(data: output.withLock { $0 }, encoding: .utf8)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
