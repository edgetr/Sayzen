import Foundation

/// What Settings › Connections offers. Each entry is reached one of three ways: Sayzen's own Mac tools (Apple's
/// Calendar, Reminders and Mail), Google's REST APIs with Sayzen's Google client, or the service's own remote MCP
/// server with an OAuth sign-in Sayzen registers for on the spot. Names are the services' own; what each does is
/// worded in i18n/<language>/settings.json under connections.about.<id>.
struct ConnectionEntry: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// Sayzen's own tools ("system:calendar"), on while they're enabled.
        case mac(tools: [String], bundleID: String)
        case google(GoogleService)
        /// A remote MCP server that signs in with OAuth.
        case remote(URL)
    }
    enum Category: String, CaseIterable, Sendable { case mail, files, work, design, developer, business }

    let id: String
    let name: String
    let kind: Kind
    let category: Category
    /// Where to read about it, opened from its menu.
    let site: String

    var isRemote: Bool { if case .remote = kind { return true }; return false }
}

enum ConnectionCatalog {
    /// Checked 2026-10-26: each remote server here advertised dynamic client registration in its OAuth metadata, so
    /// Sayzen can sign in without being registered with the service first. Slack, GitHub, Box and Asana didn't, and
    /// are left out until Sayzen has a client registered with each.
    static let entries: [ConnectionEntry] = [
        .init(id: "apple-calendar", name: "Calendar", kind: .mac(tools: ["system:calendar"], bundleID: "com.apple.iCal"), category: .mail, site: "https://support.apple.com/guide/calendar"),
        .init(id: "apple-reminders", name: "Reminders", kind: .mac(tools: ["system:reminders"], bundleID: "com.apple.reminders"), category: .mail, site: "https://support.apple.com/guide/reminders"),
        .init(id: "apple-mail", name: "Mail", kind: .mac(tools: ["system:mail"], bundleID: "com.apple.mail"), category: .mail, site: "https://support.apple.com/guide/mail"),
        .init(id: "gmail", name: "Gmail", kind: .google(.gmail), category: .mail, site: "https://mail.google.com"),
        .init(id: "google-calendar", name: "Google Calendar", kind: .google(.calendar), category: .mail, site: "https://calendar.google.com"),
        .init(id: "google-drive", name: "Google Drive", kind: .google(.drive), category: .files, site: "https://drive.google.com"),
        .init(id: "notion", name: "Notion", kind: .remote(URL(string: "https://mcp.notion.com/mcp")!), category: .files, site: "https://www.notion.com"),
        .init(id: "linear", name: "Linear", kind: .remote(URL(string: "https://mcp.linear.app/mcp")!), category: .work, site: "https://linear.app"),
        .init(id: "atlassian", name: "Jira and Confluence", kind: .remote(URL(string: "https://mcp.atlassian.com/v1/mcp")!), category: .work, site: "https://www.atlassian.com"),
        .init(id: "todoist", name: "Todoist", kind: .remote(URL(string: "https://ai.todoist.net/mcp")!), category: .work, site: "https://todoist.com"),
        .init(id: "intercom", name: "Intercom", kind: .remote(URL(string: "https://mcp.intercom.com/mcp")!), category: .work, site: "https://www.intercom.com"),
        .init(id: "zapier", name: "Zapier", kind: .remote(URL(string: "https://mcp.zapier.com/api/mcp/mcp")!), category: .work, site: "https://zapier.com"),
        .init(id: "figma", name: "Figma", kind: .remote(URL(string: "https://mcp.figma.com/mcp")!), category: .design, site: "https://www.figma.com"),
        .init(id: "canva", name: "Canva", kind: .remote(URL(string: "https://mcp.canva.com/mcp")!), category: .design, site: "https://www.canva.com"),
        .init(id: "webflow", name: "Webflow", kind: .remote(URL(string: "https://mcp.webflow.com/mcp")!), category: .design, site: "https://webflow.com"),
        .init(id: "vercel", name: "Vercel", kind: .remote(URL(string: "https://mcp.vercel.com")!), category: .developer, site: "https://vercel.com"),
        .init(id: "sentry", name: "Sentry", kind: .remote(URL(string: "https://mcp.sentry.dev/mcp")!), category: .developer, site: "https://sentry.io"),
        .init(id: "supabase", name: "Supabase", kind: .remote(URL(string: "https://mcp.supabase.com/mcp")!), category: .developer, site: "https://supabase.com"),
        .init(id: "stripe", name: "Stripe", kind: .remote(URL(string: "https://mcp.stripe.com")!), category: .business, site: "https://stripe.com"),
        .init(id: "paypal", name: "PayPal", kind: .remote(URL(string: "https://mcp.paypal.com/mcp")!), category: .business, site: "https://www.paypal.com"),
    ]
    static func entry(_ id: String) -> ConnectionEntry? { entries.first { $0.id == id } }
    /// Server ids a connection uses in mcp.json; a person's own servers can't take them.
    static var reservedIDs: Set<String> { Set(entries.map(\.id)) }

    /// Sayzen's Google client, put into Info.plist by scripts/build-app.sh from the owner's Google Cloud project
    /// (SAYZEN_GOOGLE_CLIENT_ID and SAYZEN_GOOGLE_CLIENT_SECRET, or ~/.config/sayzen/google-oauth.json). Google
    /// documents a desktop client's secret as not confidential, but it stays out of the repository all the same.
    static func googleClient(bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) -> OAuthClient? {
        let id = bundle.object(forInfoDictionaryKey: "SayzenGoogleClientID") as? String ?? environment["SAYZEN_GOOGLE_CLIENT_ID"]
        let secret = bundle.object(forInfoDictionaryKey: "SayzenGoogleClientSecret") as? String ?? environment["SAYZEN_GOOGLE_CLIENT_SECRET"]
        guard let id, !id.isEmpty else { return nil }
        return OAuthClient(id: id, secret: secret?.isEmpty == false ? secret : nil, authMethod: secret?.isEmpty == false ? "client_secret_post" : "none")
    }
    static let google = OAuthServer(authorizationEndpoint: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
                                    tokenEndpoint: URL(string: "https://oauth2.googleapis.com/token")!,
                                    revocationEndpoint: URL(string: "https://oauth2.googleapis.com/revoke")!)
}

extension ConnectionCatalog {
    /// A failure's `connection_*` code: the page words it from settings.json connections.errors.*.
    static func failureCode(_ error: Error) -> String {
        if let error = error as? LocalCommandError, error.code.hasPrefix("connection_") { return error.code }
        let code: String
        switch error {
        case let error as OAuthError:
            switch error {
            case .discovery: code = "discovery"
            case .insecure: code = "insecure"
            case .registration: code = "registration"
            case .denied(let detail): code = detail == "access_denied" ? "declined" : "denied"
            case .state: code = "state"
            case .timeout: code = "timeout"
            case .exchange: code = "exchange"
            case .signInNeeded: code = "sign_in_needed"
            case .cancelled: code = "cancelled"
            case .elsewhere: code = "elsewhere"
            }
        case let error as GoogleAPIError:
            switch error { case .signInNeeded: code = "sign_in_needed" }
        case is CancellationError: code = "cancelled"
        case MCPRuntimeError.http: code = "http"
        case let error as URLError: code = error.code == .cancelled ? "cancelled" : "network"
        default: code = "failed"
        }
        return "connection_\(code)"
    }
}
