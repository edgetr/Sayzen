import CryptoKit
import Foundation
import Security
import XCTest
@testable import Sayzen

/// The keychain helper (native/keychain/main.swift) and Sayzen's own keychain code, against keychains made for
/// the test under the temporary folder. The user's keychains are never named: the shipped helper is only run
/// as a caller it refuses, and the test build of the helper refuses any keychain in the search list.
final class KeychainHelperTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let shipped = root.appendingPathComponent("build/keychain/sayzen-keychain")
    private static let identity = "3A5A9AAABB4F9D1720F898D4E8805C75A7424076"
    private static let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-keychain-tests-\(UUID())", isDirectory: true)
    private static var testHelper: URL?
    private var keychains: [String] = []

    override class func tearDown() { try? FileManager.default.removeItem(at: scratch) }
    override func tearDown() {
        for keychain in keychains { _ = Self.run("/usr/bin/security", ["delete-keychain", keychain]) }
        keychains = []
    }

    @discardableResult
    private static func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil) -> (status: Int32, output: Data, errors: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output; process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (-1, Data(), "could not start \(executable)") }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, data, message)
    }

    /// The same source built with its test mode: a binary of its own, which can name a keychain of its own.
    private func buildTestHelper() throws -> URL {
        if let helper = Self.testHelper { return helper }
        guard Self.run("/usr/bin/xcrun", ["--find", "swiftc"]).status == 0 else { throw XCTSkip("swiftc is not available.") }
        try FileManager.default.createDirectory(at: Self.scratch, withIntermediateDirectories: true)
        let helper = Self.scratch.appendingPathComponent("sayzen-keychain-test")
        let built = Self.run("/usr/bin/xcrun", ["swiftc", "-D", "SAYZEN_KEYCHAIN_TEST", "-framework", "Security", "-o", helper.path,
                                                Self.root.appendingPathComponent("native/keychain/main.swift").path])
        XCTAssertEqual(built.status, 0, built.errors)
        Self.testHelper = helper
        return helper
    }

    /// The test parent (`parentSource`), compiled once.
    private static var parentBinary: URL?
    private func buildParent() throws -> URL {
        if let parent = Self.parentBinary { return parent }
        try FileManager.default.createDirectory(at: Self.scratch, withIntermediateDirectories: true)
        let source = Self.scratch.appendingPathComponent("parent.c")
        try Self.parentSource.write(to: source, atomically: true, encoding: .utf8)
        let parent = Self.scratch.appendingPathComponent("parent")
        let built = Self.run("/usr/bin/xcrun", ["cc", "-o", parent.path, source.path])
        XCTAssertEqual(built.status, 0, built.errors)
        Self.parentBinary = parent
        return parent
    }

    /// A copy of the test parent signed ad hoc (no certificate, so nothing from the keychain) with these options.
    private func adHocParent(_ name: String, _ options: [String]) throws -> String {
        let copy = Self.scratch.appendingPathComponent(name).path
        try? FileManager.default.removeItem(atPath: copy)
        try FileManager.default.copyItem(atPath: try buildParent().path, toPath: copy)
        XCTAssertEqual(Self.run("/usr/bin/codesign", ["--force", "--sign", "-"] + options + [copy]).status, 0)
        return copy
    }

    private func freshKeychain() throws -> String {
        try FileManager.default.createDirectory(at: Self.scratch, withIntermediateDirectories: true)
        let path = Self.scratch.appendingPathComponent("test-\(UUID()).keychain-db").path
        XCTAssertEqual(Self.run("/usr/bin/security", ["create-keychain", "-p", "test", path]).status, 0)
        keychains.append(path)
        XCTAssertEqual(Self.run("/usr/bin/security", ["unlock-keychain", "-p", "test", path]).status, 0)
        // Never one the user's programs search.
        let searched = String(decoding: Self.run("/usr/bin/security", ["list-keychains", "-d", "user"]).output, as: UTF8.self)
        XCTAssertFalse(searched.contains(path))
        return path
    }

    /// Whether an item exists, from its attributes only.
    private func exists(_ keychain: String, service: String, account: String) -> Bool {
        Self.run("/usr/bin/security", ["find-generic-password", "-s", service, "-a", account, keychain]).status == 0
    }

    func testTheShippedHelperAnswersOnlySayzenAndTakesNoOptions() throws {
        guard FileManager.default.isExecutableFile(atPath: Self.shipped.path) else { throw XCTSkip("build/keychain/sayzen-keychain is missing.") }
        // This test process is not a signed Sayzen, whatever its environment says.
        XCTAssertEqual(Self.run(Self.shipped.path, ["read"]).status, 3)
        XCTAssertEqual(Self.run(Self.shipped.path, ["read"], environment: ["HOME": Self.scratch.path]).status, 3)
        XCTAssertEqual(Self.run(Self.shipped.path, ["read", "--no-ui"]).status, 64)
        XCTAssertEqual(Self.run(Self.shipped.path, ["read", "--keychain", "/tmp/any.keychain-db", "--no-ui"]).status, 64)
        XCTAssertEqual(Self.run(Self.shipped.path, ["verify"]).status, 64)
        XCTAssertTrue(Self.run(Self.shipped.path, ["read"]).output.isEmpty)
    }

    func testTheCommittedHelperIsTheOneItsCodeHashNames() throws {
        guard FileManager.default.isExecutableFile(atPath: Self.shipped.path) else { throw XCTSkip("build/keychain/sayzen-keychain is missing.") }
        let recorded = try String(contentsOf: Self.root.appendingPathComponent("build/keychain/cdhash"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let signature = Self.run("/usr/bin/codesign", ["-d", "-vvv", Self.shipped.path]).errors
        XCTAssertTrue(signature.contains("CDHash=\(recorded)\n"), "build/keychain/cdhash does not match the committed helper")
        XCTAssertTrue(signature.contains("Identifier=com.sayzen.mac.keychain\n"))
        XCTAssertTrue(signature.contains("flags=0x10000(runtime)"))
    }

    func testOnANewMacTheHelperMakesOneKeyInItsOwnItemAndKeepsIt() throws {
        let helper = try buildTestHelper()
        let keychain = try freshKeychain()
        let first = Self.run(helper.path, ["read", "--keychain", keychain, "--no-ui"])
        XCTAssertEqual(first.status, 0, first.errors)
        XCTAssertEqual(first.output.count, 32)
        XCTAssertEqual(Self.run(helper.path, ["read", "--keychain", keychain, "--no-ui"]).output, first.output)
        XCTAssertTrue(exists(keychain, service: "Sayzen Credentials", account: "Sayzen Key"))
        // Even the test build never names a keychain the user's programs use.
        let login = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db").path
        XCTAssertEqual(Self.run(helper.path, ["read", "--keychain", login, "--no-ui"]).status, 64)
        XCTAssertEqual(Self.run(helper.path, ["read", "--no-ui"]).status, 64)
    }

    func testTheHelperNeverReplacesAnItemItCannotUse() throws {
        let helper = try buildTestHelper()
        let keychain = try freshKeychain()
        XCTAssertEqual(Self.run("/usr/bin/security", ["add-generic-password", "-s", "Sayzen Credentials", "-a", "Sayzen Key", "-w", "short",
                                                      "-T", helper.path, "-T", "/usr/bin/security", keychain]).status, 0)
        let read = Self.run(helper.path, ["read", "--keychain", keychain, "--no-ui"])
        XCTAssertEqual(read.status, 4)
        XCTAssertTrue(read.output.isEmpty)
        let kept = Self.run("/usr/bin/security", ["find-generic-password", "-s", "Sayzen Credentials", "-a", "Sayzen Key", "-w", keychain])
        XCTAssertEqual(String(decoding: kept.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), "short")
    }

    /// The handover, with callers signed ad hoc and the test build's requirement naming only the identifier: the
    /// answer goes only to the parent that started the helper, by the kernel's audit token, never into a descriptor.
    func testTheKeyGoesOnlyToTheParentThatAnswersAsItself() throws {
        let helper = try buildTestHelper().path
        let requirement = #"identifier "com.sayzen.mac""#
        let hardened = try adHocParent("adhoc-hardened", ["-i", "com.sayzen.mac", "-o", "runtime"])
        let answered = Self.run(hardened, ["mach", helper, "verify", "--requirement", requirement])
        XCTAssertEqual(answered.status, 0, answered.errors)
        XCTAssertEqual(String(decoding: answered.output, as: UTF8.self), "caller ok")
        // Started without Sayzen's port (as by Process, or by hand): nobody to ask, so nothing goes.
        let unasked = Self.run(hardened, ["none", helper, "verify", "--requirement", requirement])
        XCTAssertEqual(unasked.status, 3)
        XCTAssertTrue(unasked.output.isEmpty)
        // A program that set the helper's port, started it from a child and then became that same signed parent:
        // its own answer is not the parent's, and nothing reaches the pipe it shares.
        let attacked = Self.run(hardened, ["attack", helper, "verify", "--requirement", requirement])
        XCTAssertEqual(attacked.status, 3, attacked.errors)
        XCTAssertFalse(attacked.errors.contains("leaked"))
        // The real Sayzen requirement still applies, and an unprotected parent is still refused.
        XCTAssertEqual(Self.run(hardened, ["mach", helper, "verify"]).status, 3)
        XCTAssertEqual(Self.run(try adHocParent("adhoc-plain", ["-i", "com.sayzen.mac"]), ["mach", helper, "verify", "--requirement", requirement]).status, 6)
        XCTAssertEqual(Self.run(try adHocParent("adhoc-other", ["-i", "com.example.other", "-o", "runtime"]),
                                ["mach", helper, "verify", "--requirement", requirement]).status, 3)
    }

    /// Sayzen's own side of the handover: the key comes over Mach, and stays what the helper read.
    func testSayzenTakesTheKeyFromTheHandover() throws {
        let helper = try buildTestHelper()
        let keychain = try freshKeychain()
        let printed = Self.run(helper.path, ["read", "--keychain", keychain, "--no-ui"])
        XCTAssertEqual(printed.status, 0, printed.errors)
        let handed = try MasterKey.fromHelper(helper, arguments: ["read", "--keychain", keychain, "--no-ui", "--handover"])
        XCTAssertEqual(handed.withUnsafeBytes { Data($0) }, printed.output)
        // The handover's helper answers only a parent that gave it a port.
        XCTAssertEqual(Self.run(helper.path, ["read", "--keychain", keychain, "--no-ui", "--handover"]).status, 3)
    }

    /// Parents signed as Sayzen would be: only a hardened Sayzen, unchanged, answering the handover itself, passes.
    /// Opt-in (SAYZEN_SIGNING_TESTS=1, as scripts/release.mjs runs it): it signs with the Sayzen identity.
    func testTheHelperAnswersOnlyAHardenedUnchangedSayzenThroughItsHandover() throws {
        guard ProcessInfo.processInfo.environment["SAYZEN_SIGNING_TESTS"] == "1" else { throw XCTSkip("Set SAYZEN_SIGNING_TESTS=1 to sign test parents.") }
        let helper = try buildTestHelper()
        let parent = try buildParent()
        let debug = Self.scratch.appendingPathComponent("debug.plist")
        try #"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>com.apple.security.get-task-allow</key><true/></dict></plist>"#
            .write(to: debug, atomically: true, encoding: .utf8)
        func signed(_ name: String, _ options: [String]) -> String {
            let copy = Self.scratch.appendingPathComponent(name).path
            try? FileManager.default.removeItem(atPath: copy)
            try? FileManager.default.copyItem(atPath: parent.path, toPath: copy)
            XCTAssertEqual(Self.run("/usr/bin/codesign", ["--force", "--sign", Self.identity] + options + [copy]).status, 0)
            return copy
        }
        let hardened = signed("hardened", ["-i", "com.sayzen.mac", "-o", "runtime"])
        let answered = Self.run(hardened, ["mach", helper.path, "verify"])
        XCTAssertEqual(answered.status, 0, answered.errors)
        XCTAssertEqual(String(decoding: answered.output, as: UTF8.self), "caller ok")
        // Sayzen, but it gave no port: nothing goes to a descriptor someone else could share.
        XCTAssertEqual(Self.run(hardened, ["none", helper.path, "verify"]).status, 3)
        // A program that became Sayzen after its child started the helper.
        let attacked = Self.run(hardened, ["attack", helper.path, "verify"])
        XCTAssertEqual(attacked.status, 3, attacked.errors)
        XCTAssertFalse(attacked.errors.contains("leaked"))
        // Not hardened, or open to a debugger: not protected.
        XCTAssertEqual(Self.run(signed("plain", ["-i", "com.sayzen.mac"]), ["mach", helper.path, "verify"]).status, 6)
        XCTAssertEqual(Self.run(signed("debuggable", ["-i", "com.sayzen.mac", "-o", "runtime", "--entitlements", debug.path]),
                                ["mach", helper.path, "verify"]).status, 6)
        // Not Sayzen, or Sayzen signed by another certificate.
        XCTAssertEqual(Self.run(signed("other", ["-i", "com.example.other", "-o", "runtime"]), ["mach", helper.path, "verify"]).status, 3)
        let adhoc = Self.scratch.appendingPathComponent("adhoc").path
        try? FileManager.default.copyItem(atPath: parent.path, toPath: adhoc)
        XCTAssertEqual(Self.run("/usr/bin/codesign", ["--force", "--sign", "-", "-i", "com.sayzen.mac", "-o", "runtime", adhoc]).status, 0)
        XCTAssertEqual(Self.run(adhoc, ["mach", helper.path, "verify"]).status, 3)
        // A bundle changed after it was signed.
        let bundle = Self.scratch.appendingPathComponent("Probe.app/Contents")
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: parent, to: bundle.appendingPathComponent("MacOS/Probe"))
        try "original".write(to: bundle.appendingPathComponent("Resources/app.txt"), atomically: true, encoding: .utf8)
        try #"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>Probe</string><key>CFBundleIdentifier</key><string>com.sayzen.mac</string></dict></plist>"#
            .write(to: bundle.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
        XCTAssertEqual(Self.run("/usr/bin/codesign", ["--force", "--sign", Self.identity, "-i", "com.sayzen.mac", "-o", "runtime",
                                                      Self.scratch.appendingPathComponent("Probe.app").path]).status, 0)
        let probe = bundle.appendingPathComponent("MacOS/Probe").path
        XCTAssertEqual(Self.run(probe, ["mach", helper.path, "verify"]).status, 0)
        try "changed".write(to: bundle.appendingPathComponent("Resources/app.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(Self.run(probe, ["mach", helper.path, "verify"]).status, 6)
    }

    // `parent mach|none HELPER ARGS...`: starts the helper with Sayzen's handover port (or none), answers it as
    // Sayzen does, prints what it handed over and exits with its status. `parent attack HELPER ARGS...`: the attack
    // the handover stops (a program starts a child, which runs the helper with its output in a pipe the program
    // shares, and then turns into a signed "Sayzen" itself, the same binary, keeping its process ID and the pipe):
    // the program answers the helper's request itself and reads the pipe, and exits 90 if anything came.
    private static let parentSource = #"""
    #include <libproc.h>
    #include <mach/mach.h>
    #include <spawn.h>
    #include <stdio.h>
    #include <string.h>
    #include <sys/wait.h>
    #include <unistd.h>
    extern char **environ;
    enum { REQUEST = 0x53594B01, ANSWER = 0x53594B02, KEY = 0x53594B03 };
    typedef struct { mach_msg_header_t header; char body[64]; mach_msg_audit_trailer_t trailer; } message;
    static int receive(mach_port_t port, message *m, int ms) {
      return mach_msg(&m->header, MACH_RCV_MSG | MACH_RCV_TIMEOUT | MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
                      0, sizeof *m, port, ms, MACH_PORT_NULL);
    }
    static mach_port_t port_with_send(void) {
      mach_port_t port;
      mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
      mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);
      return port;
    }
    // Answers one request on `port` as Sayzen does and copies what comes back to `result`; 0 when something came.
    static int serve(mach_port_t port, char result[33], int ms) {
      message m;
      if (receive(port, &m, ms) != MACH_MSG_SUCCESS || m.header.msgh_id != REQUEST) return 1;
      mach_port_t answer;
      mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &answer);
      mach_msg_header_t reply = {0};
      reply.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, MACH_MSG_TYPE_MAKE_SEND_ONCE);
      reply.msgh_size = sizeof reply;
      reply.msgh_remote_port = m.header.msgh_remote_port;
      reply.msgh_local_port = answer;
      reply.msgh_id = ANSWER;
      if (mach_msg(&reply, MACH_SEND_MSG, sizeof reply, 0, MACH_PORT_NULL, 0, MACH_PORT_NULL) != MACH_MSG_SUCCESS) return 2;
      if (receive(answer, &m, ms) != MACH_MSG_SUCCESS || m.header.msgh_id != KEY) return 3;
      memcpy(result, m.body, 32);
      result[32] = 0;
      return 0;
    }
    static int status_of(int status) { return WIFEXITED(status) ? WEXITSTATUS(status) : 96; }
    // `parent mach|none HELPER ARGS...`: starts the helper with Sayzen's handover port (or none), answers it,
    // prints what it handed over and exits with its status. `parent attack HELPER ARGS...`: a program that
    // starts a child, which runs the helper, and then turns into this parent itself (a signed "Sayzen"); the
    // program answers the helper's request and reads the helper's output pipe, and exits 90 if anything came.
    int main(int argc, char **argv) {
      setvbuf(stdout, 0, _IONBF, 0);
      if (argc == 2 && strcmp(argv[1], "idle") == 0) {
        int status;
        if (wait(&status) < 0) return 95;
        return status_of(status);
      }
      if (argc < 3) return 98;
      char result[33] = {0};
      if (strcmp(argv[1], "attack") == 0) {
        mach_port_t port = port_with_send();
        if (task_set_exception_ports(mach_task_self(), EXC_MASK_RPC_ALERT, port, EXCEPTION_DEFAULT, THREAD_STATE_NONE)) return 94;
        int fds[2];
        if (pipe(fds) != 0) return 97;
        char self[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pidpath(getpid(), self, sizeof self) <= 0) return 93;
        pid_t parent = fork();
        if (parent == 0) {
          if (fork() == 0) {
            dup2(fds[1], 1);
            close(fds[0]); close(fds[1]);
            execv(argv[2], argv + 2);
            _exit(99);
          }
          close(fds[1]);  // keeps the reading end, as the attack needs
          execl(self, self, "idle", (char *)0);
          _exit(99);
        }
        close(fds[1]);
        int served = serve(port, result, 10000);
        int status;
        waitpid(parent, &status, 0);
        char leaked[64];
        ssize_t count = read(fds[0], leaked, sizeof leaked);
        if (served == 0 || count > 0) { fprintf(stderr, "leaked\n"); return 90; }
        return status_of(status);
      }
      int handover = strcmp(argv[1], "mach") == 0;
      mach_port_t port = handover ? port_with_send() : MACH_PORT_NULL;
      posix_spawnattr_t attributes;
      posix_spawnattr_init(&attributes);
      if (handover) posix_spawnattr_setexceptionports_np(&attributes, EXC_MASK_RPC_ALERT, port, EXCEPTION_DEFAULT, THREAD_STATE_NONE);
      pid_t pid;
      if (posix_spawn(&pid, argv[2], 0, &attributes, argv + 2, environ) != 0) return 99;
      if (handover && serve(port, result, 10000) == 0) fputs(result, stdout);
      int status;
      waitpid(pid, &status, 0);
      return status_of(status);
    }
    """#

    // The file-based keychain API, which test keychains need, is deprecated as a whole; calls through the
    // protocol keep its warnings out of the build.
    private static let keychainAPI: DeprecatedKeychainAPI.Type = Deprecated.self
    private static func open(_ path: String) throws -> SecKeychain { try keychainAPI.open(path) }
    private static func disallowPrompts() { keychainAPI.disallowPrompts() }
}

/// Calls the deprecated keychain API through a protocol, which keeps its deprecation warnings out of the tests.
private protocol DeprecatedKeychainAPI {
    static func open(_ path: String) throws -> SecKeychain
    static func disallowPrompts()
}
private enum Deprecated: DeprecatedKeychainAPI {
    @available(macOS, deprecated: 10.10)
    static func open(_ path: String) throws -> SecKeychain {
        var keychain: SecKeychain?
        guard SecKeychainOpen(path, &keychain) == errSecSuccess, let keychain else { throw XCTSkip("The test keychain could not be opened.") }
        return keychain
    }
    @available(macOS, deprecated: 10.10)
    static func disallowPrompts() { SecKeychainSetUserInteractionAllowed(false) }
}
