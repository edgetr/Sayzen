import AppKit

// Settings › Account and shared notes (docs/ACCOUNT.md): signing in and out, the token stand-ins the page's Convex
// client uses, its WebSocket relay, and keeping each shared note's copy on this computer up to date. Everything here is
// accepted only from the main window.

/// The account's state and its connections. Owned by WebCoordinator.
@MainActor final class AccountController {
    let configuration: AccountConfiguration?
    let vault: AccountVault
    let relay: ConvexRelay
    private(set) var placeholders = AuthPlaceholders()
    private(set) var signingIn: Task<Void, Never>?
    /// Who is signed in, kept from the sealed session so status needs no Keychain.
    private(set) var session: AccountSession?
    private var loaded = false
    var changed: () -> Void = {}

    init(configuration: AccountConfiguration?, store: CredentialStore, transport: @escaping ConvexRelay.Transport = URLSessionRelayConnection.open) {
        self.configuration = configuration
        vault = AccountVault(store: store)
        relay = ConvexRelay(transport: transport, configuration: { configuration }, placeholders: { AuthPlaceholders() }, emit: { _ in })
        relay.placeholders = { [weak self] in self?.placeholders ?? AuthPlaceholders() }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.vault.setOnChange { [weak self] in Task { @MainActor in await self?.reload() } }
        }
    }

    /// The session as sealed now.
    func reload() async {
        session = await vault.session(); loaded = true
        changed()
    }

    func status() async -> [String: Any] {
        if !loaded { session = await vault.session(); loaded = true }
        let current = session.flatMap { configuration.map($0.belongs) == true ? $0 : nil }
        let expired = await vault.expired
        return ["configured": configuration != nil, "signed_in": current != nil, "signing_in": signingIn != nil, "expired": expired || (session != nil && current == nil),
                "email": current?.email ?? NSNull(), "name": current?.name ?? NSNull(), "user_id": current?.subject ?? NSNull(),
                "convex_url": configuration?.convexURL.absoluteString ?? NSNull()]
    }

    func signIn(page: LoopbackPage, open: @escaping @MainActor (URL) -> Void) async throws {
        guard let configuration else { throw AccountError.notConfigured }
        guard signingIn == nil else { throw AccountError.busy }
        var failure: Error?
        let task = Task { @MainActor in
            do {
                let next = try await AccountSignIn.run(configuration, page: page, open: open)
                try Task.checkCancellation()
                let previous = await self.vault.session()
                // Another person signing in here: the first one's connections end, their token is revoked.
                if let previous, previous.subject != next.subject || !previous.belongs(to: configuration) { self.endConnections(); Task { await OAuth.revoke(previous.grant) } }
                try await self.vault.save(next)
            } catch { failure = error }
        }
        signingIn = task; changed()
        await task.value
        signingIn = nil; await reload()
        if let failure { throw failure }
    }
    func cancelSignIn() { signingIn?.cancel() }

    /// Signs out: the connections close, the tokens are deleted here and revoked at Clerk. Notes stay, shared ones too.
    func signOut() async {
        signingIn?.cancel()
        endConnections()
        let previous = try? await vault.remove()
        await reload()
        if let previous = previous ?? nil { await OAuth.revoke(previous.grant) }
    }

    private func endConnections() {
        relay.closeAll(reason: "Signed out.")
        placeholders.clear()
    }

    /// The stand-in for the page's Convex client (AuthPlaceholders), or nil when signed out or the sign-in ended.
    func placeholder(force: Bool) async -> String? {
        guard let configuration else { return nil }
        do {
            let token = try await vault.idToken(configuration, force: force)
            return placeholders.issue(for: token)
        } catch {
            // Offline: a token that is still good keeps working until it isn't.
            if let raw = await vault.session()?.grant.idToken, let token = IDToken(raw), token.matches(configuration), token.expiresAt.timeIntervalSinceNow > 30,
               !(error is AccountError) {
                return placeholders.issue(for: token)
            }
            return nil
        }
    }

    /// A call of Sayzen's own to the shared notes' server, as the person signed in.
    func call(_ kind: String, _ path: String, args: [String: Any]) async throws -> Any {
        guard let configuration else { throw AccountError.notConfigured }
        let token = try await vault.idToken(configuration)
        do { return try await ConvexHTTP.call(kind, path, args: args, token: token.raw, configuration: configuration) }
        catch let failure as ConvexHTTP.Failure where failure.code == "signed_out" {
            // The server refused a token that looked good here: one fresh try.
            let fresh = try await vault.idToken(configuration, force: true)
            return try await ConvexHTTP.call(kind, path, args: args, token: fresh.raw, configuration: configuration)
        }
    }

    /// The link a shared note's copy gets for the person signed in now.
    func link(id: String, role: String, version: Int, revision: Int = 0, ownerName: String?, ownerEmail: String?) throws -> SharedLink {
        guard let configuration else { throw AccountError.notConfigured }
        guard let session, session.belongs(to: configuration) else { throw AccountError.signedOut }
        guard id.count <= 64, !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { throw NotesError.invalid("That isn't a shared note.") }
        guard SharedLink.roles.contains(role) else { throw NotesError.invalid("That isn't a role.") }
        return SharedLink(id: id, role: role, account: session.subject, deployment: configuration.convexURL.absoluteString, version: max(0, version),
                          ownerName: ownerName.map { String($0.prefix(200)) }, ownerEmail: ownerEmail.map { String($0.prefix(254)) }, linkedAt: Int64(Date().timeIntervalSince1970 * 1000),
                          revision: max(0, revision))
    }

    /// Whether this copy syncs with the account signed in now.
    func owns(_ link: SharedLink) -> Bool {
        guard let configuration, let session, session.belongs(to: configuration) else { return false }
        return link.account == session.subject && link.deployment == configuration.convexURL.absoluteString
    }
}

extension WebCoordinator {
    static let accountCommands: Set<String> = ["account_status", "account_sign_in", "account_cancel_sign_in", "account_sign_out", "account_token",
                                               "account_relay_open", "account_relay_send", "account_relay_close",
                                               "notes_link_shared", "notes_unlink_shared", "notes_sync_shared"]

    func startAccount() {
        account.relay.emit = { [weak self] payload in
            guard let self, self.main.isLoaded else { return }
            self.main.emit("account-relay", payload)
        }
        account.changed = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.main.isLoaded else { return }
                self.main.emit("account-changed", await self.account.status())
            }
        }
    }

    func invokeAccount(_ name: String, args: [String: Any], surface: WebSurface) async throws -> Any? {
        // The account, its token and the notes' copies: only the main window.
        guard surface === main else { throw LocalCommandError(message: "The account is used from the main window.", code: "forbidden") }
        do {
            switch name {
            case "account_status": return await account.status()
            case "account_sign_in":
                let words = MenuStrings(language: MenuStrings.language(setting: backend.settings["ui_language"] as? String))
                do {
                    try await account.signIn(page: LoopbackPage(title: "Sayzen", done: words["account_page.done"], failed: words["account_page.failed"])) { NSWorkspace.shared.open($0) }
                } catch where error is CancellationError || error as? OAuthError == .cancelled {
                    // The person's own Cancel is no failure: the page gets the status as it is, and shows no error.
                    return await account.status()
                }
                showMain()
                return await account.status()
            case "account_cancel_sign_in": account.cancelSignIn(); return await account.status()
            case "account_sign_out": await account.signOut(); return await account.status()
            case "account_token":
                let token = await account.placeholder(force: args["force"] as? Bool == true)
                return ["token": token.map { $0 as Any } ?? NSNull()]
            case "account_relay_open":
                guard let url = args["url"] as? String, url.count <= 300 else { throw NotesError.invalid("Which address?") }
                return ["socket": try account.relay.open(url)]
            case "account_relay_send":
                guard let socket = (args["socket"] as? NSNumber)?.intValue, let data = args["data"] as? String else { throw NotesError.invalid("Which socket?") }
                account.relay.send(socket, data); return nil
            case "account_relay_close":
                guard let socket = (args["socket"] as? NSNumber)?.intValue else { throw NotesError.invalid("Which socket?") }
                let code = (args["code"] as? NSNumber)?.intValue ?? 1000
                account.relay.close(socket, code: code == 1000 || (3000...4999).contains(code) ? code : 1000, reason: String((args["reason"] as? String ?? "").prefix(120)))
                return nil
            case "notes_link_shared":
                let id = try NotesCommands.id(args)
                let link = try account.link(id: args["shared_id"] as? String ?? "", role: args["role"] as? String ?? "", version: (args["version"] as? NSNumber)?.intValue ?? 0,
                                            ownerName: args["owner_name"] as? String, ownerEmail: args["owner_email"] as? String)
                return NotesStore.payload(try notes.setShared(id: id, link: link))
            case "notes_unlink_shared":
                return NotesStore.payload(try notes.setShared(id: try NotesCommands.id(args), link: nil))
            case "notes_sync_shared":
                let link = try account.link(id: args["shared_id"] as? String ?? "", role: args["role"] as? String ?? "", version: (args["version"] as? NSNumber)?.intValue ?? 0,
                                            revision: (args["revision"] as? NSNumber)?.intValue ?? 0, ownerName: args["owner_name"] as? String, ownerEmail: args["owner_email"] as? String)
                guard let markdown = args["markdown"] as? String else { throw NotesError.invalid("The note's text is missing.") }
                let note = try notes.applyShared(link, title: args["title"] as? String ?? "", body: markdown, kind: args["kind"] as? String ?? "note",
                                                 meeting: Self.sharedMeeting(args["meeting"]))
                return NotesStore.payload(note)
            default: return nil
            }
        } catch let error as AccountError {
            throw LocalCommandError(message: error.localizedDescription, kind: "account", code: error.code)
        } catch let error as OAuthError {
            // A sign-in the browser or the service didn't finish (declined, timed out, a mismatched answer).
            throw LocalCommandError(message: error.localizedDescription, kind: "account", code: "account_sign_in_failed")
        } catch let error as NotesError {
            throw LocalCommandError(message: error.localizedDescription, kind: "notes", code: error.code)
        }
    }

    /// Someone else's meeting, as its owner shared it: the service, when, how long, and the transcript only if they
    /// included it. Nothing else (no recording file, no attendees) is taken from the server.
    static func sharedMeeting(_ raw: Any?) -> JSONValue? {
        guard let value = raw as? [String: Any] else { return nil }
        var object: [String: JSONValue] = ["version": .number(1), "shared": .bool(true)]
        object["service_name"] = .string(String((value["service_name"] as? String ?? "").prefix(80)))
        if let started = (value["started_at"] as? NSNumber)?.doubleValue { object["started_at"] = .number(started) }
        if let duration = (value["duration_ms"] as? NSNumber)?.doubleValue { object["duration_ms"] = .number(duration) }
        let turns = (value["transcript"] as? [[String: Any]] ?? []).prefix(5_000).compactMap { turn -> JSONValue? in
            guard let text = turn["text"] as? String, let start = (turn["start"] as? NSNumber)?.doubleValue, let end = (turn["end"] as? NSNumber)?.doubleValue else { return nil }
            return .object(["speaker": .string(turn["speaker"] as? String == "you" ? "you" : "them"), "start": .number(start), "end": .number(end), "text": .string(String(text.prefix(20_000)))])
        }
        object["transcript"] = .array(turns)
        return .object(object)
    }

    /// The notes tools, with Sayzen's edits to a shared note going through the shared text, so everyone with it open
    /// sees them as they would anyone's typing. Its local copy then takes the server's text.
    func runNotesTool(_ name: String, _ arguments: [String: Any]) async throws -> String {
        guard name == NotesTools.edit || name == NotesTools.append, let id = (arguments["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let note = try? notes.note(id), let link = note.sharedLink else {
            return try NotesTools.run(name, arguments, store: notes)
        }
        guard account.owns(link) else { throw NotesError.invalid("This note is shared. Sign in to Sayzen's account (Settings › Account) to change it.") }
        let account = self.account
        return try await SharedNoteEdit.run(name, arguments, note: note, link: link, store: notes) { kind, path, args in try await account.call(kind, path, args: args) }
    }
}

/// Sayzen's edits (notes_edit, notes_append) to a shared note, made on the server first and never over newer words:
/// an addition goes after the end of the shared text as it is then (`notes:appendText`, in the server's transaction), and
/// a whole new text (`notes:replaceText`) only if the shared text is still the version this copy holds. When it has
/// moved on, the copy takes the current text and the model is told to read it again and redo its edit.
@MainActor enum SharedNoteEdit {
    typealias Call = (_ kind: String, _ path: String, _ args: [String: Any]) async throws -> Any

    static func run(_ name: String, _ arguments: [String: Any], note: Note, link: SharedLink, store: NotesStore, call: Call) async throws -> String {
        guard link.canWrite else { throw NotesError.invalid("This note is shared with the user to read only, so it can't be changed.") }
        var reply: [String: Any]
        var title: String?
        do {
            if name == NotesTools.append {
                let addition = try NotesStore.validBody((arguments["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
                guard !addition.isEmpty else { throw NotesError.invalid("There's nothing to add.") }
                reply = try await call("mutation", "notes:appendText", ["id": link.id, "markdown": addition]) as? [String: Any] ?? [:]
            } else {
                guard let text = arguments["body"] as? String else { throw NotesError.invalid("Give the note's complete new text as body.") }
                let body = try NotesStore.validBody(text)
                title = try (arguments["title"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : try NotesStore.validTitle($0) }
                var args: [String: Any] = ["id": link.id, "markdown": body, "version": link.version]
                if let title { args["title"] = title }
                reply = try await call("mutation", "notes:replaceText", args) as? [String: Any] ?? [:]
            }
        } catch let failure as ConvexHTTP.Failure where failure.code == "stale" {
            // Someone wrote in the note after this copy's text: it takes the current text, and the edit isn't made.
            if let content = try? await call("query", "notes:content", ["id": link.id]) as? [String: Any], let markdown = content["markdown"] as? String {
                // Only the text and title: the revision stays, so the copy still takes any new meeting details later.
                var current = link
                current.version = (content["version"] as? NSNumber)?.intValue ?? link.version
                _ = try? store.applyShared(current, title: content["title"] as? String ?? note.title, body: markdown, kind: note.kind, meeting: nil)
            }
            throw NotesError.invalid("Someone changed this shared note after its text was read, so the edit wasn't made: it would have removed their words. Read the note again (notes_read) and make the edit on its current text.")
        } catch let failure as ConvexHTTP.Failure {
            throw NotesError.invalid(failure.message)
        }
        guard let markdown = reply["markdown"] as? String, let version = (reply["version"] as? NSNumber)?.intValue else {
            throw NotesError.invalid("The shared notes' server didn't say what the note is now.")
        }
        var next = link; next.version = version
        let saved = try store.applyShared(next, title: title ?? note.title, body: markdown, kind: note.kind, meeting: nil, source: "shared")
        return WebSurface.json(["id": saved.id, "title": saved.title, name == NotesTools.append ? "appended" : "edited": true, "undoable": false, "shared": true])
    }
}
