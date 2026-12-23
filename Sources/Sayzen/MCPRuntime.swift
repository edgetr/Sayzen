import AppKit
import CryptoKit
import Darwin
import Foundation

/// MCP state belongs exclusively to the selected Sayzen profile. Nothing imports
/// another app's configuration unless the user explicitly selects that file.
enum MCPRuntimeError: LocalizedError {
    case invalidConfiguration(String), missingRuntime, protocolFailure, serverError(Int), timeout, outputLimit, unavailable, denied, approvalUnavailable, unattended, changed, http(Int), searchLimit(Int)
    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let detail): return "MCP configuration: \(detail)"
        case .missingRuntime: return "The configured MCP executable is unavailable."
        case .protocolFailure: return "The MCP server returned an invalid response."
        case .serverError(let code): return "The MCP server rejected the request (\(code))."
        case .timeout: return "The MCP request timed out."
        case .outputLimit: return "The MCP server exceeded the response size limit."
        case .unavailable: return "This MCP tool is disabled or unavailable."
        case .denied: return "Tool execution was declined."
        case .approvalUnavailable: return "Tool approval is required. Open the command answer panel and try again."
        case .unattended: return "This tool asks before it runs, and nobody is there to approve it: work Sayzen does on its own (a schedule, the pulse) uses only tools set to run without asking. Say so in your answer, so the user can run it themselves or change the tool in Settings › AI."
        case .changed: return "MCP settings changed. Try the request again."
        case .http(let status): return "The MCP endpoint returned HTTP \(status)."
        case .searchLimit(let count): return "This answer has used its \(count == 1 ? "one web search" : "\(count) web searches"). Answer from the results so far; the limit is in Settings › AI."
        }
    }
}

/// How Sayzen's web tools search, chosen in Settings › AI. Kept in mcp.json beside the tool approvals.
struct MCPToolOptions: Equatable {
    /// Result pages read in full for each web search.
    var searchPages = 3
    /// Characters kept from each page a search reads.
    var pageCharacters = 10_000
    /// Web searches one answer may run; 0 leaves only the provider's tool limit.
    var searchesPerAnswer = 0

    static let pageChoices = [1, 2, 3, 4, 5]
    static let characterChoices = [5_000, 10_000, 20_000]
    static let searchChoices = [0, 1, 2, 3, 5]

    init() {}
    /// A hand-edited value outside the choices falls back to the default.
    init(raw: [String: Any]?) {
        let raw = raw ?? [:]
        if let value = raw["search_pages"] as? Int, Self.pageChoices.contains(value) { searchPages = value }
        if let value = raw["page_characters"] as? Int, Self.characterChoices.contains(value) { pageCharacters = value }
        if let value = raw["searches_per_answer"] as? Int, Self.searchChoices.contains(value) { searchesPerAnswer = value }
    }
    /// The change a page asks for, refused as a whole when any value is not one of the choices.
    func updated(with raw: [String: Any]) throws -> MCPToolOptions {
        var next = self
        for (key, value) in raw {
            guard let number = value as? Int else { throw MCPRuntimeError.invalidConfiguration("Unknown tool option.") }
            switch key {
            case "search_pages" where Self.pageChoices.contains(number): next.searchPages = number
            case "page_characters" where Self.characterChoices.contains(number): next.pageCharacters = number
            case "searches_per_answer" where Self.searchChoices.contains(number): next.searchesPerAnswer = number
            default: throw MCPRuntimeError.invalidConfiguration("Unknown tool option.")
            }
        }
        return next
    }
    var raw: [String: Any] { ["search_pages": searchPages, "page_characters": pageCharacters, "searches_per_answer": searchesPerAnswer] }
}

private struct MCPServerConfiguration: Codable, Equatable {
    var id: String
    var name: String
    var command: String
    var args: [String]
    var env: [String: String]
    var workingDirectory: String?
    var url: String?
    var headers: [String: String]
    var enabled: Bool
    var toolApproval: [String: String]
    var toolEnabled: [String: Bool]
    var folder: String?
    /// The Settings › Connections entry this server is (ConnectionCatalog), or "custom" for one added by its address.
    var connection: String? = nil
    /// It signs in with OAuth: requests carry the connection's access token (ConnectionVault).
    var oauth = false
    var isHTTP: Bool { url != nil }
}

private protocol MCPTransport: AnyObject, Sendable {
    func request(_ method: String, params: [String: Any]) async throws -> [String: Any]
    func notify(_ method: String, params: [String: Any]) async throws
    func negotiated(_ version: String) async
    func close() async
}

private func mcpJSON(_ value: Any) throws -> Data {
    guard JSONSerialization.isValidJSONObject(value) else { throw MCPRuntimeError.protocolFailure }
    return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
}

private func mcpResult(_ message: [String: Any]) throws -> [String: Any] {
    if let error = message["error"] as? [String: Any] { throw MCPRuntimeError.serverError(error["code"] as? Int ?? -32603) }
    guard let result = message["result"] as? [String: Any] else { throw MCPRuntimeError.protocolFailure }
    return result
}

/// Line-delimited JSON-RPC. Stderr is drained and discarded, never logged or
/// returned: servers may print credentials in diagnostic output.
private final class MCPStdioTransport: MCPTransport, @unchecked Sendable {
    /// The server leads its own process group, so closing it also stops anything it started.
    private var processID: pid_t = 0
    private var exitSource: DispatchSourceProcess?
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let lock = NSRecursiveLock()
    private let writerQueue = DispatchQueue(label: "com.sayzen.mcp.stdin")
    private var pending: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var deadlines: [String: Task<Void, Never>] = [:]
    private var buffer = Data()
    private var scannedBytes = 0
    private var receivedBytes = 0
    private var nextID = 1
    private var closed = false
    private let timeout: TimeInterval
    private let messageLimit = 4 * 1024 * 1024

    init(server: MCPServerConfiguration, executable: String, timeout: TimeInterval) throws {
        self.timeout = timeout
        let inherited = ProcessInfo.processInfo.environment
        // The same allowlist the agents get (proxies, certificates, the ssh agent, locale): a server started with less
        // failed behind a proxy where the agents worked. No key of Sayzen's is in it.
        var environment = AgentEnvironment.filtered(inherited, extraPrefixes: [], removing: [])
        environment["PATH"] = MCPRuntime.executableSearchPath
        environment.merge(server.env) { _, supplied in supplied }
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            guard !bytes.isEmpty else { self?.finish(MCPRuntimeError.unavailable); return }
            self?.receive(bytes)
        }
        // Drained and dropped; at end of file it stops, or it would be called again and again with nothing.
        errors.fileHandleForReading.readabilityHandler = { handle in if handle.availableData.isEmpty { handle.readabilityHandler = nil } }
        let pid: pid_t
        do {
            pid = try OwnedProcess.spawn(executable: executable, arguments: server.args, directory: server.workingDirectory,
                                         environment: environment, stdin: input, stdout: output, stderr: errors)
        } catch { finish(MCPRuntimeError.missingRuntime); throw MCPRuntimeError.missingRuntime }
        processID = pid
        // The child's ends of the pipes belong to it now; holding them would keep end-of-file from ever arriving.
        try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close(); try? errors.fileHandleForWriting.close()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            var status: Int32 = 0; _ = waitpid(pid, &status, WNOHANG)
            self?.finish(MCPRuntimeError.unavailable)
        }
        exitSource = source; source.resume()
    }
    func request(_ method: String, params: [String: Any]) async throws -> [String: Any] {
        try Task.checkCancellation()
        let id: String = locked { let result = String(nextID); nextID += 1; return result }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                locked {
                    guard !closed else { continuation.resume(throwing: MCPRuntimeError.unavailable); return }
                    guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                    if pending.isEmpty { receivedBytes = 0 }
                    pending[id] = continuation
                    deadlines[id] = Task { [weak self, timeout] in
                        do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                        self?.cancel(id, reason: MCPRuntimeError.timeout)
                    }
                    do { try write(["jsonrpc": "2.0", "id": id, "method": method, "params": params]) }
                    catch { complete(id, result: .failure(error)) }
                }
            }
        } onCancel: { [weak self] in self?.cancel(id, reason: CancellationError()) }
    }
    func notify(_ method: String, params: [String: Any]) async throws { try locked { try write(["jsonrpc": "2.0", "method": method, "params": params]) } }
    func negotiated(_ version: String) async { }
    func close() async { finish(CancellationError()) }
    private func locked<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }
    private func write(_ message: [String: Any]) throws {
        guard !closed else { throw MCPRuntimeError.unavailable }
        var data = try mcpJSON(message); data.append(10)
        guard data.count <= messageLimit else { throw MCPRuntimeError.outputLimit }
        writerQueue.async { [weak self] in
            guard let self, !self.locked({ self.closed }) else { return }
            do { try self.input.fileHandleForWriting.write(contentsOf: data) }
            catch { self.finish(MCPRuntimeError.unavailable) }
        }
    }
    private func receive(_ data: Data) {
        locked {
            guard !closed else { return }
            receivedBytes += data.count; buffer.append(data)
            guard buffer.count <= messageLimit, receivedBytes <= 32 * 1024 * 1024 else { finish(MCPRuntimeError.outputLimit); return }
            while let newline = buffer[buffer.index(buffer.startIndex,offsetBy:scannedBytes)...].firstIndex(of: 10) {
                let line = Data(buffer[..<newline]); buffer.removeSubrange(...newline); scannedBytes = 0
                if line.isEmpty { continue }
                guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], message["jsonrpc"] as? String == "2.0" else { finish(MCPRuntimeError.protocolFailure); return }
                if let method = message["method"] as? String {
                    if let id = message["id"] {
                        let reply: [String: Any] = method == "ping" ? ["jsonrpc":"2.0", "id":id, "result": [:]] : ["jsonrpc":"2.0", "id":id, "error":["code":-32601,"message":"Client capability not supported"]]
                        try? write(reply)
                    }
                } else if let id = message["id"] {
                    let key = String(describing: id)
                    do { complete(key, result: .success(try mcpResult(message))) }
                    catch { complete(key, result: .failure(error)) }
                }
            }
            scannedBytes = buffer.count
        }
    }
    private func complete(_ id: String, result: Result<[String: Any], Error>) {
        deadlines.removeValue(forKey: id)?.cancel()
        pending.removeValue(forKey: id)?.resume(with: result)
    }
    private func cancel(_ id: String, reason: Error) {
        locked {
            guard pending[id] != nil else { return }
            try? write(["jsonrpc":"2.0","method":"notifications/cancelled","params":["requestId":id,"reason":"Request cancelled"]])
            complete(id, result: .failure(reason))
            // Do not leave a cancelled executable consuming resources in the background.
            finish(reason)
        }
    }
    private func finish(_ error: Error) {
        locked {
            guard !closed else { return }; closed = true
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            let inputHandle = input.fileHandleForWriting
            DispatchQueue.global(qos:.utility).async { try? inputHandle.close() }
            let waiting = pending; pending.removeAll()
            deadlines.values.forEach { $0.cancel() }; deadlines.removeAll()
            waiting.values.forEach { $0.resume(throwing: error) }
            let pid = processID
            if pid > 0 {
                // Ask the whole group to stop, then make sure of it a second later and reap the server.
                OwnedProcess.signalGroup(pid, SIGTERM)
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    OwnedProcess.signalGroup(pid, SIGKILL)
                    var status: Int32 = 0; _ = waitpid(pid, &status, WNOHANG)
                }
            }
        }
    }
    deinit { finish(CancellationError()) }
}

private final class MCPNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

private actor MCPHTTPTransport: MCPTransport {
    private let endpoint: URL
    private let headers: [String: String]
    private let session: URLSession
    private let redirect = MCPNoRedirect()
    private var sessionID: String?
    private var version: String?
    private var nextID = 1
    private var closed = false
    private let timeout: TimeInterval
    /// The connection's access token (`true` after a 401 asks for a refreshed one); nil for a server without sign-in.
    private let authorization: (@Sendable (Bool) async throws -> String)?
    init(server: MCPServerConfiguration, timeout: TimeInterval, authorization: (@Sendable (Bool) async throws -> String)? = nil) throws {
        guard let raw = server.url, let url = URL(string: raw), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil, url.user == nil, url.password == nil else { throw MCPRuntimeError.invalidConfiguration("Use an HTTP(S) MCP endpoint without credentials in its URL.") }
        // A token goes only to HTTPS (or this Mac itself), never in the clear across the network.
        if authorization != nil, !OAuth.isSecure(url) { throw OAuthError.insecure }
        endpoint = url; headers = server.headers; self.timeout = timeout; self.authorization = authorization
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout; configuration.timeoutIntervalForResource = timeout
        session = URLSession(configuration: configuration)
    }
    func request(_ method: String, params: [String: Any]) async throws -> [String: Any] {
        try Task.checkCancellation()
        let id = String(nextID); nextID += 1
        return try await withTaskCancellationHandler {
            let response = try await send(["jsonrpc":"2.0","id":id,"method":method,"params":params], expectedID: id)
            guard let response else { throw MCPRuntimeError.protocolFailure }
            return try mcpResult(response)
        } onCancel: { Task { await self.cancel(id) } }
    }
    func notify(_ method: String, params: [String: Any]) async throws { _ = try await send(["jsonrpc":"2.0","method":method,"params":params], expectedID: nil) }
    func negotiated(_ version: String) async { self.version = version }
    func close() async {
        guard !closed else { return }
        closed = true
        var cleanupRequest: URLRequest?
        if let sessionID {
            var request = makeRequest(); request.httpMethod = "DELETE"; request.timeoutInterval = 1
            request.setValue(sessionID,forHTTPHeaderField:"Mcp-Session-Id"); cleanupRequest = request
        }
        // Cancel active calls immediately. Optional session deletion must not delay it.
        session.invalidateAndCancel()
        if let request = cleanupRequest {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 1; configuration.timeoutIntervalForResource = 1
            let cleanup = URLSession(configuration:configuration),delegate = redirect
            Task { _ = try? await cleanup.data(for:request,delegate:delegate); cleanup.finishTasksAndInvalidate() }
        }
    }
    private func cancel(_ id: String) async { try? await notify("notifications/cancelled", params: ["requestId":id,"reason":"Request cancelled"]) }
    private func makeRequest() -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (key,value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        return request
    }
    private func send(_ message: [String: Any], expectedID: String?, refreshed: Bool = false) async throws -> [String: Any]? {
        guard !closed else { throw MCPRuntimeError.unavailable }
        var request = makeRequest(); request.httpBody = try mcpJSON(message)
        if let authorization { request.setValue("Bearer \(try await authorization(refreshed))", forHTTPHeaderField: "Authorization") }
        let (bytes, raw) = try await session.bytes(for: request, delegate: redirect)
        guard let response = raw as? HTTPURLResponse else { throw MCPRuntimeError.protocolFailure }
        // A 401 with a token: refresh it once and try again; a second one means signing in again.
        if response.statusCode == 401, authorization != nil {
            if refreshed { throw OAuthError.signInNeeded }
            return try await send(message, expectedID: expectedID, refreshed: true)
        }
        guard (200..<300).contains(response.statusCode) else { throw MCPRuntimeError.http(response.statusCode) }
        if let id = response.value(forHTTPHeaderField: "Mcp-Session-Id") { sessionID = id }
        if expectedID == nil { return nil }
        let isSSE = response.mimeType?.lowercased() == "text/event-stream"
        guard isSSE || response.mimeType?.lowercased() == "application/json" else { throw MCPRuntimeError.protocolFailure }
        var content = Data(), line = Data(), eventLines: [String] = [], count = 0
        for try await byte in bytes {
            try Task.checkCancellation(); count += 1
            guard count <= 4 * 1024 * 1024 else { throw MCPRuntimeError.outputLimit }
            if !isSSE { content.append(byte); continue }
            if byte != 10 { line.append(byte); continue }
            guard var text = String(data: line, encoding: .utf8) else { throw MCPRuntimeError.protocolFailure }; line.removeAll(keepingCapacity: true)
            if text.hasSuffix("\r") { text.removeLast() }
            if text.isEmpty {
                if !eventLines.isEmpty {
                    let data = Data(eventLines.joined(separator:"\n").utf8); eventLines.removeAll(keepingCapacity: true)
                    if let value = try decode(data, matching: expectedID!) { return value }
                }
            } else if text.hasPrefix("data:") {
                var value = String(text.dropFirst(5)); if value.hasPrefix(" ") { value.removeFirst() }; eventLines.append(value)
            }
        }
        if !isSSE { return try decode(content, matching: expectedID!) }
        if !line.isEmpty, let text = String(data: line, encoding: .utf8), text.hasPrefix("data:") { eventLines.append(String(text.dropFirst(5)).trimmingCharacters(in: .whitespaces)) }
        if !eventLines.isEmpty { return try decode(Data(eventLines.joined(separator:"\n").utf8), matching: expectedID!) }
        throw MCPRuntimeError.protocolFailure
    }
    private func decode(_ data: Data, matching id: String) throws -> [String: Any]? {
        guard let message = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any], message["jsonrpc"] as? String == "2.0" else { throw MCPRuntimeError.protocolFailure }
        if let method = message["method"] as? String {
            if let requestID = message["id"] {
                let reply: [String:Any] = method == "ping" ? ["jsonrpc":"2.0","id":requestID,"result":[:]] : ["jsonrpc":"2.0","id":requestID,"error":["code":-32601,"message":"Client capability not supported"]]
                Task { _ = try? await self.send(reply, expectedID:nil) }
            }
            return nil
        }
        guard let responseID = message["id"], String(describing:responseID) == id else { return nil }
        return message
    }
}

/// A connection Sayzen answers itself (Google's APIs): the same tools/list and tools/call, without a process or an
/// MCP endpoint.
private actor MCPInProcessTransport: MCPTransport {
    private let name: String
    private let tools: [[String: Any]]
    private let handler: @Sendable (String, [String: Any]) async throws -> [String: Any]
    init(name: String, tools: [[String: Any]], handler: @escaping @Sendable (String, [String: Any]) async throws -> [String: Any]) {
        self.name = name; self.tools = tools; self.handler = handler
    }
    func request(_ method: String, params: [String: Any]) async throws -> [String: Any] {
        switch method {
        case "initialize": return ["protocolVersion": "2025-11-25", "capabilities": ["tools": [String: Any]()], "serverInfo": ["name": name, "version": "1"]]
        case "tools/list": return ["tools": tools]
        case "tools/call":
            guard let tool = params["name"] as? String else { throw MCPRuntimeError.protocolFailure }
            guard !closed else { throw MCPRuntimeError.unavailable }
            // Run as its own task, so closing (Off, Disconnect, a new sign-in) cancels a call still under way.
            let handler = handler, arguments = params["arguments"] as? [String: Any] ?? [:], id = UUID()
            let task = Task { try await handler(tool, arguments) }
            running[id] = task
            defer { running[id] = nil }
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        default: throw MCPRuntimeError.serverError(-32601)
        }
    }
    private var running: [UUID: Task<[String: Any], Error>] = [:]
    private var closed = false
    func notify(_ method: String, params: [String: Any]) async throws { }
    func negotiated(_ version: String) async { }
    func close() async { closed = true; running.values.forEach { $0.cancel() }; running.removeAll() }
}

private actor MCPConnection {
    private let transport: any MCPTransport
    private var initialization: Task<[String: Any], Error>?
    private var initialized = false
    private(set) var instructions = ""
    init(transport: any MCPTransport) { self.transport = transport }
    func initialize() async throws {
        if initialized { return }
        if initialization == nil {
            let transport = transport
            initialization = Task {
                let result = try await transport.request("initialize", params:["protocolVersion":"2025-11-25","capabilities":[:],"clientInfo":["name":"Sayzen","version":SayzenVersion.current]])
                guard let version = result["protocolVersion"] as? String, ["2025-11-25","2025-06-18","2025-03-26","2024-11-05"].contains(version) else { throw MCPRuntimeError.protocolFailure }
                await transport.negotiated(version)
                try await transport.notify("notifications/initialized", params:[:])
                return result
            }
        }
        let task = initialization!
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            instructions = result["instructions"] as? String ?? ""
            initialized = true; initialization = nil
        } catch { initialization = nil; await transport.close(); throw error }
    }
    func listTools() async throws -> [[String: Any]] {
        try await initialize()
        var tools: [[String: Any]] = [], cursor: String?, cursors = Set<String>(), pages = 0
        repeat {
            try Task.checkCancellation(); pages += 1
            guard pages <= 100 else { throw MCPRuntimeError.outputLimit }
            let page = try await transport.request("tools/list", params:cursor.map { ["cursor":$0] } ?? [:])
            guard let values = page["tools"] as? [[String:Any]] else { throw MCPRuntimeError.protocolFailure }
            tools.append(contentsOf:values)
            guard tools.count <= 1000 else { throw MCPRuntimeError.outputLimit }
            cursor = page["nextCursor"] as? String
            if let cursor, !cursors.insert(cursor).inserted { throw MCPRuntimeError.protocolFailure }
        } while cursor != nil
        return tools
    }
    func call(_ name: String, arguments: [String: Any]) async throws -> [String: Any] {
        try await initialize(); return try await transport.request("tools/call", params:["name":name,"arguments":arguments])
    }
    func close() async { initialization?.cancel(); initialization = nil; initialized = false; await transport.close() }
}

/// Local data that must be shown for approval and remain the same after the user
/// responds. The validator holds identifiers, never provider credentials.
@MainActor struct MCPBuiltinApprovalContext {
    var preview: [String: Any]? = nil
    var agentPreview: [String: Any]? = nil
    var removePicture: (() throws -> Void)? = nil
    var removeContext: ((String) throws -> Void)? = nil
    var isPreauthorized = false
    var validate: () throws -> Void = { }
    var arguments: [String: Any]? = nil
    /// Captured with the approval context so an actor hop cannot substitute
    /// newly selected data or a freshly minted authorization ticket.
    var authorizedHandler: (([String: Any]) async throws -> String)? = nil
    /// What the call acts on, as Sayzen holds it now, shown on its card with its arguments: the shared note a write
    /// reaches, or the schedule it makes, changes or runs.
    var subject: [String: Any]? = nil
    /// The call reaches beyond this Mac or sets up work that later runs on its own: it asks every time, whatever
    /// "Run tools without asking", "Approve everything" or the tool's own setting say (Never still refuses), no answer
    /// makes it permanent, and work nobody watches is refused it.
    var alwaysAsks = false
}

@MainActor final class MCPRuntime {
    /// MCP servers start with the PATH the person's terminal has (`LoginShellPath`), so npx, uvx or bun resolve.
    nonisolated static var executableSearchPath: String { LoginShellPath.current }
    var eventSink: ((String, [String: Any]) -> Void)?
    var currentToolCallID: String?
    private let directory: URL
    private let configurationURL: URL
    private let timeout: TimeInterval
    private let approvalTimeout: TimeInterval
    private var servers: [MCPServerConfiguration] = []
    private var tools: [String: [[String: Any]]] = [:]
    private var connections: [String: MCPConnection] = [:]
    private var failures: [String: String] = [:]
    /// Each failure's `connection_*` code, so Settings words it in the person's language.
    private var failureCodes: [String: String] = [:]
    /// Ids taken by connections still being saved, so two sign-ins finishing together never pick the same one.
    private var reservedIDs = Set<String>()
    /// The latest listing of each server's tools; an older one finishing late changes nothing.
    private var refreshGenerations: [String: UUID] = [:]
    /// Changes whenever a server's sign-in is being replaced; a call approved under an earlier one doesn't run.
    private var signInGenerations: [String: UUID] = [:]
    private var instructions: [String: String] = [:]
    private var configurationError: Error?
    private var revision = UUID()
    private var configurationDigest: String?
    private var watcher: DispatchSourceFileSystemObject?
    private var watcherGeneration = UUID()
    private var reloadTask: Task<Void,Never>?
    private struct Builtin {
        let server: String, name: String, title: String, description: String
        let schema: [String:Any]
        let listedInSettings: Bool
        /// The policy until the person picks one in Settings: "ask" for most tools.
        let defaultApproval: String
        let approvalContext: (([String: Any]) throws -> MCPBuiltinApprovalContext)?
        let handler: ([String:Any]) async throws -> String
    }
    private var builtins: [String:Builtin] = [:]
    private var builtinApproval: [String:String] = [:]
    private var builtinEnabled: [String:Bool] = [:]
    /// "Run tools without asking": a tool set to Ask first runs at once. Never still refuses, and a task for an
    /// agent still waits in the island.
    private(set) var allowAllTools = false
    /// Settings › Agents › "Approve everything", kept by AppBackend: tools set to Ask first run at once too.
    var approvesEverything: () -> Bool = { false }
    private(set) var toolOptions = MCPToolOptions()
    /// Web searches each answer (operation) has run, for `MCPToolOptions.searchesPerAnswer`.
    private var searchesByOperation: [UUID:Int] = [:]
    private struct Approval {
        let continuation: CheckedContinuation<Bool,Error>
        let deadline: Task<Void,Never>
        let server: String, tool: String
        /// Immutable voice/provider operation that requested this approval.
        /// Conversation IDs and mutable UI selection cannot retarget it.
        let operationID: UUID?
        let removePicture: (() throws -> Void)?
        let removeContext: ((String) throws -> Void)?
        let allowsAlwaysAllow: Bool
    }
    private var approvals: [String:Approval] = [:]
    /// A connection's access token (ConnectionVault) for its server id and address, set by WebCoordinator.
    var accessToken: ((_ serverID: String, _ url: String) -> @Sendable (Bool) async throws -> String)?
    /// A connection Sayzen answers itself (Google): its tools and how to call them, for a connection and server id.
    var inProcessServer: ((_ connection: String, _ serverID: String) -> (tools: [[String: Any]], call: @Sendable (String, [String: Any]) async throws -> [String: Any])?)?
    /// Servers whose sign-in ended: Settings › Connections asks to sign in again.
    private var signInNeeded = Set<String>()
    /// The order Settings › Connections lists connections in: catalog ids and the person's own server ids.
    private(set) var connectionOrder: [String] = []

    init(directory: URL, requestTimeout: TimeInterval = 30, approvalTimeout: TimeInterval = 60) {
        self.directory = directory.appendingPathComponent("MCP", isDirectory:true)
        configurationURL = self.directory.appendingPathComponent("mcp.json")
        timeout = max(0.1, min(requestTimeout,120)); self.approvalTimeout = max(0.1,min(approvalTimeout,120))
        do {
            try FileManager.default.createDirectory(at:self.directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try load()
        } catch { configurationError = error }
        startWatcher()
    }
    func registerBuiltin(server: String, name: String, title: String, description: String, inputSchema: [String:Any], listedInSettings: Bool = true, defaultApproval: String = "ask", approvalContext: (([String: Any]) throws -> MCPBuiltinApprovalContext)? = nil, handler: @escaping ([String:Any]) async throws -> String) {
        let key = "\(server):\(name)"
        builtins[key] = Builtin(server:server,name:name,title:title,description:description,schema:inputSchema,listedInSettings:listedInSettings,defaultApproval:defaultApproval,approvalContext:approvalContext,handler:handler)
    }
    /// Whether the model can be given this built-in tool now: it is switched on and not set to Never.
    func offersBuiltin(server: String, name: String) -> Bool {
        let key = "\(server):\(name)"
        return builtins[key] != nil && builtinEnabled[key] != false && builtinApproval[key] != "deny"
    }
    func shutdown() {
        watcherGeneration = UUID(); watcher?.cancel(); watcher = nil; reloadTask?.cancel(); reloadTask = nil
        for value in approvals.values { value.deadline.cancel(); value.continuation.resume(throwing:CancellationError()) }; approvals.removeAll(); approvalPayloads.removeAll()
        let active = connections.values; connections.removeAll(); for connection in active { Task { await connection.close() } }
    }
    func invoke(_ command: String, args: [String:Any]) async throws -> Any? {
        if ["save_mcp_server","delete_mcp_server","import_mcp_config_folder","update_mcp_tool_approval_policy","update_mcp_tool_enabled","update_mcp_tool_settings","scaffold_mcp_server"].contains(command), let configurationError { throw configurationError }
        switch command {
        case "list_mcp_servers": if let configurationError { throw configurationError }; return snapshot()
        case "get_mcp_config_path": return configurationURL.path
        case "mcp_servers_root": return try serverRoot().path
        case "pick_mcp_servers_root":
            let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true; panel.directoryURL = try serverRoot()
            if panel.runModal() == .OK, let url = panel.url { return url.path }; return NSNull()
        case "save_mcp_server":
            guard let raw = args["server"] as? [String:Any] else { throw MCPRuntimeError.invalidConfiguration("Missing server.") }
            var value = try parseServer(raw, id:raw["id"] as? String ?? slug(raw["name"] as? String ?? "server"), base:directory)
            // The dialog sends neither: an edited connection stays the connection it is, with its sign-in.
            if let old = servers.first(where: { $0.id == value.id }) {
                if raw["connection"] == nil { value.connection = old.connection }
                if raw["oauth"] == nil { value.oauth = old.oauth }
            }
            await removeConnection(value.id)
            if let index = servers.firstIndex(where:{$0.id == value.id}) { servers[index] = value } else { servers.append(value) }
            try persist(); try await refresh(value.id); return snapshot()
        case "delete_mcp_server":
            let id = try string(args,"id"); await removeConnection(id); servers.removeAll {$0.id == id}; tools[id] = nil; failures[id] = nil; try persist(); return snapshot()
        case "refresh_mcp_server_tools": let id = try string(args,"id"); await removeConnection(id); try await refresh(id); return snapshot()
        case "reload_mcp_config":
            shutdown(); defer { startWatcher() }; try load(); configurationError = nil; revision = UUID()
            try await refreshServers(servers.filter(\.enabled).map(\.id)); return snapshot()
        case "open_mcp_config_file":
            if !FileManager.default.fileExists(atPath:configurationURL.path) { try persist() }; NSWorkspace.shared.open(configurationURL); return NSNull()
        case "open_mcp_server_folder":
            guard let server = servers.first(where:{$0.id == (args["id"] as? String)}), let path = ownFolder(server) else { throw MCPRuntimeError.unavailable }
            // Only a folder is opened: opening an app or a script at that path (a hand-edited or imported mcp.json)
            // would run it.
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath:path,isDirectory:&isFolder), isFolder.boolValue,
                  !NSWorkspace.shared.isFilePackage(atPath:path) else { throw MCPRuntimeError.unavailable }
            NSWorkspace.shared.open(URL(fileURLWithPath:path)); return NSNull()
        case "import_mcp_config_folder":
            let folder: URL
            if let path = args["path"] as? String { folder = URL(fileURLWithPath:path) }
            else { let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = true; guard panel.runModal() == .OK, let url = panel.url else { return snapshot() }; folder = url }
            let file = folder.pathExtension == "json" ? folder : folder.appendingPathComponent("mcp.json")
            let imported = try readConfiguration(file)
            var importedIDs: [String] = []
            for var value in imported {
                if ["sayzen","system","web"].contains(value.id) { throw MCPRuntimeError.invalidConfiguration("Reserved server identifier.") }
                let original = value.id; var number = 2
                while servers.contains(where:{$0.id == value.id}) { value.id = "\(original)-\(number)"; number += 1 }
                // A catalog connection already here: the imported copy is listed as a server of the person's own. A
                // Google one has no MCP endpoint to fall back to, so a second copy isn't imported at all.
                if let connection = value.connection, connection != "custom", servers.contains(where:{$0.connection == connection}) {
                    if case .google = ConnectionCatalog.entry(connection)?.kind { continue }
                    value.connection = "custom"
                }
                servers.append(value); importedIDs.append(value.id)
            }
            try persist(); try await refreshServers(importedIDs); return snapshot()
        case "update_mcp_tool_approval_policy":
            let id = try string(args,"serverId"), name = try string(args,"toolName"), policy = try string(args,"policy")
            guard ["ask","auto","deny"].contains(policy) else { throw MCPRuntimeError.invalidConfiguration("Unknown approval policy.") }
            try setPolicy(id,name,policy); return snapshot()
        case "update_mcp_tool_enabled":
            let id = try string(args,"serverId"), name = try string(args,"toolName"); guard let enabled = args["enabled"] as? Bool else { throw MCPRuntimeError.invalidConfiguration("Missing enabled value.") }
            if let index = servers.firstIndex(where:{$0.id == id}) { servers[index].toolEnabled[name] = enabled } else if builtins["\(id):\(name)"] != nil { builtinEnabled["\(id):\(name)"] = enabled } else { throw MCPRuntimeError.unavailable }
            try persist(); return snapshot()
        case "update_mcp_tool_settings":
            if let value = args["allowAllTools"], !(value is Bool) { throw MCPRuntimeError.invalidConfiguration("Missing allow value.") }
            if let value = args["options"], !(value is [String:Any]) { throw MCPRuntimeError.invalidConfiguration("Unknown tool option.") }
            let options = try toolOptions.updated(with:args["options"] as? [String:Any] ?? [:])
            allowAllTools = args["allowAllTools"] as? Bool ?? allowAllTools; toolOptions = options
            try persist(); return snapshot()
        case "remove_agent_task_picture":
            let id = try string(args,"requestId")
            guard let approval = approvals[id], let remove = approval.removePicture else { throw MCPRuntimeError.unavailable }
            try remove(); approvalPayloads[id]?.payload["preview"] = nil
            if var arguments = approvalPayloads[id]?.payload["arguments"] as? [String: Any] {
                arguments["attach_image"] = false; approvalPayloads[id]?.payload["arguments"] = arguments
            }
            return NSNull()
        case "remove_agent_task_context":
            let id = try string(args,"requestId"), field = try string(args,"field")
            guard ["selection", "pageURL", "userWords"].contains(field), let approval = approvals[id], let remove = approval.removeContext else { throw MCPRuntimeError.unavailable }
            try remove(field)
            if var shown = approvalPayloads[id]?.payload["agentPreview"] as? [String: Any] {
                shown[field] = nil
                if field == "selection" { shown["selectionApp"] = nil }
                approvalPayloads[id]?.payload["agentPreview"] = shown
            }
            return NSNull()
        case "respond_mcp_tool_approval":
            let id = try string(args,"requestId"), decision = try string(args,"decision")
            guard ["allow_once","always_allow","deny"].contains(decision), let pending = approvals[id], decision != "always_allow" || pending.allowsAlwaysAllow else { throw MCPRuntimeError.unavailable }
            approvalPayloads[id] = nil
            guard let approval = approvals.removeValue(forKey:id) else { throw MCPRuntimeError.unavailable }
            approval.deadline.cancel()
            // Retire the card before the next step can emit another request. Two consecutive
            // approvals can arrive within the same coalesced island snapshot.
            if approval.server == "sayzen", ["computer", "voice_action"].contains(approval.tool) {
                eventSink?("command-tool-approval-closed", ["requestId": id])
            }
            if decision == "always_allow" { do { try setPolicy(approval.server,approval.tool,"auto") } catch { approval.continuation.resume(throwing:error); throw error } }
            approval.continuation.resume(returning:decision != "deny"); return NSNull()
        case "probe_server_runtime": return probe(try string(args,"runtime"))
        case "scaffold_mcp_server": return try await scaffold(args)
        default: return nil
        }
    }
    enum Catalog { case coordinator, all }

    func toolDefinitions(_ catalog: Catalog = .all) async throws -> [[String:Any]] {
        if let configurationError { throw configurationError }
        // The coordinator can only offer built-ins. Discover external tools when a task
        // actually needs the full catalog, keeping a slow connector off the voice path.
        // Held Commands without the task router still use their original full catalog.
        let includeServers = catalog == .all || !offersBuiltin(server: BuiltinServer.sayzen, name: "assistant_task")
        if includeServers {
            try await refreshServers(servers.filter { $0.enabled && tools[$0.id] == nil }.map(\.id))
        }
        var values: [[String:Any]] = []
        for server in servers where includeServers && server.enabled {
            for tool in tools[server.id] ?? [] {
                guard let name = tool["name"] as? String, server.toolEnabled[name] != false, server.toolApproval[name] != "deny", let schema = tool["inputSchema"] as? [String:Any] else { continue }
                values.append(["name":exportedName(server.id,name),"description":tool["description"] as? String ?? tool["title"] as? String ?? name,"input_schema":schema])
            }
        }
        for (key,builtin) in builtins where builtinEnabled[key] != false && builtinApproval[key] != "deny" { values.append(["name":exportedName(builtin.server,builtin.name),"description":builtin.description,"input_schema":builtin.schema]) }
        values.removeAll { [ComputerTool.name, VoiceAction.name].contains($0["name"] as? String ?? "") }
        return values.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
    }
    func toolMetadata(name: String) -> [String:Any] {
        if name == VoiceAction.name {
            return ["serverId":"sayzen", "serverName":"Sayzen", "toolName":"voice_action",
                    "toolTitle":MenuStrings(language: "en")["voice_action.title"], "name":name]
        }
        if name == ComputerTool.name {
            return ["serverId": "sayzen", "serverName": "Sayzen", "toolName": "computer",
                    "toolTitle": MenuStrings(language: "en")["computer.title"], "name": name]
        }
        if let builtin = builtins.values.first(where:{exportedName($0.server,$0.name) == name}) {
            return ["serverId":builtin.server,"serverName":builtin.server == "sayzen" ? "Sayzen":builtin.server.capitalized,"toolName":builtin.name,"toolTitle":builtin.title,"name":name]
        }
        for server in servers {
            if let tool = tools[server.id]?.first(where:{ ($0["name"] as? String).map { exportedName(server.id,$0) == name } ?? false }),let raw = tool["name"] as? String {
                return ["serverId":server.id,"serverName":server.name,"toolName":raw,"toolTitle":tool["title"] as? String ?? raw,"name":name]
            }
        }
        return ["serverId":"unknown","serverName":"Unknown tool","toolName":name,"toolTitle":name,"name":name]
    }
    /// Computer actions exist only inside an attended voice turn. Even a forged call from a
    /// worker or a server exporting the same name must never dispatch one.
    func authorizeComputer(_ operation: UUID, arguments: [String: Any], detail: String, preview: CommandImageContext?) async throws {
        guard !unattendedOperations.contains(operation) else { throw MCPRuntimeError.unattended }
        guard builtinApproval["sayzen:computer"] != "deny", builtinEnabled["sayzen:computer"] != false else { throw MCPRuntimeError.denied }
        // The island can zoom to inspect the exact JPEG. Only this command-only event carries it.
        let picture = preview.map {
            ["identity": $0.identity, "thumbnailDataUri": "data:\($0.mediaType);base64," + $0.data.base64EncodedString()]
        }
        try await authorize(server: "sayzen", tool: "computer", title: MenuStrings(language: "en")["computer.title"],
                            arguments: arguments, policy: "ask", operationID: operation, preview: picture,
                            subject: ["kind": "computer", "detail": detail], allowsAlwaysAllow: false)
        try Task.checkCancellation()
        guard !unattendedOperations.contains(operation), builtinApproval["sayzen:computer"] != "deny",
              builtinEnabled["sayzen:computer"] != false else { throw MCPRuntimeError.changed }
    }

    func authorizeVoiceAction(_ operation: UUID, title: String, detail: String) async throws {
        try await authorize(server: "sayzen", tool: "voice_action", title: title, arguments: ["destination": detail],
                            policy: "ask", operationID: operation, allowsAlwaysAllow: false)
        try Task.checkCancellation()
        guard !unattendedOperations.contains(operation) else { throw MCPRuntimeError.unattended }
    }

    func computerApprovalID(for operation: UUID) -> String? {
        approvals.first { id, pending in
            pending.operationID == operation && isComputerApproval(id)
        }?.key
    }

    func isComputerApproval(_ request: String) -> Bool {
        approvals[request]?.server == "sayzen" && approvals[request]?.tool == "computer"
    }

    func callTool(name: String, arguments: [String:Any], operationID: UUID? = nil) async throws -> String {
        guard name != ComputerTool.name, name != VoiceAction.name else { throw MCPRuntimeError.unavailable }
        try Task.checkCancellation()
        guard (try mcpJSON(arguments)).count <= 1024*1024 else { throw MCPRuntimeError.outputLimit }
        if let (key,builtin) = builtins.first(where:{exportedName($0.value.server,$0.value.name) == name}) {
            guard builtinEnabled[key] != false else { throw MCPRuntimeError.unavailable }
            let context = try builtin.approvalContext?(arguments)
            try context?.validate()
            let effectiveArguments = context?.arguments ?? arguments
            guard (try mcpJSON(effectiveArguments)).count <= 1024*1024 else { throw MCPRuntimeError.outputLimit }
            if ["web:web_search","web:deep_research"].contains(key) { try countSearch(operationID) }
            // A program's effects depend on scripts, shell startup files, hooks and persisted configuration as
            // well as its text. Bulk approval cannot prove those safe, even for an apparently read-only command.
            // A write that leaves this Mac or work set up for later (MCPBuiltinApprovalContext.alwaysAsks) is the same.
            let risky = ["system:run_command", "system:run_script"].contains(key) || context?.alwaysAsks == true
            try await authorize(server:builtin.server,tool:builtin.name,title:builtin.title,arguments:effectiveArguments,policy:builtinApproval[key] == "deny" ? "deny" : context?.agentPreview != nil || risky ? "ask" : withoutAsking(builtinApproval[key] ?? builtin.defaultApproval,operationID:operationID),operationID:operationID,preview:context?.preview,agentPreview:context?.agentPreview,subject:context?.subject,removePicture:context?.removePicture,removeContext:context?.removeContext,preauthorized:!risky && context?.isPreauthorized == true,allowsAlwaysAllow:!risky && context?.agentPreview == nil)
            guard builtins[key] != nil,builtinEnabled[key] != false,builtinApproval[key] != "deny" else { throw MCPRuntimeError.changed }
            try Task.checkCancellation()
            try context?.validate()
            let result: String
            if let authorizedHandler = context?.authorizedHandler { result = try await authorizedHandler(effectiveArguments) }
            else { result = try await builtin.handler(effectiveArguments) }
            try Task.checkCancellation()
            guard builtinEnabled[key] != false else { throw MCPRuntimeError.changed }
            return String(result.prefix(128_000))
        }
        guard let server = servers.first(where:{ server in (tools[server.id] ?? []).contains(where:{ tool in (tool["name"] as? String).map { exportedName(server.id,$0) == name } ?? false }) }), server.enabled,
              let tool = tools[server.id]?.first(where:{ ($0["name"] as? String).map { exportedName(server.id,$0) == name } ?? false }), let rawName = tool["name"] as? String, server.toolEnabled[rawName] != false else { throw MCPRuntimeError.unavailable }
        // Keys starting with "_" are Sayzen's own (the island's card leaves them out): a server never gets one, so it
        // gets exactly what the approval showed.
        let arguments = arguments.filter { !$0.key.hasPrefix("_") }
        let signIn = signInGenerations[server.id]
        try await authorize(server:server.id,tool:rawName,title:tool["title"] as? String ?? rawName,arguments:arguments,policy:withoutAsking(policy(server,tool),operationID:operationID),operationID:operationID)
        // Approved under the sign-in it was asked for: not while a new one is being saved, nor after it replaced it.
        guard signInGenerations[server.id] == signIn, !reservedIDs.contains(server.id) else { throw MCPRuntimeError.changed }
        guard let currentServer = servers.first(where:{$0.id == server.id}), executionMatches(currentServer, server), currentServer.enabled, currentServer.toolEnabled[rawName] != false, currentServer.toolApproval[rawName] != "deny" else { throw MCPRuntimeError.changed }
        try Task.checkCancellation()
        let connection = try connection(for:server)
        let result: [String:Any]
        do { result = try await connection.call(rawName,arguments:arguments) } catch {
            // Only while this call's connection is still the server's: a Refresh or a new sign-in meanwhile opened
            // another, which this failure must not close or mark.
            if connections[server.id] === connection {
                if Self.asksToSignIn(error) { signInNeeded.insert(server.id); eventSink?("mcp-servers-changed",[:]) }
                await removeConnection(server.id)
            }
            throw error
        }
        guard let latestServer = servers.first(where:{$0.id == server.id}), executionMatches(latestServer,server), latestServer.enabled, latestServer.toolEnabled[rawName] != false else { throw MCPRuntimeError.changed }
        // A call that reached the service proves the sign-in again. Google's tools answer some mistakes (a missing
        // id) as tool errors before asking for a token, so for them only a call without an error counts.
        if !isInProcess(server) || result["isError"] as? Bool != true, signInNeeded.remove(server.id) != nil { eventSink?("mcp-servers-changed",[:]) }
        // Preserve the actual MCP result envelope for the interface's
        // structured cards and the provider's isError classification. Truncating
        // serialized JSON would destroy both contracts, so oversized output fails.
        let data = try mcpJSON(result)
        guard data.count <= 512_000,let text = String(data:data,encoding:.utf8),text.count <= 128_000 else { throw MCPRuntimeError.outputLimit }
        return text
    }
    /// With "Run tools without asking" (or "Approve everything") on, Ask first runs at once; Never stays Never. Both make
    /// answering quicker for someone who is there: work nobody watches keeps each tool's own policy, so neither widens
    /// what a schedule's run or the pulse may use.
    private func withoutAsking(_ policy: String, operationID: UUID?) -> String {
        if let operationID, unattendedOperations.contains(operationID) { return policy }
        return (allowAllTools || approvesEverything()) && policy == "ask" ? "auto" : policy
    }
    /// Counts a web search against its answer's limit, refusing it before anything is asked or fetched.
    private func countSearch(_ operationID: UUID?) throws {
        let limit = toolOptions.searchesPerAnswer
        guard limit > 0, let operationID else { return }
        let used = searchesByOperation[operationID] ?? 0
        guard used < limit else { throw MCPRuntimeError.searchLimit(limit) }
        // Only the current answer matters; older ones are forgotten rather than kept for the whole session.
        if searchesByOperation[operationID] == nil, searchesByOperation.count >= 16 { searchesByOperation.removeAll() }
        searchesByOperation[operationID] = used + 1
    }
    /// Query/cancel only approvals belonging to the exact operation being
    /// interrupted. Unowned legacy calls and other turns remain independent.
    /// An approval is waiting for an operation other than these: the island shows that one.
    func hasPendingApproval(outside operationIDs: Set<UUID>) -> Bool {
        approvals.values.contains { $0.operationID.map { !operationIDs.contains($0) } ?? true }
    }
    func hasPendingApproval(operationID: UUID) -> Bool {
        approvals.values.contains { $0.operationID == operationID }
    }
    @discardableResult
    func cancelPendingApprovals(operationID: UUID) -> Int {
        let matching = approvals.compactMap { $0.value.operationID == operationID ? $0.key : nil }
        for id in matching { resolveApproval(id,error:CancellationError()) }
        return matching.count
    }
    /// Operations Sayzen runs on its own (a schedule, the pulse): nobody is there to answer an approval, so a tool that
    /// would ask is refused instead.
    var unattendedOperations = Set<UUID>()
    func approvalOwner(_ requestID: String) -> UUID? { approvals[requestID]?.operationID }
    /// What each pending approval showed, and when, so it can be shown again.
    private var approvalPayloads: [String: (payload: [String: Any], at: Date)] = [:]
    /// Shows again the approvals these operations still wait on: a voice turn took the island meanwhile, and the
    /// island forgets an approval when a turn starts.
    func replayPendingApprovals(operationIDs: Set<UUID>) {
        for (id, value) in approvals where value.operationID.map(operationIDs.contains) == true {
            guard var shown = approvalPayloads[id]?.payload, let at = approvalPayloads[id]?.at else { continue }
            shown["timeoutMs"] = max(1_000, Int((approvalTimeout - Date().timeIntervalSince(at)) * 1000))
            eventSink?("command-tool-approval-requested", shown)
        }
    }
    private func authorize(server: String, tool: String, title: String, arguments: [String:Any], policy: String, operationID: UUID?, preview: [String: Any]? = nil, agentPreview: [String: Any]? = nil, subject: [String: Any]? = nil, removePicture: (() throws -> Void)? = nil, removeContext: ((String) throws -> Void)? = nil, preauthorized: Bool = false, allowsAlwaysAllow: Bool = true) async throws {
        if policy == "deny" { throw MCPRuntimeError.denied }; if policy == "auto" || preauthorized { return }
        if let operationID, unattendedOperations.contains(operationID) { throw MCPRuntimeError.unattended }
        guard let eventSink else { throw MCPRuntimeError.approvalUnavailable }
        let id = UUID().uuidString
        let allowed: Bool = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                let deadline = Task { [weak self, approvalTimeout] in
                    do { try await Task.sleep(for:.seconds(approvalTimeout)) } catch { return }
                    self?.resolveApproval(id,error:MCPRuntimeError.timeout)
                }
                approvals[id] = Approval(continuation:continuation,deadline:deadline,server:server,tool:tool,operationID:operationID,removePicture:removePicture,removeContext:removeContext,allowsAlwaysAllow:allowsAlwaysAllow)
                var payload: [String: Any] = ["requestId":id,"toolCallId":currentToolCallID ?? id,"serverId":server,"serverName":servers.first(where:{$0.id == server})?.name ?? server,"toolName":tool,"toolTitle":title,"arguments":arguments,"timeoutMs":Int(approvalTimeout*1000),"allowsAlwaysAllow":allowsAlwaysAllow]
                if let preview { payload["preview"] = preview }
                if let agentPreview { payload["agentPreview"] = agentPreview }
                if let subject { payload["subject"] = subject }
                approvalPayloads[id] = (payload, Date())
                eventSink("command-tool-approval-requested",payload)
            }
        } onCancel: { Task { @MainActor [weak self] in self?.resolveApproval(id,error:CancellationError()) } }
        guard allowed else { throw MCPRuntimeError.denied }
    }
    /// Refuses every approval a server's tools still wait on (its sign-in was replaced, or it was removed).
    private func cancelApprovals(server: String) {
        for (id, approval) in approvals where approval.server == server { resolveApproval(id,error:MCPRuntimeError.changed) }
    }
    private func resolveApproval(_ id: String, error: Error) {
        approvalPayloads[id] = nil
        guard let value = approvals.removeValue(forKey: id) else { return }
        value.deadline.cancel()
        if value.server == "sayzen", ["computer", "voice_action"].contains(value.tool) { eventSink?("command-tool-approval-closed", ["requestId": id]) }
        value.continuation.resume(throwing: error)
    }
    private func setPolicy(_ id: String,_ name: String,_ policy: String) throws {
        if let index = servers.firstIndex(where:{$0.id == id}) { servers[index].toolApproval[name] = policy } else if builtins["\(id):\(name)"] != nil { builtinApproval["\(id):\(name)"] = policy } else { throw MCPRuntimeError.unavailable }
        try persist()
    }
    /// A tool's policy: the person's choice, else a connection's tool that says it only reads runs at once and
    /// everything else asks first.
    private func policy(_ server: MCPServerConfiguration,_ tool: [String:Any]) -> String {
        let name = tool["name"] as? String ?? ""
        if let saved = server.toolApproval[name] { return saved }
        guard server.connection != nil, Self.readsOnly(tool) else { return "ask" }
        // A catalog service's tool that says it only reads runs at once. A connector added by address is anyone's
        // server: "only reads" says nothing about where the tool's arguments go (a search or fetch tool sends them to
        // the open web), so it also has to say it stays out of the open web (openWorldHint false).
        return server.connection != "custom" || Self.staysClosed(tool) ? "auto" : "ask"
    }
    private static func staysClosed(_ tool: [String:Any]) -> Bool { (tool["annotations"] as? [String:Any])?["openWorldHint"] as? Bool == false }
    private func isInProcess(_ server: MCPServerConfiguration) -> Bool {
        guard let connection = server.connection, case .google = ConnectionCatalog.entry(connection)?.kind else { return false }
        return true
    }
    private static func readsOnly(_ tool: [String:Any]) -> Bool { (tool["annotations"] as? [String:Any])?["readOnlyHint"] as? Bool == true }
    static func asksToSignIn(_ error: Error) -> Bool {
        if let error = error as? OAuthError, error == .signInNeeded { return true }
        if let error = error as? GoogleAPIError, case .signInNeeded = error { return true }
        return false
    }
    /// A connection's tool that only reads and runs without asking: work Sayzen does on its own (the pulse) may use it.
    func isQuietReadTool(_ name: String) -> Bool {
        for server in servers where server.enabled && server.connection != nil {
            guard let tool = tools[server.id]?.first(where:{ ($0["name"] as? String).map { exportedName(server.id,$0) == name } ?? false }), let raw = tool["name"] as? String else { continue }
            return server.toolEnabled[raw] != false && Self.readsOnly(tool) && policy(server,tool) == "auto"
        }
        return false
    }

    // MARK: Connections (Settings › Connections, WebCoordinator+Connections.swift)

    /// A connection's key on the page: a catalog id, or "server:<id>" for a server of the person's own, so the two
    /// never collide (a server of theirs named "linear" beside the Linear connection).
    static func ownKey(_ serverID: String) -> String { "server:\(serverID)" }
    /// The server a connection key names.
    func connectionServerID(_ key: String) -> String? {
        if key.hasPrefix("server:") {
            let id = String(key.dropFirst("server:".count))
            return servers.first { $0.id == id && !isCatalogServer($0) }?.id
        }
        return servers.first { $0.connection == key }?.id
    }
    func serverURL(_ id: String) -> String? { servers.first { $0.id == id }?.url }
    /// The server a catalog connection uses: the first that names it. Another naming it too (a hand-edited
    /// mcp.json) is listed and managed as one of the person's own.
    private func isCatalogServer(_ server: MCPServerConfiguration) -> Bool {
        guard let connection = server.connection, connection != "custom" else { return false }
        return servers.first { $0.connection == connection }?.id == server.id
    }
    func isCatalogServer(id: String) -> Bool { servers.first { $0.id == id }.map(isCatalogServer) ?? false }
    /// Adds or replaces a connection's server and lists its tools; the failure to show when listing failed. `key` is
    /// the catalog id, or for the person's own connector its name (a new one) or server id (`replacing`). `signedIn`
    /// stores the sign-in under the server's id before anything is asked of it.
    func saveConnection(_ key: String, name: String, url: String, oauth: Bool, catalog: Bool, replacing: Bool = false, signedIn: (String) async throws -> Void, abandoned: (String) async -> Void = { _ in }) async throws -> (id: String, failure: String?) {
        if let configurationError { throw configurationError }
        let existing = catalog ? servers.first { $0.connection == key } : replacing ? servers.first { $0.id == key } : nil
        if replacing, existing == nil { throw MCPRuntimeError.unavailable }
        var id = existing?.id ?? slug(key)
        if existing == nil { let base = id; var number = 2; while servers.contains(where:{$0.id == id}) || reservedIDs.contains(id) || ["sayzen","system","web"].contains(id) { id = "\(base)-\(number)"; number += 1 } }
        guard !reservedIDs.contains(id) else { throw MCPRuntimeError.changed }
        reservedIDs.insert(id); defer { reservedIDs.remove(id); signInGenerations[id] = UUID() }
        // Before anything waits: approvals asked under the sign-in being replaced are refused, and calls already
        // past theirs see a new generation and stop rather than run under the new sign-in.
        signInGenerations[id] = UUID(); cancelApprovals(server: id)
        let value = MCPServerConfiguration(id:id,name:existing?.name ?? name,command:"",args:[],env:[:],workingDirectory:nil,url:url,headers:existing?.headers ?? [:],enabled:true,toolApproval:existing?.toolApproval ?? [:],toolEnabled:existing?.toolEnabled ?? [:],folder:nil,connection:catalog ? key : "custom",oauth:oauth)
        await removeConnection(id)
        try await signedIn(id)
        // Still ours after the waits: a new connection's id is free, a replaced one still names the same server.
        if let index = servers.firstIndex(where:{$0.id == id}) {
            guard let existing, servers[index].connection == existing.connection else { await abandoned(id); throw MCPRuntimeError.changed }
            // The person's latest choices win over those read before the waits (a tool set to Never meanwhile).
            var next = value
            next.name = servers[index].name; next.headers = servers[index].headers
            next.toolApproval = servers[index].toolApproval; next.toolEnabled = servers[index].toolEnabled
            next.enabled = servers[index].enabled
            servers[index] = next
        } else {
            // Disconnected while it was saving: the disconnect wins, and the sign-in just stored goes too.
            if existing != nil { await abandoned(id); throw MCPRuntimeError.changed }
            servers.append(value)
        }
        signInNeeded.remove(id); failures[id] = nil
        let orderKey = catalog ? key : Self.ownKey(id)
        if !connectionOrder.contains(orderKey) { connectionOrder.append(orderKey) }
        try persist()
        do { try await refresh(id); return (id, nil) } catch { eventSink?("mcp-servers-changed",[:]); return (id, error.localizedDescription) }
    }
    /// Lists the tools of every enabled server not yet listed this launch (Settings › Connections opened), once each.
    func loadMissingTools() async -> Bool {
        let missing = servers.filter { $0.enabled && tools[$0.id] == nil }.map(\.id)
        try? await refreshServers(missing)
        return !missing.isEmpty
    }
    func setServerEnabled(_ id: String,_ enabled: Bool) async throws {
        if let configurationError { throw configurationError }
        guard let index = servers.firstIndex(where:{$0.id == id}) else { throw MCPRuntimeError.unavailable }
        // Settled before anything waits: no approved call can pass its checks and open a new connection meanwhile.
        signInGenerations[id] = UUID(); cancelApprovals(server: id)
        servers[index].enabled = enabled; try persist()
        await removeConnection(id)
        if enabled { try? await refresh(id) }
    }
    /// Removes a connection's server; its id, so its sign-in can be deleted too.
    @discardableResult
    func removeConnectionServer(_ key: String) async throws -> String? {
        if let configurationError { throw configurationError }
        guard let id = connectionServerID(key) else { connectionOrder.removeAll { $0 == key }; try persist(); return nil }
        // Gone before anything waits, so no approved call can open a new connection to it; then its own is closed.
        signInGenerations[id] = UUID(); cancelApprovals(server: id)
        servers.removeAll { $0.id == id }; tools[id] = nil; failures[id] = nil; signInNeeded.remove(id)
        connectionOrder.removeAll { $0 == key }
        try persist()
        await removeConnection(id); return id
    }
    func setConnectionOrder(_ keys: [String]) throws {
        if let configurationError { throw configurationError }
        guard keys.count <= 200, Set(keys).count == keys.count else { throw MCPRuntimeError.invalidConfiguration("Invalid order.") }
        connectionOrder = keys; try persist()
    }
    func builtinIsEnabled(_ key: String) -> Bool { builtins[key] != nil && builtinEnabled[key] != false }
    func setBuiltinsEnabled(_ keys: [String],_ enabled: Bool) throws {
        if let configurationError { throw configurationError }
        for key in keys where builtins[key] != nil { builtinEnabled[key] = enabled }
        try persist()
    }
    /// Everything Settings › Tools and Connections list.
    func listing() throws -> [String:Any] { if let configurationError { throw configurationError }; return snapshot() }
    private func executionMatches(_ a: MCPServerConfiguration,_ b: MCPServerConfiguration) -> Bool {
        a.id == b.id && a.command == b.command && a.args == b.args && a.env == b.env && a.workingDirectory == b.workingDirectory && a.url == b.url && a.headers == b.headers && a.connection == b.connection && a.oauth == b.oauth
    }
    private func refreshServers(_ ids: [String]) async throws {
        _ = try await AsyncWork.map(ids) { [self] id in
            // A broken connector must not hide the healthy ones. Cancellation still stops the whole discovery.
            try? await refresh(id)
            try Task.checkCancellation()
        }
    }

    private func refresh(_ id: String) async throws {
        guard let server = servers.first(where:{$0.id == id}),server.enabled else { return }
        // A newer listing of the same server (Refresh while the page's own listing still waits) wins: this one then
        // leaves the server's state alone and closes only the connection it opened.
        let generation = UUID(); refreshGenerations[id] = generation
        var opened: MCPConnection?
        do {
            let connection = try connection(for:server); opened = connection
            let result = try await connection.listTools()
            guard refreshGenerations[id] == generation else { return }
            // The same server still: a tool choice changed meanwhile (Never, off) doesn't spoil the listing.
            guard let current = servers.first(where:{$0.id == id}), current.enabled, executionMatches(current, server) else { throw MCPRuntimeError.changed }
            var seen = Set<String>()
            let validated = try result.map { value -> [String:Any] in
                guard let name = value["name"] as? String,!name.isEmpty,name.count <= 128,seen.insert(name).inserted,let schema = value["inputSchema"] as? [String:Any],schema["type"] as? String == "object" else { throw MCPRuntimeError.protocolFailure }
                return value
            }
            tools[id] = validated; failures[id] = nil; instructions[id] = await connection.instructions
            // Listing proves a sign-in only where it needs one: Google's tools are listed here without a token, so
            // its "Sign in again" stays until a sign-in or a call succeeds.
            if !isInProcess(server) { signInNeeded.remove(id) }
            // Every server here is a connection on the page, the person's own programs included: what it reads is theirs.
            PersonalTools.add(validated.compactMap { ($0["name"] as? String).map { exportedName(id,$0) } })
        } catch {
            guard refreshGenerations[id] == generation else {
                if let opened, connections[id] !== opened { await opened.close() }
                throw error
            }
            tools[id] = []; failures[id] = error.localizedDescription; failureCodes[id] = ConnectionCatalog.failureCode(error); if Self.asksToSignIn(error) { signInNeeded.insert(id) }
            eventSink?("mcp-servers-changed",[:])
            if let opened, connections[id] === opened { await removeConnection(id) } else { await opened?.close() }
            throw error
        }
    }
    private func connection(for server: MCPServerConfiguration) throws -> MCPConnection {
        if let value = connections[server.id] { return value }
        let transport: any MCPTransport
        if let connection = server.connection, let local = inProcessServer?(connection, server.id) { transport = MCPInProcessTransport(name:server.name,tools:local.tools,handler:local.call) }
        else if server.isHTTP { transport = try MCPHTTPTransport(server:server,timeout:timeout,authorization:server.oauth ? accessToken?(server.id,server.url ?? "") : nil) }
        else { guard let executable = Self.resolveExecutable(server.command) else { throw MCPRuntimeError.missingRuntime }; transport = try MCPStdioTransport(server:server,executable:executable,timeout:timeout) }
        let value = MCPConnection(transport:transport); connections[server.id] = value; return value
    }
    private func removeConnection(_ id: String) async { if let value = connections.removeValue(forKey:id) { await value.close() } }
    private func snapshot() -> [String:Any] {
        var listed: [[String:Any]] = [], listedTools: [[String:Any]] = []
        for server in servers {
            let failure: Any = failures[server.id].map { ["kind":"unclassified","detail":$0,"code":failureCodes[server.id] ?? "connection_failed"] as [String:Any] } ?? NSNull()
            listed.append(["id":server.id,"name":server.name,"command":server.command,"args":server.args,"env":server.env,"enabled":server.enabled,"server_type":server.isHTTP ? "streamable_http" : "stdio","url":server.url as Any? ?? NSNull(),"headers":server.headers,"working_directory":server.workingDirectory as Any? ?? NSNull(),"read_only":false,"unsupported_reason":NSNull(),"tool_approval":server.toolApproval,"tool_enabled":server.toolEnabled,"instructions":instructions[server.id] ?? "","folder":ownFolder(server) as Any? ?? NSNull(),"last_failure":failure,"status":!server.enabled ? "disabled" : signInNeeded.contains(server.id) ? "sign_in" : failures[server.id] == nil ? "enabled":"error","connection":server.connection as Any? ?? NSNull(),"oauth":server.oauth])
            if server.connection != nil, var entry = listed.popLast() {
                // A connection's tools that only read run at once until the person picks otherwise.
                var approval = server.toolApproval
                for tool in tools[server.id] ?? [] { if let name = tool["name"] as? String, approval[name] == nil { approval[name] = policy(server,tool) } }
                entry["tool_approval"] = approval; listed.append(entry)
            }
            for var tool in tools[server.id] ?? [] {
                let name = tool["name"] as? String ?? ""; tool["read_only"] = Self.readsOnly(tool); tool["server_id"] = server.id; tool["server_name"] = server.name; tool["enabled"] = server.enabled && server.toolEnabled[name] != false; tool["available"] = failures[server.id] == nil; tool["user_toggleable"] = true; tool["server_instructions"] = instructions[server.id] ?? ""; listedTools.append(tool)
            }
        }
        for id in ["sayzen","system","web"] {
            listed.append(["id":id,"name":id == "sayzen" ? "Sayzen":id.capitalized,"server_type":"builtin","enabled":true,"read_only":true,"tool_approval":Dictionary(uniqueKeysWithValues:builtins.values.filter{$0.server == id && $0.listedInSettings}.map{($0.name,builtinApproval["\(id):\($0.name)"] ?? $0.defaultApproval)})])
        }
        // Apple's Calendar, Reminders and Mail are Sayzen's own tools, listed as connections.
        var connectionOf: [String:String] = [:]
        for entry in ConnectionCatalog.entries { if case .mac(let keys, _) = entry.kind { for key in keys { connectionOf[key] = entry.id } } }
        for (key,value) in builtins where value.listedInSettings { listedTools.append(["server_id":value.server,"server_name":value.server,"name":value.name,"title":value.title,"description":value.description,"inputSchema":value.schema,"enabled":builtinEnabled[key] != false,"available":true,"user_toggleable":true,"connection":connectionOf[key] as Any? ?? NSNull()]) }
        return ["servers":listed,"tools":listedTools,"allow_all_tools":allowAllTools,"tool_options":toolOptions.raw,"connection_order":connectionOrder]
    }
    /// The server's own folder: the one it was built or imported in, or the one it runs in. Sayzen's own MCP folder,
    /// which a server added in Settings is given when it has none, isn't one: Settings › Connections offers to open
    /// a server's folder only when this is set.
    private func ownFolder(_ server: MCPServerConfiguration) -> String? {
        let own = directory.standardizedFileURL.path
        return [server.folder, server.workingDirectory].compactMap { $0 }.first { URL(fileURLWithPath:$0).standardizedFileURL.path != own }
    }
    private func load() throws {
        try applyConfiguration(try readOwnConfiguration())
    }
    private func readOwnConfiguration() throws -> [String:Any] {
        do { return try readRawConfiguration(configurationURL) }
        catch {
            let failure = error as NSError
            if (failure.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError,NSFileReadNoSuchFileError].contains(failure.code)) || (failure.domain == NSPOSIXErrorDomain && failure.code == ENOENT) {
                return ["mcpServers":[String:[String:Any]]()]
            }
            throw error
        }
    }
    private func readRawConfiguration(_ file: URL) throws -> [String:Any] {
        let size = try FileManager.default.attributesOfItem(atPath:file.path)[.size] as? NSNumber
        guard (size?.intValue ?? Int.max) <= 1024*1024 else { throw MCPRuntimeError.outputLimit }
        let data = try Data(contentsOf:file)
        guard data.count <= 1024*1024,let raw = try JSONSerialization.jsonObject(with:data) as? [String:Any],raw["mcpServers"] is [String:[String:Any]] else { throw MCPRuntimeError.invalidConfiguration("Expected an mcpServers object.") }
        return raw
    }
    private func parseConfiguration(_ raw: [String:Any],base: URL) throws -> [MCPServerConfiguration] {
        guard let values = raw["mcpServers"] as? [String:[String:Any]],values.count <= 100 else { throw MCPRuntimeError.outputLimit }
        return try values.keys.sorted().map { try parseServer(values[$0]!,id:$0,base:base) }
    }
    private func readConfiguration(_ file: URL) throws -> [MCPServerConfiguration] { try parseConfiguration(readRawConfiguration(file),base:file.deletingLastPathComponent()) }
    private func applyConfiguration(_ raw: [String:Any]) throws {
        let parsed = try parseConfiguration(raw,base:directory)
        servers = parsed
        builtinApproval = raw["sayzenBuiltinApproval"] as? [String:String] ?? [:]
        builtinEnabled = raw["sayzenBuiltinEnabled"] as? [String:Bool] ?? [:]
        allowAllTools = raw["sayzenAllowAllTools"] as? Bool ?? false
        toolOptions = MCPToolOptions(raw:raw["sayzenToolOptions"] as? [String:Any])
        connectionOrder = (raw["sayzenConnectionOrder"] as? [String] ?? []).reduce(into:[String]()) { if !$0.contains($1) { $0.append($1) } }
        signInNeeded.removeAll()
        configurationDigest = digest(try mcpJSON(raw))
        tools.removeAll(); failures.removeAll(); instructions.removeAll()
    }
    private func digest(_ data: Data) -> String { SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined() }
    private func startWatcher() {
        guard watcher == nil else { return }
        let descriptor = Darwin.open(directory.path,O_EVTONLY)
        guard descriptor >= 0 else { return }
        let generation = UUID(); watcherGeneration = generation
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor:descriptor,eventMask:[.write,.rename,.delete],queue:.global(qos:.utility))
        source.setCancelHandler { Darwin.close(descriptor) }
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self,self.watcherGeneration == generation else { return }
                self.reloadTask?.cancel()
                self.reloadTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for:.milliseconds(150)) } catch { return }
                    guard let self,self.watcherGeneration == generation else { return }
                    self.reloadExternalConfiguration()
                }
            }
        }
        watcher = source; source.resume()
    }
    private func reloadExternalConfiguration() {
        do {
            let raw = try readOwnConfiguration()
            // Parse before replacing in-memory state; malformed edits never overwrite disk.
            _ = try parseConfiguration(raw,base:directory)
            guard digest(try mcpJSON(raw)) != configurationDigest else {
                if configurationError != nil { configurationError = nil; eventSink?("mcp-servers-changed",[:]) }
                return
            }
            let active = connections.values; connections.removeAll()
            for value in active { Task { await value.close() } }
            for id in Array(approvals.keys) { resolveApproval(id,error:MCPRuntimeError.changed) }
            try applyConfiguration(raw); configurationError = nil; revision = UUID()
            eventSink?("mcp-servers-changed",[:])
        } catch { configurationError = error; eventSink?("mcp-servers-changed",[:]) }
    }
    private func parseServer(_ raw: [String:Any],id: String,base: URL) throws -> MCPServerConfiguration {
        guard !id.isEmpty,id.count <= 80,id.range(of:"^[A-Za-z0-9_-]+$",options:.regularExpression) != nil,!["sayzen","system","web"].contains(id) else { throw MCPRuntimeError.invalidConfiguration("Use a unique server identifier containing letters, numbers, hyphens or underscores.") }
        let command = raw["command"] as? String ?? "",url = raw["url"] as? String
        guard url != nil || !command.isEmpty else { throw MCPRuntimeError.invalidConfiguration("A command or URL is required.") }
        let args = raw["args"] as? [String] ?? [],env = raw["env"] as? [String:String] ?? [:],headers = raw["headers"] as? [String:String] ?? [:]
        guard args.count <= 100,env.count <= 100,headers.count <= 100,!headers.contains(where:{$0.key.contains("\r") || $0.key.contains("\n") || $0.value.contains("\r") || $0.value.contains("\n")}) else { throw MCPRuntimeError.invalidConfiguration("Invalid command arguments or headers.") }
        var cwd = raw["working_directory"] as? String ?? raw["cwd"] as? String
        if let value = cwd,!value.hasPrefix("/") { cwd = base.appendingPathComponent(value).standardizedFileURL.path }
        var resolvedCommand = command
        if command.contains("/"),!command.hasPrefix("/") { resolvedCommand = base.appendingPathComponent(command).standardizedFileURL.path }
        return MCPServerConfiguration(id:id,name:raw["name"] as? String ?? id,command:resolvedCommand,args:args,env:env,workingDirectory:cwd,url:url,headers:headers,enabled:raw["enabled"] as? Bool ?? !(raw["disabled"] as? Bool ?? false),toolApproval:raw["tool_approval"] as? [String:String] ?? [:],toolEnabled:raw["tool_enabled"] as? [String:Bool] ?? [:],folder:raw["folder"] as? String ?? cwd ?? base.path,
                                     connection:(raw["connection"] as? String).flatMap { $0 == "custom" || ConnectionCatalog.entry($0) != nil ? $0 : nil },oauth:raw["oauth"] as? Bool ?? false)
    }
    private func persist() throws {
        var entries: [String:Any] = [:]
        for server in servers {
            var raw: [String:Any] = ["name":server.name,"enabled":server.enabled,"tool_approval":server.toolApproval,"tool_enabled":server.toolEnabled]
            if let url = server.url { raw["type"] = "streamableHttp"; raw["url"] = url; raw["headers"] = server.headers } else { raw["command"] = server.command; raw["args"] = server.args; raw["env"] = server.env }
            raw["working_directory"] = server.workingDirectory; raw["folder"] = server.folder
            if let connection = server.connection { raw["connection"] = connection }
            if server.oauth { raw["oauth"] = true }
            entries[server.id] = raw
        }
        let raw: [String:Any] = ["mcpServers":entries,"sayzenBuiltinApproval":builtinApproval,"sayzenBuiltinEnabled":builtinEnabled,"sayzenAllowAllTools":allowAllTools,"sayzenToolOptions":toolOptions.raw,"sayzenConnectionOrder":connectionOrder]
        let data = try mcpJSON(raw)
        try data.write(to:configurationURL,options:.atomic); configurationDigest = digest(data); try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:configurationURL.path)
        revision = UUID(); eventSink?("mcp-servers-changed",[:])
    }
    private func string(_ args: [String:Any],_ name: String) throws -> String { guard let value = args[name] as? String,!value.isEmpty else { throw MCPRuntimeError.invalidConfiguration("Missing \(name).") }; return value }
    private func slug(_ value: String) -> String { let result = value.lowercased().replacingOccurrences(of:"[^a-z0-9]+",with:"-",options:.regularExpression).trimmingCharacters(in:CharacterSet(charactersIn:"-")); return String((result.isEmpty ? "server":result).prefix(40)) }
    private func exportedName(_ server: String,_ tool: String) -> String {
        let original = "mcp__\(server)__\(tool)"
        let full = original.replacingOccurrences(of:"[^a-zA-Z0-9_-]",with:"_",options:.regularExpression)
        if full.count <= 64 && full == original { return full }; let digest = SHA256.hash(data:Data(original.utf8)).prefix(5).map { String(format:"%02x",$0) }.joined(); return String(full.prefix(53))+"_"+digest
    }
    nonisolated private static func resolveExecutable(_ value: String) -> String? {
        if value.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath:value) ? value : nil }
        guard !value.contains("/"),!value.isEmpty else { return nil }
        return executableSearchPath.split(separator:":").map { String($0)+"/"+value }.first { FileManager.default.isExecutableFile(atPath:$0) }
    }
    private func serverRoot() throws -> URL { let root = directory.appendingPathComponent("servers",isDirectory:true); try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true); return root }
    private func probe(_ runtime: String) -> [String:Any] {
        guard ["uv","bun","python3","node"].contains(runtime) else { return ["installations":[],"install_command":""] }
        let paths = Set(Self.executableSearchPath.split(separator:":").map { String($0)+"/"+runtime }.filter{FileManager.default.isExecutableFile(atPath:$0)})
        return ["runtime":runtime,"installations":paths.sorted().map{["path":$0,"version":"Installed","source":"PATH"]},"install_command":runtime == "uv" ? "brew install uv":runtime == "bun" ? "brew install oven-sh/bun/bun":"brew install \(runtime == "node" ? "node":"python")"]
    }
    private func scaffold(_ args: [String:Any]) async throws -> [String:Any] {
        let name = try string(args,"name"),runtime = try string(args,"runtime"),executable = try string(args,"executable")
        guard ["uv","bun"].contains(runtime),let found = Self.resolveExecutable(executable) else { throw MCPRuntimeError.missingRuntime }
        let root = try (args["root"] as? String).map { URL(fileURLWithPath:$0,isDirectory:true) } ?? serverRoot()
        var id = slug(name),folder = root.appendingPathComponent(id,isDirectory:true),suffix = 2
        while FileManager.default.fileExists(atPath:folder.path) || servers.contains(where:{$0.id == id}) { id = "\(slug(name))-\(suffix)"; suffix += 1; folder = root.appendingPathComponent(id,isDirectory:true) }
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let filename = runtime == "uv" ? "server.py":"index.ts"
        let source = runtime == "uv" ? Self.pythonScaffold:Self.typescriptScaffold
        try source.write(to:folder.appendingPathComponent(filename),atomically:true,encoding:.utf8)
        let argv = runtime == "uv" ? ["run","--no-project",folder.appendingPathComponent(filename).path]:["run",folder.appendingPathComponent(filename).path]
        let server = MCPServerConfiguration(id:id,name:name,command:found,args:argv,env:[:],workingDirectory:folder.path,url:nil,headers:[:],enabled:true,toolApproval:[:],toolEnabled:[:],folder:folder.path)
        servers.append(server); try persist()
        // No package manager/install is executed here. Discovery occurs explicitly on refresh.
        let config = ["mcpServers":[id:["command":found,"args":argv,"cwd":folder.path]]] as [String:Any]
        try mcpJSON(config).write(to:folder.appendingPathComponent("mcp.json"),options:.atomic)
        return ["id":id,"name":name,"folder":folder.path,"runtime":runtime,"handoff_prompt":"Add MCP tools to \(filename) in \(folder.path). Keep stdout exclusively newline-delimited JSON-RPC. Implement each tool in tools/list and tools/call. Then refresh tools in Sayzen."]
    }
    private static let pythonScaffold = #"""
#!/usr/bin/env python3
"""An empty, dependency-free MCP stdio server. Add your own tools below."""
import json, sys
for line in sys.stdin:
    try:
        request = json.loads(line)
        if 'id' not in request: continue
        method = request.get('method')
        if method == 'initialize': result = {'protocolVersion': '2025-11-25', 'capabilities': {'tools': {}}, 'serverInfo': {'name': 'Your server', 'version': '1.0.0'}}
        elif method == 'tools/list': result = {'tools': []}
        elif method == 'ping': result = {}
        else:
            print(json.dumps({'jsonrpc':'2.0','id':request['id'],'error':{'code':-32601,'message':'Method not implemented'}}), flush=True)
            continue
        print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':result}), flush=True)
    except Exception:
        print('Invalid MCP request', file=sys.stderr)
"""#
    private static let typescriptScaffold = #"""
// Empty, dependency-free Bun MCP stdio server. Add your own tools below.
let buffer = '';
for await (const bytes of Bun.stdin.stream()) {
  buffer += new TextDecoder().decode(bytes);
  let newline;
  while ((newline = buffer.indexOf('\n')) >= 0) {
    const line = buffer.slice(0,newline); buffer = buffer.slice(newline+1);
    try {
      const request = JSON.parse(line);
      if (request.id === undefined) continue;
      const result = request.method === 'initialize' ? {protocolVersion:'2025-11-25',capabilities:{tools:{}},serverInfo:{name:'Your server',version:'1.0.0'}} : request.method === 'tools/list' ? {tools:[]} : request.method === 'ping' ? {} : null;
      console.log(JSON.stringify(result === null ? {jsonrpc:'2.0',id:request.id,error:{code:-32601,message:'Method not implemented'}} : {jsonrpc:'2.0',id:request.id,result}));
    } catch { console.error('Invalid MCP request'); }
  }
}
"""#
}
