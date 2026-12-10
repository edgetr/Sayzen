import CryptoKit
import Foundation
import Security
import XCTest
@testable import Sayzen

/// The sealed credentials file and direct Keychain master-key storage. Keychain tests create an isolated
/// temporary keychain outside the user's search list so the user's login keychain is never touched.
@MainActor final class CredentialStoreTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent(CredentialStore.fileName) }
    private let master = SymmetricKey(size: .bits256)
    private var testKeychains: [String] = []

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-credentials-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDown() async throws {
        for path in testKeychains { _ = Self.run("/usr/bin/security", ["delete-keychain", path]) }
        testKeychains = []
        try? FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    private static func run(_ executable: String, _ arguments: [String]) -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (-1, Data()) }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    private func freshKeychain() throws -> (path: String, ref: SecKeychain) {
        let path = directory.appendingPathComponent("test-\(UUID()).keychain-db").path
        XCTAssertEqual(Self.run("/usr/bin/security", ["create-keychain", "-p", "test", path]).status, 0)
        testKeychains.append(path)
        XCTAssertEqual(Self.run("/usr/bin/security", ["unlock-keychain", "-p", "test", path]).status, 0)
        let searched = String(decoding: Self.run("/usr/bin/security", ["list-keychains", "-d", "user"]).output, as: UTF8.self)
        XCTAssertFalse(searched.contains(path))
        var keychain: SecKeychain?
        XCTAssertEqual(SecKeychainOpen(path, &keychain), errSecSuccess)
        return (path, try XCTUnwrap(keychain))
    }

    private func store(key: SymmetricKey? = nil) -> CredentialStore {
        let key = key ?? master
        return CredentialStore(file: file, master: { key })
    }

    func testSecretsAreSealedAndReadBackAfterARelaunch() throws {
        try store().write(Data("sk-or-secret-value".utf8), account: "openrouter-api-key")
        let sealed = try Data(contentsOf: file)
        XCTAssertNil(sealed.range(of: Data("sk-or-secret-value".utf8)))
        XCTAssertNil(sealed.range(of: Data("openrouter".utf8)))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        let relaunched = store()
        XCTAssertEqual(try relaunched.read("openrouter-api-key"), Data("sk-or-secret-value".utf8))
        try relaunched.remove("openrouter-api-key")
        XCTAssertNil(try store().read("openrouter-api-key"))
    }

    func testAnotherMasterKeyLeavesTheFileAlone() throws {
        try store().write(Data("sk-ant".utf8), account: "anthropic-api-key")
        let before = try Data(contentsOf: file)
        let other = store(key: SymmetricKey(size: .bits256))
        XCTAssertThrowsError(try other.read("anthropic-api-key")) { XCTAssertEqual($0 as? StorageError, .credentialsUnreadable) }
        XCTAssertThrowsError(try other.write(Data("replacement".utf8), account: "anthropic-api-key"))
        XCTAssertThrowsError(try other.historyKey(create: true))
        XCTAssertFalse(other.contains("anthropic-api-key"))
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testWithoutTheMasterKeyNothingIsReadMovedOrWritten() throws {
        let unavailable = CredentialStore(file: file, master: { throw MasterKey.Failure.unavailable("denied") })
        XCTAssertThrowsError(try unavailable.read("openai-api-key")) { XCTAssertEqual($0 as? StorageError, .credentialsUnavailable) }
        XCTAssertThrowsError(try unavailable.write(Data("x".utf8), account: "openai-api-key"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testOnlySealedCredentialsAreLoadedAndHistoryKeyPersists() throws {
        // A generic-password keychain source is deliberately absent from the store's interface.
        XCTAssertNil(try store().read("account"))
        XCTAssertNil(try store().read("connection-notion"))
        XCTAssertNil(try store().read("openrouter-api-key"))
        XCTAssertNil(try store().historyKey(create: false))
        let made = try XCTUnwrap(store().historyKey(create: true))
        let again = try XCTUnwrap(store().historyKey(create: false))
        XCTAssertEqual(made.withUnsafeBytes { Data($0) }, again.withUnsafeBytes { Data($0) })
    }

    func testFromKeychainCreatesOneKeyAndReadsItBack() throws {
        let (path, keychain) = try freshKeychain()
        let first = try MasterKey.fromKeychain(keychain)
        let second = try MasterKey.fromKeychain(keychain)
        let firstBytes = first.withUnsafeBytes { Data($0) }
        XCTAssertEqual(firstBytes.count, MasterKey.length)
        XCTAssertEqual(second.withUnsafeBytes { Data($0) }, firstBytes)
        XCTAssertEqual(Self.run("/usr/bin/security", ["find-generic-password", "-s", MasterKey.service, "-a", MasterKey.account, path]).status, 0)
    }

    func testFromKeychainNeverReplacesAnInvalidItem() throws {
        let (path, keychain) = try freshKeychain()
        var item: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: MasterKey.service,
            kSecAttrAccount: MasterKey.account,
            kSecAttrLabel: MasterKey.service,
            kSecValueData: Data("short".utf8),
            kSecUseKeychain: keychain,
        ]
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        XCTAssertThrowsError(try MasterKey.fromKeychain(keychain))
        // The existing item stays untouched so a sealed store is never orphaned.
        item = [kSecClass: kSecClassGenericPassword, kSecAttrService: MasterKey.service, kSecAttrAccount: MasterKey.account,
                kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne, kSecMatchSearchList: [keychain]]
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(item as CFDictionary, &result), errSecSuccess)
        XCTAssertEqual(result as? Data, Data("short".utf8))
        _ = path
    }

    func testTheAppKeepsProviderKeysInTheInjectedStore() throws {
        let credentials = CredentialStore.ephemeral()
        try credentials.write(Data("sk-saved".utf8), account: CredentialStore.apiKeyAccount(.openAI))
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false, credentials: credentials)
        defer { model.shutdown() }
        XCTAssertTrue(model.providerHasKey(.openAI)); XCTAssertFalse(model.providerHasKey(.anthropic))
        try model.saveProviderKey(.anthropic, key: " sk-ant-new ")
        XCTAssertEqual(try credentials.read("anthropic-api-key"), Data("sk-ant-new".utf8))
        XCTAssertTrue(model.providerHasKey(.anthropic))
        try model.removeProviderKey(.anthropic)
        XCTAssertNil(try credentials.read("anthropic-api-key"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "an ephemeral store writes no file")
    }
}
