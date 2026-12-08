import Foundation
import Network
import Security

/// Development-only HTTP bridge so the interface can run in a normal browser against the real engine.
/// It exists only in builds compiled with the SAYZEN_DEV_BRIDGE condition (scripts/build-app.sh with
/// SAYZEN_WITH_DEV_BRIDGE=1), and then starts only when the SAYZEN_DEV_BRIDGE environment variable is set.
/// It listens on 127.0.0.1, answers only requests addressed to that host, from a localhost page, carrying the
/// random token written to ~/Library/Application Support/Sayzen/dev-bridge.json (readable by this user only).
///   POST /invoke  {"command": String, "args": Object}  ->  {"ok": true, "result": …} or {"ok": false, "error": …}
///   GET  /events?token=…  Server-Sent Events carrying {"event": String, "payload": …} for the main window's events.
@MainActor final class DevBridgeServer {
    static private(set) var shared: DevBridgeServer?

    typealias Invoke = @MainActor (String, [String: Any]) async throws -> Any?
    private let listener: NWListener
    private let invoke: Invoke
    private var eventStreams: [ObjectIdentifier: NWConnection] = [:]
    private let port: UInt16
    private let token: String
    nonisolated static let maximumBody = 8 << 20

    static func startIfRequested(invoke: @escaping Invoke) {
        #if SAYZEN_DEV_BRIDGE
        guard shared == nil, let flag = ProcessInfo.processInfo.environment["SAYZEN_DEV_BRIDGE"], !flag.isEmpty, flag != "0" else { return }
        let port = UInt16(ProcessInfo.processInfo.environment["SAYZEN_DEV_BRIDGE_PORT"] ?? "") ?? 47800
        do {
            let token = try randomToken()
            shared = try DevBridgeServer(port: port, token: token, invoke: invoke)
            try writeHandoff(url: "http://127.0.0.1:\(port)", token: token)
            NSLog("Sayzen dev bridge listening on http://127.0.0.1:\(port)")
        } catch {
            NSLog("Sayzen dev bridge could not start: \(error.localizedDescription)")
        }
        #endif
    }

    private static func randomToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw LocalCommandError(message: "No randomness for the dev bridge token.") }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Where the dev server reads the bridge address and token; only this user can read it.
    static var handoffURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sayzen/dev-bridge.json")
    }
    private static func writeHandoff(url: String, token: String) throws {
        let file = handoffURL
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONSerialization.data(withJSONObject: ["url": url, "token": token])
        FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try data.write(to: file)
    }

    private init(port: UInt16, token: String, invoke: @escaping Invoke) throws {
        self.port = port
        self.token = token
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
        self.invoke = invoke
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        listener.start(queue: .main)
    }

    func broadcast(_ event: String, _ payload: Any) {
        guard !eventStreams.isEmpty else { return }
        let body = Self.json(["event": event, "payload": payload])
        let frame = Data("data: \(body)\n\n".utf8)
        for connection in eventStreams.values { connection.send(content: frame, completion: .contentProcessed { _ in }) }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: .main)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self else { return }
                var buffer = buffer
                if let data { buffer.append(data) }
                if let request = DevBridgeRequest(buffer) {
                    self.handle(request, on: connection)
                } else if complete || error != nil || buffer.count > Self.maximumBody + 65_536 || DevBridgeRequest.isMalformed(buffer) {
                    connection.cancel()
                } else {
                    self.receiveRequest(on: connection, buffer: buffer)
                }
            }
        }
    }

    private func handle(_ request: DevBridgeRequest, on connection: NWConnection) {
        // Addressed to this listener by name (no DNS rebinding), from a page served on this machine.
        guard Self.isLocalHost(request.headers["host"], port: port),
              let origin = request.headers["origin"], Self.isLocalOrigin(origin) else {
            return respond(connection, status: 403, body: Data(), origin: nil)
        }
        // A CORS preflight cannot carry the token; it only learns which headers are allowed.
        if request.method == "OPTIONS" { return respond(connection, status: 204, body: Data(), origin: origin) }
        guard Self.matches(request.headers["x-sayzen-token"] ?? request.query["token"], token) else {
            return respond(connection, status: 401, body: Data(), origin: origin)
        }
        switch (request.method, request.path) {
        case ("GET", "/events"):
            var head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: keep-alive\r\n"
            head += "Access-Control-Allow-Origin: \(origin)\r\nVary: Origin\r\n"
            connection.send(content: Data((head + "\r\n: connected\n\n").utf8), completion: .contentProcessed { _ in })
            let id = ObjectIdentifier(connection)
            eventStreams[id] = connection
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled: Task { @MainActor in self?.eventStreams[id] = nil }
                default: break
                }
            }
        case ("POST", "/invoke"):
            guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let command = object["command"] as? String else {
                return respond(connection, status: 400, body: Data(Self.json(["ok": false, "error": ["message": "Expected {command, args}."]]).utf8), origin: origin)
            }
            let args = object["args"] as? [String: Any] ?? [:]
            Task { @MainActor in
                let reply: [String: Any]
                do {
                    reply = ["ok": true, "result": try await self.invoke(command, args) ?? NSNull()]
                } catch {
                    reply = ["ok": false, "error": LocalCommandError.payload(error)]
                }
                self.respond(connection, status: 200, body: Data(Self.json(reply).utf8), origin: origin)
            }
        default:
            respond(connection, status: 404, body: Data(), origin: origin)
        }
    }

    private func respond(_ connection: NWConnection, status: Int, body: Data, origin: String?) {
        var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Status")\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        if let origin {
            head += "Access-Control-Allow-Origin: \(origin)\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, X-Sayzen-Token\r\nVary: Origin\r\n"
        }
        connection.send(content: Data((head + "\r\n").utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    static func isLocalOrigin(_ origin: String) -> Bool {
        guard let url = URL(string: origin), url.scheme == "http" || url.scheme == "https", let host = url.host else { return false }
        return host == "localhost" || host == "127.0.0.1"
    }
    static func isLocalHost(_ header: String?, port: UInt16) -> Bool {
        guard let header else { return false }
        return header == "127.0.0.1:\(port)" || header == "localhost:\(port)"
    }
    /// Compares in time independent of where the strings first differ.
    static func matches(_ supplied: String?, _ expected: String) -> Bool {
        guard let supplied else { return false }
        let a = Array(supplied.utf8), b = Array(expected.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func json(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }
}

struct DevBridgeRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    /// Headers that can never become a valid request: a bad or out-of-range length, or a conflicting one.
    static func isMalformed(_ buffer: Data) -> Bool {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return buffer.count > 65_536 }
        let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n").dropFirst()
        let lengths = lines.filter { $0.lowercased().hasPrefix("content-length:") }.map { $0.split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? "" }
        if lengths.count > 1 { return true }
        if let value = lengths.first { guard let length = Int(value), length >= 0, length <= DevBridgeServer.maximumBody else { return true } }
        return lines.contains { $0.lowercased().hasPrefix("transfer-encoding:") }
    }

    /// Returns nil until the headers and the full Content-Length body have arrived.
    init?(_ buffer: Data) {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard !Self.isMalformed(buffer) else { return nil }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = end.upperBound
        guard length >= 0, buffer.count - bodyStart >= length else { return nil }
        method = String(parts[0])
        let target = URLComponents(string: String(parts[1]))
        path = target?.path ?? ""
        query = Dictionary((target?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        self.headers = headers
        body = buffer.subdata(in: bodyStart..<(bodyStart + length))
    }
}
