import CryptoKit
import Foundation
import Security

// Sayzen's secrets (the provider API keys and the key that seals history and recordings) live in one file,
// credentials.sealed in Sayzen's Application Support folder, sealed with AES-GCM under a 32-byte master key.
// The master key is the only secret in the Keychain, in the item "Sayzen Credentials", and Sayzen gets it
// once per launch from its keychain helper (native/keychain/main.swift).
//
// Sayzen is signed without an Apple Team ID, so macOS remembers keychain access by the exact code hash of
// the program that asked, and Sayzen's changes with every build. The helper is one fixed, committed binary
// that every release ships unchanged, so the one approval it needs lasts across updates. It gives the key
// only to a signed, hardened, unmodified Sayzen. Development builds, which it refuses, read the same item
// themselves.
//
// Published releases use only this sealed store; old generic-password items are never imported.

/// Gives the master key, or throws.
typealias MasterKeySource = () throws -> SymmetricKey

enum MasterKey {
    static let service = "Sayzen Credentials"
    static let account = "Sayzen Key"
    static let length = 32
    /// The helper's exit statuses for a caller it does not serve (native/keychain/main.swift).
    static let notServed: Set<Int32> = [3, 6]

    enum Failure: Error {
        /// The helper does not serve this Sayzen: a development build, or one changed after signing.
        case notServed(Int32)
        case unavailable(String)
    }

    /// The live source: the helper next to Sayzen's executable, and the Keychain itself for a Sayzen the
    /// helper does not serve or one without the helper (`swift run`).
    static func live() -> MasterKeySource {
        let helper = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("sayzen-keychain")
        return chained(helper: helper.flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil },
                       fallback: { try fromKeychain() })
    }

    static func chained(helper: URL?, fallback: @escaping MasterKeySource) -> MasterKeySource {
        return {
            guard let helper else { return try fallback() }
            do { return try fromHelper(helper) } catch Failure.notServed(let status) {
                NSLog("Sayzen: the keychain helper does not serve this build (status \(status)); using the Keychain directly.")
                return try fallback()
            }
        }
    }

    /// Runs the helper with nothing from Sayzen's environment and takes the key from its handover: Mach messages
    /// on a port only Sayzen receives on, which the helper gets as its RPC-alert exception port. The helper
    /// answers only when the kernel's audit token for Sayzen's answer names its parent, so no process that shares
    /// a descriptor with the helper can read the key (native/keychain/main.swift, "handover").
    static func fromHelper(_ helper: URL, arguments: [String] = ["read"]) throws -> SymmetricKey {
        let task = mach_task_self_
        var port = mach_port_t(MACH_PORT_NULL)
        guard mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &port) == KERN_SUCCESS else {
            throw Failure.unavailable("The keychain helper could not start.")
        }
        defer { mach_port_mod_refs(task, port, MACH_PORT_RIGHT_RECEIVE, -1) }
        guard mach_port_insert_right(task, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
            throw Failure.unavailable("The keychain helper could not start.")
        }
        defer { mach_port_deallocate(task, port) }
        let output = Pipe(), errors = Pipe()
        let pid = try spawn(helper, arguments: arguments, port: port, output: output, errors: errors)
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()

        var answer = mach_port_t(MACH_PORT_NULL)
        defer { if answer != mach_port_t(MACH_PORT_NULL) { mach_port_mod_refs(task, answer, MACH_PORT_RIGHT_RECEIVE, -1) } }
        var handed: Data?
        var waitStatus: Int32 = 0, exited = false
        while handed == nil {
            let listening = answer == mach_port_t(MACH_PORT_NULL) ? port : answer
            if let message = HelperMessage.receive(on: listening, timeout: exited ? 0 : 200) {
                // Only the helper Sayzen started is answered or believed.
                guard message.sender == pid else { message.destroy(); continue }
                if listening == port, message.id == HelperMessage.request, message.body.isEmpty, message.replyIsSendOnce {
                    guard mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &answer) == KERN_SUCCESS else { message.destroy(); break }
                    if !HelperMessage.answer(message, with: answer) { break }
                } else if listening == answer, message.id == HelperMessage.key, message.body.count == length {
                    handed = message.body
                } else {
                    message.destroy()
                }
                continue
            }
            if exited { break }
            if waitpid(pid, &waitStatus, WNOHANG) == pid { exited = true }
        }
        if !exited { while waitpid(pid, &waitStatus, 0) < 0 && errno == EINTR {} }
        _ = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile().prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // WIFEXITED and WEXITSTATUS.
        let normal = waitStatus & 0x7f == 0
        let status = (waitStatus >> 8) & 0xff
        guard normal, status == 0 else {
            if normal, notServed.contains(status) { throw Failure.notServed(status) }
            // The helper's messages carry no secret.
            NSLog("Sayzen: the keychain helper failed (status \(status)): \(message)")
            throw Failure.unavailable(message)
        }
        // Only a handover counts: the key is never taken from a file descriptor (security.md, "Keychain helper").
        guard let handed else { throw Failure.unavailable("The keychain helper gave no key.") }
        return SymmetricKey(data: handed)
    }

    /// Starts the helper with an empty environment, from "/", with nothing open but its input (empty), its output
    /// and errors, and Sayzen's handover port as its RPC-alert exception port.
    private static func spawn(_ helper: URL, arguments: [String], port: mach_port_t, output: Pipe, errors: Pipe) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw Failure.unavailable("The keychain helper could not start.") }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw Failure.unavailable("The keychain helper could not start.") }
        defer { posix_spawnattr_destroy(&attributes) }
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all); sigemptyset(&none)
        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setsigdefault(&attributes, &all) == 0,
              posix_spawnattr_setsigmask(&attributes, &none) == 0,
              posix_spawnattr_setexceptionports_np(&attributes, exception_mask_t(EXC_MASK_RPC_ALERT), port,
                                                   exception_behavior_t(EXCEPTION_DEFAULT), thread_state_flavor_t(THREAD_STATE_NONE)) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, errors.fileHandleForWriting.fileDescriptor, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, "/") == 0 else {
            throw Failure.unavailable("The keychain helper could not start.")
        }
        var argv = ([helper.path] + arguments).map { strdup($0) } + [nil]
        defer { for pointer in argv { free(pointer) } }
        var envp: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        let result = argv.withUnsafeMutableBufferPointer { arguments in
            envp.withUnsafeMutableBufferPointer { values in
                posix_spawn(&pid, helper.path, &actions, &attributes, arguments.baseAddress!, values.baseAddress!)
            }
        }
        guard result == 0 else { throw Failure.unavailable("The keychain helper could not start.") }
        return pid
    }

    /// The same item, read or made by Sayzen itself. `keychain` names a test keychain.
    static func fromKeychain(_ keychain: SecKeychain? = nil) throws -> SymmetricKey {
        func read() -> (OSStatus, Data?) {
            var search: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
                                           kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
            if let keychain { search[kSecMatchSearchList] = [keychain] }
            var result: CFTypeRef?
            let status = SecItemCopyMatching(search as CFDictionary, &result)
            return (status, result as? Data)
        }
        var (status, data) = read()
        if status == errSecItemNotFound {
            var item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
                                         kSecAttrLabel: service,
                                         kSecValueData: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }]
            if let keychain { item[kSecUseKeychain] = keychain }
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess || added == errSecDuplicateItem else { throw Failure.unavailable("The key could not be stored (\(added)).") }
            (status, data) = read()
        }
        guard status == errSecSuccess, let data, data.count == length else { throw Failure.unavailable("The key could not be read (\(status)).") }
        return SymmetricKey(data: data)
    }
}

/// The sealed credentials file. Every secret is read from and written through it; a store that could not
/// get the master key or open the file refuses both, and never replaces the file.
final class CredentialStore: @unchecked Sendable {
    static let historyAccount = "history-key"
    static func apiKeyAccount(_ provider: LLMProvider) -> String { "\(provider.rawValue)-api-key" }
    static let fileName = "credentials.sealed"
    private static let context = Data("sayzen-credentials-v1".utf8)

    struct Contents: Codable, Equatable {
        var version = 1
        var items: [String: Data] = [:]
        /// Old items that hold another secret than the file (written by an earlier Sayzen after the move).
        /// They stay, and are not read again.
        var keptLegacy: [String] = []
    }

    /// nil keeps everything in memory.
    let file: URL?
    private let master: MasterKeySource
    private let lock = NSLock()
    private var state: State = .unloaded
    private enum State { case unloaded, ready(SymmetricKey, Contents), failed(StorageError) }

    init(file: URL?, master: @escaping MasterKeySource) {
        self.file = file; self.master = master
    }
    /// Sayzen's own store, in `directory`.
    static func live(directory: URL) -> CredentialStore {
        CredentialStore(file: directory.appendingPathComponent(fileName), master: MasterKey.live())
    }
    /// A store for tests and fixtures: in memory, under a random key, without the Keychain.
    static func ephemeral() -> CredentialStore {
        let key = SymmetricKey(size: .bits256)
        return CredentialStore(file: nil, master: { key })
    }

    func read(_ account: String) throws -> Data? {
        try locked { try loaded().1.items[account] }
    }
    func contains(_ account: String) -> Bool { ((try? read(account)) ?? nil) != nil }
    func write(_ value: Data, account: String) throws {
        try locked {
            let (key, contents) = try loaded()
            var next = contents; next.items[account] = value
            try commit(next, key: key)
        }
    }
    func remove(_ account: String) throws {
        try locked {
            let (key, contents) = try loaded()
            guard contents.items[account] != nil else { return }
            var next = contents; next.items[account] = nil
            try commit(next, key: key)
        }
    }
    /// The key that seals history and recordings. With `create`, a new one is made only when there is
    /// none in the sealed store.
    func historyKey(create: Bool) throws -> SymmetricKey? {
        try locked {
            let (key, contents) = try loaded()
            if let data = contents.items[Self.historyAccount] {
                guard data.count == 32 else { throw StorageError.invalidKey }
                return SymmetricKey(data: data)
            }
            guard create else { return nil }
            let made = SymmetricKey(size: .bits256)
            var next = contents; next.items[Self.historyAccount] = made.withUnsafeBytes { Data($0) }
            try commit(next, key: key)
            return made
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    private func loaded() throws -> (SymmetricKey, Contents) {
        switch state {
        case .ready(let key, let contents): return (key, contents)
        case .failed(let error): throw error
        case .unloaded: break
        }
        do {
            let key: SymmetricKey
            do { key = try master() } catch { throw StorageError.credentialsUnavailable }
            var contents = Contents()
            if let file, FileManager.default.fileExists(atPath: file.path) {
                do { contents = try Self.open(Data(contentsOf: file), key: key) } catch { throw StorageError.credentialsUnreadable }
            }
            state = .ready(key, contents)
            return (key, contents)
        } catch let error as StorageError {
            state = .failed(error)
            throw error
        }
    }

    private func commit(_ contents: Contents, key: SymmetricKey) throws {
        if let file {
            try Self.seal(contents, key: key).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        state = .ready(key, contents)
    }

    static func seal(_ contents: Contents, key: SymmetricKey) throws -> Data {
        guard let combined = try AES.GCM.seal(JSONEncoder().encode(contents), using: key, authenticating: context).combined else {
            throw StorageError.credentialsUnreadable
        }
        return combined
    }
    static func open(_ data: Data, key: SymmetricKey) throws -> Contents {
        try JSONDecoder().decode(Contents.self, from: AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: context))
    }
}

/// One message of the keychain helper's handover (native/keychain/main.swift): its id, the bytes after its header,
/// the process that sent it by the kernel's audit token, and the reply right it carries.
struct HelperMessage {
    static let request: mach_msg_id_t = 0x5359_4B01
    static let answer: mach_msg_id_t = 0x5359_4B02
    static let key: mach_msg_id_t = 0x5359_4B03
    private static let headerSize = MemoryLayout<mach_msg_header_t>.size

    var header: mach_msg_header_t
    var body: Data
    var sender: pid_t

    var id: mach_msg_id_t { header.msgh_id }
    var replyIsSendOnce: Bool {
        header.msgh_bits & 0x1f == mach_msg_bits_t(MACH_MSG_TYPE_PORT_SEND_ONCE) && header.msgh_remote_port != mach_port_t(MACH_PORT_NULL)
    }

    /// A message without ports or out-of-line memory, at most 64 bytes after its header; anything else is destroyed.
    static func receive(on port: mach_port_t, timeout: mach_msg_timeout_t) -> HelperMessage? {
        var buffer = [UInt8](repeating: 0, count: 256)
        defer { _ = buffer.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        return buffer.withUnsafeMutableBytes { raw -> HelperMessage? in
            let header = raw.baseAddress!.assumingMemoryBound(to: mach_msg_header_t.self)
            // MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT): the kernel adds the sender's audit token.
            let options = MACH_RCV_MSG | MACH_RCV_TIMEOUT | (MACH_RCV_TRAILER_AUDIT << 24)
            guard mach_msg(header, options, 0, mach_msg_size_t(raw.count), port, timeout, mach_port_t(MACH_PORT_NULL)) == MACH_MSG_SUCCESS else {
                return nil
            }
            let size = Int(header.pointee.msgh_size)
            guard header.pointee.msgh_bits & mach_msg_bits_t(MACH_MSGH_BITS_COMPLEX) == 0, size >= headerSize, size <= headerSize + 64 else {
                mach_msg_destroy(header)
                return nil
            }
            let trailer = raw.loadUnaligned(fromByteOffset: (size + 3) & ~3, as: mach_msg_audit_trailer_t.self)
            // The audit token's sixth word is the process ID.
            return HelperMessage(header: header.pointee, body: Data(raw[headerSize..<size]),
                                 sender: pid_t(bitPattern: trailer.msgh_audit.val.5))
        }
    }

    /// Answers a request with a send-once right to `port`, which Sayzen alone receives on.
    static func answer(_ request: HelperMessage, with port: mach_port_t) -> Bool {
        var reply = mach_msg_header_t()
        reply.msgh_bits = mach_msg_bits_t(MACH_MSG_TYPE_MOVE_SEND_ONCE) | (mach_msg_bits_t(MACH_MSG_TYPE_MAKE_SEND_ONCE) << 8)
        reply.msgh_size = mach_msg_size_t(headerSize)
        reply.msgh_remote_port = request.header.msgh_remote_port
        reply.msgh_local_port = port
        reply.msgh_id = answer
        let sent = mach_msg(&reply, MACH_SEND_MSG | MACH_SEND_TIMEOUT, reply.msgh_size, 0, mach_port_t(MACH_PORT_NULL), 5_000,
                            mach_port_t(MACH_PORT_NULL))
        if sent != MACH_MSG_SUCCESS { request.destroy() }
        return sent == MACH_MSG_SUCCESS
    }

    /// Releases the reply right a message carried.
    func destroy() {
        var header = self.header
        mach_msg_destroy(&header)
    }
}
