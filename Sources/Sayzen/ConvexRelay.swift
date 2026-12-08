import Foundation

/// The main window's WebSocket to the shared notes' server, opened here on its behalf. Pages can't open sockets (their
/// CSP and the bridge forbid it) and never hold the account's token, so the page's Convex client uses a bridge-backed
/// WebSocket (web/src/lib/relaySocket.ts): native opens the real `wss://` connection, only to the configured
/// deployment's sync endpoint, forwards frames both ways, and puts the id_token in place of the page's placeholder.
@MainActor final class ConvexRelay {
    /// One connection under way, as the transport sees it.
    protocol Connection: AnyObject {
        func send(_ text: String)
        func close(code: Int, reason: String)
    }
    enum Event: Equatable {
        case open, message(String), closed(code: Int, reason: String)
    }
    /// Opens a connection to `url`; `events` arrives on the main actor.
    typealias Transport = (_ url: URL, _ events: @escaping @MainActor (Event) -> Void) -> Connection

    static let maximumSockets = 4
    private var sockets: [Int: Connection] = [:]
    private var nextID = 1
    var configuration: () -> AccountConfiguration?
    var placeholders: () -> AuthPlaceholders
    /// `account-relay` to the main window: `{socket, type: "open" | "message" | "close", data?, code?, reason?}`.
    var emit: (_ payload: [String: Any]) -> Void
    private let transport: Transport

    init(transport: @escaping Transport = URLSessionRelayConnection.open, configuration: @escaping () -> AccountConfiguration?,
         placeholders: @escaping () -> AuthPlaceholders, emit: @escaping ([String: Any]) -> Void) {
        self.transport = transport; self.configuration = configuration; self.placeholders = placeholders; self.emit = emit
    }

    var openCount: Int { sockets.count }

    func open(_ raw: String) throws -> Int {
        guard let configuration = configuration() else { throw AccountError.notConfigured }
        guard let url = configuration.relayURL(raw) else {
            throw LocalCommandError(message: "Sayzen connects only to its own shared notes' server.", kind: "account", code: "account_relay_refused")
        }
        // A client that reconnects closes its old socket first; a page that doesn't has its oldest one closed.
        if sockets.count >= Self.maximumSockets, let oldest = sockets.keys.min() {
            close(oldest, code: 1000, reason: "Too many connections.")
            emit(["socket": oldest, "type": "close", "code": 1000, "reason": "Too many connections."])
        }
        let id = nextID; nextID += 1
        sockets[id] = transport(url) { [weak self] event in self?.received(event, socket: id) }
        return id
    }

    func send(_ id: Int, _ text: String) {
        guard let connection = sockets[id] else { return }
        switch RelayOutgoing.rewrite(text, placeholders: placeholders()) {
        case .forward(let frame): connection.send(frame)
        case .refuse(let reason):
            // The page hears the socket close, as from a server; its client reconnects and asks for a token again.
            close(id, code: 4001, reason: reason)
            emit(["socket": id, "type": "close", "code": 4001, "reason": reason])
        }
    }

    func close(_ id: Int, code: Int = 1000, reason: String = "") {
        sockets.removeValue(forKey: id)?.close(code: code, reason: reason)
    }

    /// Signing out ends every connection: the page's client hears them close.
    func closeAll(reason: String) {
        for id in sockets.keys.sorted() {
            close(id, code: 1000, reason: reason)
            emit(["socket": id, "type": "close", "code": 1000, "reason": reason])
        }
    }

    private func received(_ event: Event, socket id: Int) {
        guard sockets[id] != nil else { return }
        switch event {
        case .open: emit(["socket": id, "type": "open"])
        case .message(let text): emit(["socket": id, "type": "message", "data": placeholders().scrub(text)])
        case .closed(let code, let reason):
            sockets[id] = nil
            emit(["socket": id, "type": "close", "code": code, "reason": String(placeholders().scrub(reason).prefix(200))])
        }
    }
}

/// The real connection: URLSession's WebSocket, no cookies or cache, large enough for Convex's transitions.
final class URLSessionRelayConnection: NSObject, ConvexRelay.Connection, URLSessionWebSocketDelegate, @unchecked Sendable {
    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private let events: @MainActor (ConvexRelay.Event) -> Void
    private let lock = NSLock()
    private var ended = false

    private init(events: @escaping @MainActor (ConvexRelay.Event) -> Void) { self.events = events }

    static func open(_ url: URL, events: @escaping @MainActor (ConvexRelay.Event) -> Void) -> ConvexRelay.Connection {
        let connection = URLSessionRelayConnection(events: events)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil; configuration.urlCache = nil; configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: connection, delegateQueue: nil)
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 64 * 1024 * 1024
        connection.session = session; connection.task = task
        task.resume()
        connection.receive()
        return connection
    }

    func send(_ text: String) {
        task?.send(.string(text)) { [weak self] error in if error != nil { self?.finish(code: 1006, reason: "") } }
    }
    func close(code: Int, reason: String) {
        lock.lock(); ended = true; lock.unlock()
        task?.cancel(with: URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure, reason: Data(reason.utf8))
        session?.finishTasksAndInvalidate()
    }

    private func receive() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.string(let text)): self.deliver(.message(text)); self.receive()
            case .success(.data(let data)): self.deliver(.message(String(decoding: data, as: UTF8.self))); self.receive()
            case .success: self.receive()
            case .failure: self.finish(code: self.task?.closeCode.rawValue ?? 1006, reason: self.task?.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? "")
            }
        }
    }
    private func deliver(_ event: ConvexRelay.Event) {
        lock.lock(); let done = ended; lock.unlock()
        guard !done else { return }
        let events = self.events
        Task { @MainActor in events(event) }
    }
    private func finish(code: Int, reason: String) {
        lock.lock(); let done = ended; ended = true; lock.unlock()
        guard !done else { return }
        let events = self.events
        Task { @MainActor in events(.closed(code: code == 0 ? 1006 : code, reason: reason)) }
        session?.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) { deliver(.open) }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        finish(code: closeCode.rawValue, reason: reason.map { String(decoding: $0, as: UTF8.self) } ?? "")
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(code: 1006, reason: "")
    }
    // The deployment's address is fixed; a redirect would take the token elsewhere.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Sayzen's own calls to the shared notes' server (its edits to a shared note), over Convex's HTTP API with the
/// account's id_token. Only to the configured deployment; no redirects.
enum ConvexHTTP {
    struct Failure: LocalizedError {
        let code: String, message: String
        var errorDescription: String? { message }
    }
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20; configuration.timeoutIntervalForResource = 40
        configuration.httpCookieStorage = nil; configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: OAuth.credentialSession.delegate, delegateQueue: nil)
    }()

    /// `kind` is "query", "mutation" or "action"; `path` a function such as "notes:replaceText".
    static func call(_ kind: String, _ path: String, args: [String: Any], token: String, configuration: AccountConfiguration) async throws -> Any {
        precondition(["query", "mutation", "action"].contains(kind))
        var request = URLRequest(url: configuration.convexURL.appendingPathComponent("api").appendingPathComponent(kind))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["path": path, "args": args, "format": "json"])
        let (data, raw) = try await session.data(for: request)
        let status = (raw as? HTTPURLResponse)?.statusCode ?? 0
        let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if reply["status"] as? String == "success" { return reply["value"] ?? NSNull() }
        // A function's own failure (ConvexError) carries a code and words; anything else is the server failing.
        if let detail = reply["errorData"] as? [String: Any], let code = detail["code"] as? String {
            throw Failure(code: code, message: detail["message"] as? String ?? "The shared notes' server refused that.")
        }
        throw Failure(code: status == 401 ? "signed_out" : "server", message: "The shared notes' server didn't answer (HTTP \(status)).")
    }
}
