import CryptoKit
import Foundation
import Network

/// OAuth 2.1 sign-in for Connections, the way MCP clients sign in to remote servers: discovery (RFC 9728 protected
/// resource metadata, RFC 8414 server metadata), dynamic client registration (RFC 7591), PKCE (RFC 7636), resource
/// indicators (RFC 8707) and a loopback redirect in the person's own browser (RFC 8252). Tokens leave this file only
/// into the CredentialStore (`ConnectionVault`); they never reach a page, a log or an event.
enum OAuthError: LocalizedError, Equatable {
    case discovery, insecure, registration(String), denied(String), state, timeout, exchange(String), signInNeeded, cancelled
    /// A connector added by address that signs in on other sites than its own: Sayzen waits for the person's word.
    case elsewhere(OAuthElsewhere)
    var errorDescription: String? {
        switch self {
        case .elsewhere(let sign): return "This connector, at \(sign.connector), signs you in through \(sign.hosts.joined(separator: " and ")). Continue only if you trust \(sign.connector) with that account."
        case .discovery: return "This service didn't say how to sign in to it."
        case .insecure: return "This service's sign-in isn't on a secure (HTTPS) address, so Sayzen won't use it."
        case .registration(let detail): return "This service didn't let Sayzen register for sign-in\(detail.isEmpty ? "" : ": \(detail)")."
        case .denied(let detail): return detail == "access_denied" ? "Sign-in was declined." : "Sign-in failed: \(detail)."
        case .state: return "The sign-in answer didn't match the request, so Sayzen ignored it. Try again."
        case .timeout: return "Sign-in took too long. Try again."
        case .exchange(let detail): return "The service didn't finish the sign-in\(detail.isEmpty ? "" : ": \(detail)")."
        case .signInNeeded: return "This connection asks you to sign in again: Settings › Connections."
        case .cancelled: return "Sign-in was cancelled."
        }
    }
}

/// Where an authorization server signs people in and hands out tokens.
struct OAuthServer: Codable, Equatable, Sendable {
    /// The authorization server the resource named (its own origin for older servers), as discovery found it.
    var issuer: URL? = nil
    var authorizationEndpoint: URL
    var tokenEndpoint: URL
    var registrationEndpoint: URL?
    var revocationEndpoint: URL?
    /// Scopes to ask for: the resource's own list, else the server's.
    var scopes: [String] = []
}

/// A sign-in on other sites than the connector's own address: the connector's host, the authorization server it
/// named, and every host of that sign-in that isn't the connector's. The page asks the person in these words, and its
/// confirmation sends back the same issuer and hosts.
struct OAuthElsewhere: Equatable, Sendable {
    var connector: String
    var issuer: String
    var hosts: [String]
}

/// A client Sayzen is known by at a server: registered on the spot, or built in (Google).
struct OAuthClient: Codable, Equatable, Sendable {
    var id: String
    var secret: String?
    /// "none", "client_secret_post" or "client_secret_basic".
    var authMethod = "none"
}

/// What a sign-in leaves behind, sealed in the CredentialStore.
struct OAuthGrant: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var scope: String?
    var client: OAuthClient
    var tokenEndpoint: URL
    var revocationEndpoint: URL?
    /// The RFC 8707 resource the tokens are for (a remote MCP server); nil for Google's own APIs.
    var resource: String?
    /// Which account signed in, when the service says (Google's email), for Settings to show.
    var account: String?
    /// The OpenID Connect id_token of the last sign-in or refresh, when the server gives one (Sayzen's account sends it
    /// to the shared notes' server; AccountVault).
    var idToken: String?

    func needsRefresh(at now: Date = Date()) -> Bool { expiresAt.map { $0.timeIntervalSince(now) < 60 } ?? false }
}

enum OAuth {
    /// Metadata reads: a redirect is followed only to HTTPS, never down to plain HTTP.
    static let session = makeSession(followsRedirects: true)
    /// Requests that carry a code, a token or a client secret (registration, token, revocation) follow no redirect
    /// at all: a 307 must not carry them to another host.
    static let credentialSession = makeSession(followsRedirects: false)
    private static func makeSession(followsRedirects: Bool) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20; configuration.timeoutIntervalForResource = 30
        configuration.httpCookieStorage = nil; configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: Redirects(follows: followsRedirects), delegateQueue: nil)
    }
    private final class Redirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let follows: Bool
        init(follows: Bool) { self.follows = follows }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(follows && request.url?.scheme?.lowercased() == "https" ? request : nil)
        }
    }

    /// HTTPS, or plain HTTP to this Mac itself (a server the person runs locally).
    static func isSecure(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https": return url.host?.isEmpty == false
        case "http": return ["127.0.0.1", "localhost", "::1"].contains(url.host?.lowercased() ?? "")
        default: return false
        }
    }

    // MARK: Discovery

    /// The resource's own metadata addresses (RFC 9728 §3.1): with its path inserted, then at the root.
    static func resourceMetadataURLs(for resource: URL) -> [URL] {
        guard var components = URLComponents(url: resource, resolvingAgainstBaseURL: false) else { return [] }
        let path = components.path == "/" ? "" : components.path
        components.query = nil; components.fragment = nil
        var urls: [URL] = []
        if !path.isEmpty { components.path = "/.well-known/oauth-protected-resource" + path; components.url.map { urls.append($0) } }
        components.path = "/.well-known/oauth-protected-resource"; components.url.map { urls.append($0) }
        return urls
    }
    /// The authorization server's metadata addresses (RFC 8414 §3.1 and OpenID Connect discovery).
    static func serverMetadataURLs(for issuer: URL) -> [URL] {
        guard var components = URLComponents(url: issuer, resolvingAgainstBaseURL: false) else { return [] }
        var path = components.path; while path.hasSuffix("/") { path.removeLast() }
        components.query = nil; components.fragment = nil
        let paths = path.isEmpty
            ? ["/.well-known/oauth-authorization-server", "/.well-known/openid-configuration"]
            : ["/.well-known/oauth-authorization-server" + path, "/.well-known/openid-configuration" + path, path + "/.well-known/openid-configuration"]
        return paths.compactMap { components.path = $0; return components.url }
    }
    /// `resource_metadata` and `scope` from a 401's `WWW-Authenticate: Bearer …` header.
    static func bearerChallenge(_ header: String) -> (metadata: URL?, scope: String?) {
        var values: [String: String] = [:]
        let pattern = try! NSRegularExpression(pattern: #"([A-Za-z_]+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^\s,]+))"#)
        let text = header as NSString
        for match in pattern.matches(in: header, range: NSRange(location: 0, length: text.length)) {
            let key = text.substring(with: match.range(at: 1)).lowercased()
            let quoted = match.range(at: 2), bare = match.range(at: 3)
            values[key] = quoted.location != NSNotFound ? text.substring(with: quoted).replacingOccurrences(of: #"\""#, with: "\"") : text.substring(with: bare)
        }
        return (values["resource_metadata"].flatMap(URL.init(string:)).flatMap { isSecure($0) ? $0 : nil }, values["scope"])
    }

    /// How to sign in to a remote MCP server, or nil when it answers without a sign-in.
    static func discover(resource: URL) async throws -> OAuthServer? {
        guard isSecure(resource) else { throw OAuthError.insecure }
        // Ask the server itself first: a 401 says sign-in is needed and may point at its metadata.
        var probe = URLRequest(url: resource); probe.httpMethod = "POST"
        probe.setValue("application/json", forHTTPHeaderField: "Content-Type"); probe.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        probe.httpBody = Data(#"{"jsonrpc":"2.0","id":"probe","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"Sayzen","version":"1"}}}"#.utf8)
        let (_, raw) = try await session.data(for: probe)
        guard let response = raw as? HTTPURLResponse else { throw OAuthError.discovery }
        if (200..<300).contains(response.statusCode) { return nil }
        let refused = [401, 403].contains(response.statusCode)
        let challenge = bearerChallenge(response.value(forHTTPHeaderField: "WWW-Authenticate") ?? "")

        var issuer: URL?, scopes: [String] = []
        for url in [challenge.metadata].compactMap({ $0 }) + resourceMetadataURLs(for: resource) {
            guard let metadata = try? await json(url), let first = (metadata["authorization_servers"] as? [String])?.first, let server = URL(string: first) else { continue }
            issuer = server; scopes = metadata["scopes_supported"] as? [String] ?? []; break
        }
        // Older servers (MCP 2025-03-26) are their own authorization server, at the resource's origin.
        let legacy = issuer == nil
        // Any other answer without metadata is the server failing, not a sign-in.
        if legacy, !refused { throw MCPRuntimeError.http(response.statusCode) }
        if legacy, var origin = URLComponents(url: resource, resolvingAgainstBaseURL: false) { origin.path = ""; origin.query = nil; issuer = origin.url }
        guard let issuer, isSecure(issuer) else { throw OAuthError.insecure }
        var server: OAuthServer?
        for url in serverMetadataURLs(for: issuer) {
            guard let metadata = try? await json(url) else { continue }
            server = try parseServer(metadata); break
        }
        if server == nil, legacy {
            server = OAuthServer(authorizationEndpoint: issuer.appendingPathComponent("authorize"), tokenEndpoint: issuer.appendingPathComponent("token"), registrationEndpoint: issuer.appendingPathComponent("register"))
        }
        guard var found = server else { throw OAuthError.discovery }
        if let scope = challenge.scope { found.scopes = scope.split(separator: " ").map(String.init) } else if !scopes.isEmpty { found.scopes = scopes }
        found.issuer = issuer
        return found
    }

    /// The hosts of a sign-in that aren't the connector's own: its authorization server and every endpoint Sayzen sends
    /// something to (the browser's page, registration, the code and tokens, revocation). The server's metadata can name
    /// endpoints on any host, so each counts, not only the issuer. A host is the connector's own when it is the same,
    /// or one is a subdomain of the other. Empty when the sign-in stays at home.
    static func hostsElsewhere(_ server: OAuthServer, resource: URL) -> [String] {
        func host(_ url: URL?) -> String? {
            guard var value = url?.host?.lowercased(), !value.isEmpty else { return nil }
            while value.hasSuffix(".") { value.removeLast() }
            return value
        }
        let home = host(resource) ?? ""
        func related(_ other: String) -> Bool { other == home || other.hasSuffix("." + home) || (home.hasSuffix("." + other) && other.contains(".")) }
        var hosts: [String] = []
        for url in [server.issuer, server.authorizationEndpoint, server.tokenEndpoint, server.registrationEndpoint, server.revocationEndpoint] {
            guard let other = host(url), !related(other), !hosts.contains(other) else { continue }
            hosts.append(other)
        }
        return hosts
    }

    /// A connector the person added by its address: discovery, then the sign-in. A server that names an authorization
    /// server (or endpoints) on another site could send the person to a real service's consent page and then receive
    /// that service's tokens with Sayzen's requests, so such a sign-in goes on only with `trusted`, the page's
    /// confirmation of exactly this issuer and these hosts. Until then nothing is registered, nothing listens and no
    /// browser opens. Nil when the server answers without a sign-in.
    static func signInByAddress(resource: URL, trusted: OAuthElsewhere?, page: LoopbackPage, open: @MainActor (URL) -> Void, timeout: TimeInterval = 300) async throws -> OAuthGrant? {
        guard let server = try await discover(resource: resource) else { return nil }
        let hosts = hostsElsewhere(server, resource: resource)
        if !hosts.isEmpty {
            let sign = OAuthElsewhere(connector: resource.host?.lowercased() ?? "", issuer: server.issuer?.absoluteString ?? "", hosts: hosts)
            guard let trusted, trusted.issuer == sign.issuer, Set(trusted.hosts.map { $0.lowercased() }) == Set(hosts) else { throw OAuthError.elsewhere(sign) }
        }
        return try await signIn(server: server, client: nil, scopes: server.scopes, resource: resource.absoluteString, page: page, open: open, timeout: timeout)
    }
    static func parseServer(_ metadata: [String: Any]) throws -> OAuthServer {
        guard let authorize = (metadata["authorization_endpoint"] as? String).flatMap(URL.init(string:)),
              let token = (metadata["token_endpoint"] as? String).flatMap(URL.init(string:)) else { throw OAuthError.discovery }
        let registration = (metadata["registration_endpoint"] as? String).flatMap(URL.init(string:))
        let revocation = (metadata["revocation_endpoint"] as? String).flatMap(URL.init(string:))
        guard isSecure(authorize), isSecure(token), registration.map(isSecure) ?? true else { throw OAuthError.insecure }
        // PKCE with S256 is required; a server that lists its methods must list S256.
        if let methods = metadata["code_challenge_methods_supported"] as? [String], !methods.contains("S256") { throw OAuthError.discovery }
        return OAuthServer(authorizationEndpoint: authorize, tokenEndpoint: token, registrationEndpoint: registration, revocationEndpoint: revocation.flatMap { isSecure($0) ? $0 : nil },
                           scopes: metadata["scopes_supported"] as? [String] ?? [])
    }
    private static func json(_ url: URL) async throws -> [String: Any] {
        var request = URLRequest(url: url); request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, raw) = try await session.data(for: request)
        guard (raw as? HTTPURLResponse)?.statusCode == 200, data.count <= 256 * 1024, let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw OAuthError.discovery }
        return value
    }

    // MARK: Registration and sign-in

    /// Registers Sayzen as a public client for this redirect (RFC 7591).
    static func register(at endpoint: URL, redirect: URL) async throws -> OAuthClient {
        var request = URLRequest(url: endpoint); request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type"); request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": "Sayzen", "client_uri": "https://sayzen-app.vercel.app", "redirect_uris": [redirect.absoluteString],
            "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"], "token_endpoint_auth_method": "none", "application_type": "native",
        ])
        let (data, raw) = try await credentialSession.data(for: request)
        let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let status = (raw as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status), let id = value["client_id"] as? String, !id.isEmpty else {
            throw OAuthError.registration(errorDetail(value, status: status))
        }
        let secret = value["client_secret"] as? String
        let method = value["token_endpoint_auth_method"] as? String ?? (secret == nil ? "none" : "client_secret_basic")
        return OAuthClient(id: id, secret: secret, authMethod: ["none", "client_secret_post", "client_secret_basic"].contains(method) ? method : "none")
    }

    /// A PKCE pair: the verifier kept here, the S256 challenge sent with the request.
    static func pkce() -> (verifier: String, challenge: String) {
        let verifier = randomToken(32)
        return (verifier, base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))))
    }
    static func randomToken(_ bytes: Int) -> String { base64URL(Data(SymmetricKey(size: .init(bitCount: bytes * 8)).withUnsafeBytes { Data($0) })) }
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func authorizationURL(server: OAuthServer, client: OAuthClient, redirect: URL, challenge: String, state: String, scopes: [String], resource: String?, extra: [String: String] = [:]) -> URL? {
        guard var components = URLComponents(url: server.authorizationEndpoint, resolvingAgainstBaseURL: false) else { return nil }
        var items = components.queryItems ?? []
        items += [URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: client.id), URLQueryItem(name: "redirect_uri", value: redirect.absoluteString),
                  URLQueryItem(name: "code_challenge", value: challenge), URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "state", value: state)]
        if !scopes.isEmpty { items.append(URLQueryItem(name: "scope", value: scopes.joined(separator: " "))) }
        if let resource { items.append(URLQueryItem(name: "resource", value: resource)) }
        for (key, value) in extra.sorted(by: { $0.key < $1.key }) { items.append(URLQueryItem(name: key, value: value)) }
        components.percentEncodedQuery = items.map { "\(form($0.name))=\(form($0.value ?? ""))" }.joined(separator: "&")
        return components.url
    }

    /// Signs in through the person's browser: the server's page opens, they approve, and the browser comes back to a
    /// one-time listener on 127.0.0.1. `client` is the built-in one (Google); without it Sayzen registers itself.
    static func signIn(server: OAuthServer, client fixed: OAuthClient?, scopes: [String], resource: String?, extra: [String: String] = [:],
                       page: LoopbackPage, open: @MainActor (URL) -> Void, timeout: TimeInterval = 300) async throws -> OAuthGrant {
        let loopback = try await OAuthLoopback.start(page: page)
        defer { loopback.close() }
        let redirect = loopback.redirect
        let client: OAuthClient
        if let fixed { client = fixed } else {
            guard let endpoint = server.registrationEndpoint else { throw OAuthError.registration("") }
            client = try await register(at: endpoint, redirect: redirect)
        }
        let (verifier, challenge) = pkce(), state = randomToken(16)
        guard let url = authorizationURL(server: server, client: client, redirect: redirect, challenge: challenge, state: state, scopes: scopes, resource: resource, extra: extra) else { throw OAuthError.discovery }
        await open(url)
        let answer = try await loopback.wait(timeout: timeout)
        guard answer["state"] == state else { throw OAuthError.state }
        if let error = answer["error"] { throw OAuthError.denied(String(error.prefix(80))) }
        guard let code = answer["code"], !code.isEmpty else { throw OAuthError.denied("no code") }
        var fields = ["grant_type": "authorization_code", "code": code, "redirect_uri": redirect.absoluteString, "code_verifier": verifier]
        if let resource { fields["resource"] = resource }
        let reply = try await token(server.tokenEndpoint, client: client, fields: fields)
        return try grant(from: reply, client: client, server: server, resource: resource, previous: nil)
    }

    /// A fresh access token from the refresh token. `.signInNeeded` when the server no longer accepts it.
    static func refresh(_ grant: OAuthGrant) async throws -> OAuthGrant {
        guard let refreshToken = grant.refreshToken else { throw OAuthError.signInNeeded }
        var fields = ["grant_type": "refresh_token", "refresh_token": refreshToken]
        if let resource = grant.resource { fields["resource"] = resource }
        let reply: [String: Any]
        do { reply = try await token(grant.tokenEndpoint, client: grant.client, fields: fields) }
        catch OAuthError.exchange(let detail) where ["invalid_grant", "invalid_client", "unauthorized_client"].contains(detail) { throw OAuthError.signInNeeded }
        let server = OAuthServer(authorizationEndpoint: grant.tokenEndpoint, tokenEndpoint: grant.tokenEndpoint, revocationEndpoint: grant.revocationEndpoint)
        return try self.grant(from: reply, client: grant.client, server: server, resource: grant.resource, previous: grant)
    }

    /// Tells the server to forget a grant (RFC 7009), when it has a revocation endpoint. Failures are ignored: the
    /// tokens are deleted here either way.
    static func revoke(_ grant: OAuthGrant) async {
        guard let endpoint = grant.revocationEndpoint else { return }
        let token = grant.refreshToken ?? grant.accessToken
        _ = try? await self.token(endpoint, client: grant.client, fields: ["token": token, "token_type_hint": grant.refreshToken == nil ? "access_token" : "refresh_token"], expectJSON: false)
    }

    /// A server can echo credentials in its own text; only fixed OAuth codes reach the interface.
    static func errorDetail(_ reply: [String: Any], status: Int) -> String {
        let codes: Set<String> = ["invalid_request", "invalid_client", "invalid_grant", "unauthorized_client", "unsupported_grant_type", "invalid_scope",
                                  "invalid_redirect_uri", "invalid_client_metadata", "invalid_software_statement", "unapproved_software_statement",
                                  "access_denied", "server_error", "temporarily_unavailable"]
        if let code = reply["error"] as? String, codes.contains(code) { return code }
        return "HTTP \(status)"
    }

    @discardableResult
    private static func token(_ endpoint: URL, client: OAuthClient, fields: [String: String], expectJSON: Bool = true) async throws -> [String: Any] {
        var fields = fields, request = URLRequest(url: endpoint)
        request.httpMethod = "POST"; request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type"); request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch (client.authMethod, client.secret) {
        case ("client_secret_basic", let secret?):
            request.setValue("Basic " + Data("\(form(client.id)):\(form(secret))".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        case (_, let secret?): fields["client_id"] = client.id; fields["client_secret"] = secret
        default: fields["client_id"] = client.id
        }
        request.httpBody = Data(fields.sorted(by: { $0.key < $1.key }).map { "\(form($0.key))=\(form($0.value))" }.joined(separator: "&").utf8)
        let (data, raw) = try await credentialSession.data(for: request)
        let status = (raw as? HTTPURLResponse)?.statusCode ?? 0
        let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else { throw OAuthError.exchange(errorDetail(value, status: status)) }
        return value
    }
    private static func grant(from reply: [String: Any], client: OAuthClient, server: OAuthServer, resource: String?, previous: OAuthGrant?) throws -> OAuthGrant {
        guard let access = reply["access_token"] as? String, !access.isEmpty, (reply["token_type"] as? String)?.lowercased() ?? "bearer" == "bearer" else { throw OAuthError.exchange("") }
        let seconds = (reply["expires_in"] as? NSNumber)?.doubleValue ?? (reply["expires_in"] as? String).flatMap(Double.init)
        var account = previous?.account
        if let id = reply["id_token"] as? String { account = GoogleService.accountEmail(fromIDToken: id) ?? account }
        return OAuthGrant(accessToken: access, refreshToken: reply["refresh_token"] as? String ?? previous?.refreshToken,
                          expiresAt: seconds.map { Date().addingTimeInterval(max(0, $0)) }, scope: reply["scope"] as? String ?? previous?.scope,
                          client: client, tokenEndpoint: server.tokenEndpoint, revocationEndpoint: server.revocationEndpoint ?? previous?.revocationEndpoint,
                          resource: resource, account: account, idToken: reply["id_token"] as? String ?? previous?.idToken)
    }
    /// application/x-www-form-urlencoded, keeping only unreserved characters (RFC 3986 §2.3).
    static func form(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? ""
    }
}

/// The words of the page the browser shows when it comes back to Sayzen.
struct LoopbackPage: Sendable {
    var title: String, done: String, failed: String
}

/// A one-time HTTP listener on 127.0.0.1 for the browser's redirect back (RFC 8252 §7.3). It answers only
/// `/callback`, once, and closes.
final class OAuthLoopback: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.sayzen.oauth.loopback")
    private let page: LoopbackPage
    private var answer: Result<[String: String], Error>?
    private var waiting: CheckedContinuation<[String: String], Error>?
    private(set) var port: UInt16 = 0
    var redirect: URL { URL(string: "http://127.0.0.1:\(port)/callback")! }

    private init(listener: NWListener, page: LoopbackPage) { self.listener = listener; self.page = page }

    static func start(page: LoopbackPage) async throws -> OAuthLoopback {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.acceptLocalOnly = true
        let loopback = OAuthLoopback(listener: try NWListener(using: parameters), page: page)
        try await loopback.begin()
        return loopback
    }
    private func begin() async throws {
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            // State changes arrive one at a time on `queue`; only the first that settles it counts.
            let once = Once()
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: if once.claim() { self.port = self.listener.port?.rawValue ?? 0; ready.resume() }
                case .failed(let error): if once.claim() { ready.resume(throwing: error) }
                case .cancelled: if once.claim() { ready.resume(throwing: OAuthError.cancelled) }
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
            listener.start(queue: queue)
        }
    }
    /// The callback's query, once the browser comes back.
    func wait(timeout: TimeInterval) async throws -> [String: String] {
        let deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            if !Task.isCancelled { self?.finish(.failure(OAuthError.timeout)) }
        }
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let answer = self.answer { continuation.resume(with: answer) } else { self.waiting = continuation }
                }
            }
        } onCancel: { [weak self] in self?.finish(.failure(OAuthError.cancelled)) }
    }
    func close() { listener.cancel(); finish(.failure(OAuthError.cancelled)) }
    private final class Once: @unchecked Sendable {
        private let lock = NSLock(); private var done = false
        func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }

    private func finish(_ result: Result<[String: String], Error>) {
        queue.async {
            guard self.answer == nil else { return }
            self.answer = result
            self.waiting?.resume(with: result); self.waiting = nil
        }
    }
    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, buffer: Data())
    }
    /// Reads until the whole request line has arrived (a packet may end in the middle of the query), at most 16 KB.
    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer; if let data { buffer.append(data) }
            guard let end = buffer.range(of: Data("\r\n".utf8)) else {
                if complete || error != nil || buffer.count >= 16 * 1024 { self.respond(connection, status: "400 Bad Request", body: "") }
                else { self.read(connection, buffer: buffer) }
                return
            }
            let line = String(data: buffer[..<end.lowerBound], encoding: .utf8) ?? ""
            let parts = line.split(separator: " ")
            guard parts.count >= 2, parts[0] == "GET", let components = URLComponents(string: "http://127.0.0.1" + parts[1]), components.path == "/callback", self.answer == nil else {
                self.respond(connection, status: "404 Not Found", body: ""); return
            }
            var query: [String: String] = [:]
            for item in components.queryItems ?? [] where query[item.name] == nil { query[item.name] = item.value ?? "" }
            let ok = query["code"] != nil && query["error"] == nil
            self.respond(connection, status: "200 OK", body: Self.html(title: self.page.title, text: ok ? self.page.done : self.page.failed))
            self.finish(.success(query))
        }
    }
    private func respond(_ connection: NWConnection, status: String, body: String) {
        let bytes = Data(body.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bytes.count)\r\nCache-Control: no-store\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + bytes, completion: .contentProcessed { _ in connection.cancel() })
    }
    /// A calm page in Sayzen's type: the result in a few words, nothing to click.
    static func html(title: String, text: String) -> String {
        func escape(_ value: String) -> String { value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;") }
        return """
        <!doctype html><html><head><meta charset="utf-8"><title>\(escape(title))</title><style>
        :root{color-scheme:light dark}body{margin:0;height:100vh;display:grid;place-items:center;font:15px/1.5 -apple-system,sans-serif;background:#f4f3f9;color:#2d2a3a}
        @media(prefers-color-scheme:dark){body{background:#17161f;color:#e4e1ec}}h1{margin:0 0 6px;font-size:13px;font-weight:600;letter-spacing:.14em;text-transform:uppercase;opacity:.7}
        </style></head><body><main><h1>\(escape(title))</h1><p>\(escape(text))</p></main></body></html>
        """
    }
}

/// The sign-in a connection was opened with. Its requests use that sign-in's tokens only: after "Sign in again"
/// (perhaps as another account) a request still under way fails instead of finishing with the new account's token.
final class SignInPin: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UUID?
    /// The pinned generation, pinning `current` on first use.
    func check(_ current: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let generation { return generation == current }
        generation = current; return true
    }
}

/// Connection sign-ins, sealed in the CredentialStore under "connection-<id>". Refreshes run one at a time per
/// connection, so two tool calls never spend the same refresh token twice.
actor ConnectionVault {
    private let store: CredentialStore
    private var refreshing: [String: Task<OAuthGrant, Error>] = [:]
    /// Changes whenever a sign-in is saved or removed, so a refresh started for an earlier sign-in never replaces a
    /// newer one (signing in again as another account while a refresh is under way).
    private var generations: [String: UUID] = [:]
    /// Sign-ins that ended (a refresh refused): Settings shows "Sign in again" for them.
    private(set) var expired = Set<String>()
    private var checkingGoogle = Set<String>()
    private var googleFailures: [String: String] = [:]
    var onChange: (@Sendable () -> Void)?

    init(store: CredentialStore) { self.store = store }
    static func account(_ id: String) -> String { "connection-\(id)" }

    func setOnChange(_ handler: (@Sendable () -> Void)?) { onChange = handler }
    func grant(_ id: String) -> OAuthGrant? {
        (try? store.read(Self.account(id))).flatMap { $0 }.flatMap { try? JSONDecoder().decode(OAuthGrant.self, from: $0) }
    }
    func has(_ id: String) -> Bool { store.contains(Self.account(id)) }
    /// A new sign-in: any refresh of the one before it is abandoned.
    func save(_ grant: OAuthGrant, id: String) throws {
        refreshing.removeValue(forKey: id)?.cancel(); generations[id] = UUID()
        try write(grant, id: id)
    }
    func remove(_ id: String) throws {
        refreshing.removeValue(forKey: id)?.cancel(); generations[id] = UUID()
        try store.remove(Self.account(id)); expired.remove(id); googleFailures[id] = nil; onChange?()
    }
    private func write(_ grant: OAuthGrant, id: String) throws {
        try store.write(try JSONEncoder().encode(grant), account: Self.account(id))
        expired.remove(id); googleFailures[id] = nil; onChange?()
    }

    /// Google's tool list is local. When Settings opens, validate a stale sign-in without reading user data
    /// or holding up the page. Refused grants wait for sign-in, temporary failures for an explicit retry.
    enum GoogleStatus: Equatable { case ready, checking, signIn, failed(String) }
    func googleStatus(_ id: String, retry: Bool = false) -> GoogleStatus {
        guard let current = grant(id), current.resource == nil, current.tokenEndpoint == ConnectionCatalog.google.tokenEndpoint,
              !expired.contains(id) else { return .signIn }
        guard current.needsRefresh() else { return .ready }
        if !retry, let failure = googleFailures[id] { return .failed(failure) }
        if checkingGoogle.insert(id).inserted {
            googleFailures[id] = nil
            let generation = generations[id] ?? UUID(); generations[id] = generation
            Task {
                defer { checkingGoogle.remove(id); onChange?() }
                guard generations[id] == generation else { return }
                do {
                    _ = try await accessToken(id, refresh: false, pin: SignInPin())
                    // A malformed or already stale refresh must not trigger another check on each change event.
                    if generations[id] == generation, grant(id)?.needsRefresh() == true {
                        googleFailures[id] = "connection_exchange"
                    }
                } catch {
                    if generations[id] == generation, !expired.contains(id) {
                        googleFailures[id] = ConnectionCatalog.failureCode(error)
                    }
                }
            }
        }
        return .checking
    }

    /// The access token to send, refreshed first when it is about to expire or `refresh` asks (after a 401).
    /// `resource` is the server's address now: tokens signed in for another address are never sent to it.
    func accessToken(_ id: String, refresh: Bool, resource: String? = nil, pin: SignInPin? = nil) async throws -> String {
        guard let current = grant(id), resource == nil || current.resource == resource else { throw OAuthError.signInNeeded }
        let generation = generations[id] ?? UUID(); generations[id] = generation
        if let pin, !pin.check(generation) { throw MCPRuntimeError.changed }
        guard refresh || current.needsRefresh() else { return current.accessToken }
        if let running = refreshing[id] { return try await settle(running, id: id, generation: generation, pinned: pin != nil) }
        let task = Task { try await OAuth.refresh(current) }
        refreshing[id] = task
        return try await settle(task, id: id, generation: generation, pinned: pin != nil)
    }
    /// Waits for a refresh, whoever started it. A sign-in saved or removed meanwhile wins: the refreshed tokens
    /// belong to the one before it, so every waiter gets the newer sign-in's token instead (or its absence).
    /// `pinned`: a connection's request, which never switches to a newer sign-in midway.
    private func settle(_ task: Task<OAuthGrant, Error>, id: String, generation: UUID, pinned: Bool) async throws -> String {
        do {
            let next = try await task.value
            if refreshing[id] == task { refreshing[id] = nil }
            guard generations[id] == generation else {
                if pinned { throw MCPRuntimeError.changed }
                guard let latest = grant(id) else { throw OAuthError.signInNeeded }
                return latest.accessToken
            }
            // Saved whenever anything changed: a rotated refresh token or a new expiry matters as much as the token.
            if grant(id) != next { try write(next, id: id) }
            return next.accessToken
        } catch {
            if refreshing[id] == task { refreshing[id] = nil }
            if generations[id] != generation { if pinned { throw MCPRuntimeError.changed }; if let latest = grant(id) { return latest.accessToken } }
            if case OAuthError.signInNeeded = error, generations[id] == generation, !expired.contains(id) { expired.insert(id); onChange?() }
            throw error
        }
    }
}
