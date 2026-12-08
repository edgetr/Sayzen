import Darwin
import Foundation

/// Where each agent keeps tasks that have no project. Configuration is read
/// lazily, and the environment/text seams keep fixtures out of agent profiles.
struct AgentProjectWorkspaceRoots {
    static let configurationPrefixBytes = 1_048_576
    private let environment: [String: String]
    private let readConfiguration: (URL) throws -> String?

    init(environment: [String: String] = [:], readConfiguration: @escaping (URL) throws -> String? = AgentProjectWorkspaceRoots.readPrefix) {
        self.environment = environment
        self.readConfiguration = readConfiguration
    }

    static func local() -> Self {
        let codexHome = getenv("CODEX_HOME").map { String(cString: $0) }
        return Self(environment: codexHome.map { ["CODEX_HOME": $0] } ?? [:])
    }

    func root(agent: String, homeDirectory: URL?, defaultRoot: URL) -> URL {
        guard agent == "codex", let file = configurationURL(homeDirectory: homeDirectory),
              let text = try? readConfiguration(file), let path = Self.configuredCodexRoot(in: text) else { return defaultRoot }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    func configurationURL(homeDirectory: URL?) -> URL? {
        if let value = environment["CODEX_HOME"], value.hasPrefix("/") {
            return URL(fileURLWithPath: value, isDirectory: true).appendingPathComponent("config.toml")
        }
        return homeDirectory?.appendingPathComponent(".codex/config.toml")
    }

    /// This is a deliberately small line reader, rather than
    /// a general TOML parser: first matching key, literal quote-delimited value,
    /// no backslash decoding, and an absolute nonempty trimmed path.
    static func configuredCodexRoot(in text: String) -> String? {
        var desktop = false
        // Lines and delimiters are scanned as Unicode scalars, not extended graphemes:
        // CRLF and a quote followed by a combining mark still delimit fields.
        for rawLine in text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars
            if line.first == "[" {
                if let end = line.dropFirst().firstIndex(of: "]") {
                    let table = String(String.UnicodeScalarView(line[line.index(after: line.startIndex)..<end]
                        .filter { $0 != "\"" && $0 != "'" })).trimmingCharacters(in: .whitespacesAndNewlines)
                    desktop = table == "desktop"
                } else { desktop = false }
                continue
            }
            guard desktop, let separator = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<separator]).trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard key == "projectlessWorkspaceRoot" else { continue }
            let value = String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars
            guard let quote = value.first, quote == "\"" || quote == "'",
                  let end = value.dropFirst().firstIndex(of: quote) else { return nil }
            let path = String(value[value.index(after: value.startIndex)..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            return path.hasPrefix("/") ? path : nil
        }
        return nil
    }

    private static func readPrefix(_ url: URL) throws -> String? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return String(data: try handle.read(upToCount: configurationPrefixBytes) ?? Data(), encoding: .utf8)
    }
}
