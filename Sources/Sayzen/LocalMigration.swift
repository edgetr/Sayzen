import Foundation
import SQLite3

struct LocalMigration: Sendable {
    struct DictionaryTerm: Equatable, Sendable {
        let phrase: String
        let replacement: String?
        var payload: [String: Any] { ["phrase": phrase, "replacement": replacement as Any? ?? NSNull()] }
    }
    struct Snippet: Equatable, Sendable {
        let trigger: String
        let content: String
        var payload: [String: Any] { ["trigger": trigger, "content": content] }
    }
    struct Preview: Sendable {
        let dictionary: [DictionaryTerm]
        let snippets: [Snippet]
        let warnings: [String]
        var payload: [String: Any] { ["dictionary": dictionary.map(\.payload), "snippets": snippets.map(\.payload), "warnings": warnings] }
    }
    struct Availability: Sendable {
        let available: Bool
        let dictionaryCount: Int
        let snippetsCount: Int
        var payload: [String: Any] { ["available": available, "dictionary_count": dictionaryCount, "snippets_count": snippetsCount] }
    }

    static let schemaQuery = "SELECT phrase, replacement, isSnippet, isDeleted FROM Dictionary LIMIT 0"
    static let dictionaryQuery = "SELECT phrase, replacement FROM Dictionary WHERE isSnippet = 0 AND isDeleted = 0 AND phrase != 'undefined undefined'"
    static let snippetsQuery = "SELECT phrase, replacement FROM Dictionary WHERE isSnippet = 1 AND isDeleted = 0 AND replacement IS NOT NULL AND replacement != ''"
    let databaseURL: URL

    init(databaseURL: URL? = nil) {
        self.databaseURL = databaseURL ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Wispr Flow/flow.sqlite")
    }

    func availability() throws -> [String: Any] {
        try availabilitySnapshot().payload
    }
    func availabilityAsync() async throws -> Availability {
        try await readDetached { try self.availabilitySnapshot() }
    }
    func previewAsync() async throws -> Preview {
        try await readDetached { try self.preview() }
    }
    private func readDetached<T: Sendable>(_ read: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) { try Task.checkCancellation(); return try read() }
        return try await withTaskCancellationHandler {
            let value = try await worker.value
            try Task.checkCancellation()
            return value
        } onCancel: { worker.cancel() }
    }
    private func availabilitySnapshot() throws -> Availability {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: databaseURL.path) else { return Availability(available: false, dictionaryCount: 0, snippetsCount: 0) }
        let contents = try preview()
        return Availability(available: true, dictionaryCount: contents.dictionary.count, snippetsCount: contents.snippets.count)
    }

    func preview() throws -> Preview {
        try Task.checkCancellation()
        let source = databaseURL.resolvingSymlinksInPath()
        guard databaseURL.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: source.path), attributes[.type] as? FileAttributeType == .typeRegular else {
            throw LocalCommandError(message: "Wispr Flow's local flow.sqlite profile was not found.", kind: "migration", code: "source_missing")
        }
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(source.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { if let database { sqlite3_close(database) } }
        guard opened == SQLITE_OK, let database else { throw LocalCommandError(message: "Wispr Flow's local profile could not be opened read-only.", kind: "migration", code: "source_unreadable") }
        sqlite3_busy_timeout(database, 1_000)
        sqlite3_progress_handler(database, 1_000, { _ in Task<Never, Never>.isCancelled ? 1 : 0 }, nil)
        try execute("BEGIN", database: database)
        defer { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) }
        var schema: OpaquePointer?
        guard sqlite3_prepare_v2(database, Self.schemaQuery, -1, &schema, nil) == SQLITE_OK else { throw schemaError() }
        defer { sqlite3_finalize(schema) }
        guard sqlite3_step(schema) == SQLITE_DONE else { throw schemaError() }

        var warnings: [String] = [], dictionary: [DictionaryTerm] = [], snippets: [Snippet] = []
        try rows(Self.dictionaryQuery, database: database) { phrase, replacement in
            guard let phrase else { warnings.append("An invalid dictionary row was skipped."); return }
            dictionary.append(.init(phrase: phrase, replacement: replacement))
        }
        try rows(Self.snippetsQuery, database: database) { phrase, replacement in
            guard let phrase, let replacement else { warnings.append("An invalid snippet row was skipped."); return }
            snippets.append(.init(trigger: phrase, content: replacement))
        }
        return Preview(dictionary: dictionary, snippets: snippets, warnings: warnings)
    }

    private func rows(_ query: String, database: OpaquePointer, consume: (String?, String?) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { throw schemaError() }
        defer { sqlite3_finalize(statement) }
        while true {
            try Task.checkCancellation()
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return }
            guard result == SQLITE_ROW else { throw queryError(result) }
            let replacementType = sqlite3_column_type(statement, 1)
            if replacementType != SQLITE_TEXT && replacementType != SQLITE_NULL { try consume(nil, nil) }
            else { try consume(text(statement, column: 0), text(statement, column: 1)) }
        }
    }
    private func text(_ statement: OpaquePointer?, column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT, let bytes = sqlite3_column_text(statement, column) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        let value = String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8)
        return value.flatMap { $0.contains("\0") ? nil : $0 }
    }
    private func execute(_ query: String, database: OpaquePointer) throws {
        let result = sqlite3_exec(database, query, nil, nil, nil)
        guard result == SQLITE_OK else { throw queryError(result) }
    }
    private func schemaError() -> LocalCommandError { .init(message: "This Wispr Flow profile does not have the supported Dictionary schema. The source was not changed.", kind: "migration", code: "unsupported_schema") }
    private func queryError(_ code: Int32) -> Error {
        if Task<Never, Never>.isCancelled { return CancellationError() }
        if code == SQLITE_BUSY || code == SQLITE_LOCKED { return LocalCommandError(message: "Wispr Flow's local profile is busy. Try again after closing Wispr Flow.", kind: "migration", code: "source_busy", retryable: true) }
        return LocalCommandError(message: "Wispr Flow's local profile could not be read. The source was not changed.", kind: "migration", code: "source_unreadable")
    }
}
