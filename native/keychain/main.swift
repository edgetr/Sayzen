// Sayzen's keychain helper: it prints, for the Sayzen process that started it, the 32-byte master key
// that seals Sayzen's credentials file (API keys and the history key), kept in the login keychain item
// "Sayzen Credentials".
//
// Sayzen is signed with a self-signed certificate that has no Apple Team ID, so macOS records keychain
// access by the exact code hash of the program that asked. Sayzen's own code hash changes with every
// build; this helper's never does, because every release ships this same signed binary (build/keychain/,
// made by native/keychain/build.sh and checked by scripts/release.mjs). The helper creates the item, so
// its access list and partition belong to the helper, and Sayzen updates never ask for it again.
//
// Only a Sayzen that nothing else can run code in may have the key: signed with the Sayzen certificate,
// with the hardened runtime and no entitlement that lets another program in (a debugger, DYLD variables),
// its bundle intact on disk. The key goes only in a Mach message to a port that Sayzen, identified by the
// kernel's audit token for the very message that named the port, gave for it (see "handover" below), never
// to a file descriptor that another process could share.
//
// Once Sayzen is signed with a Developer ID, the Team ID keeps keychain access across updates and this
// helper can go away.
//
//   sayzen-keychain read    the master key from the login keychain, for Sayzen only
//
// The shipped helper has nothing else. Tests build a separate binary from this file with
// -D SAYZEN_KEYCHAIN_TEST, which adds `verify [--requirement R]` (the handover and the caller checks
// alone, answering "caller ok"; R replaces the Sayzen requirement, so tests can sign callers ad hoc) and
// `read --keychain PATH --no-ui [--handover]` (any caller, a keychain of its own, no prompt; the key on
// standard output, or handed over to whichever parent answers); its code hash differs, so it cannot read
// the user's item without macOS asking.
import Darwin
import Foundation
import Security

let service = "Sayzen Credentials"
let account = "Sayzen Key"
let keyLength = 32
// The SHA-1 of the self-signed "Sayzen" certificate, which is its own root.
let callerRequirement =
  "identifier \"com.sayzen.mac\" and certificate root = H\"3a5a9aaabb4f9d1720f898d4e8805c75a7424076\""
// Entitlements that would let another program run code inside the caller.
let openingEntitlements = [
  "com.apple.security.get-task-allow",
  "com.apple.security.cs.allow-dyld-environment-variables",
  "com.apple.security.cs.debugger",
]
// Code signing status bits (<kern/cs_blobs.h>).
let csRuntime: UInt32 = 0x0001_0000
let csDebugged: UInt32 = 0x1000_0000
let csGetTaskAllow: UInt32 = 0x0000_0004

// Exit codes, for Sayzen's log: Sayzen has the key only on 0. On 3 and 6 it is not a Sayzen this
// helper serves (a development build), which then uses the keychain itself; on 4 the keychain is
// unavailable, and on 5 the key could not be handed over.
enum Status: Int32 {
  case usage = 64
  case caller = 3
  case keychain = 4
  case handover = 5
  case unprotected = 6
}

func fail(_ status: Status, _ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(status.rawValue)
}

// The key is handed over in Mach messages, never through a file descriptor. A pipe or socket says nothing
// about who reads it: a program could start a child, have it run this helper, and only then replace itself
// with a real Sayzen, keeping its process ID and every descriptor it shares with the program, which then
// reads the key from its own copy. A Mach message instead carries, stamped by the kernel, the audit token of
// the very process that sent it, which names one process image: after that process runs another program
// its old token no longer names anything.
//
// The handover: Sayzen starts the helper with a send right to a port of its own as the helper's RPC-alert
// exception port (posix_spawnattr_setexceptionports_np; the kernel raises no such exception). The helper
// sends a request there with a reply port of its own; Sayzen answers it with a port it alone receives on.
// Only if the answer's sender, by its audit token, is the helper's parent and that parent is a Sayzen
// that nothing else can run code in does the key go, as raw bytes, to the port that answer named.
let handoverRequest: mach_msg_id_t = 0x5359_4B01
let handoverAnswer: mach_msg_id_t = 0x5359_4B02
let handoverKey: mach_msg_id_t = 0x5359_4B03
let headerSize = mach_msg_size_t(MemoryLayout<mach_msg_header_t>.size)

struct KeyMessage {
  var header = mach_msg_header_t()
  var key: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
}

func messageBits(remote: Int32, local: Int32 = 0) -> mach_msg_bits_t {
  mach_msg_bits_t(remote) | (mach_msg_bits_t(local) << 8)
}

// The port Sayzen gave, or nothing: this helper was not started by Sayzen's handover.
func parentPort() -> mach_port_t {
  let capacity = Int(EXC_TYPES_COUNT)
  var masks = [exception_mask_t](repeating: 0, count: capacity)
  var ports = [mach_port_t](repeating: 0, count: capacity)
  var behaviors = [exception_behavior_t](repeating: 0, count: capacity)
  var flavors = [thread_state_flavor_t](repeating: 0, count: capacity)
  var count = mach_msg_type_number_t(capacity)
  guard
    task_get_exception_ports(
      mach_task_self_, exception_mask_t(EXC_MASK_RPC_ALERT), &masks, &count, &ports, &behaviors, &flavors)
      == KERN_SUCCESS,
    let port = ports.prefix(Int(count)).first, isValid(port)
  else { fail(.caller, "Only Sayzen can use this helper.") }
  return port
}

// Neither MACH_PORT_NULL nor MACH_PORT_DEAD.
func isValid(_ port: mach_port_t) -> Bool { port != mach_port_t(MACH_PORT_NULL) && port != ~mach_port_t(0) }

// Asks the port Sayzen gave and returns the answer's sender and the port it named for the key. A sender
// that does not answer in time, or answers with anything else, is not Sayzen.
func handshake(_ parent: mach_port_t) -> (sender: audit_token_t, answer: mach_port_t) {
  var reply = mach_port_t(MACH_PORT_NULL)
  guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &reply) == KERN_SUCCESS else {
    fail(.caller, "The caller could not be identified.")
  }
  var request = mach_msg_header_t()
  request.msgh_bits = messageBits(remote: MACH_MSG_TYPE_COPY_SEND, local: MACH_MSG_TYPE_MAKE_SEND_ONCE)
  request.msgh_size = headerSize
  request.msgh_remote_port = parent
  request.msgh_local_port = reply
  request.msgh_id = handoverRequest
  guard mach_msg(&request, MACH_SEND_MSG | MACH_SEND_TIMEOUT, headerSize, 0, mach_port_t(MACH_PORT_NULL), 5_000,
                 mach_port_t(MACH_PORT_NULL)) == MACH_MSG_SUCCESS
  else { fail(.caller, "Only Sayzen can use this helper.") }
  var buffer = [UInt8](repeating: 0, count: 256)
  return buffer.withUnsafeMutableBytes { raw -> (audit_token_t, mach_port_t) in
    let header = raw.baseAddress!.assumingMemoryBound(to: mach_msg_header_t.self)
    // MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT): the kernel adds the sender's audit token.
    let options = MACH_RCV_MSG | MACH_RCV_TIMEOUT | (MACH_RCV_TRAILER_AUDIT << 24)
    guard mach_msg(header, options, 0, mach_msg_size_t(raw.count), reply, 30_000, mach_port_t(MACH_PORT_NULL))
      == MACH_MSG_SUCCESS
    else { fail(.caller, "Only Sayzen can use this helper.") }
    let bits = header.pointee.msgh_bits
    guard header.pointee.msgh_id == handoverAnswer, header.pointee.msgh_size == headerSize,
      bits & mach_msg_bits_t(MACH_MSGH_BITS_COMPLEX) == 0,
      bits & 0x1f == mach_msg_bits_t(MACH_MSG_TYPE_PORT_SEND_ONCE), isValid(header.pointee.msgh_remote_port)
    else {
      mach_msg_destroy(header)
      fail(.caller, "Only Sayzen can use this helper.")
    }
    let trailer = raw.loadUnaligned(fromByteOffset: Int(headerSize), as: mach_msg_audit_trailer_t.self)
    return (trailer.msgh_audit, header.pointee.msgh_remote_port)
  }
}

// The key, or a test's answer, to the port the verified parent named.
func handOver(_ bytes: Data, to port: mach_port_t) {
  var message = KeyMessage()
  message.header.msgh_bits = messageBits(remote: MACH_MSG_TYPE_MOVE_SEND_ONCE)
  message.header.msgh_size = mach_msg_size_t(MemoryLayout<KeyMessage>.size)
  message.header.msgh_remote_port = port
  message.header.msgh_id = handoverKey
  withUnsafeMutableBytes(of: &message.key) { _ = bytes.copyBytes(to: $0.bindMemory(to: UInt8.self)) }
  let sent = mach_msg(&message.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, message.header.msgh_size, 0,
                      mach_port_t(MACH_PORT_NULL), 5_000, mach_port_t(MACH_PORT_NULL))
  _ = withUnsafeMutableBytes(of: &message.key) { $0.initializeMemory(as: UInt8.self, repeating: 0) }
  guard sent == MACH_MSG_SUCCESS else { fail(.handover, "The key could not be handed to Sayzen.") }
}

// The sender must be this helper's parent, as the process image that is running now, and a signed Sayzen
// that no other program can run code in. A parent that exited meanwhile leaves this process adopted by
// launchd, so the parent ID is read again last.
func verifyCaller(_ sender: audit_token_t, requirement text: String) {
  let parent = getppid()
  // The audit token's sixth word is the process ID.
  guard parent > 1, pid_t(bitPattern: sender.val.5) == parent else { fail(.caller, "Only Sayzen can use this helper.") }
  var token = sender
  let audit = withUnsafeBytes(of: &token) { Data($0) }
  var code: SecCode?
  guard
    SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: audit] as CFDictionary, [], &code)
      == errSecSuccess, let code
  else { fail(.caller, "The caller could not be identified.") }
  var requirement: SecRequirement?
  guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
    let requirement
  else { fail(.caller, "The caller requirement is invalid.") }
  guard SecCodeCheckValidity(code, [], requirement) == errSecSuccess else {
    fail(.caller, "Only Sayzen can use this helper.")
  }
  var information: CFDictionary?
  guard
    // A running code object is accepted where a static one is declared (SecCode.h).
    SecCodeCopySigningInformation(
      unsafeBitCast(code, to: SecStaticCode.self),
      SecCSFlags(rawValue: kSecCSDynamicInformation | kSecCSSigningInformation), &information)
      == errSecSuccess, let information = information as? [String: Any],
    let status = (information[kSecCodeInfoStatus as String] as? NSNumber)?.uint32Value
  else { fail(.unprotected, "The caller's signature could not be read.") }
  let entitlements = information[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
  guard status & csRuntime != 0, status & (csDebugged | csGetTaskAllow) == 0,
    !openingEntitlements.contains(where: { (entitlements[$0] as? Bool) == true })
  else { fail(.unprotected, "This Sayzen is not protected from other programs.") }
  // Its bundle on disk must be the one signed, every resource and nested framework included.
  var staticCode: SecStaticCode?
  guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
    SecStaticCodeCheckValidity(
      staticCode, SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate), requirement)
      == errSecSuccess
  else { fail(.unprotected, "This Sayzen was changed after it was signed.") }
  guard getppid() == parent else { fail(.caller, "The caller exited.") }
}

#if SAYZEN_KEYCHAIN_TEST
func resolved(_ path: String) -> String {
  URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
}

func keychainPath(_ keychain: SecKeychain) -> String? {
  var length: UInt32 = 1024
  var buffer = [CChar](repeating: 0, count: 1024)
  guard SecKeychainGetPath(keychain, &length, &buffer) == errSecSuccess else { return nil }
  return resolved(String(cString: buffer))
}

// A test keychain must not be one the user's programs use.
func testKeychain(_ path: String) -> SecKeychain {
  let target = resolved(path)
  var used: [String] = []
  var list: CFArray?
  if SecKeychainCopySearchList(&list) == errSecSuccess, let keychains = list as? [SecKeychain] {
    used += keychains.compactMap(keychainPath)
  }
  var fallback: SecKeychain?
  if SecKeychainCopyDefault(&fallback) == errSecSuccess, let fallback, let path = keychainPath(fallback) {
    used.append(path)
  }
  if used.contains(target) || target.hasSuffix("/login.keychain-db") {
    fail(.usage, "Only a keychain outside the search list can be named.")
  }
  var keychain: SecKeychain?
  guard SecKeychainOpen(target, &keychain) == errSecSuccess, let keychain else {
    fail(.keychain, "The keychain could not be opened.")
  }
  return keychain
}
#endif

var arguments = Array(CommandLine.arguments.dropFirst())
#if SAYZEN_KEYCHAIN_TEST
// `verify`: only the handover and the caller checks, which tests run from parents signed in different ways.
if arguments.first == "verify" {
  var requirement = callerRequirement
  if arguments.count == 3, arguments[1] == "--requirement" { requirement = arguments[2] }
  else if arguments.count != 1 { fail(.usage, "usage: verify [--requirement R]") }
  let (sender, answer) = handshake(parentPort())
  verifyCaller(sender, requirement: requirement)
  handOver(Data("caller ok".utf8) + Data(repeating: 0, count: keyLength - 9), to: answer)
  exit(0)
}
#endif
guard arguments.first == "read" else { fail(.usage, "usage: sayzen-keychain read") }
arguments.removeFirst()
var keychain: SecKeychain?
// Where the key goes: the port the verified parent named, or (test builds only) standard output.
var answer: mach_port_t?
#if SAYZEN_KEYCHAIN_TEST
var interactive = true
var handover = false
while !arguments.isEmpty {
  let option = arguments.removeFirst()
  switch option {
  case "--keychain":
    guard !arguments.isEmpty else { fail(.usage, "--keychain needs a path.") }
    keychain = testKeychain(arguments.removeFirst())
  case "--no-ui":
    interactive = false
  case "--handover":
    handover = true
  default:
    fail(.usage, "Unknown option \(option).")
  }
}
if keychain == nil {
  guard interactive else { fail(.usage, "--no-ui needs --keychain.") }
  let (sender, port) = handshake(parentPort())
  verifyCaller(sender, requirement: callerRequirement)
  answer = port
} else if handover {
  // Any caller, but still only the parent that answered.
  let (sender, port) = handshake(parentPort())
  guard pid_t(bitPattern: sender.val.5) == getppid() else { fail(.caller, "Only the parent can be answered.") }
  answer = port
}
SecKeychainSetUserInteractionAllowed(interactive)
#else
guard arguments.isEmpty else { fail(.usage, "usage: sayzen-keychain read") }
let (sender, port) = handshake(parentPort())
verifyCaller(sender, requirement: callerRequirement)
answer = port
#endif

func read() -> (OSStatus, Data?) {
  var search: [CFString: Any] = [
    kSecClass: kSecClassGenericPassword,
    kSecAttrService: service,
    kSecAttrAccount: account,
    kSecReturnData: true,
    kSecMatchLimit: kSecMatchLimitOne,
  ]
  if let keychain { search[kSecMatchSearchList] = [keychain] }
  var result: CFTypeRef?
  let status = SecItemCopyMatching(search as CFDictionary, &result)
  return (status, result as? Data)
}

var (status, key) = read()
if status == errSecItemNotFound {
  // The first run: a new random key, in an item this helper makes and so owns. An item another run
  // made meanwhile wins; the key is read back either way.
  var bytes = [UInt8](repeating: 0, count: keyLength)
  guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
    fail(.keychain, "No random bytes for a new key.")
  }
  var item: [CFString: Any] = [
    kSecClass: kSecClassGenericPassword,
    kSecAttrService: service,
    kSecAttrAccount: account,
    kSecAttrLabel: service,
    kSecValueData: Data(bytes),
  ]
  if let keychain { item[kSecUseKeychain] = keychain }
  let added = SecItemAdd(item as CFDictionary, nil)
  guard added == errSecSuccess || added == errSecDuplicateItem else {
    fail(.keychain, "The key could not be stored (\(added)).")
  }
  (status, key) = read()
}
// An existing item is never replaced: the credentials file was sealed with it.
guard status == errSecSuccess, let key, key.count == keyLength else {
  fail(.keychain, "The key could not be read (\(status)).")
}
if let answer { handOver(key, to: answer) } else {
  #if SAYZEN_KEYCHAIN_TEST
  FileHandle.standardOutput.write(key)
  #endif
}
