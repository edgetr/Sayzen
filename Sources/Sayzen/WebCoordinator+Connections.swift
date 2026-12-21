import AppKit
import EventKit

/// Settings › Connections: apps and services the assistant reaches, the way Claude's connectors and ChatGPT's apps
/// work. Apple's apps are Sayzen's own tools; Google goes through its REST APIs; everything else is the service's own
/// remote MCP server, signed in to in the person's browser (OAuth.swift). Once connected, a connection's tools join
/// every answer, schedule and the pulse straight away.
extension WebCoordinator {
    static let connectionCommands: Set<String> = ["get_connections", "connect", "connect_by_address", "cancel_connect", "refresh_connection", "disconnect", "set_connection_enabled", "reorder_connections", "open_connection_site"]

    func startConnections() {
        let vault = connectionVault
        // Each connection opened is pinned to the sign-in it first uses (SignInPin).
        mcp.accessToken = { serverID, url in
            let pin = SignInPin()
            return { refresh in try await vault.accessToken(serverID, refresh: refresh, resource: url, pin: pin) }
        }
        mcp.inProcessServer = { connection, serverID in
            guard let entry = ConnectionCatalog.entry(connection), case .google(let service) = entry.kind else { return nil }
            let pin = SignInPin()
            let api = GoogleAPI(service: service, token: { refresh in try await vault.accessToken(serverID, refresh: refresh, pin: pin) })
            return (service.tools, { name, arguments in try await api.call(name, arguments: arguments) })
        }
        Task { await vault.setOnChange { Task { @MainActor [weak self] in self?.main.emit("connections-changed") } } }
    }

    func invokeConnections(_ name: String, args: [String: Any]) async throws -> Any? {
        do { return try await connectionCommand(name, args: args) }
        catch { throw Self.connectionFailure(error) }
    }

    /// A failure the page can word in the person's language: `code` names it ("connection_declined" →
    /// settings.json connections.errors.declined); `message` stays English for anything without words of its own.
    /// A sign-in on another site carries the question the page asks (`connection_elsewhere`, `detail`).
    static func connectionFailure(_ error: Error) -> LocalCommandError {
        if let error = error as? LocalCommandError, error.code.hasPrefix("connection_") { return error }
        var detail: [String: any Sendable]?
        if case OAuthError.elsewhere(let sign) = error { detail = ["connector": sign.connector, "issuer": sign.issuer, "hosts": sign.hosts] }
        return LocalCommandError(message: error.localizedDescription, kind: "connection", code: ConnectionCatalog.failureCode(error), detail: detail)
    }

    private func connectionCommand(_ name: String, args: [String: Any]) async throws -> Any? {
        func key() throws -> String {
            guard let value = args["id"] as? String, !value.isEmpty, value.count <= 120 else { throw LocalCommandError(message: "Which connection?") }
            return value
        }
        switch name {
        case "get_connections":
            // A connection's tools are listed when first needed; opening the page is such a time.
            Task { [weak self] in if await self?.mcp.loadMissingTools() == true { self?.main.emit("connections-changed") } }
            return await connectionsPayload()
        case "connect": try await connect(try key()); return await connectionsPayload()
        case "connect_by_address":
            guard let raw = args["url"] as? String, let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)), OAuth.isSecure(url), url.user == nil, url.password == nil else {
                throw LocalCommandError(message: "Use the connector's HTTPS address, like https://example.com/mcp.", code: "connection_address")
            }
            let label = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            // The page names the attempt ("op:…"), so its Cancel reaches this sign-in while the dialog waits.
            let operation = (args["operation"] as? String).flatMap { $0.count <= 80 && !$0.isEmpty ? "op:\($0)" : nil }
            // The person's answer to "sign in through another site?": the issuer and hosts the page was shown.
            let trusted = (args["trusted_sign_in"] as? [String: Any]).flatMap { value -> OAuthElsewhere? in
                guard let issuer = value["issuer"] as? String, issuer.count <= 2048, let hosts = value["hosts"] as? [String], (1...8).contains(hosts.count), hosts.allSatisfy({ $0.count <= 253 }) else { return nil }
                return OAuthElsewhere(connector: url.host?.lowercased() ?? "", issuer: issuer, hosts: hosts)
            }
            try await connectAddress(url, name: label?.isEmpty == false ? String(label!.prefix(80)) : url.host ?? "Connector",
                                     replacing: (args["replacing"] as? String).flatMap(mcp.connectionServerID), operation: operation, trusted: trusted)
            return await connectionsPayload()
        case "cancel_connect": connecting[try key()]?.cancel(); return await connectionsPayload()
        case "refresh_connection":
            // Trying a failed connection again: its tools are listed anew, and a failure comes back worded.
            guard let server = mcp.connectionServerID(try key()) else { throw LocalCommandError(message: "This connection isn't set up.", code: "connection_unknown") }
            _ = try await mcp.invoke("refresh_mcp_server_tools", args: ["id": server])
            return await connectionsPayload(retrying: server)
        case "disconnect": try await disconnect(try key()); return await connectionsPayload()
        case "set_connection_enabled":
            guard let enabled = args["enabled"] as? Bool else { throw LocalCommandError(message: "On or off?") }
            let id = try key()
            if !id.hasPrefix("server:"), let entry = ConnectionCatalog.entry(id), case .mac(let tools, _) = entry.kind { try mcp.setBuiltinsEnabled(tools, enabled) }
            else if let server = mcp.connectionServerID(id) { try await mcp.setServerEnabled(server, enabled) }
            else { throw LocalCommandError(message: "This connection isn't set up.", code: "connection_unknown") }
            return await connectionsPayload()
        case "reorder_connections":
            guard let order = args["order"] as? [String] else { throw LocalCommandError(message: "Missing order.") }
            try mcp.setConnectionOrder(order); return await connectionsPayload()
        case "open_connection_site":
            guard let entry = ConnectionCatalog.entry(try key()), let url = URL(string: entry.site) else { return nil }
            NSWorkspace.shared.open(url); return nil
        default: return nil
        }
    }

    /// Everything the page shows: the catalog with each entry's state, the person's own servers, and the order.
    func connectionsPayload(retrying: String? = nil) async -> [String: Any] {
        let listing: [String: Any], configurationError: String?
        do { listing = try mcp.listing(); configurationError = nil } catch { listing = [:]; configurationError = error.localizedDescription }
        let servers = listing["servers"] as? [[String: Any]] ?? [], tools = listing["tools"] as? [[String: Any]] ?? []
        let googleReady = ConnectionCatalog.googleClient() != nil
        let systemApproval = servers.first { $0["id"] as? String == "system" }?["tool_approval"] as? [String: String] ?? [:]
        var items: [[String: Any]] = []
        for entry in ConnectionCatalog.entries {
            var item: [String: Any] = ["id": entry.id, "name": entry.name, "category": entry.category.rawValue, "site": entry.site, "connecting": connecting[entry.id] != nil]
            switch entry.kind {
            case .mac(let keys, let bundleID):
                item["icon_url"] = assets.applicationIcon(bundleIdentifier: bundleID).flatMap(LocalAssetRegistry.url(for:))?.absoluteString
                let on = keys.allSatisfy(mcp.builtinIsEnabled)
                let access: EKAuthorizationStatus? = entry.id == "apple-calendar" ? EKEventStore.authorizationStatus(for: .event) : entry.id == "apple-reminders" ? EKEventStore.authorizationStatus(for: .reminder) : nil
                let blocked = access != nil && access != .fullAccess
                item["can_request_access"] = access == .notDetermined
                item["kind"] = "mac"; item["connected"] = true; item["enabled"] = on
                item["status"] = !on ? "disabled" : blocked ? "needs_access" : "enabled"
                item["tools"] = tools.filter { $0["connection"] as? String == entry.id }
                item["approval"] = systemApproval.filter { approval in keys.contains("system:\(approval.key)") }
            case .google, .remote:
                item["kind"] = entry.isRemote ? "remote" : "google"
                if case .google = entry.kind { item["available"] = googleReady }
                if case .remote(let url) = entry.kind { item["url"] = url.absoluteString }
                if let server = servers.first(where: { $0["connection"] as? String == entry.id }), let id = server["id"] as? String {
                    item["connected"] = true; item["server"] = server; item["enabled"] = server["enabled"] as? Bool ?? true
                    item["status"] = server["status"] ?? "enabled"; item["approval"] = server["tool_approval"] ?? [:]
                    if case .google = entry.kind, server["status"] as? String == "enabled", connecting[entry.id] == nil {
                        switch await connectionVault.googleStatus(id, retry: retrying == id) {
                        case .ready: break
                        case .checking: item["status"] = "checking"
                        case .signIn: item["status"] = "sign_in"
                        case .failed(let code): item["status"] = "error"; item["check_error"] = code
                        }
                    }
                    item["account"] = await connectionVault.grant(id)?.account ?? NSNull()
                    item["tools"] = tools.filter { $0["server_id"] as? String == id }
                } else { item["connected"] = false }
            }
            items.append(item)
        }
        // The person's own servers: added by address here, or as programs and config files earlier.
        for server in servers where server["server_type"] as? String != "builtin" {
            guard let id = server["id"] as? String, !mcp.isCatalogServer(id: id) else { continue }
            items.append(["id": MCPRuntime.ownKey(id), "name": server["name"] ?? id, "kind": "custom", "category": "custom", "connected": true, "server": server, "enabled": server["enabled"] as? Bool ?? true,
                          "status": server["status"] ?? "enabled", "url": server["url"] ?? NSNull(), "approval": server["tool_approval"] ?? [:], "connecting": connecting[MCPRuntime.ownKey(id)] != nil,
                          "account": await connectionVault.grant(id)?.account ?? NSNull(), "tools": tools.filter { $0["server_id"] as? String == id }])
        }
        // A broken mcp.json says so instead of looking like nothing is connected.
        return ["connections": items, "order": listing["connection_order"] ?? [], "google_ready": googleReady, "configuration_error": configurationError ?? NSNull()]
    }

    /// Connects a catalog entry: turns Apple's tools on (asking macOS for access), or signs in through the browser.
    func connect(_ id: String) async throws {
        guard let entry = ConnectionCatalog.entry(id) else { throw LocalCommandError(message: "Sayzen doesn't know this connection.", code: "connection_unknown") }
        switch entry.kind {
        case .mac(let keys, _):
            try mcp.setBuiltinsEnabled(keys, true)
            var order = mcp.connectionOrder; if !order.contains(id) { order.append(id); try mcp.setConnectionOrder(order) }
            // Ask for access now, while the person is looking, rather than in the middle of a pulse.
            do {
                if id == "apple-calendar" { try await MacInfo.access(to: .event) }
                if id == "apple-reminders" { try await MacInfo.access(to: .reminder) }
            } catch { throw LocalCommandError(message: error.localizedDescription, kind: "connection", code: "connection_permission") }
        case .google(let service):
            guard let client = ConnectionCatalog.googleClient() else {
                throw LocalCommandError(message: "This build of Sayzen has no Google sign-in yet. Until it does, add your Google account in System Settings › Internet Accounts and connect Apple's Calendar and Mail.", code: "connection_no_google")
            }
            try await signingIn(id) {
                // A revocation of this account's earlier sign-in still under way finishes first, so it can't end this one.
                for revocation in self.googleRevocations.values { await revocation.value }
                let grant = try await OAuth.signIn(server: ConnectionCatalog.google, client: client, scopes: service.scopes, resource: nil,
                                                   extra: ["access_type": "offline", "prompt": "consent", "include_granted_scopes": "true"], page: self.loopbackPage(), open: self.openSignIn)
                try await self.saveConnection(id, name: entry.name, url: service.address, grant: grant, catalog: true)
            }
        case .remote(let url):
            try await signingIn(id) {
                let server = try await OAuth.discover(resource: url)
                let grant = try await server.asyncMap { try await OAuth.signIn(server: $0, client: nil, scopes: $0.scopes, resource: url.absoluteString, page: self.loopbackPage(), open: self.openSignIn) }
                try await self.saveConnection(id, name: entry.name, url: url.absoluteString, grant: grant, catalog: true)
            }
        }
    }

    /// A connector of the person's choosing, by its address; `replacing` (a server id) signs one of theirs in again.
    /// `operation` is the page's own name for the attempt, which its Cancel uses. A sign-in on another site waits for
    /// `trusted`, the person's yes to that issuer and those hosts (OAuth.signInByAddress).
    func connectAddress(_ url: URL, name: String, replacing: String?, operation: String?, trusted: OAuthElsewhere? = nil) async throws {
        let key = operation ?? replacing.map(MCPRuntime.ownKey) ?? "address:\(url.absoluteString)"
        try await signingIn(key) {
            let grant = try await OAuth.signInByAddress(resource: url, trusted: trusted, page: self.loopbackPage(), open: self.openSignIn)
            try await self.saveConnection(replacing ?? name, name: name, url: url.absoluteString, grant: grant, catalog: false, replacing: replacing != nil)
        }
    }

    private func saveConnection(_ key: String, name: String, url: String, grant: OAuthGrant?, catalog: Bool, replacing: Bool = false) async throws {
        let vault = connectionVault
        // A sign-in cancelled while the browser was still open saves nothing; once saving starts it finishes, so a
        // late Cancel never leaves a connection saved but reported as cancelled.
        try Task.checkCancellation()
        let mcp = mcp
        let saved = try await Task { @MainActor in
            try await mcp.saveConnection(key, name: name, url: url, oauth: grant != nil, catalog: catalog, replacing: replacing, signedIn: { id in
                if let grant { try await vault.save(grant, id: id) } else { try await vault.remove(id) }
            }, abandoned: { id in try? await vault.remove(id) })
        }.value
        showMain()
        if let failure = saved.failure { throw LocalCommandError(message: "Signed in, but Sayzen couldn't list its tools: \(failure)", code: "connection_tools") }
    }

    /// Runs one sign-in per connection, cancellable from the page; the page hears when it starts and ends.
    private func signingIn(_ key: String, _ work: @escaping @MainActor () async throws -> Void) async throws {
        guard connecting[key] == nil else { throw LocalCommandError(message: "Sayzen is already waiting for this sign-in in your browser.", code: "connection_busy") }
        var failure: Error?
        let task = Task { @MainActor in do { try await work() } catch { failure = error } }
        connecting[key] = task; main.emit("connections-changed")
        await task.value
        connecting[key] = nil; main.emit("connections-changed")
        // The outcome is what the work reports: a Cancel that came while it was saving changes nothing.
        if let failure { throw failure }
    }

    func disconnect(_ id: String) async throws {
        connecting[id]?.cancel()
        if !id.hasPrefix("server:"), let entry = ConnectionCatalog.entry(id), case .mac(let keys, _) = entry.kind { try mcp.setBuiltinsEnabled(keys, false); return }
        guard let server = try await mcp.removeConnectionServer(id) else { return }
        forgetSignIn(server)
    }

    /// Deletes a server's sign-in here and asks the service to forget it too.
    func forgetSignIn(_ serverID: String) {
        let vault = connectionVault
        Task { @MainActor [weak self] in
            let grant = await vault.grant(serverID)
            try? await vault.remove(serverID)
            guard let grant, let self else { return }
            // Google's sign-ins for Gmail, Calendar and Drive grow one authorization for the account
            // (include_granted_scopes): revoking it would end the others too, so it's revoked only with the last,
            // and not while another Google sign-in is still finishing (it may be joining that same authorization).
            if grant.tokenEndpoint == ConnectionCatalog.google.tokenEndpoint {
                let google = ConnectionCatalog.entries.filter { if case .google = $0.kind { return true }; return false }.map(\.id)
                // Every Google sign-in there is now, this server's own included: it may have been connected again.
                @MainActor func shared() async -> Bool {
                    for other in google.compactMap { self.mcp.connectionServerID($0) } {
                        if let grant2 = await vault.grant(other), grant2.client.id == grant.client.id, grant2.account == grant.account { return true }
                    }
                    return false
                }
                for _ in 0..<600 where google.contains(where: { self.connecting[$0] != nil }) { try? await Task.sleep(for: .milliseconds(500)) }
                if google.contains(where: { self.connecting[$0] != nil }) { return }
                if await shared() { return }
                // No wait from this check to registering the revocation: a sign-in that began during the check above
                // wins; one beginning after waits for the revocation to finish (connect, .google).
                if google.contains(where: { self.connecting[$0] != nil }) { return }
                let id = UUID(), revocation = Task { await OAuth.revoke(grant) }
                self.googleRevocations[id] = revocation
                defer { self.googleRevocations[id] = nil }
                await revocation.value
                return
            }
            await OAuth.revoke(grant)
        }
    }

    private func openSignIn(_ url: URL) { NSWorkspace.shared.open(url) }
    private func loopbackPage() -> LoopbackPage {
        let words = MenuStrings(language: MenuStrings.language(setting: backend.settings["ui_language"] as? String))
        return LoopbackPage(title: "Sayzen", done: words["connection_page.done"], failed: words["connection_page.failed"])
    }
}

private extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        switch self { case .some(let value): return try await transform(value); case .none: return nil }
    }
}

extension GoogleService {
    /// What Settings shows as the connection's address.
    var address: String {
        switch self {
        case .gmail: return "https://gmail.googleapis.com"
        case .calendar: return "https://www.googleapis.com/calendar/v3"
        case .drive: return "https://www.googleapis.com/drive/v3"
        }
    }
}
