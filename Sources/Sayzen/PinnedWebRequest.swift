import Foundation

/// curl preserves hostname TLS verification while --connect-to fixes the peer; URLSession has no public pin API.
enum PinnedWebRequest {
    struct Response: Sendable { let status: Int; let location: String?; let body: Data }

    static func arguments(_ url: URL, address: String) -> [String] {
        let peer = address.contains(":") ? "[\(address)]" : address
        return ["--disable", "--silent", "--noproxy", "*", "--proto", "=https", "--max-time", "30",
                "--max-filesize", "3000000", "--include", "--connect-to", "::\(peer):\(url.port ?? 443)",
                "--user-agent", "Mozilla/5.0 Sayzen/\(SayzenVersion.current)", "--url", url.absoluteString]
    }

    static func fetch(_ url: URL, address: String) async throws -> Response {
        let child = Child()
        return try await withTaskCancellationHandler {
            let task = Task.detached { try child.run(arguments(url, address: address)) }
            return try await task.value
        } onCancel: { child.cancel() }
    }

    private final class Child: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false
        func cancel() {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
            if let process, process.isRunning { process.terminate() }
        }
        func run(_ arguments: [String]) throws -> Response {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            process.arguments = arguments
            // Ignore user curl configuration, proxies, cookies and TLS overrides.
            process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
            process.standardOutput = output; process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            lock.lock()
            if cancelled { lock.unlock(); throw CancellationError() }
            do { try process.run(); self.process = process; lock.unlock() }
            catch { lock.unlock(); throw error }
            defer { if process.isRunning { process.terminate() }; process.waitUntilExit() }
            var data = Data()
            while let chunk = try output.fileHandleForReading.read(upToCount: 16_384), !chunk.isEmpty {
                data.append(chunk)
                guard data.count <= 3_065_536 else { throw LocalCommandError(message: "The page exceeds the text size limit.") }
            }
            process.waitUntilExit()
            lock.lock(); let stopped = cancelled; lock.unlock()
            if stopped { throw CancellationError() }
            guard process.terminationStatus == 0 else { throw LocalCommandError(message: "The public page could not be read.") }
            return try parse(data)
        }
    }

    static func parse(_ data: Data) throws -> Response {
        var data = data
        while let separator = data.range(of: Data("\r\n\r\n".utf8)) {
            let header = String(decoding: data[..<separator.lowerBound], as: UTF8.self)
            let lines = header.components(separatedBy: "\r\n")
            guard let first = lines.first, first.hasPrefix("HTTP/"), let status = Int(first.split(separator: " ").dropFirst().first ?? "") else { break }
            data = Data(data[separator.upperBound...])
            if (100..<200).contains(status) { continue }
            let location = lines.dropFirst().first { $0.lowercased().hasPrefix("location:") }.map { String($0.dropFirst(9)).trimmingCharacters(in: .whitespaces) }
            return Response(status: status, location: location, body: data)
        }
        throw LocalCommandError(message: "The public page returned an invalid response.")
    }
}
