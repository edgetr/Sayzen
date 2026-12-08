import Foundation
import SQLite3
import XCTest
@testable import Sayzen

final class LocalMigrationTests: XCTestCase {
    private struct Row {
        var phrase: String?
        var replacement: String?
        var snippet: Int32 = 0
        var deleted: Int32 = 0
    }
    private func source(_ rows: [Row], schema: String = "CREATE TABLE Dictionary (phrase TEXT, replacement TEXT, isSnippet INTEGER, isDeleted INTEGER)") throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("flow.sqlite")
        var database: OpaquePointer?
        guard sqlite3_open(file.path, &database) == SQLITE_OK else { throw LocalCommandError(message: "Fixture open failed") }
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, schema, nil, nil, nil) == SQLITE_OK else { throw LocalCommandError(message: "Fixture schema failed") }
        if !rows.isEmpty {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, "INSERT INTO Dictionary (phrase,replacement,isSnippet,isDeleted) VALUES (?,?,?,?)", -1, &statement, nil) == SQLITE_OK else { throw LocalCommandError(message: "Fixture insert failed") }
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for row in rows {
                for (column, value) in [(Int32(1), row.phrase), (Int32(2), row.replacement)] {
                    if let value { _ = value.withCString { sqlite3_bind_text(statement, column, $0, -1, transient) } }
                    else { sqlite3_bind_null(statement, column) }
                }
                sqlite3_bind_int(statement, 3, row.snippet); sqlite3_bind_int(statement, 4, row.deleted)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw LocalCommandError(message: "Fixture row failed") }
                sqlite3_reset(statement); sqlite3_clear_bindings(statement)
            }
        }
        return (directory, file)
    }
    @MainActor private func backend(source: URL, folder: URL) -> (AppModel, AppBackend) {
        let model = AppModel(storageDirectory: folder, enableSystemIntegration: false)
        return (model, AppBackend(model: model, migration: LocalMigration(databaseURL: source)))
    }

    func testQueriesFilterDeletedSentinelAndEmptySnippetsWithoutChangingSource() throws {
        let (_, file) = try source([
            Row(phrase: "say zin", replacement: "Sayzen"), Row(phrase: "Whisper", replacement: nil),
            Row(phrase: "removed", replacement: nil, deleted: 1), Row(phrase: "undefined undefined", replacement: nil),
            Row(phrase: "my signature", replacement: "Best,\nEge", snippet: 1),
            Row(phrase: "empty", replacement: "", snippet: 1), Row(phrase: "null", replacement: nil, snippet: 1),
            Row(phrase: "removed snippet", replacement: "not imported", snippet: 1, deleted: 1)
        ])
        let previous = try Data(contentsOf: file), migration = LocalMigration(databaseURL: file)
        let available = try migration.availability()
        XCTAssertEqual(available["dictionary_count"] as? Int, 2); XCTAssertEqual(available["snippets_count"] as? Int, 1)
        let preview = try migration.preview()
        XCTAssertEqual(Set(preview.dictionary.map(\.phrase)), Set(["say zin", "Whisper"]))
        XCTAssertEqual(preview.dictionary.first { $0.phrase == "say zin" }?.replacement, "Sayzen")
        XCTAssertEqual(preview.snippets, [.init(trigger: "my signature", content: "Best,\nEge")])
        XCTAssertTrue(preview.warnings.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), previous)
    }

    func testMissingAndUnsupportedSourcesAreNotInventedAndArePreserved() throws {
        let missing = LocalMigration(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("absent-\(UUID().uuidString)/flow.sqlite"))
        XCTAssertEqual(try missing.availability()["available"] as? Bool, false)
        XCTAssertThrowsError(try missing.preview()) { XCTAssertEqual(($0 as? LocalCommandError)?.code, "source_missing") }
        let (_, file) = try source([], schema: "CREATE TABLE Dictionary (phrase TEXT, replacement TEXT)")
        let previous = try Data(contentsOf: file)
        XCTAssertThrowsError(try LocalMigration(databaseURL: file).preview()) { XCTAssertEqual(($0 as? LocalCommandError)?.code, "unsupported_schema") }
        XCTAssertEqual(try Data(contentsOf: file), previous)
    }

    @MainActor func testExplicitSelectedImportMapsReplacementsPersistsAndDeduplicates() async throws {
        let (directory, file) = try source([
            Row(phrase: "say zin", replacement: "Sayzen"), Row(phrase: "Whisper", replacement: nil), Row(phrase: "unselected", replacement: "Excluded"),
            Row(phrase: "my signature", replacement: "Best,\nEge", snippet: 1), Row(phrase: "unselected snippet", replacement: "Excluded", snippet: 1)
        ])
        let previous = try Data(contentsOf: file), profile = directory.appendingPathComponent("Sayzen")
        let (model, adapter) = backend(source: file, folder: profile)
        let arguments: [String: Any] = ["dictionaryPhrases": ["say zin", "Whisper", "not in source"], "snippetTriggers": ["my signature"]]
        let first = try await adapter.invoke("import_wisprflow", arguments) as? [String: Any]
        XCTAssertEqual(first?["dictionary_imported"] as? Int, 2); XCTAssertEqual(first?["dictionary_skipped"] as? Int, 1)
        XCTAssertEqual((adapter.dictionary.first { $0["word"] as? String == "Sayzen" })?["misspellings"] as? [String], ["say zin"])
        XCTAssertEqual(model.snippets.map(\.trigger), ["my signature"])
        XCTAssertEqual(TextRules.apply("say zin uses WHISPER", vocabulary: model.vocabulary, snippets: []), "Sayzen uses Whisper")
        let repeated = try await adapter.invoke("import_wisprflow", arguments) as? [String: Any]
        XCTAssertEqual(repeated?["dictionary_imported"] as? Int, 0); XCTAssertEqual(repeated?["snippets_skipped"] as? Int, 1)
        let (reloadedModel, reloaded) = backend(source: file, folder: profile)
        XCTAssertEqual(reloaded.dictionary.count, 2)
        XCTAssertEqual(reloadedModel.vocabulary.map(\.spoken), ["Sayzen", "say zin", "Whisper"])
        XCTAssertEqual(try Data(contentsOf: file), previous)
    }

    @MainActor func testImportPreservesExistingConflictsAndRespectsOriginalHundredTermLimit() async throws {
        let (directory, file) = try source([Row(phrase: "taken alias", replacement: "Different"), Row(phrase: "New one", replacement: nil), Row(phrase: "New two", replacement: nil), Row(phrase: "signature", replacement: "Source value", snippet: 1)])
        let (model, adapter) = backend(source: file, folder: directory.appendingPathComponent("Sayzen"))
        _ = try await adapter.invoke("save_dictionary_term", ["word": "Existing", "misspellings": ["taken alias"]])
        for index in 1...98 { _ = try await adapter.invoke("save_dictionary_term", ["word": "Existing \(index)", "misspellings": []]) }
        _ = try await adapter.invoke("add_snippet", ["trigger": "Signature", "content": "Local value"])
        let result = try await adapter.invoke("import_wisprflow", ["dictionaryPhrases": ["taken alias", "New one", "New two"], "snippetTriggers": ["signature"]]) as? [String: Any]
        XCTAssertEqual(result?["dictionary_imported"] as? Int, 1); XCTAssertEqual(result?["dictionary_skipped_full"] as? Int, 1)
        XCTAssertEqual(result?["dictionary_skipped"] as? Int, 1); XCTAssertEqual(result?["snippets_skipped"] as? Int, 1)
        XCTAssertEqual(adapter.dictionary.count, 100)
        XCTAssertEqual(model.snippets.first?.content, "Local value")
        XCTAssertEqual((adapter.dictionary.first { $0["word"] as? String == "Existing" })?["misspellings"] as? [String], ["taken alias"])
    }

    @MainActor func testImportRollsBackWhenOwnSettingsCannotBeWritten() async throws {
        let (directory, file) = try source([Row(phrase: "say zin", replacement: "Sayzen"), Row(phrase: "signature", replacement: "Best", snippet: 1)])
        let previous = try Data(contentsOf: file), profile = directory.appendingPathComponent("Sayzen")
        let (model, adapter) = backend(source: file, folder: profile)
        try FileManager.default.createDirectory(at: profile.appendingPathComponent("settings.json"), withIntermediateDirectories: false)
        do { _ = try await adapter.invoke("import_wisprflow", ["dictionaryPhrases": ["say zin"], "snippetTriggers": ["signature"]]); XCTFail("Expected settings failure") }
        catch { XCTAssertEqual((error as? LocalCommandError)?.code, "settings_write") }
        XCTAssertTrue(adapter.dictionary.isEmpty && model.snippets.isEmpty && model.vocabulary.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("frontend-state.json").path))
        XCTAssertEqual(try Data(contentsOf: file), previous)
    }

    @MainActor func testCancelledMigrationCannotPublishOrChangeLocalState() async throws {
        let (directory, file) = try source([Row(phrase: "say zin", replacement: "Sayzen"), Row(phrase: "signature", replacement: "Best", snippet: 1)])
        let (model, adapter) = backend(source: file, folder: directory.appendingPathComponent("Sayzen"))
        let task = Task { @MainActor in
            try await adapter.invoke("import_wisprflow", ["dictionaryPhrases": ["say zin"], "snippetTriggers": ["signature"]])
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(adapter.dictionary.isEmpty && model.snippets.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.storageDirectory.appendingPathComponent("frontend-state.json").path))
        let available = try await LocalMigration(databaseURL: file).availabilityAsync()
        XCTAssertEqual(available.dictionaryCount, 1, "the source is untouched")
    }
}
