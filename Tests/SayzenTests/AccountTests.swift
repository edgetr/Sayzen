import CryptoKit
import Foundation
import XCTest
@testable import Sayzen

/// The optional account (docs/ACCOUNT.md): its configuration, the browser sign-in with PKCE and a loopback that checks
/// state, the sealed session with its single refresh and revocation, the page's token placeholders, the relay pinned to
/// the configured deployment, and the copies of shared notes.
@MainActor final class AccountTests: XCTestCase {
    private let configuration = AccountConfiguration(issuer: "https://clerk.example.dev", clientID: "client_1", convexURL: "https://happy-otter-123.convex.cloud")!

    // MARK: Configuration

    func testConfigurationIsPublicValuesOnlyAndRefusesAnythingButAnOrigin() {
        XCTAssertEqual(configuration.issuer.absoluteString, "https://clerk.example.dev")
        XCTAssertEqual(configuration.server.authorizationEndpoint.absoluteString, "https://clerk.example.dev/oauth/authorize")
        XCTAssertEqual(configuration.server.tokenEndpoint.absoluteString, "https://clerk.example.dev/oauth/token")
        XCTAssertEqual(configuration.server.revocationEndpoint?.absoluteString, "https://clerk.example.dev/oauth/token/revoke")
        XCTAssertEqual(AccountConfiguration(issuer: "https://clerk.example.dev/", clientID: "client_1", convexURL: "https://a.convex.cloud/")?.issuer.absoluteString, "https://clerk.example.dev")
        // Not configured: missing values, an unexpanded build variable, plain HTTP elsewhere, a path, credentials.
        XCTAssertNil(AccountConfiguration(issuer: nil, clientID: "client_1", convexURL: "https://a.convex.cloud"))
        XCTAssertNil(AccountConfiguration(issuer: "https://clerk.example.dev", clientID: "$(SAYZEN_CLERK_CLIENT_ID)", convexURL: "https://a.convex.cloud"))
        XCTAssertNil(AccountConfiguration(issuer: "http://clerk.example.dev", clientID: "client_1", convexURL: "https://a.convex.cloud"))
        XCTAssertNil(AccountConfiguration(issuer: "https://clerk.example.dev/x", clientID: "client_1", convexURL: "https://a.convex.cloud"))
        XCTAssertNil(AccountConfiguration(issuer: "https://clerk.example.dev", clientID: "client 1", convexURL: "https://a.convex.cloud"))
        XCTAssertNil(AccountConfiguration(issuer: "https://clerk.example.dev", clientID: "client_1", convexURL: "https://user:pw@a.convex.cloud"))
        // A backend on this Mac (tests, a local Convex) may be plain HTTP.
        XCTAssertNotNil(AccountConfiguration(issuer: "http://127.0.0.1:4000", clientID: "c", convexURL: "http://127.0.0.1:3210"))
        // Info.plist first, then the environment of a development run.
        let fromEnvironment = AccountConfiguration.current(bundle: Bundle(for: Self.self), environment: [
            "SAYZEN_CLERK_FRONTEND_API": "https://clerk.example.dev", "SAYZEN_CLERK_CLIENT_ID": "client_1", "SAYZEN_CONVEX_URL": "https://happy-otter-123.convex.cloud"])
        XCTAssertEqual(fromEnvironment, configuration)
        XCTAssertNil(AccountConfiguration.current(bundle: Bundle(for: Self.self), environment: [:]))
    }

    func testTheRelayOpensOnlyTheDeploymentsSyncEndpoint() {
        XCTAssertEqual(configuration.relayURL("wss://happy-otter-123.convex.cloud/api/1.49.0/sync")?.absoluteString, "wss://happy-otter-123.convex.cloud/api/1.49.0/sync")
        XCTAssertNotNil(configuration.relayURL("wss://HAPPY-OTTER-123.convex.cloud/api/1.50.0-alpha.1/sync"))
        for refused in ["wss://evil.example.com/api/1.49.0/sync", "ws://happy-otter-123.convex.cloud/api/1.49.0/sync", "https://happy-otter-123.convex.cloud/api/1.49.0/sync",
                        "wss://happy-otter-123.convex.cloud/api/1.49.0/sync?x=1", "wss://happy-otter-123.convex.cloud:8443/api/1.49.0/sync",
                        "wss://a@happy-otter-123.convex.cloud/api/1.49.0/sync", "wss://happy-otter-123.convex.cloud/api/query", "wss://happy-otter-123.convex.cloud.evil.com/api/1.49.0/sync",
                        "wss://happy-otter-123.convex.cloud/api/1.49.0/sync/../../x", ""] {
            XCTAssertNil(configuration.relayURL(refused), refused)
        }
        // A local backend over plain WebSocket, only when the deployment itself is local.
        let local = AccountConfiguration(issuer: "http://127.0.0.1:4000", clientID: "c", convexURL: "http://127.0.0.1:3210")!
        XCTAssertNotNil(local.relayURL("ws://127.0.0.1:3210/api/1.49.0/sync"))
        XCTAssertNil(local.relayURL("ws://127.0.0.1:3211/api/1.49.0/sync"))
    }

    // MARK: Tokens

    static func jwt(_ claims: [String: Any]) -> String {
        func part(_ object: [String: Any]) -> String { OAuth.base64URL(try! JSONSerialization.data(withJSONObject: object)) }
        return part(["alg": "RS256", "typ": "JWT"]) + "." + part(claims) + "." + OAuth.base64URL(Data("signature".utf8))
    }
    func idToken(sub: String = "user_1", email: String = "a@example.com", issuedAt: Date = Date(), lifetime: TimeInterval = 86_400, iss: String? = nil, aud: Any? = nil) -> String {
        Self.jwt(["iss": iss ?? configuration.issuer.absoluteString, "aud": aud ?? [configuration.clientID], "sub": sub, "email": email, "email_verified": true,
                  "name": "Ada", "iat": Int(issuedAt.timeIntervalSince1970), "exp": Int(issuedAt.timeIntervalSince1970 + lifetime)])
    }

    func testIDTokenClaimsAndWhoIssuedThem() throws {
        let token = try XCTUnwrap(IDToken(idToken()))
        XCTAssertEqual(token.subject, "user_1"); XCTAssertEqual(token.email, "a@example.com"); XCTAssertTrue(token.emailVerified); XCTAssertEqual(token.name, "Ada")
        XCTAssertTrue(token.matches(configuration))
        // Clerk's aud is an array; a plain string works too; a trailing slash on iss is the same issuer.
        XCTAssertTrue(IDToken(idToken(iss: "https://clerk.example.dev/", aud: "client_1"))!.matches(configuration))
        XCTAssertFalse(IDToken(idToken(iss: "https://other.example.dev"))!.matches(configuration))
        XCTAssertFalse(IDToken(idToken(aud: ["someone_else"]))!.matches(configuration))
        XCTAssertNil(IDToken("not.a"))
        XCTAssertNil(IDToken("a.b.c"))
    }

    func testPlaceholdersStandInForTheTokenAndOnlyTheirsAreSwapped() throws {
        let raw = idToken()
        let token = try XCTUnwrap(IDToken(raw))
        var placeholders = AuthPlaceholders()
        let placeholder = placeholders.issue(for: token)
        XCTAssertFalse(placeholder.contains(raw)); XCTAssertNotEqual(placeholder, raw)
        // Shaped like a JWT the page's client can read: iat now, the real token's exp, nothing else of it.
        let claims = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(IDToken.base64URL(String(placeholder.split(separator: ".")[1])))) as? [String: Any])
        XCTAssertEqual((claims["exp"] as? NSNumber)?.intValue, Int(token.expiresAt.timeIntervalSince1970))
        XCTAssertEqual(Double((claims["iat"] as? NSNumber)?.intValue ?? 0), Date().timeIntervalSince1970, accuracy: 5)
        XCTAssertNil(claims["sub"]); XCTAssertNil(claims["email"])

        let authenticate = #"{"type":"Authenticate","baseVersion":0,"tokenType":"User","value":"\#(placeholder)"}"#
        XCTAssertEqual(RelayOutgoing.rewrite(authenticate, placeholders: placeholders), .forward(#"{"type":"Authenticate","baseVersion":0,"tokenType":"User","value":"\#(raw)"}"#))
        // Every other message passes byte for byte.
        let query = #"{"type":"ModifyQuerySet","baseVersion":0,"newVersion":1,"modifications":[{"type":"Add","queryId":0,"udfPath":"notes:list","args":[{}]}]}"#
        XCTAssertEqual(RelayOutgoing.rewrite(query, placeholders: placeholders), .forward(query))
        XCTAssertEqual(RelayOutgoing.rewrite(#"{"type":"Authenticate","baseVersion":1,"tokenType":"None"}"#, placeholders: placeholders), .forward(#"{"type":"Authenticate","baseVersion":1,"tokenType":"None"}"#))
        // A token the page made up, an admin key, or anything that isn't JSON never reaches the server.
        if case .forward = RelayOutgoing.rewrite(#"{"type":"Authenticate","baseVersion":0,"tokenType":"User","value":"\#(raw)"}"#, placeholders: placeholders) { XCTFail("a raw token from the page was forwarded") }
        if case .forward = RelayOutgoing.rewrite(#"{"type":"Authenticate","baseVersion":0,"tokenType":"Admin","value":"prod:key"}"#, placeholders: placeholders) { XCTFail("an admin key was forwarded") }
        if case .forward = RelayOutgoing.rewrite("not json", placeholders: placeholders) { XCTFail("not JSON was forwarded") }
        // The server's words never carry the real token back.
        XCTAssertEqual(placeholders.scrub("bad token \(raw)"), "bad token \(placeholder)")
        // Signing out forgets them all.
        placeholders.clear()
        if case .forward = RelayOutgoing.rewrite(authenticate, placeholders: placeholders) { XCTFail("a placeholder outlived sign-out") }
        // Only the latest few are kept.
        for _ in 0..<(AuthPlaceholders.limit + 2) { _ = placeholders.issue(for: token) }
        XCTAssertNil(placeholders.token(for: placeholder))
    }

    // MARK: The relay

    final class FakeConnection: ConvexRelay.Connection {
        var sent: [String] = []; var closed: (Int, String)?
        func send(_ text: String) { sent.append(text) }
        func close(code: Int, reason: String) { closed = (code, reason) }
    }

    func testTheRelayForwardsBothWaysAndPutsTheTokenInOnlyOnItsWayToTheDeployment() throws {
        var connections: [(URL, FakeConnection, @MainActor (ConvexRelay.Event) -> Void)] = []
        var emitted: [[String: Any]] = []
        let raw = idToken()
        var placeholders = AuthPlaceholders()
        let placeholder = placeholders.issue(for: IDToken(raw)!)
        let relay = ConvexRelay(transport: { url, events in let connection = FakeConnection(); connections.append((url, connection, events)); return connection },
                                configuration: { self.configuration }, placeholders: { placeholders }, emit: { emitted.append($0) })
        XCTAssertThrowsError(try relay.open("wss://evil.example.com/api/1.49.0/sync"))
        XCTAssertTrue(connections.isEmpty)
        let socket = try relay.open("wss://happy-otter-123.convex.cloud/api/1.49.0/sync")
        XCTAssertEqual(connections.first?.0.host, "happy-otter-123.convex.cloud")
        let (_, connection, events) = connections[0]
        events(.open)
        XCTAssertEqual(emitted.last?["type"] as? String, "open")
        relay.send(socket, #"{"type":"Authenticate","baseVersion":0,"tokenType":"User","value":"\#(placeholder)"}"#)
        XCTAssertEqual(connection.sent.last, #"{"type":"Authenticate","baseVersion":0,"tokenType":"User","value":"\#(raw)"}"#)
        events(.message(#"{"type":"AuthError","error":"Token \#(raw) expired"}"#))
        let message = try XCTUnwrap(emitted.last?["data"] as? String)
        XCTAssertFalse(message.contains(raw)); XCTAssertTrue(message.contains(placeholder))
        // An unknown token closes the socket instead of reaching the server.
        relay.send(socket, #"{"type":"Authenticate","baseVersion":1,"tokenType":"User","value":"forged"}"#)
        XCTAssertEqual(connection.sent.count, 1); XCTAssertEqual(connection.closed?.0, 4001)
        XCTAssertEqual(emitted.last?["type"] as? String, "close")
        // Signing out closes every connection, and the page hears it.
        let second = try relay.open("wss://happy-otter-123.convex.cloud/api/1.49.0/sync")
        relay.closeAll(reason: "Signed out.")
        XCTAssertEqual(connections[1].1.closed?.0, 1000); XCTAssertEqual(relay.openCount, 0)
        XCTAssertEqual(emitted.last?["socket"] as? Int, second)
        // Without a configuration nothing opens.
        let unconfigured = ConvexRelay(transport: { _, _ in FakeConnection() }, configuration: { nil }, placeholders: { AuthPlaceholders() }, emit: { _ in })
        XCTAssertThrowsError(try unconfigured.open("wss://happy-otter-123.convex.cloud/api/1.49.0/sync"))
    }

    // MARK: The sealed session

    actor Counter { var value = 0; func next() -> Int { value += 1; return value } }

    func testTheSessionRefreshesOnceWhenItMustAndNeverChangesWhoIsSignedIn() async throws {
        let store = CredentialStore.ephemeral()
        let vault = AccountVault(store: store)
        let soon = idToken(issuedAt: Date().addingTimeInterval(-86_000), lifetime: 86_400)
        let grant = OAuthGrant(accessToken: "a1", refreshToken: "r1", expiresAt: Date().addingTimeInterval(400), client: configuration.client,
                               tokenEndpoint: configuration.server.tokenEndpoint, revocationEndpoint: configuration.server.revocationEndpoint, idToken: soon)
        try await vault.save(AccountSession(grant: grant, token: IDToken(soon)!, configuration: configuration))
        let refreshes = Counter()
        let fresh = idToken()
        await vault.setRefresher { previous in
            _ = await refreshes.next()
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(previous.refreshToken, "r1")
            var next = previous; next.accessToken = "a2"; next.refreshToken = "r2"; next.idToken = fresh
            return next
        }
        // Two callers at once: one refresh, and the rotated refresh token is what's kept.
        async let first = vault.idToken(configuration)
        async let second = vault.idToken(configuration)
        let tokens = try await [first, second]
        XCTAssertEqual(tokens.map(\.raw), [fresh, fresh])
        let count = await refreshes.value
        XCTAssertEqual(count, 1)
        let kept = await vault.session()
        XCTAssertEqual(kept?.grant.refreshToken, "r2")
        // A token that's good for a while is used as it is; `force` right after a refresh doesn't spend another.
        _ = try await vault.idToken(configuration, force: true)
        let after = await refreshes.value
        XCTAssertEqual(after, 1)

        // Another person's token from the token endpoint is a sign-in problem, never a switch of account.
        let stranger = idToken(sub: "user_2")
        await vault.setRefresher { previous in var next = previous; next.idToken = stranger; return next }
        do { _ = try await vault.idToken(configuration, validFor: 90_000); XCTFail("expected a refusal") } catch let error as AccountError { XCTAssertEqual(error, .signInNeeded) }
        // The refresh token refused: Settings says to sign in again.
        await vault.setRefresher { _ in throw OAuthError.signInNeeded }
        do { _ = try await vault.idToken(configuration, validFor: 90_000); XCTFail("expected sign-in") } catch let error as AccountError { XCTAssertEqual(error, .signInNeeded) }
        let expired = await vault.expired
        XCTAssertTrue(expired)
        // A session from another configuration (a build moved to production) isn't used.
        let production = AccountConfiguration(issuer: "https://clerk.sayzen.app", clientID: "client_1", convexURL: "https://happy-otter-123.convex.cloud")!
        do { _ = try await vault.idToken(production); XCTFail("expected sign-in") } catch let error as AccountError { XCTAssertEqual(error, .signInNeeded) }
        // Signing out during a refresh: its tokens are dropped.
        await vault.setRefresher { previous in try await Task.sleep(for: .milliseconds(200)); var next = previous; next.idToken = fresh; return next }
        let racing = Task { try await vault.idToken(self.configuration, validFor: 90_000) }
        try await Task.sleep(for: .milliseconds(50))
        let removed = try await vault.remove()
        XCTAssertNotNil(removed)
        do { _ = try await racing.value; XCTFail("expected sign-out") } catch {}
        let afterSignOut = await vault.session()
        XCTAssertNil(afterSignOut)
        XCTAssertFalse(store.contains(AccountVault.key))
    }

    func testTheSessionIsSealedWithTheAPIKeysAndNeverInPlainText() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-account-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = SymmetricKey(size: .bits256)
        let store = CredentialStore(file: directory.appendingPathComponent("credentials.sealed"), master: { key })
        let raw = idToken()
        let grant = OAuthGrant(accessToken: "access-secret", refreshToken: "refresh-secret", expiresAt: nil, client: configuration.client, tokenEndpoint: configuration.server.tokenEndpoint, idToken: raw)
        try await AccountVault(store: store).save(AccountSession(grant: grant, token: IDToken(raw)!, configuration: configuration))
        let bytes = try Data(contentsOf: directory.appendingPathComponent("credentials.sealed"))
        for secret in ["refresh-secret", "access-secret", raw, "a@example.com"] { XCTAssertNil(bytes.range(of: Data(secret.utf8)), secret) }
        let reopened = await AccountVault(store: CredentialStore(file: directory.appendingPathComponent("credentials.sealed"), master: { key })).session()
        XCTAssertEqual(reopened?.subject, "user_1"); XCTAssertEqual(reopened?.grant.refreshToken, "refresh-secret")
    }

    // MARK: Signing in through the browser, against an owned server

    func testSignInWithPKCEAndTheLoopbackRefreshAndRevoke() async throws {
        let fixture = try await Fixture.start(); defer { fixture.stop() }
        let local = AccountConfiguration(issuer: "http://127.0.0.1:\(fixture.port)", clientID: "client_1", convexURL: "https://happy-otter-123.convex.cloud")!
        let page = LoopbackPage(title: "Sayzen", done: "Signed in", failed: "Failed")
        let session = try await AccountSignIn.run(local, page: page, open: { url in Task.detached { _ = try? await URLSession.shared.data(from: url) } })
        XCTAssertEqual(session.subject, "user_1"); XCTAssertEqual(session.email, "a@example.com"); XCTAssertEqual(session.grant.refreshToken, "refresh-1")
        let asked = try await fixture.get("/last-authorize")
        XCTAssertEqual(asked["code_challenge_method"] as? String, "S256")
        XCTAssertEqual(asked["scope"] as? String, "openid email profile offline_access")
        XCTAssertTrue((asked["redirect_uri"] as? String)?.hasPrefix("http://127.0.0.1:") == true)
        XCTAssertEqual(asked["verified"] as? Bool, true, "the token request's verifier matches the challenge")

        let vault = AccountVault(store: .ephemeral())
        try await vault.save(session)
        // Fresh enough: no refresh. Asked for a longer life: one refresh, with the token rotated.
        _ = try await vault.idToken(local)
        let refreshed = try await vault.idToken(local, validFor: 90_000 * 2)
        XCTAssertEqual(refreshed.subject, "user_1")
        let kept = await vault.session()
        XCTAssertEqual(kept?.grant.refreshToken, "refresh-2")
        // Signing out revokes the refresh token at the server.
        let removed = try await vault.remove()
        await OAuth.revoke(try XCTUnwrap(removed).grant)
        let revoked = try await fixture.get("/revoked")
        XCTAssertEqual(revoked["token"] as? String, "refresh-2"); XCTAssertEqual(revoked["hint"] as? String, "refresh_token")

        // A browser that comes back with another request's state is ignored.
        try await fixture.post("/foreign-state")
        do { _ = try await AccountSignIn.run(local, page: page, open: { url in Task.detached { _ = try? await URLSession.shared.data(from: url) } }, timeout: 5); XCTFail("expected a refusal") }
        catch let error as OAuthError { XCTAssertEqual(error, .state) }
        // An id_token from another issuer is refused.
        try await fixture.post("/other-issuer")
        do { _ = try await AccountSignIn.run(local, page: page, open: { url in Task.detached { _ = try? await URLSession.shared.data(from: url) } }); XCTFail("expected a refusal") }
        catch let error as AccountError { XCTAssertEqual(error, .wrongToken) }
    }

    private struct Fixture {
        let process: Process, directory: URL, port: Int
        static func start() async throws -> Fixture {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-account-oidc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let script = directory.appendingPathComponent("oidc.py"), portFile = directory.appendingPathComponent("port")
            try source.write(to: script, atomically: true, encoding: .utf8)
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); process.arguments = ["-u", script.path, portFile.path]
            try process.run()
            for _ in 0..<100 {
                if let text = try? String(contentsOf: portFile, encoding: .utf8), let port = Int(text) { return Fixture(process: process, directory: directory, port: port) }
                try await Task.sleep(for: .milliseconds(50))
            }
            process.terminate(); throw XCTSkip("The OIDC fixture didn't start.")
        }
        func get(_ path: String) async throws -> [String: Any] {
            let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        }
        func post(_ path: String) async throws {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!); request.httpMethod = "POST"
            _ = try await URLSession.shared.data(for: request)
        }
        func stop() { process.terminate(); try? FileManager.default.removeItem(at: directory) }
        static let source = #"""
import base64, hashlib, json, sys, time, urllib.parse, http.server
state = {'authorize': {}, 'challenge': None, 'refresh': 0, 'revoked': {}, 'foreign': False, 'other_issuer': False}
def b64(data): return base64.urlsafe_b64encode(data).decode().rstrip('=')
def token(issuer):
    now = int(time.time())
    claims = {'iss': issuer, 'aud': ['client_1'], 'sub': 'user_1', 'email': 'a@example.com', 'email_verified': True, 'name': 'Ada', 'iat': now, 'exp': now + 86400}
    return b64(json.dumps({'alg': 'RS256'}).encode()) + '.' + b64(json.dumps(claims).encode()) + '.' + b64(b'sig')
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def base(self): return 'http://127.0.0.1:%d' % self.server.server_port
    def reply(self, status, body=b'{}', headers={}):
        self.send_response(status); self.send_header('Content-Type', 'application/json'); self.send_header('Content-Length', str(len(body)))
        for key, value in headers.items(): self.send_header(key, value)
        self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        if url.path == '/last-authorize': return self.reply(200, json.dumps(state['authorize']).encode())
        if url.path == '/revoked': return self.reply(200, json.dumps(state['revoked']).encode())
        if url.path == '/oauth/authorize':
            query = dict(urllib.parse.parse_qsl(url.query))
            state['authorize'] = dict(query); state['challenge'] = query['code_challenge']
            returned = 'someone-else' if state['foreign'] else query['state']
            return self.reply(302, b'', {'Location': query['redirect_uri'] + '?code=code-1&state=' + urllib.parse.quote(returned)})
        self.reply(404)
    def do_POST(self):
        length = int(self.headers.get('Content-Length') or 0); body = self.rfile.read(length) if length else b''
        url = urllib.parse.urlparse(self.path)
        if url.path == '/foreign-state': state['foreign'] = True; return self.reply(200)
        if url.path == '/other-issuer': state['foreign'] = False; state['other_issuer'] = True; return self.reply(200)
        form = dict(urllib.parse.parse_qsl(body.decode()))
        if url.path == '/oauth/token/revoke':
            state['revoked'] = {'token': form.get('token'), 'hint': form.get('token_type_hint')}; return self.reply(200)
        if url.path == '/oauth/token':
            if form.get('client_id') != 'client_1' or 'client_secret' in form: return self.reply(401, b'{"error":"invalid_client"}')
            issuer = 'https://elsewhere.example' if state['other_issuer'] else self.base()
            if form['grant_type'] == 'authorization_code':
                expected = b64(hashlib.sha256(form.get('code_verifier', '').encode()).digest())
                state['authorize']['verified'] = expected == state['challenge']
                if expected != state['challenge']: return self.reply(400, b'{"error":"invalid_grant"}')
                return self.reply(200, json.dumps({'access_token': 'access-1', 'refresh_token': 'refresh-1', 'id_token': token(issuer), 'token_type': 'Bearer', 'expires_in': 86400}).encode())
            if form['grant_type'] == 'refresh_token':
                state['refresh'] += 1
                if form.get('refresh_token') != 'refresh-%d' % state['refresh']: return self.reply(400, b'{"error":"invalid_grant"}')
                return self.reply(200, json.dumps({'access_token': 'access-2', 'refresh_token': 'refresh-%d' % (state['refresh'] + 1), 'id_token': token(issuer), 'token_type': 'Bearer', 'expires_in': 86400}).encode())
        self.reply(404)
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
open(sys.argv[1], 'w').write(str(server.server_port))
server.serve_forever()
"""#
    }

    // MARK: Shared notes' copies

    func testACopyFollowsTheSharedTextAndStaysWhenSharingEnds() throws {
        let store = NotesStore(file: nil) { _ in nil }
        let mine = try store.create(title: "Plan", body: "# Plan", kind: nil, source: "person")
        try store.sayzenEdit(id: mine.id, body: "# Plan\n\n- [ ] ship")
        XCTAssertTrue(try store.note(mine.id).canUndo)
        let link = SharedLink(id: "jd7abc", role: "owner", account: "user_1", deployment: "https://happy-otter-123.convex.cloud", version: 1, ownerName: "Ada", ownerEmail: "a@example.com", linkedAt: 1)
        let linked = try store.setShared(id: mine.id, link: link)
        XCTAssertEqual(linked.sharedLink, link)
        XCTAssertFalse(linked.canUndo, "the shared text moved on from Sayzen's earlier edit")
        XCTAssertEqual((NotesStore.listItem(linked)["shared"] as? [String: Any])?["id"] as? String, "jd7abc")

        // A newer version updates the copy; an older one never replaces it.
        var newer = link; newer.version = 4
        let updated = try store.applyShared(newer, title: "Plan v2", body: "# Plan\n\n- [x] ship", kind: "note", meeting: nil)
        XCTAssertEqual(updated.id, mine.id); XCTAssertEqual(updated.body, "# Plan\n\n- [x] ship"); XCTAssertEqual(updated.sharedLink?.version, 4)
        var older = link; older.version = 2
        let kept = try store.applyShared(older, title: "Plan v2", body: "stale", kind: "note", meeting: nil)
        XCTAssertEqual(kept.body, "# Plan\n\n- [x] ship"); XCTAssertEqual(kept.sharedLink?.version, 4)

        // Someone else's note arrives as a new copy; its meeting details come only from what they shared.
        let theirs = SharedLink(id: "jd7xyz", role: "viewer", account: "user_1", deployment: link.deployment, version: 3, ownerName: "Bo", ownerEmail: nil, linkedAt: 2)
        let meeting = WebCoordinator.sharedMeeting(["service_name": "Zoom", "started_at": 1_793_540_000_000, "duration_ms": 60_000, "audio": ["file": "x.enc"],
                                                    "transcript": [["speaker": "you", "start": 1, "end": 2, "text": "Hi"], ["speaker": "boss", "start": 3, "end": 4, "text": "Hello"]]])
        let copy = try store.applyShared(theirs, title: "Review", body: "## Summary", kind: "meeting", meeting: meeting)
        XCTAssertNotEqual(copy.id, mine.id); XCTAssertEqual(copy.kind, "meeting")
        XCTAssertEqual(MeetingNoteAccess.turns(copy.meeting).map(\.text), ["Hi", "Hello"])
        XCTAssertNil(MeetingNoteAccess.audioFile(copy.meeting), "no recording file is taken from the server")
        // Another account's link to the same id is another copy.
        var otherAccount = theirs; otherAccount.account = "user_2"
        XCTAssertNotEqual(try store.applyShared(otherAccount, title: "Review", body: "x", kind: "note", meeting: nil).id, copy.id)

        // The owner's own meeting details are never replaced from the server.
        let recorded = try store.createMeeting(title: "Call", body: "notes", meeting: .object(["service_name": .string("Zoom"), "transcript": .array([])]))
        _ = try store.setShared(id: recorded.id, link: SharedLink(id: "jd7own", role: "owner", account: "user_1", deployment: link.deployment, version: 1, ownerName: nil, ownerEmail: nil, linkedAt: 3))
        let after = try store.applyShared(SharedLink(id: "jd7own", role: "owner", account: "user_1", deployment: link.deployment, version: 2, ownerName: nil, ownerEmail: nil, linkedAt: 3),
                                          title: "Call", body: "notes 2", kind: "meeting", meeting: meeting)
        XCTAssertEqual(after.meeting, recorded.meeting)

        // Sharing ends: the copy stays, unlinked.
        let unlinked = try store.setShared(id: mine.id, link: nil)
        XCTAssertNil(unlinked.sharedLink); XCTAssertEqual(unlinked.body, "# Plan\n\n- [x] ship")
    }

    func testLinkingAndUnlinkingTellTheOpenNoteItIsSharing() throws {
        let store = NotesStore(file: nil) { _ in nil }
        let mine = try store.create(title: "Plan", body: "# Plan", kind: nil, source: "person")
        var events: [String] = []
        store.changed = { id, source in if id == mine.id { events.append(source) } }
        let link = SharedLink(id: "jd7abc", role: "owner", account: "user_1", deployment: "https://happy-otter-123.convex.cloud", version: 1, ownerName: nil, ownerEmail: nil, linkedAt: 1)
        _ = try store.setShared(id: mine.id, link: link)
        _ = try store.applyShared(link, title: "Plan", body: "# Plan", kind: "note", meeting: nil)
        _ = try store.setShared(id: mine.id, link: nil)
        // "sharing" switches the open note's editor (local and synced); "shared" is the shared text reaching the copy.
        XCTAssertEqual(events, ["sharing", "shared", "sharing"])
    }

    func testAMeetingsNewDetailsReachTheCopyByRevisionAndAnOlderRevisionNeverReplacesThem() throws {
        let store = NotesStore(file: nil) { _ in nil }
        let link = SharedLink(id: "jd7meet", role: "viewer", account: "user_1", deployment: "https://happy-otter-123.convex.cloud", version: 3, ownerName: "Bo", ownerEmail: nil, linkedAt: 2)
        let without = WebCoordinator.sharedMeeting(["service_name": "Zoom", "started_at": 1, "duration_ms": 60_000])
        let with = WebCoordinator.sharedMeeting(["service_name": "Zoom", "started_at": 1, "duration_ms": 60_000, "transcript": [["speaker": "them", "start": 1, "end": 2, "text": "Hello"]]])
        let copy = try store.applyShared(link, title: "Review", body: "## Summary", kind: "meeting", meeting: without)
        XCTAssertTrue(MeetingNoteAccess.turns(copy.meeting).isEmpty)
        // The owner includes the transcript: the text's version stays, the revision goes up, and the copy takes it.
        var included = link; included.revision = 1
        let updated = try store.applyShared(included, title: "Review", body: "## Summary", kind: "meeting", meeting: with)
        XCTAssertEqual(MeetingNoteAccess.turns(updated.meeting).map(\.text), ["Hello"]); XCTAssertEqual(updated.sharedLink?.revision, 1)
        // An answer from before (revision 0) doesn't take it back out.
        let stale = try store.applyShared(link, title: "Review", body: "## Summary", kind: "meeting", meeting: without)
        XCTAssertEqual(MeetingNoteAccess.turns(stale.meeting).map(\.text), ["Hello"]); XCTAssertEqual(stale.sharedLink?.revision, 1)
        // A link stored before revisions existed reads as 0.
        let old = try JSONDecoder().decode(SharedLink.self, from: Data(#"{"id":"x","role":"owner","account":"a","deployment":"d","version":1,"linked_at":1}"#.utf8))
        XCTAssertNil(old.revision)
    }

    /// The shared notes' server for Sayzen's own calls, in memory: a text, its version, and someone typing.
    private final class SharedServer {
        var markdown: String, version: Int
        var calls: [(path: String, args: [String: Any])] = []
        init(markdown: String, version: Int) { self.markdown = markdown; self.version = version }
        func call(_ kind: String, _ path: String, _ args: [String: Any]) throws -> Any {
            calls.append((path, args))
            switch path {
            case "notes:appendText":
                markdown = markdown.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + (args["markdown"] as? String ?? ""); version += 1
                return ["markdown": markdown, "version": version]
            case "notes:replaceText":
                guard args["version"] as? Int == version else { throw ConvexHTTP.Failure(code: "stale", message: "This shared note changed after that text was read.") }
                markdown = args["markdown"] as? String ?? ""; version += 1
                return ["markdown": markdown, "version": version]
            case "notes:content": return ["id": "jd7abc", "title": "Plan", "version": version, "revision": 0, "markdown": markdown]
            default: throw ConvexHTTP.Failure(code: "server", message: "?")
            }
        }
    }

    func testSayzensEditsToASharedNoteNeverRemoveNewerWords() async throws {
        let store = NotesStore(file: nil) { _ in nil }
        let mine = try store.create(title: "Plan", body: "# Plan\n\nStart here.", kind: nil, source: "person")
        let link = SharedLink(id: "jd7abc", role: "editor", account: "user_1", deployment: "https://happy-otter-123.convex.cloud", version: 1, ownerName: nil, ownerEmail: nil, linkedAt: 1)
        let note = try store.setShared(id: mine.id, link: link)
        // Bob typed a line the copy doesn't have yet (it follows ~1.5 s later, or later still offline).
        let server = SharedServer(markdown: "# Plan\n\nStart here.\n\nBob's newer line.", version: 2)

        // An addition sends only the addition; the server puts it after the text as it is now, and the copy takes that.
        let appended = try await SharedNoteEdit.run(NotesTools.append, ["id": note.id, "text": "Added by Sayzen."], note: note, link: link, store: store, call: server.call)
        XCTAssertEqual(server.calls.last?.path, "notes:appendText"); XCTAssertEqual(server.calls.last?.args["markdown"] as? String, "Added by Sayzen.")
        XCTAssertTrue(appended.contains("\"appended\":true"))
        XCTAssertEqual(try store.note(note.id).body, "# Plan\n\nStart here.\n\nBob's newer line.\n\nAdded by Sayzen.")
        XCTAssertEqual(try store.note(note.id).sharedLink?.version, 3)

        // A whole new text made from an older copy is refused by version; the copy takes the current text, and the model
        // is told to read it again. Bob's line stays.
        let staleNote = try store.note(note.id)
        var staleLink = try XCTUnwrap(staleNote.sharedLink); staleLink.version = 2
        do {
            _ = try await SharedNoteEdit.run(NotesTools.edit, ["id": note.id, "body": "# Plan\n\nRewritten."], note: staleNote, link: staleLink, store: store, call: server.call)
            XCTFail("a stale edit went through")
        } catch let error as NotesError { XCTAssertTrue(error.localizedDescription.contains("Read the note again"), error.localizedDescription) }
        XCTAssertEqual(server.calls.dropLast().last?.args["version"] as? Int, 2, "the edit says which version it was made from")
        XCTAssertTrue(server.markdown.contains("Bob's newer line."))
        XCTAssertEqual(try store.note(note.id).sharedLink?.version, 3)

        // Made again from the current copy, it goes through.
        let current = try store.note(note.id)
        _ = try await SharedNoteEdit.run(NotesTools.edit, ["id": note.id, "body": current.body + "\n\nAnd Sayzen's.", "title": "Plan"], note: current, link: try XCTUnwrap(current.sharedLink), store: store, call: server.call)
        XCTAssertEqual(server.calls.last?.args["version"] as? Int, 3)
        XCTAssertTrue(try store.note(note.id).body.hasSuffix("And Sayzen's.")); XCTAssertTrue(try store.note(note.id).body.contains("Bob's newer line."))

        // A viewer's copy can't be changed.
        var viewer = link; viewer.role = "viewer"
        do { _ = try await SharedNoteEdit.run(NotesTools.append, ["id": note.id, "text": "x"], note: note, link: viewer, store: store, call: server.call); XCTFail("a viewer wrote") }
        catch let error as NotesError { XCTAssertEqual(error.code, "invalid") }
    }
}
