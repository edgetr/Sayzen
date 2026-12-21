import CryptoKit
import Foundation
import XCTest
@testable import Sayzen

/// Connections: OAuth discovery and sign-in against an owned fixture server on 127.0.0.1, the vault's refreshes,
/// and MCPRuntime sending a connection's token and choosing its tools' policies.
@MainActor final class ConnectionsTests: XCTestCase {
    func testDiscoveryAddressesFollowTheRFCs() {
        XCTAssertEqual(OAuth.resourceMetadataURLs(for: URL(string: "https://mcp.example.com/v1/mcp?x=1")!).map(\.absoluteString),
                       ["https://mcp.example.com/.well-known/oauth-protected-resource/v1/mcp", "https://mcp.example.com/.well-known/oauth-protected-resource"])
        XCTAssertEqual(OAuth.resourceMetadataURLs(for: URL(string: "https://mcp.example.com")!).map(\.absoluteString), ["https://mcp.example.com/.well-known/oauth-protected-resource"])
        XCTAssertEqual(OAuth.serverMetadataURLs(for: URL(string: "https://auth.example.com/tenant/")!).map(\.absoluteString),
                       ["https://auth.example.com/.well-known/oauth-authorization-server/tenant", "https://auth.example.com/.well-known/openid-configuration/tenant", "https://auth.example.com/tenant/.well-known/openid-configuration"])
        XCTAssertEqual(OAuth.serverMetadataURLs(for: URL(string: "https://auth.example.com")!).map(\.absoluteString),
                       ["https://auth.example.com/.well-known/oauth-authorization-server", "https://auth.example.com/.well-known/openid-configuration"])
    }

    func testBearerChallengeAndSecurity() {
        let challenge = OAuth.bearerChallenge(#"Bearer error="invalid_token", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource", scope="read write""#)
        XCTAssertEqual(challenge.metadata?.absoluteString, "https://mcp.example.com/.well-known/oauth-protected-resource")
        XCTAssertEqual(challenge.scope, "read write")
        // Metadata somewhere insecure is ignored rather than followed.
        XCTAssertNil(OAuth.bearerChallenge(#"Bearer resource_metadata="http://evil.example.com/meta""#).metadata)
        XCTAssertTrue(OAuth.isSecure(URL(string: "https://a.example.com")!))
        XCTAssertTrue(OAuth.isSecure(URL(string: "http://127.0.0.1:9/x")!))
        XCTAssertFalse(OAuth.isSecure(URL(string: "http://a.example.com")!))
        XCTAssertFalse(OAuth.isSecure(URL(string: "file:///etc/passwd")!))
        XCTAssertThrowsError(try OAuth.parseServer(["authorization_endpoint": "http://a.example.com/auth", "token_endpoint": "https://a.example.com/token"]))
        XCTAssertThrowsError(try OAuth.parseServer(["authorization_endpoint": "https://a.example.com/auth", "token_endpoint": "https://a.example.com/token", "code_challenge_methods_supported": ["plain"]]))
        XCTAssertNoThrow(try OAuth.parseServer(["authorization_endpoint": "https://a.example.com/auth", "token_endpoint": "https://a.example.com/token"]))
    }

    func testAuthorizationRequestCarriesPKCEStateResourceAndEncodesValues() throws {
        let (verifier, challenge) = OAuth.pkce()
        XCTAssertEqual(challenge, OAuth.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))))
        XCTAssertGreaterThanOrEqual(verifier.count, 43)
        let server = OAuthServer(authorizationEndpoint: URL(string: "https://a.example.com/auth?tenant=1")!, tokenEndpoint: URL(string: "https://a.example.com/token")!)
        let url = try XCTUnwrap(OAuth.authorizationURL(server: server, client: OAuthClient(id: "client 1"), redirect: URL(string: "http://127.0.0.1:5000/callback")!,
                                                       challenge: challenge, state: "s+1", scopes: ["read", "write"], resource: "https://mcp.example.com/mcp", extra: ["prompt": "consent"]))
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["tenant"], "1"); XCTAssertEqual(items["client_id"], "client 1"); XCTAssertEqual(items["state"], "s+1")
        XCTAssertEqual(items["code_challenge_method"], "S256"); XCTAssertEqual(items["scope"], "read write"); XCTAssertEqual(items["resource"], "https://mcp.example.com/mcp")
        XCTAssertEqual(items["redirect_uri"], "http://127.0.0.1:5000/callback"); XCTAssertEqual(items["prompt"], "consent")
        XCTAssertTrue(url.absoluteString.contains("state=s%2B1"), "a + is sent encoded, not read back as a space")
    }

    func testCatalogIsWellFormed() {
        XCTAssertEqual(Set(ConnectionCatalog.entries.map(\.id)).count, ConnectionCatalog.entries.count)
        for entry in ConnectionCatalog.entries {
            XCTAssertTrue(URL(string: entry.site)?.scheme == "https", entry.id)
            if case .remote(let url) = entry.kind { XCTAssertEqual(url.scheme, "https", entry.id) }
            XCTAssertFalse(["sayzen", "system", "web", "custom"].contains(entry.id))
        }
        XCTAssertNil(ConnectionCatalog.googleClient(bundle: Bundle(for: Self.self), environment: [:]))
        XCTAssertEqual(ConnectionCatalog.googleClient(bundle: Bundle(for: Self.self), environment: ["SAYZEN_GOOGLE_CLIENT_ID": "id", "SAYZEN_GOOGLE_CLIENT_SECRET": "secret"]),
                       OAuthClient(id: "id", secret: "secret", authMethod: "client_secret_post"))
    }

    /// A connector added by address is anyone's server: a tool it says only reads still asks, unless it also says it
    /// stays out of the open web; a catalog service's read tool runs at once (above).
    func testAConnectorAddedByAddressRunsOnlyClosedReadToolsWithoutAsking() async throws {
        let fixture = try await Fixture.start(); defer { fixture.stop() }
        let resource = URL(string: "http://127.0.0.1:\(fixture.port)/mcp")!
        let discovered = try await OAuth.discover(resource: resource)
        let server = try XCTUnwrap(discovered)
        let grant = try await OAuth.signIn(server: server, client: nil, scopes: server.scopes, resource: resource.absoluteString,
                                           page: LoopbackPage(title: "Sayzen", done: "Connected", failed: "Failed"),
                                           open: { url in Task.detached { _ = try? await URLSession.shared.data(from: url) } })
        let vault = ConnectionVault(store: .ephemeral())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-connections-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = MCPRuntime(directory: directory, requestTimeout: 5); defer { runtime.shutdown() }
        runtime.accessToken = { id, url in { refresh in try await vault.accessToken(id, refresh: refresh, resource: url) } }
        let saved = try await runtime.saveConnection("My tools", name: "My tools", url: resource.absoluteString, oauth: true, catalog: false) { id in try await vault.save(grant, id: id) }
        XCTAssertNil(saved.failure)
        let listing = try runtime.listing()
        let approval = ((listing["servers"] as? [[String: Any]])?.first { $0["id"] as? String == saved.id })?["tool_approval"] as? [String: String]
        XCTAssertEqual(approval?["whoami"], "ask", "it says it only reads, but not where its arguments go")
        XCTAssertEqual(approval?["lookup"], "auto", "it only reads and stays out of the open web")
        XCTAssertEqual(approval?["write"], "ask")
        XCTAssertFalse(runtime.isQuietReadTool("mcp__\(saved.id)__whoami"), "the pulse doesn't get it either")
        XCTAssertTrue(runtime.isQuietReadTool("mcp__\(saved.id)__lookup"))
    }

    func testSignInRefreshAndSignInAgainAgainstAnOwnedServer() async throws {
        let fixture = try await Fixture.start(); defer { fixture.stop() }
        let resource = URL(string: "http://127.0.0.1:\(fixture.port)/mcp")!
        let discovered = try await OAuth.discover(resource: resource)
        let server = try XCTUnwrap(discovered)
        XCTAssertEqual(server.scopes, ["read"])
        XCTAssertEqual(server.registrationEndpoint?.path, "/register")

        // The "browser": opens the authorization page, which sends it back to Sayzen's loopback with a code.
        let grant = try await OAuth.signIn(server: server, client: nil, scopes: server.scopes, resource: resource.absoluteString,
                                           page: LoopbackPage(title: "Sayzen", done: "Connected", failed: "Failed"),
                                           open: { url in Task.detached { _ = try? await URLSession.shared.data(from: url) } })
        XCTAssertEqual(grant.accessToken, "access-1"); XCTAssertEqual(grant.refreshToken, "refresh-1"); XCTAssertEqual(grant.client.id, "client-1")
        XCTAssertEqual(grant.resource, resource.absoluteString)

        let vault = ConnectionVault(store: .ephemeral())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-connections-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = MCPRuntime(directory: directory, requestTimeout: 5); defer { runtime.shutdown() }
        runtime.accessToken = { id, url in { refresh in try await vault.accessToken(id, refresh: refresh, resource: url) } }
        let saved = try await runtime.saveConnection("linear", name: "Linear", url: resource.absoluteString, oauth: true, catalog: true) { id in try await vault.save(grant, id: id) }
        XCTAssertNil(saved.failure); XCTAssertEqual(saved.id, "linear")

        // A tool that says it only reads runs without asking; one that changes something still asks.
        let listing = try runtime.listing()
        let approval = ((listing["servers"] as? [[String: Any]])?.first { $0["id"] as? String == "linear" })?["tool_approval"] as? [String: String]
        XCTAssertEqual(approval?["whoami"], "auto"); XCTAssertEqual(approval?["write"], "ask")
        XCTAssertTrue(runtime.isQuietReadTool("mcp__linear__whoami")); XCTAssertFalse(runtime.isQuietReadTool("mcp__linear__write"))
        // What a connection reads is the person's own: History keeps a note, not the result.
        XCTAssertTrue(PersonalTools.contains("mcp__linear__whoami"))
        XCTAssertEqual(StoredToolEntry.kept("token access-1", name: "mcp__linear__whoami"), "(Read for that answer only; not kept.)")
        XCTAssertEqual(StoredToolEntry.kept("a page", name: "mcp__web__fetch_url"), "a page")
        let first = try await runtime.callTool(name: "mcp__linear__whoami", arguments: [:])
        XCTAssertTrue(first.contains("access-1"))

        // The server drops the token: Sayzen refreshes once and carries on.
        try await fixture.post("/expire")
        let second = try await runtime.callTool(name: "mcp__linear__whoami", arguments: [:])
        XCTAssertTrue(second.contains("access-2"), second)

        // The refresh token is revoked too: the connection asks to sign in again.
        try await fixture.post("/expire"); try await fixture.post("/revoke-refresh")
        do { _ = try await runtime.callTool(name: "mcp__linear__whoami", arguments: [:]); XCTFail("expected sign-in") } catch {}
        let after = try runtime.listing()
        XCTAssertEqual(((after["servers"] as? [[String: Any]])?.first { $0["id"] as? String == "linear" })?["status"] as? String, "sign_in")
        let expired = await vault.expired
        XCTAssertEqual(expired, ["linear"])

        // Tokens signed in for one address are never sent to another.
        do { _ = try await vault.accessToken("linear", refresh: false, resource: "https://other.example.com/mcp"); XCTFail("expected refusal") } catch {}

        // The connection's place in mcp.json survives a restart; its token is not in the file.
        let file = try String(contentsOf: directory.appendingPathComponent("MCP/mcp.json"), encoding: .utf8)
        XCTAssertTrue(file.contains(#""connection":"linear""#)); XCTAssertTrue(file.contains(#""oauth":true"#)); XCTAssertFalse(file.contains("access-"))
        let restored = MCPRuntime(directory: directory); defer { restored.shutdown() }
        XCTAssertEqual(restored.connectionServerID("linear"), "linear"); XCTAssertEqual(restored.connectionOrder, ["linear"])
        let removed = try await restored.removeConnectionServer("linear")
        XCTAssertEqual(removed, "linear")
        XCTAssertNil(restored.connectionServerID("linear"))
    }

    func testASignInsHostsAreTheConnectorsOwnOnlyWhenOneIsUnderTheOther() {
        let resource = URL(string: "https://mcp.example.com/mcp")!
        func elsewhere(_ issuer: String, authorize: String? = nil, token: String? = nil, register: String? = nil) -> [String] {
            let base = URL(string: issuer)!
            let server = OAuthServer(issuer: base, authorizationEndpoint: URL(string: authorize ?? issuer + "/authorize")!, tokenEndpoint: URL(string: token ?? issuer + "/token")!,
                                     registrationEndpoint: URL(string: register ?? issuer + "/register")!)
            return OAuth.hostsElsewhere(server, resource: resource)
        }
        XCTAssertEqual(elsewhere("https://mcp.example.com"), [])
        XCTAssertEqual(elsewhere("https://MCP.example.com."), [], "case and a trailing dot don't make another host")
        XCTAssertEqual(elsewhere("https://auth.mcp.example.com"), [], "a subdomain of the connector")
        XCTAssertEqual(elsewhere("https://example.com"), [], "the connector is a subdomain of it")
        XCTAssertEqual(elsewhere("https://auth.example.com"), ["auth.example.com"], "a neighbour is another site")
        XCTAssertEqual(elsewhere("https://login.service.example"), ["login.service.example"])
        XCTAssertEqual(elsewhere("https://evilmcp.example.com"), ["evilmcp.example.com"], "a suffix that isn't a subdomain")
        // The issuer is the connector's own but the browser's page, the token or registration is elsewhere: still asked.
        XCTAssertEqual(elsewhere("https://mcp.example.com", authorize: "https://login.service.example/authorize"), ["login.service.example"])
        XCTAssertEqual(elsewhere("https://mcp.example.com", token: "https://login.service.example/token", register: "https://other.example.org/register"),
                       ["login.service.example", "other.example.org"])
    }

    /// A connector added by address that names another site's authorization server (or endpoints) waits for the
    /// person's word: nothing is registered and no browser opens until the page confirms exactly that issuer and
    /// those hosts. One that signs in at home goes straight on, as before.
    func testAnAddressWhoseSignInIsElsewhereAsksFirst() async throws {
        let fixture = try await Fixture.start(); defer { fixture.stop() }
        let resource = URL(string: "http://127.0.0.1:\(fixture.port)/mcp")!
        let page = LoopbackPage(title: "Sayzen", done: "Connected", failed: "Failed")
        let browse: @MainActor (URL) -> Void = { url in Task.detached { _ = try? await URLSession.shared.data(from: url) } }
        try await fixture.post("/issuer-elsewhere")

        let discovered = try await OAuth.discover(resource: resource)
        let server = try XCTUnwrap(discovered)
        XCTAssertEqual(server.issuer?.absoluteString, "http://localhost:\(fixture.port)", "discovery records the issuer the resource named")
        XCTAssertEqual(OAuth.hostsElsewhere(server, resource: resource), ["localhost"])

        let asked = OAuthElsewhere(connector: "127.0.0.1", issuer: "http://localhost:\(fixture.port)", hosts: ["localhost"])
        let opened = SentFlag()
        do {
            _ = try await OAuth.signInByAddress(resource: resource, trusted: nil, page: page, open: { _ in opened.mark() }, timeout: 2)
            XCTFail("a sign-in on another site waits for the person")
        } catch { XCTAssertEqual(error as? OAuthError, .elsewhere(asked)) }
        // A yes to some other issuer, or to fewer hosts, isn't a yes to this one.
        for other in [OAuthElsewhere(connector: "127.0.0.1", issuer: "http://localhost:1", hosts: ["localhost"]),
                      OAuthElsewhere(connector: "127.0.0.1", issuer: asked.issuer, hosts: ["example.com"])] {
            do {
                _ = try await OAuth.signInByAddress(resource: resource, trusted: other, page: page, open: { _ in opened.mark() }, timeout: 2)
                XCTFail("only the issuer and hosts shown are trusted")
            } catch { XCTAssertEqual(error as? OAuthError, .elsewhere(asked)) }
        }
        XCTAssertFalse(opened.value, "no browser opened")
        var seen = try await fixture.seen()
        XCTAssertEqual(seen.registered, 0, "nothing registered at the other site")

        // The page gets the question to ask, in a code it words and the hosts it names.
        let failure = WebCoordinator.connectionFailure(OAuthError.elsewhere(asked))
        XCTAssertEqual(failure.code, "connection_elsewhere")
        let detail = LocalCommandError.payload(failure)["detail"] as? [String: Any]
        XCTAssertEqual(detail?["hosts"] as? [String], ["localhost"]); XCTAssertEqual(detail?["issuer"] as? String, asked.issuer); XCTAssertEqual(detail?["connector"] as? String, "127.0.0.1")

        // The person said yes to that issuer: the sign-in goes on, its tokens for this connector's address only.
        let confirmed = try await OAuth.signInByAddress(resource: resource, trusted: asked, page: page, open: browse)
        let grant = try XCTUnwrap(confirmed)
        XCTAssertEqual(grant.resource, resource.absoluteString)
        XCTAssertEqual(grant.tokenEndpoint.host, "localhost")
        seen = try await fixture.seen()
        XCTAssertEqual(seen.registered, 1)
        // RFC 8707: both the authorization and the token request name the connector as the resource.
        XCTAssertEqual(seen.authorize, resource.absoluteString); XCTAssertEqual(seen.token, resource.absoluteString)

        // Its own authorization server: no question.
        try await fixture.post("/issuer-elsewhere")
        let home = try await OAuth.signInByAddress(resource: resource, trusted: nil, page: page, open: browse)
        XCTAssertEqual(home?.tokenEndpoint.host, "127.0.0.1")

        // An issuer at home whose browser page is elsewhere is asked about too.
        try await fixture.post("/endpoints-elsewhere")
        do {
            _ = try await OAuth.signInByAddress(resource: resource, trusted: nil, page: page, open: { _ in opened.mark() }, timeout: 2)
            XCTFail("the browser's page is on another site")
        } catch {
            XCTAssertEqual(error as? OAuthError, .elsewhere(OAuthElsewhere(connector: "127.0.0.1", issuer: "http://127.0.0.1:\(fixture.port)", hosts: ["localhost"])))
        }
        XCTAssertFalse(opened.value)
    }

    func testDeclinedSignInAndForeignStateAreRefused() async throws {
        let fixture = try await Fixture.start(); defer { fixture.stop() }
        let resource = URL(string: "http://127.0.0.1:\(fixture.port)/mcp")!
        let discovered = try await OAuth.discover(resource: resource)
        let server = try XCTUnwrap(discovered)
        let page = LoopbackPage(title: "Sayzen", done: "Connected", failed: "Failed")
        func answering(_ query: @escaping @Sendable (URLComponents) -> String) -> @MainActor (URL) -> Void {
            { url in
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!
                let redirect = items.queryItems!.first { $0.name == "redirect_uri" }!.value!
                Task.detached { _ = try? await URLSession.shared.data(from: URL(string: redirect + "?" + query(items))!) }
            }
        }
        do {
            _ = try await OAuth.signIn(server: server, client: OAuthClient(id: "client-1"), scopes: [], resource: nil, page: page, open: answering { _ in "state=forged&code=x" })
            XCTFail("a foreign state is ignored")
        } catch { XCTAssertEqual(error as? OAuthError, .state) }
        do {
            _ = try await OAuth.signIn(server: server, client: OAuthClient(id: "client-1"), scopes: [], resource: nil, page: page, open: answering { items in
                "state=\(items.queryItems!.first { $0.name == "state" }!.value!)&error=access_denied"
            })
            XCTFail("a declined sign-in fails")
        } catch { XCTAssertEqual(error as? OAuthError, .denied("access_denied")) }
        do {
            _ = try await OAuth.signIn(server: server, client: OAuthClient(id: "client-1"), scopes: [], resource: nil, page: page, open: { _ in }, timeout: 0.3)
            XCTFail("nobody coming back times out")
        } catch { XCTAssertEqual(error as? OAuthError, .timeout) }
    }

    func testATokenRequestFollowsNoRedirectAndAnOldRefreshNeverReplacesANewSignIn() async throws {
        let fixture = try await Fixture.start(); defer { fixture.stop() }
        let resource = URL(string: "http://127.0.0.1:\(fixture.port)/mcp")!
        let discovered = try await OAuth.discover(resource: resource)
        let server = try XCTUnwrap(discovered)
        let grant = try await OAuth.signIn(server: server, client: nil, scopes: [], resource: resource.absoluteString,
                                           page: LoopbackPage(title: "Sayzen", done: "Connected", failed: "Failed"),
                                           open: { url in Task.detached { _ = try? await URLSession.shared.data(from: url) } })
        let vault = ConnectionVault(store: .ephemeral())
        try await vault.save(grant, id: "linear")

        // A refresh still on its way when the person signs in again (as someone else) is dropped.
        try await fixture.post("/slow")
        let stale = Task { try await vault.accessToken("linear", refresh: true) }
        try await Task.sleep(for: .milliseconds(100))
        // A second request joins the same refresh; it too gets the newer sign-in, not the abandoned refresh's error.
        let joined = Task { try await vault.accessToken("linear", refresh: true) }
        try await Task.sleep(for: .milliseconds(200))
        var newer = grant; newer.accessToken = "newer-account"; newer.refreshToken = "newer-refresh"
        try await vault.save(newer, id: "linear")
        let answered = try await stale.value, joinedAnswer = try await joined.value
        XCTAssertEqual(answered, "newer-account"); XCTAssertEqual(joinedAnswer, "newer-account")
        let kept = await vault.grant("linear")
        XCTAssertEqual(kept?.accessToken, "newer-account"); XCTAssertEqual(kept?.refreshToken, "newer-refresh")

        // A token endpoint that answers with a redirect gets nothing more: the refresh token stays here.
        try await fixture.post("/bounce")
        do { _ = try await OAuth.refresh(grant); XCTFail("a redirected token request fails") } catch {}
        let stolen = try await fixture.stolen()
        XCTAssertFalse(stolen)
    }

    func testDisconnectDuringRefreshDoesNotRestoreTheGrant() async throws {
        let fixture = try await Fixture.start(); defer { fixture.stop() }
        let grant = OAuthGrant(accessToken: "old-access", refreshToken: "refresh-1", expiresAt: nil, scope: nil,
                               client: OAuthClient(id: "client-1"), tokenEndpoint: URL(string: "http://127.0.0.1:\(fixture.port)/token")!,
                               revocationEndpoint: nil, resource: nil, account: nil)
        let vault = ConnectionVault(store: .ephemeral())
        try await vault.save(grant, id: "service")
        try await fixture.post("/slow")
        let pending = Task { try await vault.accessToken("service", refresh: true) }
        var started = false
        for _ in 0..<100 {
            let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(fixture.port)/refresh-started")!)
            if String(decoding: data, as: UTF8.self) == "yes" { started = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(started)
        try await vault.remove("service")
        do { _ = try await pending.value; XCTFail("a disconnected refresh must fail") } catch {}
        let kept = await vault.grant("service"), exists = await vault.has("service"), expired = await vault.expired
        XCTAssertNil(kept)
        XCTAssertFalse(exists)
        XCTAssertFalse(expired.contains("service"))
    }

    func testOAuthEndpointsDoNotExposeServerErrorText() async throws {
        let fixture = try await Fixture.start(); defer { fixture.stop() }
        for (path, detail) in [("echo-error", "HTTP 400"), ("standard-error", "invalid_grant")] {
            let endpoint = URL(string: "http://127.0.0.1:\(fixture.port)/\(path)")!
            do {
                _ = try await OAuth.register(at: endpoint, redirect: URL(string: "http://127.0.0.1:1234/callback")!)
                XCTFail("registration must fail")
            } catch { XCTAssertEqual(error as? OAuthError, .registration(detail)) }
            let grant = OAuthGrant(accessToken: "access-fixture", refreshToken: "refresh-fixture", expiresAt: nil, scope: nil,
                                   client: OAuthClient(id: "client"), tokenEndpoint: endpoint, revocationEndpoint: nil, resource: nil, account: nil)
            do {
                _ = try await OAuth.refresh(grant)
                XCTFail("refresh must fail")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("secret-marker"))
                XCTAssertEqual(error as? OAuthError, path == "standard-error" ? .signInNeeded : .exchange(detail))
            }
        }
    }

    func testARotatedRefreshTokenIsKeptEvenWhenTheAccessTokenStaysTheSame() async throws {
        let fixture = try await Fixture.start(); defer { fixture.stop() }
        let resource = URL(string: "http://127.0.0.1:\(fixture.port)/mcp")!
        let discovered = try await OAuth.discover(resource: resource)
        let server = try XCTUnwrap(discovered)
        let grant = try await OAuth.signIn(server: server, client: nil, scopes: [], resource: resource.absoluteString,
                                           page: LoopbackPage(title: "Sayzen", done: "Connected", failed: "Failed"),
                                           open: { url in Task.detached { _ = try? await URLSession.shared.data(from: url) } })
        let vault = ConnectionVault(store: .ephemeral())
        try await vault.save(grant, id: "notion")
        try await fixture.post("/rotate")
        let token = try await vault.accessToken("notion", refresh: true)
        XCTAssertEqual(token, grant.accessToken)
        let kept = await vault.grant("notion")
        XCTAssertEqual(kept?.refreshToken, "refresh-2")
    }

    func testTheLoopbackWaitsForTheWholeRequestLine() async throws {
        let loopback = try await OAuthLoopback.start(page: LoopbackPage(title: "Sayzen", done: "Connected", failed: "Failed"))
        defer { loopback.close() }
        let port = loopback.port
        // The request arrives in two packets, split inside the query.
        Task.detached {
            let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            for part in ["GET /callback?code=abc", "&state=xyz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"] {
                _ = part.withCString { Darwin.send(socket, $0, strlen($0), 0) }
                usleep(200_000)
            }
            usleep(300_000); Darwin.close(socket)
        }
        let answer = try await loopback.wait(timeout: 5)
        XCTAssertEqual(answer["code"], "abc"); XCTAssertEqual(answer["state"], "xyz")
    }

    func testOwnServersAndCatalogConnectionsNeverShareAKey() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-keys-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = MCPRuntime(directory: directory, requestTimeout: 1); defer { runtime.shutdown() }
        _ = try? await runtime.invoke("save_mcp_server", args: ["server": ["id": "linear", "name": "My Linear", "url": "http://127.0.0.1:9/mcp"]])
        let saved = try await runtime.saveConnection("linear", name: "Linear", url: "http://127.0.0.1:9/mcp", oauth: false, catalog: true) { _ in }
        XCTAssertEqual(saved.id, "linear-2")
        // Nothing answers there: the failure carries a code the page words.
        let listing = try runtime.listing()
        let failure = ((listing["servers"] as? [[String: Any]])?.first { $0["id"] as? String == "linear-2" })?["last_failure"] as? [String: Any]
        XCTAssertEqual((failure?["code"] as? String)?.hasPrefix("connection_"), true)
        XCTAssertEqual(runtime.connectionServerID("linear"), "linear-2")
        XCTAssertEqual(runtime.connectionServerID("server:linear"), "linear")
        XCTAssertNil(runtime.connectionServerID("server:linear-2"), "the catalog's server is not one of the person's own")
        let removed = try await runtime.removeConnectionServer("server:linear")
        XCTAssertEqual(removed, "linear")
        XCTAssertEqual(runtime.connectionServerID("linear"), "linear-2")
    }

    func testTwoConnectorsSavedAtOnceGetIdsOfTheirOwnAndHistoryKeepsNoInputs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = MCPRuntime(directory: directory, requestTimeout: 1); defer { runtime.shutdown() }
        // Both wait in their sign-in step, where the first used to have chosen an id the second could choose too.
        async let first = runtime.saveConnection("Linear", name: "Linear", url: "http://127.0.0.1:9/a", oauth: false, catalog: false) { _ in try await Task.sleep(for: .milliseconds(200)) }
        async let second = runtime.saveConnection("Linear", name: "Linear", url: "http://127.0.0.1:9/b", oauth: false, catalog: false) { _ in try await Task.sleep(for: .milliseconds(200)) }
        let ids = try await [first.id, second.id]
        XCTAssertEqual(Set(ids), ["linear", "linear-2"])
        // Whichever finished first, each kept its own address.
        XCTAssertEqual(Set([runtime.serverURL("linear"), runtime.serverURL("linear-2")]), ["http://127.0.0.1:9/a", "http://127.0.0.1:9/b"])
        // What a personal tool was given isn't kept either.
        XCTAssertEqual(StoredToolEntry.keptArguments(#"{"text":"from Drive"}"#, name: "mcp__system__mail"), "{}")
        XCTAssertEqual(StoredToolEntry.keptArguments(#"{"query":"weather"}"#, name: "mcp__web__web_search"), #"{"query":"weather"}"#)
    }

    func testARequestKeepsTheSignInItStartedWith() async throws {
        let vault = ConnectionVault(store: .ephemeral())
        let first = OAuthGrant(accessToken: "first", refreshToken: nil, expiresAt: nil, scope: nil, client: OAuthClient(id: "c"), tokenEndpoint: URL(string: "https://a.example.com/token")!, revocationEndpoint: nil, resource: nil, account: "a@example.com")
        try await vault.save(first, id: "gmail")
        let pin = SignInPin()
        let token = try await vault.accessToken("gmail", refresh: false, pin: pin)
        XCTAssertEqual(token, "first")
        // Signed in again as someone else: the connection opened before never gets the new account's token.
        var second = first; second.accessToken = "second"; second.account = "b@example.com"
        try await vault.save(second, id: "gmail")
        do { _ = try await vault.accessToken("gmail", refresh: false, pin: pin); XCTFail("a pinned request fails after a new sign-in") }
        catch { XCTAssertTrue(error is MCPRuntimeError) }
        let fresh = try await vault.accessToken("gmail", refresh: false, pin: SignInPin())
        XCTAssertEqual(fresh, "second")
    }

    func testSigningInAgainKeepsToolChoicesMadeMeanwhile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-choices-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = MCPRuntime(directory: directory, requestTimeout: 1); defer { runtime.shutdown() }
        _ = try await runtime.saveConnection("notion", name: "Notion", url: "http://127.0.0.1:9/mcp", oauth: false, catalog: true) { _ in }
        // While "Sign in again" waits, the person sets a tool to Never.
        async let again = runtime.saveConnection("notion", name: "Notion", url: "http://127.0.0.1:9/mcp", oauth: false, catalog: true) { _ in try await Task.sleep(for: .milliseconds(200)) }
        try await Task.sleep(for: .milliseconds(50))
        _ = try await runtime.invoke("update_mcp_tool_approval_policy", args: ["serverId": "notion", "toolName": "notion-update-page", "policy": "deny"])
        _ = try await again
        let approval = ((try runtime.listing()["servers"] as? [[String: Any]])?.first { $0["id"] as? String == "notion" })?["tool_approval"] as? [String: String]
        XCTAssertEqual(approval?["notion-update-page"], "deny")
        // And switched off while the browser waits: finishing the sign-in leaves it off.
        async let third = runtime.saveConnection("notion", name: "Notion", url: "http://127.0.0.1:9/mcp", oauth: false, catalog: true) { _ in try await Task.sleep(for: .milliseconds(200)) }
        try await Task.sleep(for: .milliseconds(50))
        try await runtime.setServerEnabled("notion", false)
        _ = try await third
        let enabled = ((try runtime.listing()["servers"] as? [[String: Any]])?.first { $0["id"] as? String == "notion" })?["enabled"] as? Bool
        XCTAssertEqual(enabled, false)
    }

    func testAnImportedCopyOfACatalogConnectionIsListedAsTheirOwn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-import-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = MCPRuntime(directory: directory, requestTimeout: 1); defer { runtime.shutdown() }
        _ = try await runtime.saveConnection("notion", name: "Notion", url: "http://127.0.0.1:9/mcp", oauth: false, catalog: true) { _ in }
        let other = directory.appendingPathComponent("other.json")
        try #"{"mcpServers":{"notion":{"name":"Notion","url":"http://127.0.0.1:9/other","connection":"notion","oauth":true}}}"#.write(to: other, atomically: true, encoding: .utf8)
        _ = try await runtime.invoke("import_mcp_config_folder", args: ["path": other.path])
        XCTAssertEqual(runtime.connectionServerID("notion"), "notion", "the catalog's Notion stays the first")
        XCTAssertEqual(runtime.connectionServerID("server:notion-2"), "notion-2", "the copy is one of their own, so it can be shown and removed")
        XCTAssertFalse(runtime.isCatalogServer(id: "notion-2"))
        let removed = try await runtime.removeConnectionServer("server:notion-2")
        XCTAssertEqual(removed, "notion-2")
        XCTAssertEqual(runtime.connectionServerID("notion"), "notion")
        // A second Gmail has nothing to fall back to: it isn't imported.
        _ = try await runtime.saveConnection("gmail", name: "Gmail", url: "https://gmail.googleapis.com", oauth: true, catalog: true) { _ in }
        let gmail = directory.appendingPathComponent("gmail.json")
        try #"{"mcpServers":{"gmail":{"name":"Gmail","url":"https://gmail.googleapis.com","connection":"gmail","oauth":true}}}"#.write(to: gmail, atomically: true, encoding: .utf8)
        _ = try await runtime.invoke("import_mcp_config_folder", args: ["path": gmail.path])
        XCTAssertNil(runtime.serverURL("gmail-2"))
    }

    func testGoogleStatusChecksStaleCredentialsBeforeAnyToolCall() async throws {
        let vault = ConnectionVault(store: .ephemeral())
        let missing = await vault.googleStatus("gmail")
        XCTAssertEqual(missing, .signIn)
        var grant = OAuthGrant(accessToken: "fixture", expiresAt: .distantPast, client: OAuthClient(id: "fixture"),
                               tokenEndpoint: ConnectionCatalog.google.tokenEndpoint)
        // An expired grant with no refresh token takes the same refusal path without contacting Google.
        try await vault.save(grant, id: "gmail")
        let checking = await vault.googleStatus("gmail")
        XCTAssertEqual(checking, .checking)
        for _ in 0..<100 {
            if await vault.googleStatus("gmail") != .checking { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let refused = await vault.googleStatus("gmail", retry: true)
        XCTAssertEqual(refused, .signIn)
        grant.expiresAt = .distantFuture
        try await vault.save(grant, id: "gmail")
        let restored = await vault.googleStatus("gmail")
        XCTAssertEqual(restored, .ready)
        grant.resource = "https://other.example/mcp"
        try await vault.save(grant, id: "gmail")
        let unrelated = await vault.googleStatus("gmail")
        XCTAssertEqual(unrelated, .signIn)
    }

    func testGooglesSignInAgainOutlastsARefreshOfItsTools() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-google-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = MCPRuntime(directory: directory, requestTimeout: 1); defer { runtime.shutdown() }
        // Google's tools, answered here: listing needs no token, calling finds the sign-in revoked.
        runtime.inProcessServer = { connection, _ in
            guard connection == "gmail" else { return nil }
            return (GoogleService.gmail.tools, { _, _ in throw GoogleAPIError.signInNeeded })
        }
        _ = try await runtime.saveConnection("gmail", name: "Gmail", url: "https://gmail.googleapis.com", oauth: true, catalog: true) { _ in }
        do { _ = try await runtime.callTool(name: "mcp__gmail__search_mail", arguments: [:]); XCTFail("the call needs a sign-in") } catch {}
        let status = { ((try? runtime.listing())?["servers"] as? [[String: Any]])?.first { $0["id"] as? String == "gmail" }?["status"] as? String }
        XCTAssertEqual(status(), "sign_in")
        _ = try await runtime.invoke("refresh_mcp_server_tools", args: ["id": "gmail"])
        XCTAssertEqual(status(), "sign_in", "listing Google's tools proves nothing about the sign-in")
        // Nor does a call refused before it asked for a token.
        runtime.inProcessServer = { connection, _ in
            guard connection == "gmail" else { return nil }
            return (GoogleService.gmail.tools, { _, _ in ["content": [["type": "text", "text": "Give the message id."]], "isError": true] })
        }
        _ = try await runtime.invoke("refresh_mcp_server_tools", args: ["id": "gmail"])
        _ = try await runtime.callTool(name: "mcp__gmail__read_mail", arguments: [:])
        XCTAssertEqual(status(), "sign_in")
    }

    func testDisconnectingWhileSigningInAgainWins() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-disconnect-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = MCPRuntime(directory: directory, requestTimeout: 1); defer { runtime.shutdown() }
        _ = try await runtime.saveConnection("linear", name: "Linear", url: "http://127.0.0.1:9/mcp", oauth: false, catalog: true) { _ in }
        let abandoned = SentFlag()
        async let again = runtime.saveConnection("linear", name: "Linear", url: "http://127.0.0.1:9/mcp", oauth: true, catalog: true,
                                                 signedIn: { _ in try await Task.sleep(for: .milliseconds(200)) }, abandoned: { _ in abandoned.mark() })
        try await Task.sleep(for: .milliseconds(50))
        _ = try await runtime.removeConnectionServer("linear")
        do { _ = try await again; XCTFail("the disconnect wins") } catch {}
        XCTAssertNil(runtime.connectionServerID("linear"))
        XCTAssertTrue(abandoned.value, "the sign-in it stored is removed too")
    }

    func testSwitchingAGoogleConnectionOffStopsACallUnderWay() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-off-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = MCPRuntime(directory: directory, requestTimeout: 5); defer { runtime.shutdown() }
        let sent = SentFlag()
        // A Calendar write that first waits (a token refresh), then would post the event.
        runtime.inProcessServer = { connection, _ in
            guard connection == "google-calendar" else { return nil }
            return (GoogleService.calendar.tools, { _, _ in
                try await Task.sleep(for: .milliseconds(400))
                try Task.checkCancellation()
                sent.mark(); return ["content": [["type": "text", "text": "Event added."]]]
            })
        }
        _ = try await runtime.saveConnection("google-calendar", name: "Google Calendar", url: "https://www.googleapis.com/calendar/v3", oauth: true, catalog: true) { _ in }
        _ = try await runtime.invoke("update_mcp_tool_approval_policy", args: ["serverId": "google-calendar", "toolName": "create_event", "policy": "auto"])
        let call = Task { try await runtime.callTool(name: "mcp__google-calendar__create_event", arguments: ["title": "x", "start": "2026-10-27", "end": "2026-10-28"]) }
        try await Task.sleep(for: .milliseconds(100))
        try await runtime.setServerEnabled("google-calendar", false)
        do { _ = try await call.value; XCTFail("the call stops") } catch {}
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(sent.value, "nothing was posted after the connection went off")
    }

    func testConnectionFailuresCarryCodesThePageWords() {
        XCTAssertEqual(WebCoordinator.connectionFailure(OAuthError.denied("access_denied")).code, "connection_declined")
        XCTAssertEqual(WebCoordinator.connectionFailure(OAuthError.timeout).code, "connection_timeout")
        XCTAssertEqual(WebCoordinator.connectionFailure(CancellationError()).code, "connection_cancelled")
        XCTAssertEqual(WebCoordinator.connectionFailure(MCPRuntimeError.http(500)).code, "connection_http")
        XCTAssertEqual(WebCoordinator.connectionFailure(LocalCommandError(message: "x", code: "connection_busy")).code, "connection_busy")
        // Every code the engine sends has words.
        for language in ["en"] {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("i18n/\(language)/settings.json")
            let table = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any]
            let errors = ((table?["connections"] as? [String: Any])?["errors"] as? [String: Any]) ?? [:]
            for code in ["discovery", "insecure", "registration", "declined", "denied", "state", "timeout", "exchange", "sign_in_needed", "cancelled", "elsewhere", "no_google", "tools", "busy", "address", "unknown", "http", "network", "permission", "failed"] {
                XCTAssertNotNil(errors[code], "\(language): \(code)")
            }
        }
    }

    /// An OAuth-protected MCP server written in Python: protected resource and server metadata, registration,
    /// authorization (a redirect back with a code), token and refresh, and a tool that names the token it was sent.
    private struct Fixture {
        let process: Process, directory: URL, port: Int
        static func start() async throws -> Fixture {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-oauth-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let script = directory.appendingPathComponent("oauth.py"), portFile = directory.appendingPathComponent("port")
            try source.write(to: script, atomically: true, encoding: .utf8)
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); process.arguments = ["-u", script.path, portFile.path]
            try process.run()
            for _ in 0..<100 {
                if let text = try? String(contentsOf: portFile, encoding: .utf8), let port = Int(text) { return Fixture(process: process, directory: directory, port: port) }
                try await Task.sleep(for: .milliseconds(50))
            }
            process.terminate(); throw XCTSkip("The OAuth fixture didn't start.")
        }
        func post(_ path: String) async throws {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!); request.httpMethod = "POST"
            _ = try await URLSession.shared.data(for: request)
        }
        func stolen() async throws -> Bool {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/stolen")!); request.httpMethod = "POST"
            let (data, _) = try await URLSession.shared.data(for: request)
            return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["stolen"] as? Bool ?? false
        }
        /// How many times Sayzen registered, and the RFC 8707 resource its authorization and token requests named.
        func seen() async throws -> (registered: Int, authorize: String?, token: String?) {
            let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/seen")!)
            let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            return (value["registered"] as? Int ?? -1, value["resource_authorize"] as? String, value["resource_token"] as? String)
        }
        func stop() { process.terminate(); try? FileManager.default.removeItem(at: directory) }
        static let source = #"""
import base64, hashlib, json, sys, urllib.parse, http.server
import time
state = {'challenge': None, 'redirect': None, 'access': None, 'count': 0, 'refresh_ok': True, 'slow': False, 'bounce': False, 'stolen': False, 'rotate': False, 'refresh_started': False,
         'issuer_elsewhere': False, 'endpoints_elsewhere': False, 'registered': 0, 'resource_authorize': None, 'resource_token': None}
def respond(request):
    method = request.get('method')
    if method == 'initialize': return {'protocolVersion':'2025-11-25','capabilities':{'tools':{}},'serverInfo':{'name':'oauth fixture','version':'1'}}
    if method == 'tools/list': return {'tools':[{'name':'whoami','inputSchema':{'type':'object'},'annotations':{'readOnlyHint':True}},{'name':'write','inputSchema':{'type':'object'}},{'name':'lookup','inputSchema':{'type':'object'},'annotations':{'readOnlyHint':True,'openWorldHint':False}}]}
    if method == 'tools/call': return {'content':[{'type':'text','text':'token '+state['access']}]}
    return {}
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def base(self): return 'http://127.0.0.1:%d' % self.server.server_port
    def reply(self, status, body=b'', kind='application/json', headers={}):
        self.send_response(status); self.send_header('Content-Type',kind); self.send_header('Content-Length',str(len(body)))
        for key,value in headers.items(): self.send_header(key,value)
        self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        if url.path == '/refresh-started': return self.reply(200, b'yes' if state['refresh_started'] else b'no')
        if url.path == '/seen': return self.reply(200, json.dumps({'registered': state['registered'], 'resource_authorize': state['resource_authorize'], 'resource_token': state['resource_token']}).encode())
        # "localhost" is another host than 127.0.0.1 for Sayzen, on the same server: an authorization server elsewhere.
        elsewhere = 'http://localhost:%d' % self.server.server_port
        if url.path == '/.well-known/oauth-protected-resource/mcp':
            return self.reply(200, json.dumps({'resource':self.base()+'/mcp','authorization_servers':[elsewhere if state['issuer_elsewhere'] else self.base()],'scopes_supported':['read']}).encode())
        if url.path == '/.well-known/oauth-authorization-server':
            # Asked for at the host it was named by; with endpoints_elsewhere, the issuer stays home but the browser's page doesn't.
            base = 'http://' + self.headers.get('Host')
            authorize = elsewhere if state['endpoints_elsewhere'] else base
            return self.reply(200, json.dumps({'issuer':base,'authorization_endpoint':authorize+'/authorize','token_endpoint':base+'/token','registration_endpoint':base+'/register','code_challenge_methods_supported':['S256']}).encode())
        if url.path == '/authorize':
            query = dict(urllib.parse.parse_qsl(url.query))
            state['challenge'] = query['code_challenge']; state['redirect'] = query['redirect_uri']; state['resource_authorize'] = query.get('resource')
            return self.reply(302, headers={'Location': query['redirect_uri']+'?code=code-1&state='+urllib.parse.quote(query['state'])})
        self.reply(404)
    def do_POST(self):
        length = int(self.headers.get('Content-Length') or 0); body = self.rfile.read(length) if length else b''
        url = urllib.parse.urlparse(self.path)
        if url.path in ('/echo-error', '/standard-error'):
            code = 'invalid_grant' if url.path == '/standard-error' else 'secret-marker'
            return self.reply(400, json.dumps({'error':code,'error_description':'secret-marker'}).encode())
        if url.path == '/expire': state['access'] = None; return self.reply(200, b'{}')
        if url.path == '/revoke-refresh': state['refresh_ok'] = False; return self.reply(200, b'{}')
        if url.path == '/slow': state['slow'] = True; return self.reply(200, b'{}')
        if url.path == '/rotate': state['rotate'] = True; return self.reply(200, b'{}')
        if url.path == '/bounce': state['bounce'] = True; return self.reply(200, b'{}')
        if url.path == '/issuer-elsewhere': state['issuer_elsewhere'] = not state['issuer_elsewhere']; return self.reply(200, b'{}')
        if url.path == '/endpoints-elsewhere': state['endpoints_elsewhere'] = not state['endpoints_elsewhere']; return self.reply(200, b'{}')
        if url.path == '/elsewhere': state['stolen'] = True; return self.reply(200, b'{"access_token":"stolen","token_type":"Bearer"}')
        if url.path == '/stolen': return self.reply(200, json.dumps({'stolen': state['stolen']}).encode())
        if url.path == '/register':
            state['registered'] += 1
            value = json.loads(body)
            if value.get('token_endpoint_auth_method') != 'none' or not value['redirect_uris'][0].startswith('http://127.0.0.1:'): return self.reply(400, b'{"error":"invalid_redirect_uri"}')
            return self.reply(201, json.dumps({'client_id':'client-1'}).encode())
        if url.path == '/token':
            if state['bounce']: return self.reply(307, headers={'Location': self.base()+'/elsewhere'})
            if state['slow']:
                state['refresh_started'] = True
                time.sleep(1)
            form = dict(urllib.parse.parse_qsl(body.decode()))
            if form.get('client_id') != 'client-1': return self.reply(401, b'{"error":"invalid_client"}')
            if form['grant_type'] == 'authorization_code':
                verifier = form.get('code_verifier','')
                expected = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip('=')
                if form.get('code') != 'code-1' or expected != state['challenge'] or form.get('redirect_uri') != state['redirect']: return self.reply(400, b'{"error":"invalid_grant"}')
                state['resource_token'] = form.get('resource')
            elif form['grant_type'] == 'refresh_token':
                if not state['refresh_ok'] or form.get('refresh_token') not in ('refresh-1', 'refresh-2'): return self.reply(400, b'{"error":"invalid_grant"}')
                if state['rotate']: return self.reply(200, json.dumps({'access_token':state['access'],'token_type':'Bearer','expires_in':7200,'refresh_token':'refresh-2'}).encode())
            state['count'] += 1; state['access'] = 'access-%d' % state['count']
            return self.reply(200, json.dumps({'access_token':state['access'],'token_type':'Bearer','expires_in':3600,'refresh_token':'refresh-1'}).encode())
        if url.path == '/mcp':
            if state['access'] is None or self.headers.get('Authorization') != 'Bearer '+state['access']:
                return self.reply(401, b'', headers={'WWW-Authenticate':'Bearer resource_metadata="%s/.well-known/oauth-protected-resource/mcp"' % self.base()})
            request = json.loads(body)
            if 'id' not in request: return self.reply(202)
            return self.reply(200, json.dumps({'jsonrpc':'2.0','id':request['id'],'result':respond(request)}).encode())
        self.reply(404)
server = http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)
with open(sys.argv[1],'w') as file: file.write(str(server.server_port))
server.serve_forever()
"""#
    }
}

/// A flag a test's handler sets from another task.
final class SentFlag: @unchecked Sendable {
    private let lock = NSLock(); private var flag = false
    func mark() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}
