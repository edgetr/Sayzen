import Foundation

/// Starts a child process as the leader of its own process group, so stopping it can stop everything it started:
/// `killpg` reaches its children and grandchildren, which killing the child alone would leave running.
enum OwnedProcess {
    enum SpawnError: Error { case prepare, directory, start }

    static func spawn(executable: String, arguments: [String], directory: String?, environment: [String: String],
                      stdin: Pipe, stdout: Pipe, stderr: Pipe) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw SpawnError.prepare }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw SpawnError.prepare }
        defer { posix_spawnattr_destroy(&attributes) }
        // Signals start at their defaults with none blocked: a child otherwise inherits whatever its parent ignores
        // (a test runner ignores SIGTERM), and stopping it would wait for the SIGKILL that follows.
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all); sigemptyset(&none)
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawnattr_setsigdefault(&attributes, &all) == 0,
              posix_spawnattr_setsigmask(&attributes, &none) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdin.fileHandleForReading.fileDescriptor, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdout.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stderr.fileHandleForWriting.fileDescriptor, STDERR_FILENO) == 0 else {
            throw SpawnError.prepare
        }
        if let directory, posix_spawn_file_actions_addchdir_np(&actions, directory) != 0 { throw SpawnError.directory }
        // A child that exits without reading its input must not end Sayzen: a write into a pipe nobody reads raises
        // SIGPIPE, whose default is to kill the writer. With this the write fails with EPIPE, which the callers handle.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        var argv = ([executable] + arguments).map { strdup($0) } + [nil]
        var envp = environment.sorted { $0.key < $1.key }.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { for pointer in argv { free(pointer) }; for pointer in envp { free(pointer) } }
        var pid: pid_t = 0
        let result = argv.withUnsafeMutableBufferPointer { arguments in
            envp.withUnsafeMutableBufferPointer { values in
                posix_spawn(&pid, executable, &actions, &attributes, arguments.baseAddress!, values.baseAddress!)
            }
        }
        guard result == 0 else { throw SpawnError.start }
        return pid
    }

    /// Signals the whole group the child leads. A group Sayzen itself belongs to is never a target.
    static func signalGroup(_ pid: pid_t, _ signal: Int32) {
        guard pid > 1, pid != getpgrp() else { return }
        _ = killpg(pid, signal)
    }
}
