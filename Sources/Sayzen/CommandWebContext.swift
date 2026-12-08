import Foundation

/// Links captured when a command starts. Resolution never follows later focus
/// changes or silently substitutes a browser tab for an invalid explicit URL.
struct CommandWebContext {
    let selectedURL: URL?
    let browserURL: URL?
    init(selectedText: String = "", browserURL: URL? = nil) {
        let text = String(selectedText.prefix(32_000)).trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = Self.validURL(text) { selectedURL = direct }
        else if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { $0.url.flatMap { Self.validURL($0.absoluteString) } }
            selectedURL = matches.count == 1 ? matches[0] : nil
        } else { selectedURL = nil }
        self.browserURL = browserURL.flatMap { Self.validURL($0.absoluteString) }
    }
    func resolve(explicit: String?) throws -> URL {
        if let explicit, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let url = Self.validURL(explicit.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw LocalCommandError(message: "Use a valid HTTP(S) page URL without embedded credentials.") }
            return url
        }
        guard let url = selectedURL ?? browserURL else { throw LocalCommandError(message: "Open a page in your browser, select a link, or provide its URL.") }
        return url
    }
    func following(selectedText: String, browserURL: URL?) -> CommandWebContext {
        let captured = CommandWebContext(selectedText: selectedText, browserURL: browserURL)
        return captured.selectedURL != nil || captured.browserURL != nil ? captured : self
    }
    @MainActor func approvalContext(arguments: [String: Any], turnID: UUID, isCurrent: @escaping (UUID) -> Bool, execute: @escaping (String) async throws -> String) throws -> MCPBuiltinApprovalContext {
        if let provided = arguments["url"], !(provided is String) { throw LocalCommandError(message: "The page URL must be a string when provided.") }
        let url = try resolve(explicit: arguments["url"] as? String).absoluteString
        let validate: () throws -> Void = {
            try Task.checkCancellation()
            guard isCurrent(turnID) else { throw CancellationError() }
        }
        var resolved = arguments; resolved["url"] = url
        // The URL is visible in the local approval card, not uploaded with an
        // unrelated initial request. Only the approved handler fetches it.
        return MCPBuiltinApprovalContext(validate: validate, arguments: resolved, authorizedHandler: { _ in
            try validate()
            let result = try await execute(url)
            try validate()
            return result
        })
    }
    func initialText(_ text: String, tools: [[String: Any]]) -> String {
        let names = Set(tools.compactMap { $0["name"] as? String })
        guard let url = selectedURL ?? browserURL else { return text }
        let page = names.contains("mcp__web__fetch_url")
        let video = names.contains("mcp__web__youtube_summary") && Self.isYouTube(url)
        guard page || video else { return text }
        let origin = selectedURL == nil ? "A browser page" : "A selected link"
        let tool = page ? "mcp__web__fetch_url" : "mcp__web__youtube_summary"
        return text + "\n\n\(origin) is available from this command's captured context. When the request refers to this page or video, call \(tool) with its URL omitted to read the captured link after tool approval."
    }
    private static func validURL(_ text: String) -> URL? {
        guard !text.isEmpty, text.utf8.count <= 8192, !text.contains(where: \.isWhitespace), !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let components = URLComponents(string: text), let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
              let url = components.url else { return nil }
        return url
    }
    private static func isYouTube(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return ["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"].contains(host)
    }
}
