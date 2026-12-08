import CryptoKit
import Foundation

// Sayzen's optional account (docs/ACCOUNT.md): only for sharing notes. Clerk signs the person in as an OpenID Connect
// provider (the browser, PKCE, a one-time loopback, OAuth.swift) and the shared notes' server (Convex) accepts that
// sign-in's id_token. The tokens are sealed with the API keys (AccountVault) and leave this process only to Clerk's
// token endpoints and to the configured Convex deployment (ConvexRelay, ConvexHTTP); never to a page, a log, an event,
// a URL or a child process.

/// Where the account signs in and where shared notes live: public values put into Info.plist by
/// scripts/build-app.sh from ~/.config/sayzen/account.json (or SAYZEN_CLERK_FRONTEND_API, SAYZEN_CLERK_CLIENT_ID and
/// SAYZEN_CONVEX_URL for a development run). Without them the account is "not configured" and everything else works.
struct AccountConfiguration: Equatable, Sendable {
    /// Clerk's Frontend API: the OpenID issuer, and the host of its OAuth endpoints.
    let issuer: URL
    /// The public OAuth client (PKCE, no secret) Sayzen signs in as; the id_token's audience.
    let clientID: String
    /// The Convex deployment, `https://<name>.convex.cloud`.
    let convexURL: URL

    static let scopes = ["openid", "email", "profile", "offline_access"]

    init?(issuer: String?, clientID: String?, convexURL: String?) {
        func clean(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty, !value.hasPrefix("$(") else { return nil }
            return value
        }
        guard let rawIssuer = clean(issuer), let clientID = clean(clientID), let rawConvex = clean(convexURL),
              clientID.count <= 200, clientID.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }),
              let issuer = Self.origin(rawIssuer), let convex = Self.origin(rawConvex) else { return nil }
        self.issuer = issuer; self.clientID = clientID; self.convexURL = convex
    }

    /// An origin only (scheme, host, port), HTTPS or this Mac itself (tests and a local backend).
    private static func origin(_ raw: String) -> URL? {
        var text = raw; while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), OAuth.isSecure(url), url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/" else { return nil }
        return url
    }

    static func current(bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) -> AccountConfiguration? {
        func value(_ plist: String, _ variable: String) -> String? {
            (bundle.object(forInfoDictionaryKey: plist) as? String).flatMap { $0.isEmpty ? nil : $0 } ?? environment[variable]
        }
        return AccountConfiguration(issuer: value("SayzenClerkFrontendAPI", "SAYZEN_CLERK_FRONTEND_API"),
                                    clientID: value("SayzenClerkClientID", "SAYZEN_CLERK_CLIENT_ID"),
                                    convexURL: value("SayzenConvexURL", "SAYZEN_CONVEX_URL"))
    }

    /// Clerk's OAuth endpoints (its discovery document, /.well-known/openid-configuration, names these).
    var server: OAuthServer {
        OAuthServer(authorizationEndpoint: issuer.appendingPathComponent("oauth/authorize"), tokenEndpoint: issuer.appendingPathComponent("oauth/token"),
                    revocationEndpoint: issuer.appendingPathComponent("oauth/token/revoke"), scopes: Self.scopes)
    }
    var client: OAuthClient { OAuthClient(id: clientID) }

    /// The one WebSocket address the relay opens: the deployment's own sync endpoint, `wss://<host>/api/<version>/sync`
    /// (`ws://` only for a backend on this Mac). Anything else the page asks for is refused.
    func relayURL(_ raw: String) -> URL? {
        guard let url = URLComponents(string: raw), url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              let host = url.host?.lowercased(), host == convexURL.host?.lowercased(), url.port == convexURL.port else { return nil }
        let secure = convexURL.scheme?.lowercased() == "https"
        guard url.scheme?.lowercased() == (secure ? "wss" : "ws") else { return nil }
        guard url.path.range(of: #"^/api/[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?/sync$"#, options: .regularExpression) != nil else { return nil }
        return url.url
    }
}

/// The claims Sayzen reads from an id_token. It came straight from the token endpoint over TLS, so it isn't verified
/// again here (OpenID Connect Core §3.1.3.7); Convex verifies its signature on every connection.
struct IDToken: Equatable, Sendable {
    let raw: String
    let issuer: String, audience: [String], subject: String
    let email: String?, emailVerified: Bool, name: String?
    let issuedAt: Date, expiresAt: Date

    init?(_ raw: String) {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let data = Self.base64URL(String(parts[1])),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let issuer = claims["iss"] as? String, let subject = claims["sub"] as? String, !subject.isEmpty,
              let exp = (claims["exp"] as? NSNumber)?.doubleValue else { return nil }
        self.raw = raw; self.issuer = issuer; self.subject = subject
        audience = (claims["aud"] as? [String]) ?? (claims["aud"] as? String).map { [$0] } ?? []
        email = claims["email"] as? String
        emailVerified = (claims["email_verified"] as? Bool) ?? false
        let given = claims["given_name"] as? String, family = claims["family_name"] as? String
        name = (claims["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? [given, family].compactMap { $0 }.joined(separator: " ").nilIfEmpty
        expiresAt = Date(timeIntervalSince1970: exp)
        issuedAt = (claims["iat"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } ?? Date()
    }

    /// Issued by this configuration's Clerk, for Sayzen's client.
    func matches(_ configuration: AccountConfiguration) -> Bool {
        func trimmed(_ value: String) -> String { var text = value; while text.hasSuffix("/") { text.removeLast() }; return text }
        return trimmed(issuer) == trimmed(configuration.issuer.absoluteString) && audience.contains(configuration.clientID)
    }

    static func base64URL(_ text: String) -> Data? {
        var value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while value.count % 4 != 0 { value += "=" }
        return Data(base64Encoded: value)
    }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

enum AccountError: LocalizedError, Equatable {
    case notConfigured, signedOut, signInNeeded, wrongToken, busy
    var errorDescription: String? {
        switch self {
        case .notConfigured: return "This build of Sayzen has no account set up."
        case .signedOut: return "Sign in to Sayzen's account first (Settings › Account)."
        case .signInNeeded: return "Your Sayzen account asks you to sign in again (Settings › Account)."
        case .wrongToken: return "The sign-in didn't come from Sayzen's account service, so Sayzen ignored it."
        case .busy: return "Sayzen is already waiting for this sign-in in your browser."
        }
    }
    var code: String {
        switch self {
        case .notConfigured: return "account_not_configured"
        case .signedOut: return "account_signed_out"
        case .signInNeeded: return "account_sign_in_needed"
        case .wrongToken: return "account_wrong_token"
        case .busy: return "account_busy"
        }
    }
}

/// What a sign-in leaves, sealed under "account": the OAuth grant (refresh token, id_token) and who signed in.
struct AccountSession: Codable, Equatable, Sendable {
    var grant: OAuthGrant
    var issuer: String
    var clientID: String
    var subject: String
    var email: String?
    var name: String?

    init(grant: OAuthGrant, token: IDToken, configuration: AccountConfiguration) {
        self.grant = grant; issuer = configuration.issuer.absoluteString; clientID = configuration.clientID
        subject = token.subject; email = token.email; name = token.name
    }
    /// A session kept from another issuer or client (a build switched to production) is never used with this one.
    func belongs(to configuration: AccountConfiguration) -> Bool {
        issuer == configuration.issuer.absoluteString && clientID == configuration.clientID
    }
}

/// The account's session, sealed in the CredentialStore. Refreshes run one at a time, so the rotating refresh token
/// (Clerk replaces it on every use) is never spent twice.
actor AccountVault {
    static let key = "account"
    private let store: CredentialStore
    private var refreshing: Task<AccountSession, Error>?
    private var generation = UUID()
    /// The refresh token was refused: Settings shows "Sign in again".
    private(set) var expired = false
    var onChange: (@Sendable () -> Void)?
    /// For tests: the token endpoint's refresh, normally OAuth.refresh.
    var refresher: @Sendable (OAuthGrant) async throws -> OAuthGrant = { try await OAuth.refresh($0) }

    init(store: CredentialStore) { self.store = store }

    func setOnChange(_ handler: (@Sendable () -> Void)?) { onChange = handler }
    func setRefresher(_ refresher: @escaping @Sendable (OAuthGrant) async throws -> OAuthGrant) { self.refresher = refresher }

    func session() -> AccountSession? {
        (try? store.read(Self.key)).flatMap { $0 }.flatMap { try? JSONDecoder().decode(AccountSession.self, from: $0) }
    }
    func save(_ session: AccountSession) throws {
        refreshing?.cancel(); refreshing = nil; generation = UUID()
        try store.write(try JSONEncoder().encode(session), account: Self.key)
        expired = false; onChange?()
    }
    /// Signs out here: the session is deleted and returned, so the caller can ask Clerk to revoke it.
    @discardableResult
    func remove() throws -> AccountSession? {
        refreshing?.cancel(); refreshing = nil; generation = UUID()
        let previous = session()
        try store.remove(Self.key)
        expired = false; onChange?()
        return previous
    }

    /// An id_token valid for at least `validFor` seconds, refreshed first when it isn't (or when `force` is set and it
    /// is older than a minute: the server refused it).
    func idToken(_ configuration: AccountConfiguration, validFor: TimeInterval = 600, force: Bool = false, now: Date = Date()) async throws -> IDToken {
        guard let current = session() else { throw AccountError.signedOut }
        guard current.belongs(to: configuration) else { throw AccountError.signInNeeded }
        if let raw = current.grant.idToken, let token = IDToken(raw), token.matches(configuration), token.subject == current.subject,
           token.expiresAt.timeIntervalSince(now) > validFor, !(force && now.timeIntervalSince(token.issuedAt) > 60) {
            return token
        }
        let started = generation
        let task: Task<AccountSession, Error>
        if let running = refreshing { task = running } else {
            let refresher = self.refresher
            task = Task { () async throws -> AccountSession in
                let grant = try await refresher(current.grant)
                guard let raw = grant.idToken, let token = IDToken(raw), token.matches(configuration) else { throw AccountError.wrongToken }
                // Another person's token for this session is a sign-in problem, never a switch of account.
                guard token.subject == current.subject else { throw AccountError.signInNeeded }
                var next = current; next.grant = grant; next.email = token.email ?? current.email; next.name = token.name ?? current.name
                return next
            }
            refreshing = task
        }
        do {
            let next = try await task.value
            if refreshing == task { refreshing = nil }
            // Signed out or in again meanwhile: these tokens belong to the session before.
            guard generation == started else { throw AccountError.signedOut }
            if session() != next { try store.write(try JSONEncoder().encode(next), account: Self.key); onChange?() }
            guard let raw = next.grant.idToken, let token = IDToken(raw) else { throw AccountError.signInNeeded }
            return token
        } catch {
            if refreshing == task { refreshing = nil }
            if generation == started, case OAuthError.signInNeeded = error, !expired { expired = true; onChange?() }
            if case OAuthError.signInNeeded = error { throw AccountError.signInNeeded }
            throw error
        }
    }
}

enum AccountSignIn {
    /// Signs in through the person's browser and checks the id_token is this configuration's.
    static func run(_ configuration: AccountConfiguration, page: LoopbackPage, open: @MainActor (URL) -> Void, timeout: TimeInterval = 300) async throws -> AccountSession {
        let grant = try await OAuth.signIn(server: configuration.server, client: configuration.client, scopes: AccountConfiguration.scopes, resource: nil,
                                           page: page, open: open, timeout: timeout)
        guard let raw = grant.idToken, let token = IDToken(raw), token.matches(configuration) else { throw AccountError.wrongToken }
        return AccountSession(grant: grant, token: token, configuration: configuration)
    }
}

/// Stand-ins the page's Convex client sends where a token would go. The page never holds the id_token: native gives it
/// a placeholder shaped like a JWT (its `iat` now and the real token's `exp`, so the client asks again before the real
/// one expires) and swaps it for the real token in the Authenticate message on its way to Convex (ConvexRelay).
struct AuthPlaceholders: Sendable {
    private var issued: [(placeholder: String, token: String)] = []
    static let limit = 8

    mutating func issue(for token: IDToken, now: Date = Date()) -> String {
        func encode(_ object: [String: Any]) -> String { OAuth.base64URL((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()) }
        let placeholder = encode(["alg": "none", "typ": "sayzen-placeholder"]) + "."
            + encode(["iat": Int(now.timeIntervalSince1970), "exp": Int(token.expiresAt.timeIntervalSince1970), "jti": OAuth.randomToken(16)]) + ".placeholder"
        issued.append((placeholder, token.raw))
        if issued.count > Self.limit { issued.removeFirst(issued.count - Self.limit) }
        return placeholder
    }
    func token(for placeholder: String) -> String? { issued.last { $0.placeholder == placeholder }?.token }
    mutating func clear() { issued.removeAll() }
    /// A server's words never carry a real token back to the page.
    func scrub(_ text: String) -> String {
        var text = text
        for entry in issued where text.contains(entry.token) { text = text.replacingOccurrences(of: entry.token, with: entry.placeholder) }
        return text
    }
}

/// What the relay does with a message from the page before it goes to Convex.
enum RelayOutgoing: Equatable {
    case forward(String)
    /// Not sent; the socket is closed with this reason.
    case refuse(String)

    /// Authenticate messages carry a placeholder Sayzen issued, swapped for its token; an admin key or an unknown
    /// value is refused. Every other message passes byte for byte.
    static func rewrite(_ text: String, placeholders: AuthPlaceholders) -> RelayOutgoing {
        guard text.utf8.count <= 16 * 1024 * 1024 else { return .refuse("A message was too large.") }
        guard let data = text.data(using: .utf8), let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .refuse("A message wasn't JSON.") }
        guard message["type"] as? String == "Authenticate" else { return .forward(text) }
        switch message["tokenType"] as? String {
        case "None": return .forward(text)
        case "User":
            guard let placeholder = message["value"] as? String, let token = placeholders.token(for: placeholder) else { return .refuse("Sign in again.") }
            let quoted = "\"" + placeholder + "\""
            // The placeholder and the token are base64url and dots: no JSON escaping on either side.
            guard text.components(separatedBy: quoted).count == 2 else { return .refuse("A message wasn't understood.") }
            return .forward(text.replacingOccurrences(of: quoted, with: "\"" + token + "\""))
        default: return .refuse("Only a person's sign-in is sent.")
        }
    }
}
