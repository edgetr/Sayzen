import AppKit
import CryptoKit

/// Join a new, empty Excalidraw room as a short-lived collaborator. The browser
/// gets the normal room link. No extension, pasteboard access or browser scripting.
@MainActor enum ExcalidrawRoom {
    private static let endpoint = URL(string: "wss://oss-collab.excalidraw.com/socket.io/?EIO=4&transport=websocket")!

    static func draw(_ elements: [[String: Any]], check: @MainActor () throws -> Void,
                     open: (URL) -> Bool = { NSWorkspace.shared.open($0) }) async throws {
        guard (1...48).contains(elements.count) else { throw ComputerError.drawing }
        let room = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let key = SymmetricKey(size: .bits128)
        let fragment = key.withUnsafeBytes { Data($0).base64EncodedString() }
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        guard let link = URL(string: "https://excalidraw.com/#room=\(room),\(fragment)") else { throw ComputerError.editor }
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        var request = URLRequest(url: endpoint, timeoutInterval: 12)
        request.setValue("https://excalidraw.com", forHTTPHeaderField: "Origin")
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 256 * 1024
        func timeout(after duration: Duration) -> Task<Void, Error> {
            Task {
                try await Task.sleep(for: duration)
                socket.cancel(with: .goingAway, reason: nil)
            }
        }
        let joining = timeout(after: .seconds(35))
        defer {
            joining.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }
        try check()
        socket.resume()
        try await withTaskCancellationHandler {
            // Engine.IO 4, Socket.IO default namespace. Only consume connection
            // events. Never read drawings or accept an existing room from a model.
            var joined = false, opened = false
            while true {
                try check()
                guard case .string(let frame) = try await socket.receive() else { continue }
                try check()
                if frame.hasPrefix("0{") { try await socket.send(.string("40")); continue }
                if frame == "2" { try await socket.send(.string("3")); continue }
                guard frame.hasPrefix("42["), let values = try? JSONSerialization.jsonObject(with: Data(frame.dropFirst(2).utf8)) as? [Any],
                      let event = values.first as? String else { continue }
                if event == "init-room", !joined {
                    joined = true
                    try await socket.send(.string("42[\"join-room\",\"\(room)\"]"))
                } else if event == "first-in-room", joined, !opened {
                    guard open(link) else { throw ComputerError.editor }
                    opened = true
                } else if event == "new-user" {
                    guard opened else { throw ComputerError.editor }
                    break
                }
            }
            // A browser that took a while to start still gets the complete
            // drawing. Keep a separate bound on an unresponsive connection.
            joining.cancel()
            let sending = timeout(after: .seconds(20))
            defer { sending.cancel() }
            // Foundation processes control frames (including the final pong) while
            // a receive is outstanding. Discard all drawing data from the room.
            let reader = Task {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    if case .string(let frame) = message, frame == "2" {
                        try await socket.send(.string("3"))
                    }
                }
            }
            defer { reader.cancel() }
            // The original collaboration format uses two binary attachments for
            // each scene event, the sealed JSON with tag and its independent IV.
            let header = "452-[\"server-broadcast\",\"\(room)\",{\"_placeholder\":true,\"num\":0},{\"_placeholder\":true,\"num\":1}]"
            // Initialize the empty room first. Centering the browser on only the
            // first box can put the right half of the diagram outside the viewport.
            // Show each element in order, with at most five seconds of
            // deliberate pauses even for a full 48-element sketch.
            let interval = Duration.milliseconds(min(220, 5_000 / elements.count))
            for index in 0...elements.count {
                if index > 0 { try await Task.sleep(for: interval) }
                try check()
                let update = index == 0 ? [] : [elements[index - 1]]
                let message: [String: Any] = ["type": index == 0 ? "SCENE_INIT" : "SCENE_UPDATE",
                                              "payload": ["elements": update]]
                let sealed = try AES.GCM.seal(JSONSerialization.data(withJSONObject: message), using: key)
                try await socket.send(.string(header))
                try await socket.send(.data(sealed.ciphertext + sealed.tag))
                try await socket.send(.data(Data(sealed.nonce)))
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                socket.sendPing { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
            try check()
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
