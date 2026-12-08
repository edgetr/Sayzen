import Foundation

/// Sayzen's licence and third-party notices (`LICENSE`, `NOTICE`, `THIRD_PARTY_NOTICES.md`), copied into
/// `Contents/Resources/` by `scripts/build-app.sh` so the distributed app satisfies Apache-2.0 §4 and its
/// dependencies' licences. Read on demand for Settings › About.
enum LicenceNotices {
    enum Document: String, CaseIterable, Sendable {
        case notice
        case license
        case thirdParty = "third_party"

        var filename: String {
            switch self {
            case .notice: "NOTICE"
            case .license: "LICENSE"
            case .thirdParty: "THIRD_PARTY_NOTICES.md"
            }
        }
    }

    struct Loaded: Sendable, Equatable {
        let document: Document
        let filename: String
        let text: String
    }

    /// Reads one of the three fixed notice documents by allowlisted key; never accepts a file path.
    /// In a `.app` bundle, only `Contents/Resources/` is searched; builds run directly from the repository
    /// may fall back to the repository root.
    static func read(
        _ rawDocument: String?,
        resourceRoot: URL? = Bundle.main.resourceURL,
        sourceRoot: URL? = Bundle.main.bundleURL.pathExtension == "app" ? nil : defaultSourceRoot
    ) throws -> Loaded {
        guard let rawDocument, let document = Document(rawValue: rawDocument) else {
            throw LocalCommandError(message: "Unknown licence document.", kind: "notices", code: "invalid_document")
        }
        let candidates = [resourceRoot, sourceRoot].compactMap { $0?.appendingPathComponent(document.filename) }
        for url in candidates {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                return Loaded(document: document, filename: document.filename, text: text)
            }
        }
        throw LocalCommandError(message: "\(document.filename) is not available in this build.", kind: "notices", code: "not_found")
    }

    static var defaultSourceRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
