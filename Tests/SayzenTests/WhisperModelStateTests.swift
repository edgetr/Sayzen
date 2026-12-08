import Foundation
import XCTest
@testable import Sayzen

/// Which Whisper model is downloaded, selected and in use, deleting and cancelling, and the fn key setting.
/// Every model folder here is a temporary fixture; nothing reads or writes the person's own models.
@MainActor final class WhisperModelStateTests: XCTestCase {
    private var directories: [URL] = []
    override func tearDown() async throws {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories.removeAll()
    }
    private func temporaryDirectory(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-\(name)-\(UUID().uuidString)", isDirectory: true)
        directories.append(url); return url
    }
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "com.sayzen.tests.\(UUID().uuidString)")! }

    /// Writes the files a downloaded variant has (contents are placeholders), leaving out the listed relative paths.
    @discardableResult
    private func writeModel(_ name: String, in models: URL, omitting omitted: Set<String> = [], empty: Set<String> = []) throws -> URL {
        let folder = WhisperModelFiles.folder(for: name, in: models)
        var files = ["config.json", "generation_config.json"]
        for compiled in WhisperModelFiles.compiledModels {
            files += WhisperModelFiles.compiledModelFiles.map { "\(compiled).mlmodelc/\($0)" } + ["\(compiled).mlmodelc/metadata.json"]
        }
        for file in files where !omitted.contains(file) {
            let url = folder.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(empty.contains(file) ? [] : Array("fixture".utf8)).write(to: url)
        }
        return folder
    }
    private func engine(_ name: String, prepare: @escaping (String) async throws -> Void = { _ in }) -> (AppModel, AppBackend) {
        let services = VoicePipelineServices(start: { _ in throw CancellationError() }, stop: { throw CancellationError() }, cleanup: {},
                                             transcribe: { _, _, _ in throw CancellationError() }, apiKey: { _ in "" }, prepare: prepare)
        let model = AppModel(storageDirectory: temporaryDirectory(name), enableSystemIntegration: false, voicePipeline: services)
        return (model, AppBackend(model: model))
    }
    private func load(_ model: String, _ engine: (AppModel, AppBackend)) async throws {
        _ = try await engine.1.invoke("sayzen_load_whisper", ["model": model])
        try await wait { engine.0.modelReady && engine.0.phase == .idle }
    }

    // MARK: Files on disk

    func testAModelIsDownloadedOnlyWhenEveryFileIsThere() throws {
        let models = temporaryDirectory("models"), store = defaults()
        XCTAssertTrue(WhisperModelFiles.isComplete(try writeModel("tiny", in: models)))
        XCTAssertFalse(WhisperModelFiles.isComplete(try writeModel("base", in: models, omitting: ["TextDecoder.mlmodelc/weights/weight.bin"])), "a partial download")
        XCTAssertFalse(WhisperModelFiles.isComplete(try writeModel("small", in: models, empty: ["AudioEncoder.mlmodelc/weights/weight.bin"])), "an empty weights file")
        // A recorded folder that lost files does not count, and the standard folder is found without a record.
        let service = WhisperService(defaults: store, modelsDirectory: models)
        store.set(models.appendingPathComponent("moved").path, forKey: "whisper.model-folder.tiny")
        XCTAssertEqual(service.modelFolder(for: "tiny")?.standardizedFileURL, WhisperModelFiles.folder(for: "tiny", in: models).standardizedFileURL)
        store.set(WhisperModelFiles.folder(for: "base", in: models).path, forKey: "whisper.model-folder.base")
        XCTAssertFalse(service.hasCachedModel("base"))
    }

    func testDeletingRemovesTheModelAndItsDownloadRecordsOnlyInsideTheModelsFolder() throws {
        let base = temporaryDirectory("delete"), models = base.appendingPathComponent("Models"), outside = base.appendingPathComponent("Outside")
        let store = defaults(), service = WhisperService(defaults: store, modelsDirectory: models)
        let tiny = try writeModel("tiny", in: models)
        let cache = WhisperModelFiles.downloadCache(for: "tiny", in: models)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        store.set(outside.path, forKey: "whisper.model-folder.small")
        try service.deleteModel("tiny")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tiny.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        try service.deleteModel("small")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path), "a folder outside the models directory is never removed")
    }

    // MARK: One source of truth for the selected model

    /// In use means selected, loaded and ready; deleting it moves to another downloaded model, and deleting the last
    /// leaves the selection waiting for a download.
    func testInUseIsTheLoadedSelectedModelAndDeletingItMovesToAnother() async throws {
        let fixture = engine("selection"); let (model, backend) = fixture
        defer { model.shutdown() }
        try writeModel("tiny", in: model.whisperModelsDirectory); try writeModel("base", in: model.whisperModelsDirectory)
        try await load("base", fixture)
        XCTAssertEqual(backend.providerSettings()["whisper_in_use"] as? String, "base")
        _ = try await backend.invoke("sayzen_save_provider_settings", ["settings": ["whisper_model": "tiny"]])
        XCTAssertTrue(backend.providerSettings()["whisper_in_use"] is NSNull, "base loaded earlier while tiny is selected: neither is in use")
        let rows = try await whisperRows(backend)
        XCTAssertTrue(rows.allSatisfy { $0["ready"] as? Bool == false })

        try await load("base", fixture)
        _ = try await backend.invoke("sayzen_delete_whisper_model", ["model": "base"])
        XCTAssertEqual(model.preferences.whisperModel, "tiny")
        try await wait { model.modelReady && model.phase == .idle }
        _ = try await backend.invoke("sayzen_delete_whisper_model", ["model": "tiny"])
        XCTAssertFalse(model.modelReady)
        XCTAssertEqual(model.preferences.whisperModel, "tiny", "the selection stays, waiting for a new download")
        let remaining = try await whisperRows(backend)
        XCTAssertTrue(remaining.allSatisfy { $0["downloaded"] as? Bool == false })
    }

    /// Delete the model in Finder: the next check reports it missing everywhere and a recording takes the "model missing"
    /// path; another model on this Mac takes over without a download.
    func testAModelRemovedInFinderIsReportedMissing() async throws {
        let fixture = engine("finder-removed"); let (model, backend) = fixture
        defer { model.shutdown() }
        model.checksWhisperFilesOverride = true
        let folder = try writeModel("base", in: model.whisperModelsDirectory)
        try await load("base", fixture)
        XCTAssertEqual(model.whisperReadinessForRecording(), .ready)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("AudioEncoder.mlmodelc/weights/weight.bin"))
        XCTAssertTrue(backend.providerSettings()["whisper_in_use"] is NSNull, "even before the check runs, nothing claims it is in use")
        XCTAssertTrue(model.verifyWhisperFiles())
        XCTAssertFalse(model.modelReady)
        XCTAssertEqual(backend.providerSettings()["model_files"] as? String, "incomplete")
        XCTAssertEqual(model.whisperReadinessForRecording(), .missing)
        try writeModel("tiny", in: model.whisperModelsDirectory)
        XCTAssertEqual(model.whisperReadinessForRecording(), .loading, "another model still here takes over")
        XCTAssertEqual(model.preferences.whisperModel, "tiny")
        XCTAssertEqual(model.phase, .idle, "a background load does not block recording")
    }

    // MARK: Setup and cancelling

    func testCancellingADownloadStopsItAndRemovesPartialFiles() async throws {
        let models = temporaryDirectory("cancel")
        let started = expectation(description: "download started")
        var cancelled = false
        let service = WhisperService(defaults: defaults(), modelsDirectory: models, download: { variant, base, progress in
            // Like WhisperKit: files land one by one in the variant folder, partial bytes in the download cache.
            let folder = WhisperModelFiles.folder(for: variant, in: base), cache = WhisperModelFiles.downloadCache(for: variant, in: base)
            for directory in [folder, cache] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
            try Data("{}".utf8).write(to: folder.appendingPathComponent("config.json"))
            try Data("partial".utf8).write(to: cache.appendingPathComponent("weight.bin.etag.incomplete"))
            progress(0.25); started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) } catch { cancelled = true; throw error }
            return folder
        })
        let preparation = Task { try await service.prepare(model: "small") }
        await fulfillment(of: [started], timeout: 5)
        preparation.cancel()
        do { try await preparation.value; XCTFail("a cancelled download does not finish") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(cancelled, "the transfer itself was cancelled")
        XCTAssertFalse(FileManager.default.fileExists(atPath: WhisperModelFiles.folder(for: "small", in: models).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: WhisperModelFiles.downloadCache(for: "small", in: models).path))
        XCTAssertFalse(service.isReady)
    }

    func testAFailedOrCancelledSetupNeverClaimsReadiness() async throws {
        let (failing, failingBackend) = engine("setup-failure", prepare: { _ in throw ProviderError.invalidResponse })
        defer { failing.shutdown() }
        _ = try await failingBackend.invoke("sayzen_load_whisper", ["model": "small"])
        try await wait { failing.phase == .error }
        XCTAssertFalse(failing.modelReady)

        // A cancelled old setup finishing late cannot overwrite the next one.
        let gate = PreparationGate()
        let (model, backend) = engine("setup-cancelled", prepare: { try await gate.wait($0) })
        defer { model.shutdown(); gate.finishAll() }
        _ = try await backend.invoke("sayzen_load_whisper", ["model": "tiny"])
        try await wait { gate.pending["tiny"] != nil }
        model.cancel()
        _ = try await backend.invoke("sayzen_load_whisper", ["model": "small"])
        try await wait { gate.pending["small"] != nil }
        gate.finish("tiny")
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(model.phase, .preparing)
        XCTAssertFalse(model.modelReady)
        gate.finish("small")
        try await wait { model.modelReady && model.phase == .idle }
        XCTAssertEqual(backend.providerSettings()["whisper_model"] as? String, "small")
    }

    /// Only the assistant needs a provider key; dictation falls back to local formatting.
    func testDictationWorksWithoutAProviderKey() async throws {
        let dictation = engine("no-key"), assistant = engine("no-key-assistant")
        defer { dictation.0.shutdown(); assistant.0.shutdown() }
        try await load("tiny", dictation); try await load("tiny", assistant)
        dictation.0.requiresDictationCleanup = true
        dictation.0.toggleRecording(mode: .dictation)
        XCTAssertNotEqual(dictation.0.phase, .error)
        dictation.0.cancel()
        assistant.0.toggleRecording(mode: .assistant)
        XCTAssertEqual(assistant.0.phase, .error)
        XCTAssertTrue(assistant.0.modelReady, "a missing key does not unload Whisper")
    }

    func testFnConflictsOnlyWithAShortcutOnFnAloneAndProblemsGetTheirOwnNotices() {
        let fn: [String: Any] = ["primary_keycode": 63, "primary_is_modifier": true, "required_flags": 0]
        let fnSpace: [String: Any] = ["primary_keycode": 49, "primary_is_modifier": false, "required_flags": 0x800000]
        XCTAssertEqual(FnKeyUsage.payload(raw: nil, hotkeys: ["push_to_talk": fn, "persistent": fnSpace], listenerReady: true)["conflict"] as? Bool, true)
        XCTAssertEqual(FnKeyUsage.payload(raw: NSNumber(value: 0), hotkeys: ["push_to_talk": fn], listenerReady: true)["conflict"] as? Bool, false, "fn does nothing")
        XCTAssertEqual(FnKeyUsage.payload(raw: NSNumber(value: 2), hotkeys: ["persistent": fnSpace], listenerReady: true)["conflict"] as? Bool, false,
                       "fn with another key does not trigger the Globe action")
        let failed: [String: Any] = ["code": "capture_start_failed", "message": "The microphone could not start."]
        XCTAssertEqual(ToastNotice.recording(event: "transcription-error", payload: failed, mode: .dictation, microphoneDenied: true)?.kind, "microphone_denied")
        XCTAssertEqual(ToastNotice.recording(event: "transcription-error", payload: ["code": CaptureStartupWatchdog.errorCode], mode: .dictation)?.kind, "microphone_timeout")
        XCTAssertNil(ToastNotice.recording(event: "transcription-error", payload: failed, mode: .assistant), "the island shows the assistant's errors")
        XCTAssertEqual(ToastNotice.model(missing: true).kind, "model_missing")
    }

    private func whisperRows(_ backend: AppBackend) async throws -> [[String: Any]] {
        let value = try await backend.invoke("sayzen_get_whisper_models", [:])
        return try XCTUnwrap(value as? [[String: Any]])
    }
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<400 { if condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        throw LocalCommandError(message: "The Whisper fixture did not settle")
    }
}

@MainActor private final class PreparationGate {
    var pending: [String: CheckedContinuation<Void, Error>] = [:]
    func wait(_ model: String) async throws { try await withCheckedThrowingContinuation { pending[model] = $0 } }
    func finish(_ model: String) { pending.removeValue(forKey: model)?.resume() }
    func finishAll() { let values = pending.values; pending.removeAll(); for continuation in values { continuation.resume(throwing: CancellationError()) } }
}
