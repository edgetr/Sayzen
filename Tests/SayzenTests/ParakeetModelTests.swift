import Foundation
import XCTest
@testable import Sayzen

/// Parakeet beside Whisper: the catalog and its order, what a new install selects, the rows Settings reads, where
/// Parakeet's files live, its download, cancel and delete, words from its tokens, and which engine each call reaches.
/// Every model here is a fixture or a fake engine; nothing is downloaded and the person's models are never read.
@MainActor final class ParakeetModelTests: XCTestCase {
    private var directories: [URL] = []
    override func tearDown() async throws {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories.removeAll()
    }
    private func temporaryDirectory(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-\(name)-\(UUID().uuidString)", isDirectory: true)
        directories.append(url); return url
    }

    /// Writes the files a downloaded Parakeet has (placeholder contents), leaving out the listed relative paths.
    @discardableResult
    private func writeParakeet(in models: URL, omitting omitted: Set<String> = [], empty: Set<String> = [], extra: [String] = []) throws -> URL {
        let folder = ParakeetModelFiles.folder(in: models)
        var files = [ParakeetModelFiles.vocabulary, "config.json"]
        for compiled in ParakeetModelFiles.compiledModels {
            files += WhisperModelFiles.compiledModelFiles.map { "\(compiled).mlmodelc/\($0)" } + ["\(compiled).mlmodelc/metadata.json"]
        }
        for file in files + extra where !omitted.contains(file) {
            let url = folder.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(empty.contains(file) ? [] : Array("fixture".utf8)).write(to: url)
        }
        return folder
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<400 { if condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        throw LocalCommandError(message: "The Parakeet fixture did not settle")
    }

    // MARK: Catalog and selection

    func testParakeetComesFirstAndIsTheRecommendationAndANewInstallsSelection() {
        XCTAssertEqual(SpeechModelCatalog.parakeet, "parakeet-tdt-0.6b-v2")
        XCTAssertEqual(SpeechModelCatalog.offered, ["parakeet-tdt-0.6b-v2", "tiny", "base", "small", "large-v3-v20240930_626MB"])
        XCTAssertEqual(SpeechModelCatalog.recommended, SpeechModelCatalog.parakeet)
        XCTAssertEqual(Preferences().whisperModel, SpeechModelCatalog.parakeet, "a new install selects Parakeet")
        XCTAssertEqual(SpeechModelCatalog.family("parakeet-tdt-0.6b-v2"), .parakeet)
        XCTAssertEqual(SpeechModelCatalog.family("small"), .whisper)
        XCTAssertEqual(SpeechModelCatalog.languages("parakeet-tdt-0.6b-v2"), "english")
        XCTAssertEqual(SpeechModelCatalog.languages("large-v3-v20240930_626MB"), "multilingual")
        XCTAssertEqual(SpeechModelCatalog.label("base"), "Whisper base", "Whisper's status lines read as before")
        XCTAssertEqual(SpeechModelCatalog.label(SpeechModelCatalog.parakeet), "Parakeet")
    }

    /// A saved Whisper selection is kept: an existing install is never moved to Parakeet or made to download.
    func testASavedWhisperSelectionIsKept() throws {
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(SavedState())) as? [String: Any])
        var preferences = try XCTUnwrap(state["preferences"] as? [String: Any])
        preferences["whisperModel"] = "base"; state["preferences"] = preferences
        let decoded = try JSONDecoder().decode(SavedState.self, from: JSONSerialization.data(withJSONObject: state))
        XCTAssertEqual(decoded.preferences.whisperModel, "base")

        let directory = temporaryDirectory("saved-whisper")
        let first = AppModel(storageDirectory: directory, enableSystemIntegration: false)
        first.preferences.whisperModel = "small"; first.save(); first.shutdown()
        let reopened = AppModel(storageDirectory: directory, enableSystemIntegration: false); defer { reopened.shutdown() }
        XCTAssertEqual(reopened.preferences.whisperModel, "small")
        XCTAssertEqual(AppBackend(model: reopened).providerSettings()["whisper_model"] as? String, "small")
    }

    func testRowsNameEachModelsFamilyAndLanguagesWithParakeetFirst() async throws {
        let model = AppModel(storageDirectory: temporaryDirectory("rows"), enableSystemIntegration: false); defer { model.shutdown() }
        let backend = AppBackend(model: model)
        let settings = backend.providerSettings()
        XCTAssertEqual(settings["whisper_model"] as? String, SpeechModelCatalog.parakeet)
        XCTAssertEqual(settings["recommended_whisper_model"] as? String, "parakeet-tdt-0.6b-v2")
        let value = try await backend.invoke("sayzen_get_whisper_models", [:])
        let rows = try XCTUnwrap(value as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["id"] as? String }, SpeechModelCatalog.offered)
        XCTAssertEqual(rows.map { $0["family"] as? String }, ["parakeet", "whisper", "whisper", "whisper", "whisper"])
        XCTAssertEqual(rows.map { $0["languages"] as? String }, ["english", "multilingual", "multilingual", "multilingual", "multilingual"])
        let keys: Set<String> = ["id", "family", "languages", "downloaded", "selected", "ready", "in_use", "state", "progress", "files"]
        for row in rows { XCTAssertEqual(Set(row.keys), keys) }
        XCTAssertEqual(rows[0]["selected"] as? Bool, true)
        XCTAssertEqual(rows[0]["files"] as? String, "missing")
    }

    // MARK: Files on disk

    func testParakeetLivesInItsOwnFolderAndCountsOnlyWhenComplete() throws {
        let models = temporaryDirectory("files")
        XCTAssertEqual(ParakeetModelFiles.folder(in: models).standardizedFileURL.path,
                       models.appendingPathComponent("parakeet/parakeet-tdt-0.6b-v2").standardizedFileURL.path)
        XCTAssertEqual(ParakeetModelFiles.compiledModels.map { "\($0).mlmodelc" }.sorted(), ["Decoder.mlmodelc", "Encoder.mlmodelc", "JointDecision.mlmodelc", "Preprocessor.mlmodelc"])
        XCTAssertEqual(ParakeetModelFiles.vocabulary, "parakeet_vocab.json")
        XCTAssertTrue(ParakeetModelFiles.isComplete(try writeParakeet(in: temporaryDirectory("complete"))))
        XCTAssertFalse(ParakeetModelFiles.isComplete(try writeParakeet(in: temporaryDirectory("no-vocab"), omitting: ["parakeet_vocab.json"])))
        XCTAssertFalse(ParakeetModelFiles.isComplete(try writeParakeet(in: temporaryDirectory("no-weights"), omitting: ["Encoder.mlmodelc/weights/weight.bin"])))
        XCTAssertFalse(ParakeetModelFiles.isComplete(try writeParakeet(in: temporaryDirectory("empty"), empty: ["Decoder.mlmodelc/weights/weight.bin"])))
        XCTAssertFalse(ParakeetModelFiles.isComplete(try writeParakeet(in: temporaryDirectory("partial"), extra: ["Encoder.mlmodelc/weights/weight.bin.partial"])),
                       "a file still downloading")

        let service = ParakeetService(modelsDirectory: models)
        XCTAssertFalse(service.hasCachedModel(SpeechModelCatalog.parakeet))
        XCTAssertFalse(service.hasIncompleteModel(SpeechModelCatalog.parakeet), "no folder: missing, not incomplete")
        try writeParakeet(in: models, omitting: ["JointDecision.mlmodelc/model.mil"])
        XCTAssertTrue(service.hasIncompleteModel(SpeechModelCatalog.parakeet))
        try writeParakeet(in: models)
        XCTAssertTrue(service.hasCachedModel(SpeechModelCatalog.parakeet))
        XCTAssertFalse(service.hasCachedModel("base"), "Parakeet's service answers only for Parakeet")
    }

    func testDeletingParakeetRemovesExactlyItsFolder() throws {
        let models = temporaryDirectory("delete")
        let folder = try writeParakeet(in: models)
        let sibling = ParakeetModelFiles.parent(in: models).appendingPathComponent("keep")
        let whisper = WhisperModelFiles.folder(for: "tiny", in: models)
        for directory in [sibling, whisper] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        try SpeechModels(whisper: WhisperService(defaults: UserDefaults(suiteName: "com.sayzen.tests.\(UUID().uuidString)")!, modelsDirectory: models),
                         parakeet: ParakeetService(modelsDirectory: models)).deleteModel(SpeechModelCatalog.parakeet)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: whisper.path), "Whisper's models stay")
    }

    // MARK: Download, cancel, load

    func testDownloadReportsProgressThenLoadsAndWarmsUpOnce() async throws {
        let models = temporaryDirectory("download")
        let engine = FakeParakeetEngine(text: "Hello there.")
        var progressSeen: [Double] = []
        let service = ParakeetService(modelsDirectory: models, download: { [unowned self] parent, progress in
            XCTAssertEqual(parent.standardizedFileURL, ParakeetModelFiles.parent(in: models).standardizedFileURL)
            progress(0.5)
            try await Task.sleep(for: .milliseconds(30))
            return try self.writeParakeet(in: models)
        }, load: { folder in
            XCTAssertEqual(folder.standardizedFileURL, ParakeetModelFiles.folder(in: models).standardizedFileURL)
            return engine
        })
        let observer = service.$downloadProgress.sink { if let value = $0 { progressSeen.append(value) } }
        defer { observer.cancel() }
        try await service.prepare(model: SpeechModelCatalog.parakeet)
        XCTAssertTrue(service.isReady)
        XCTAssertEqual(service.stage, .ready)
        XCTAssertEqual(service.loadedModelName, SpeechModelCatalog.parakeet)
        XCTAssertTrue(progressSeen.contains(0.5))
        XCTAssertEqual(engine.passes, 1, "one warm-up pass before it counts as ready")
        try await service.prepare(model: SpeechModelCatalog.parakeet)
        XCTAssertEqual(engine.passes, 1, "already ready: nothing runs again")
        do { try await service.prepare(model: "base"); XCTFail("Parakeet's service prepares only Parakeet") } catch {}
    }

    func testCancellingADownloadStopsItAndRemovesPartialFiles() async throws {
        let models = temporaryDirectory("cancel")
        let started = expectation(description: "download started")
        var cancelled = false
        let service = ParakeetService(modelsDirectory: models, download: { parent, progress in
            // Like FluidAudio: files land in the model's folder, the one in flight as `.partial`.
            let folder = ParakeetModelFiles.folder(in: models)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("Encoder.mlmodelc/weights"), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: folder.appendingPathComponent("parakeet_vocab.json"))
            try Data("partial".utf8).write(to: folder.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin.partial"))
            progress(0.25); started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) } catch { cancelled = true; throw error }
            return folder
        }, load: { _ in FakeParakeetEngine(text: "") })
        let preparation = Task { try await service.prepare(model: SpeechModelCatalog.parakeet) }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertTrue(service.isPreparing(SpeechModelCatalog.parakeet))
        XCTAssertFalse(service.hasIncompleteModel(SpeechModelCatalog.parakeet), "a download under way is not incomplete")
        preparation.cancel()
        do { try await preparation.value; XCTFail("a cancelled download does not finish") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(cancelled, "the transfer itself was cancelled")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ParakeetModelFiles.folder(in: models).path))
        XCTAssertFalse(service.isReady)
        XCTAssertEqual(service.stage, .idle)
    }

    /// Switching away during a download and straight back: the cancelled download, still unwinding, must not delete the
    /// files of the download that replaced it.
    func testACancelledDownloadNeverRemovesItsReplacementsFiles() async throws {
        let models = temporaryDirectory("replace")
        let started = expectation(description: "first download started")
        var calls = 0
        let service = ParakeetService(modelsDirectory: models, download: { [self] parent, progress in
            calls += 1
            if calls == 1 {
                started.fulfill()
                do { try await Task.sleep(for: .seconds(30)) } catch {
                    // The transfer takes a moment to stop after it is cancelled.
                    try? await Task.sleep(for: .milliseconds(150))
                    throw CancellationError()
                }
            }
            // The replacement's transfer is in flight while the cancelled one unwinds; its files must survive that.
            let partial = ParakeetModelFiles.folder(in: models).appendingPathComponent("Encoder.mlmodelc/weights/weight.bin.partial")
            try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("partial".utf8).write(to: partial)
            try await Task.sleep(for: .milliseconds(400))
            guard FileManager.default.fileExists(atPath: partial.path) else { throw ProviderError.incompleteModelDownload }
            try FileManager.default.removeItem(at: partial)
            return try self.writeParakeet(in: models)
        }, load: { _ in FakeParakeetEngine(text: "") })
        let first = Task { try await service.prepare(model: SpeechModelCatalog.parakeet) }
        await fulfillment(of: [started], timeout: 5)
        service.unload()
        try await service.prepare(model: SpeechModelCatalog.parakeet)
        _ = try? await first.value
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(service.isReady)
        XCTAssertTrue(service.hasCachedModel(SpeechModelCatalog.parakeet), "the replacement's files are still there")
    }

    func testADownloadThatEndsShortFailsAsIncomplete() async throws {
        let models = temporaryDirectory("short")
        let service = ParakeetService(modelsDirectory: models, download: { [unowned self] _, _ in
            try self.writeParakeet(in: models, omitting: ["Decoder.mlmodelc/coremldata.bin"])
        }, load: { _ in FakeParakeetEngine(text: "") })
        do { try await service.prepare(model: SpeechModelCatalog.parakeet); XCTFail("an incomplete download is not loaded") }
        catch { XCTAssertEqual(error as? ProviderError, .incompleteModelDownload) }
        XCTAssertEqual(service.stage, .failed)
        XCTAssertFalse(service.isReady)
    }

    // MARK: Transcription

    func testTokensBecomeWordsTimedFromTheirFirstToLastToken() {
        let tokens = [ParakeetToken(text: " Hel", start: 0.08, end: 0.16), ParakeetToken(text: "lo", start: 0.16, end: 0.32),
                      ParakeetToken(text: ",", start: 0.32, end: 0.4), ParakeetToken(text: " it", start: 0.56, end: 0.64),
                      ParakeetToken(text: "'s", start: 0.64, end: 0.72), ParakeetToken(text: "\u{2581}Sayzen", start: 0.8, end: 1.2),
                      ParakeetToken(text: " ", start: 1.2, end: 1.28), ParakeetToken(text: "2", start: 1.28, end: 1.36),
                      ParakeetToken(text: "<unk>", start: 1.36, end: 1.44), ParakeetToken(text: ".", start: 1.44, end: 1.52)]
        XCTAssertEqual(ParakeetTranscript.words(tokens), [
            LiveWords.Word(text: "Hello,", start: 0.08, end: 0.4), LiveWords.Word(text: "it's", start: 0.56, end: 0.72),
            LiveWords.Word(text: "Sayzen", start: 0.8, end: 1.2), LiveWords.Word(text: "2.", start: 1.28, end: 1.52)
        ])
        XCTAssertEqual(ParakeetTranscript.words([ParakeetToken(text: "ing", start: 0, end: 0.1)]).map(\.text), ["ing"], "a first token always starts a word")
        XCTAssertTrue(ParakeetTranscript.words([]).isEmpty)
    }

    /// Parakeet v2 wrote the name as "Saison" in a real run on a synthesized voice; the wake phrase still hears it.
    func testTheWakePhraseHearsParakeetsSpellingOfTheName() {
        XCTAssertEqual(WakePhrase.remainder(after: "Hey Saison, what time is it?"), "what time is it")
    }

    func testParakeetHearsEnglishWhateverTheLanguageAndPadsShortAudio() async throws {
        let models = temporaryDirectory("transcribe")
        try writeParakeet(in: models)
        let engine = FakeParakeetEngine(text: " Send it. ", tokens: [ParakeetToken(text: " Send", start: 0, end: 0.3), ParakeetToken(text: " it", start: 0.3, end: 0.5), ParakeetToken(text: ".", start: 0.5, end: 0.6)])
        let speech = SpeechModels(whisper: WhisperService(defaults: UserDefaults(suiteName: "com.sayzen.tests.\(UUID().uuidString)")!, modelsDirectory: models),
                                  parakeet: ParakeetService(modelsDirectory: models, load: { _ in engine }))
        try await speech.prepare(model: SpeechModelCatalog.parakeet)
        XCTAssertTrue(speech.isReady)
        XCTAssertEqual(speech.status, "Parakeet · runs locally")
        XCTAssertFalse(speech.takesVocabularyPrompt)
        let text = try await speech.transcribe(audioPath: "/tmp/sayzen-none.wav", language: "auto", vocabulary: [VocabularyEntry(spoken: "x", written: "y")])
        XCTAssertEqual(text, "Send it.")
        XCTAssertEqual(engine.files.last?.path, "/tmp/sayzen-none.wav")
        let preview = try await speech.preview(samples: [Float](repeating: 0.1, count: 2_000), language: nil)
        XCTAssertEqual(preview.text, "Send it.")
        XCTAssertEqual(preview.words.map(\.text), ["Send", "it."])
        XCTAssertEqual(engine.sampleCounts.last, 4_800, "audio under 0.3 s is padded to FluidAudio's minimum")

        engine.text = "   "
        do { _ = try await speech.transcribe(audioPath: "/tmp/sayzen-none.wav", language: "en"); XCTFail("nothing heard") }
        catch { XCTAssertEqual(error as? ProviderError, .emptyTranscription) }
    }

    /// One engine is loaded at a time: preparing Whisper unloads Parakeet and the state shown is Whisper's.
    func testChoosingTheOtherFamilyUnloadsTheFirst() async throws {
        let models = temporaryDirectory("switch")
        try writeParakeet(in: models)
        let engine = FakeParakeetEngine(text: "hi")
        let speech = SpeechModels(whisper: WhisperService(defaults: UserDefaults(suiteName: "com.sayzen.tests.\(UUID().uuidString)")!, modelsDirectory: models,
                                                          download: { _, _, _ in throw ProviderError.invalidResponse }),
                                  parakeet: ParakeetService(modelsDirectory: models, load: { _ in engine }))
        try await speech.prepare(model: SpeechModelCatalog.parakeet)
        XCTAssertEqual(speech.loadedModelName, SpeechModelCatalog.parakeet)
        do { try await speech.prepare(model: "tiny"); XCTFail("the fake Whisper download fails") } catch {}
        XCTAssertFalse(speech.parakeet.isReady)
        XCTAssertNil(speech.loadedModelName)
        XCTAssertFalse(speech.isReady)
        XCTAssertEqual(speech.stage, .failed, "Whisper's state is the one shown")
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(engine.unloaded, "Parakeet's models were freed")
    }

    /// The app's own path: Settings loads Parakeet, the row reads in use, and a conversation's words get the
    /// Dictionary afterwards since Parakeet takes no prompt.
    func testTheAppLoadsParakeetAndConversationsGetTheDictionary() async throws {
        let directory = temporaryDirectory("app")
        let engine = FakeParakeetEngine(text: "ask say zen about it")
        var downloads = 0
        let model = AppModel(storageDirectory: directory, enableSystemIntegration: false, parakeetDownloader: { [unowned self] parent, progress in
            downloads += 1; progress(1)
            return try self.writeParakeet(in: parent.deletingLastPathComponent())
        }, parakeetLoader: { _ in engine })
        defer { model.shutdown() }
        let backend = AppBackend(model: model)
        _ = try await backend.invoke("sayzen_load_whisper", ["model": SpeechModelCatalog.parakeet])
        try await wait { model.modelReady && model.phase == .idle }
        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(backend.providerSettings()["whisper_in_use"] as? String, SpeechModelCatalog.parakeet)
        XCTAssertEqual(backend.providerSettings()["downloaded_models"] as? [String], [SpeechModelCatalog.parakeet])
        let value = try await backend.invoke("sayzen_get_whisper_models", [:])
        let rows = try XCTUnwrap(value as? [[String: Any]])
        XCTAssertEqual(rows.first?["ready"] as? Bool, true)
        XCTAssertEqual(rows.first?["files"] as? String, "complete")

        model.vocabulary = [VocabularyEntry(spoken: "say zen", written: "Sayzen")]
        let heard = try await model.conversationTranscript(URL(fileURLWithPath: "/tmp/sayzen-turn.wav"))
        XCTAssertEqual(heard, "ask Sayzen about it")

        _ = try await backend.invoke("sayzen_delete_whisper_model", ["model": SpeechModelCatalog.parakeet])
        XCTAssertFalse(model.modelReady)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ParakeetModelFiles.folder(in: model.whisperModelsDirectory).path))
        XCTAssertEqual(model.preferences.whisperModel, SpeechModelCatalog.parakeet, "the selection waits for a new download")
    }
}

/// A loaded Parakeet that answers with a fixed transcript and records what it was given.
private final class FakeParakeetEngine: ParakeetEngine, @unchecked Sendable {
    var text: String
    var tokens: [ParakeetToken]
    private(set) var passes = 0
    private(set) var sampleCounts: [Int] = []
    private(set) var files: [URL] = []
    private(set) var unloaded = false
    init(text: String, tokens: [ParakeetToken] = []) { self.text = text; self.tokens = tokens }
    func transcribe(samples: [Float]) async throws -> ParakeetTranscript {
        passes += 1; sampleCounts.append(samples.count)
        return ParakeetTranscript(text: text, tokens: tokens)
    }
    func transcribe(file: URL) async throws -> ParakeetTranscript {
        files.append(file)
        return ParakeetTranscript(text: text, tokens: tokens)
    }
    func unload() async { unloaded = true }
}
