import Foundation

enum FormattingSiteIdentity {
    /// A website's identity for formatting places: lowercase, no www prefix,
    /// and an explicit numeric port remains part of the selected place.
    static func host(from url: URL?) -> String? {
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let raw = url.host?.lowercased(), raw.range(of: "^[a-z0-9._-]+$", options: .regularExpression) != nil else { return nil }
        let host = raw.hasPrefix("www.") ? String(raw.dropFirst(4)) : raw
        guard !host.isEmpty else { return nil }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }

    /// The page's path, lowercased, for the built-in catalog's path-specific sites (claude.ai/code). It stays on
    /// the Mac: only the matched category reaches the cleanup prompt. Query and fragment are never read.
    static func path(from url: URL?) -> String? {
        guard host(from: url) != nil, let url else { return nil }
        return url.path.lowercased()
    }
}
