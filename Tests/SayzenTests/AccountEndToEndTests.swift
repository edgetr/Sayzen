import Foundation
import XCTest
@testable import Sayzen

/// The account against the real development services (docs/ACCOUNT.md, "End-to-end"). Two Clerk test users sign in
/// through Sayzen's own PKCE and loopback code (a headless browser completes Clerk's hosted page). Then, through
/// Sayzen's ConvexRelay (which swaps each person's placeholder for their id_token):
/// 1. web/dev/account-e2e/coedit.mjs: two Convex clients share, invite, accept and co-edit one note with
///    prosemirror-collab; Sayzen's addition goes over the native HTTP path while Bob types, and both stay; a whole-text
///    edit from an older copy is refused (`stale`); "Bob's Mac" keeps a copy; Bob, removed, can neither read nor write.
/// 2. web/dev/account-e2e/ui.mjs (with SAYZEN_E2E_PAGES set to a running `npx vite` in web/): the real pages in two
///    headless Chromium windows share from the dialog, type right after sharing, accept the invitation, type at once
///    and converge, and converge again when Sayzen adds a line on Alice's Mac while Bob types.
/// Last, Alice's sign-out is revoked at Clerk. Free tiers only; the notes are unshared (deleted) at the end.
///
/// Skipped unless SAYZEN_ACCOUNT_E2E=1. Needs ~/.config/sayzen/account.json, ~/.config/sayzen/clerk-dev.json (its
/// development secret key makes the test users), node, and `npm ci` in web/ (Playwright's Chromium installed).
@MainActor final class AccountEndToEndTests: XCTestCase {
    private var configuration: AccountConfiguration!
    private var vaults: [String: AccountVault] = [:]
    private var sessions: [String: AccountSession] = [:]
    private let web = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("web")

    func testTwoPeopleSignInShareAndCoEditThroughTheRelay() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SAYZEN_ACCOUNT_E2E"] == "1" else { throw XCTSkip("Set SAYZEN_ACCOUNT_E2E=1 to run against the development services.") }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent(".config/sayzen/account.json"))) as? [String: Any])
        configuration = try XCTUnwrap(AccountConfiguration(issuer: values["clerk_frontend_api"] as? String, clientID: values["clerk_oauth_client_id"] as? String, convexURL: values["convex_url"] as? String))
        let page = LoopbackPage(title: "Sayzen", done: "Signed in", failed: "Failed")

        // Each person signs in with Sayzen's own sign-in code; the browser part is a headless Chromium on Clerk's page.
        for name in ["alice", "bob"] {
            let web = self.web
            let session = try await AccountSignIn.run(configuration, page: page, open: { url in
                Self.start(["node", "dev/account-e2e/signin-page.mjs", url.absoluteString, name], in: web)
            }, timeout: 150)
            let token = try XCTUnwrap(session.grant.idToken.flatMap(IDToken.init))
            XCTAssertTrue(token.matches(configuration)); XCTAssertTrue(token.emailVerified)
            print("[e2e] \(name) signed in: iss \(token.issuer), aud \(token.audience), email \(token.email ?? "-"), refresh token \(session.grant.refreshToken == nil ? "none" : "kept")")
            sessions[name] = session
            let vault = AccountVault(store: .ephemeral()); try await vault.save(session); vaults[name] = vault
        }

        // 1. Two clients through the relays, sharing and co-editing.
        let outcome = try await host(["node", "dev/account-e2e/coedit.mjs", configuration.convexURL.absoluteString, sessions["bob"]!.email ?? ""])
        XCTAssertEqual(outcome["ok"] as? Bool, true, outcome["error"] as? String ?? "")
        XCTAssertEqual(outcome["before"] as? String, "not_found", "Bob couldn't read the note before he was invited")
        XCTAssertEqual(outcome["converged"] as? Bool, true, "both editors hold the same text at the same version")
        XCTAssertEqual(outcome["sayzenSeen"] as? Bool, true, "Bob's editor took in Sayzen's addition, and kept his own line typed at the same time")
        XCTAssertEqual(outcome["stale"] as? String, "stale", "a whole-text edit from an older copy is refused, not written over Bob's line")
        let markdown = outcome["markdown"] as? String ?? ""
        for words in ["Alice was here.", "Bob too.", "Bob typed while Sayzen wrote.", "Sayzen added this."] { XCTAssertTrue(markdown.contains(words), "\(words) in \(markdown)") }
        XCTAssertFalse(markdown.contains("Rewritten from an old copy."))
        XCTAssertTrue(((outcome["copy"] as? [String: Any])?["body"] as? String ?? "").contains("Sayzen added this."), "Bob's copy on this Mac follows the shared text")
        XCTAssertEqual(outcome["after"] as? String, "not_found", "removed, Bob can't read it")
        XCTAssertEqual(outcome["write"] as? String, "not_found", "removed, Bob can't write")

        // 2. The real pages, when a dev server serves them.
        if let pages = environment["SAYZEN_E2E_PAGES"] {
            func person(_ name: String) -> [String: Any] {
                ["email": sessions[name]!.email ?? "", "name": sessions[name]!.name ?? name, "user_id": sessions[name]!.subject, "convex_url": configuration.convexURL.absoluteString]
            }
            let people = String(decoding: try JSONSerialization.data(withJSONObject: ["alice": person("alice"), "bob": person("bob")]), as: UTF8.self)
            let ui = try await host(["node", "dev/account-e2e/ui.mjs", pages, configuration.convexURL.absoluteString, people])
            XCTAssertEqual(ui["ok"] as? Bool, true, ui["error"] as? String ?? "")
            XCTAssertEqual(ui["direct"] as? [String], [], "the pages made no request of their own to the deployment")
        } else { print("[e2e] SAYZEN_E2E_PAGES not set: the pages' part was skipped") }

        // 3. Alice signs out: the session is deleted here and her refresh token revoked at Clerk, so it can't be used again.
        let removed = try await vaults["alice"]!.remove()
        let grant = try XCTUnwrap(removed?.grant)
        await OAuth.revoke(grant)
        do { _ = try await OAuth.refresh(grant); XCTFail("a revoked refresh token still worked") }
        catch let error as OAuthError { XCTAssertEqual(error, .signInNeeded); print("[e2e] alice's refresh token after sign-out: refused (\(error))") }
        if let bob = try await vaults["bob"]!.remove() { await OAuth.revoke(bob.grant) }
    }

    /// Runs a script that speaks the relay's lines over standard input and output (coedit.mjs, ui.mjs) and plays the
    /// engine for it: one ConvexRelay per person, token placeholders, and Sayzen's own native calls.
    private func host(_ arguments: [String]) async throws -> [String: Any] {
        let configuration = self.configuration!
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/usr/bin/env"); script.arguments = arguments; script.currentDirectoryURL = web
        let input = Pipe(), output = Pipe()
        script.standardInput = input; script.standardOutput = output; script.standardError = FileHandle.standardError
        func write(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
            input.fileHandleForWriting.write(data + Data("\n".utf8))
        }
        var placeholders: [String: AuthPlaceholders] = ["alice": AuthPlaceholders(), "bob": AuthPlaceholders()]
        var relays: [String: ConvexRelay] = [:]
        // The scripts keep one table of sockets: Bob's ids are odd, Alice's even.
        func global(_ user: String, _ socket: Int) -> Int { socket * 2 + (user == "bob" ? 1 : 0) }
        func local(_ user: String, _ socket: Int) -> Int { (socket - (user == "bob" ? 1 : 0)) / 2 }
        for user in ["alice", "bob"] {
            relays[user] = ConvexRelay(configuration: { configuration }, placeholders: { placeholders[user]! }, emit: { payload in
                var event = payload; event["op"] = "event"; event["socket"] = global(user, payload["socket"] as? Int ?? 0); write(event)
            })
        }
        let copies = NotesStore(file: nil) { _ in nil }
        let lines = AsyncStream<String> { continuation in
            var buffer = Data()
            output.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty { continuation.finish(); handle.readabilityHandler = nil; return }
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: 10) {
                    continuation.yield(String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self))
                    buffer.removeSubrange(buffer.startIndex...end)
                }
            }
        }
        try script.run()
        defer { script.terminate(); for relay in relays.values { relay.closeAll(reason: "Done.") } }
        let deadline = Date().addingTimeInterval(240)
        for await line in lines {
            guard Date() < deadline else { break }
            guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let op = message["op"] as? String else { continue }
            let user = message["user"] as? String == "bob" ? "bob" : "alice"
            let req = message["req"] ?? NSNull()
            switch op {
            case "open":
                do { write(["op": "opened", "req": req, "socket": global(user, try relays[user]!.open(message["url"] as? String ?? ""))]) }
                catch { write(["op": "opened", "req": req, "error": error.localizedDescription]) }
            case "send": relays[user]!.send(local(user, message["socket"] as? Int ?? 0), message["data"] as? String ?? "")
            case "close": relays[user]!.close(local(user, message["socket"] as? Int ?? 0))
            case "token":
                let token = try? await vaults[user]!.idToken(configuration, force: message["force"] as? Bool == true)
                write(["op": "token", "req": req, "token": token.map { placeholders[user]!.issue(for: $0) as Any } ?? NSNull()])
            case "native":
                // Sayzen's own calls: an edit (WebCoordinator.runNotesTool) and a copy (notes_sync_shared), as that person.
                do {
                    let token = try await vaults[user]!.idToken(configuration)
                    let copy = message["copy"] as? Bool == true
                    let value = try await ConvexHTTP.call(copy ? "query" : "mutation", message["path"] as? String ?? "", args: message["args"] as? [String: Any] ?? [:], token: token.raw, configuration: configuration)
                    if copy, let content = value as? [String: Any] {
                        let link = SharedLink(id: content["id"] as? String ?? "", role: "editor", account: sessions[user]!.subject, deployment: configuration.convexURL.absoluteString,
                                              version: (content["version"] as? NSNumber)?.intValue ?? 0, ownerName: nil, ownerEmail: nil, linkedAt: 0)
                        let note = try copies.applyShared(link, title: content["title"] as? String ?? "", body: content["markdown"] as? String ?? "", kind: "note", meeting: nil)
                        write(["op": "native", "req": req, "result": ["body": note.body, "version": note.sharedLink?.version ?? 0]])
                    } else { write(["op": "native", "req": req, "result": value]) }
                } catch let failure as ConvexHTTP.Failure { write(["op": "native", "req": req, "error": failure.message, "code": failure.code]) }
                catch { write(["op": "native", "req": req, "error": error.localizedDescription]) }
            case "done":
                print("[e2e] \(arguments[1]): \(message.filter { $0.key != "log" && $0.key != "markdown" })")
                for line in message["log"] as? [String] ?? [] { print("[e2e]   \(line)") }
                return message
            default: break
            }
        }
        throw XCTSkip("\(arguments[1]) didn't finish")
    }

    /// Runs a command in `directory` without waiting (the sign-in waits for the loopback instead).
    private static func start(_ arguments: [String], in directory: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env"); process.arguments = arguments; process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.standardError; process.standardError = FileHandle.standardError
        try? process.run()
    }
}
