import CryptoKit
import Foundation
import Security

// Sayzen's secrets (the provider API keys and the key that seals history and recordings) live in one file,
// credentials.sealed in Sayzen's Application Support folder, sealed with AES-GCM under a 32-byte master key.
// The master key is the only secret in the Keychain, in the item "Sayzen Credentials".
//
// Sayzen is signed with an Apple Developer ID certificate carrying our Team ID, so macOS binds Keychain access
// to Sayzen's bundle identifier and Team ID and preserves access across updates without a helper binary.
//
// Published releases use only this sealed store; old generic-password items are never imported.

/// Gives the master key, or throws.
typealias MasterKeySource = () throws -> SymmetricKey

enum MasterKey {
    static let service = "Sayzen Credentials"
    static let account = "Sayzen Key"
    static let length = 32

    enum Failure: Error {
        case unavailable(String)
    }

    /// The live source: reads or creates the master key in the user's login Keychain.
    static func live() -> MasterKeySource {
        { try fromKeychain() }
    }

    /// Reads or creates the master key item in the Keychain. `keychain` names an isolated test keychain.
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
