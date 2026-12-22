import XCTest
@testable import Sayzen

/// Each provider's model picker: the newest of each family up front, older ones under legacy, and OpenRouter's full list.
final class ProviderModelCatalogTests: XCTestCase {
    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text + "T00:00:00Z")! }
    private func anthropic(_ id: String, _ day: String) -> ModelCatalogBuilder.AnthropicModel { .init(id: id, displayName: id, createdAt: date(day)) }

    func testAnthropicFeaturesTheNewestOfEachFamilyAndANewReleaseMovesItsPredecessorToLegacy() {
        let models = [anthropic("claude-opus-5-5", "2026-09-21"), anthropic("claude-sonnet-5-5", "2026-09-28"), anthropic("claude-fable-5-1", "2026-08-31"),
                      anthropic("claude-haiku-5-5", "2026-09-10"), anthropic("claude-opus-5", "2026-07-23"), anthropic("claude-mythos-5-1", "2026-08-31")]
        let catalog = ModelCatalogBuilder.anthropic(models)
        XCTAssertEqual(catalog.featured.map(\.modelID), ["claude-fable-5-1", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"])
        XCTAssertEqual(catalog.legacy.map(\.value), ["claude-mythos-5-1", "claude-opus-5"])
        XCTAssertFalse(catalog.allowsCustomModel)
        let newer = ModelCatalogBuilder.anthropic(models + [anthropic("claude-opus-5-6", "2026-12-01")])
        XCTAssertEqual(newer.legacy.first?.value, "claude-opus-5-5")
        XCTAssertEqual(ModelCatalogBuilder.resolve("latest:opus", provider: .anthropic, catalog: newer), "claude-opus-5-6")
        // Exact IDs stay as they are.
        XCTAssertEqual(ModelCatalogBuilder.resolve("claude-opus-5", provider: .anthropic, catalog: nil), "claude-opus-5")
    }

    func testAnthropicUsesTheListsOwnFamiliesAndReleaseOrder() {
        func model(_ id: String, _ name: String, _ created: Date?, _ line: String?) -> ModelCatalogBuilder.AnthropicModel { .init(id: id, displayName: name, createdAt: created, line: line) }
        let catalog = ModelCatalogBuilder.anthropic([
            // Released without a known date: the list gives the epoch, and its place in the list still makes it the newest.
            model("claude-opus-6", "Claude Opus 6", Date(timeIntervalSince1970: 0), "opus"),
            model("claude-new-1", "Claude New 1", date("2027-01-10"), "new"), model("claude-opus-5-6", "Claude Opus 5.6", date("2026-12-01"), "opus"),
            model("claude-opus-lab", "Claude Opus Lab", date("2026-11-20"), ""), model("claude-new-0", "Claude New 0", date("2026-11-01"), "new"),
            model("claude-sonnet-5-6", "Claude Sonnet 5.6", date("2026-10-30"), nil),
        ])
        XCTAssertEqual(catalog.featured.map(\.label), ["Fable 5.2", "Opus 6", "Sonnet 5.6", "Haiku 5.5", "New 1"])
        XCTAssertEqual(catalog.featured.map(\.value), ["latest:fable", "latest:opus", "latest:sonnet", "latest:haiku", "claude-new-1"])
        XCTAssertEqual(catalog.legacy.map(\.value), ["claude-opus-5-6", "claude-opus-lab", "claude-new-0"], "a model in no family is never taken for the newest of one")
    }

    @MainActor func testBeforeTheListIsFetchedTheBuiltInModelsStandInAndAChosenOlderOneStays() async throws {
        let built = ModelCatalogBuilder.fallback(for: .anthropic)
        XCTAssertEqual(built.featured.map(\.label), ["Fable 5.2", "Opus 5.6", "Sonnet 5.6", "Haiku 5.5"])
        XCTAssertEqual(built.legacy.map(\.label), ["Fable 5.1", "Opus 5.5", "Sonnet 5.5", "Haiku 4.5"])
        XCTAssertEqual(ModelCatalogBuilder.resolve("latest:fable", provider: .anthropic, catalog: nil), "claude-fable-5-2")
        XCTAssertTrue(ModelCatalogBuilder.fallback(for: .openAI).legacy.isEmpty)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-picker-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = AppModel(storageDirectory: folder, enableSystemIntegration: false)
        let backend = AppBackend(model: model, migration: LocalMigration(databaseURL: folder.appendingPathComponent("absent/flow.sqlite")))
        _ = try await backend.invoke("sayzen_save_provider_settings", ["settings": ["anthropic_model": "claude-opus-5-5"]])
        // A list that can't be fetched leaves the built-in one.
        do { try await model.modelCatalogs.refresh(.anthropic) { _ in throw URLError(.notConnectedToInternet) }; XCTFail("Expected a failure") } catch {}
        func picker() async throws -> (selected: String?, featured: [String], legacy: [String]) {
            let answer = try await backend.invoke("sayzen_get_model_catalog", ["provider": "anthropic"]) as? [String: Any]
            let values = { (key: String) in (answer?[key] as? [[String: String]] ?? []).compactMap { $0["model_id"] } }
            return (answer?["selected"] as? String, values("featured"), values("legacy"))
        }
        let before = try await picker()
        XCTAssertEqual(before.selected, "claude-opus-5-5"); XCTAssertTrue(before.legacy.contains("claude-opus-5-5"))
        // The next list has a newer Opus: it takes the family's place by itself, and the chosen model is untouched.
        let list = [anthropic("claude-opus-5-7", "2027-02-01"), anthropic("claude-opus-5-6", "2026-12-01"), anthropic("claude-opus-5-5", "2026-09-21")]
        try await model.modelCatalogs.refresh(.anthropic) { _ in ModelCatalogBuilder.anthropic(list) }
        let after = try await picker()
        XCTAssertEqual(after.featured[1], "claude-opus-5-7"); XCTAssertEqual(after.legacy, ["claude-opus-5-6", "claude-opus-5-5"])
        XCTAssertEqual(after.selected, "claude-opus-5-5"); XCTAssertEqual(model.selectedModel(for: .anthropic), "claude-opus-5-5")
        _ = try await backend.invoke("sayzen_save_provider_settings", ["settings": ["anthropic_model": "latest:opus"]])
        XCTAssertEqual(model.selectedModel(for: .anthropic), "claude-opus-5-7")
    }

    func testOpenAIGroupsFamiliesAndLeavesOutNonChatModels() {
        let ids = ["gpt-6-astra", "gpt-6.1-sol", "gpt-6-sol", "gpt-5.6-terra", "gpt-6-luna", "gpt-6-astra-2026-09-03", "gpt-image-2.5-flare", "gpt-realtime-2", "text-embedding-3-large"]
        let catalog = ModelCatalogBuilder.openAI(ids.enumerated().map { ModelCatalogBuilder.OpenAIModel(id: $0.element, created: 1_000 - $0.offset) })
        XCTAssertEqual(catalog.featured.map(\.modelID), ["gpt-6-astra", "gpt-6.1-sol", "gpt-5.6-terra", "gpt-6-luna"])
        XCTAssertEqual(catalog.legacy.map(\.value), ["gpt-6-sol", "gpt-6-astra-2026-09-03"])
    }

    func testOpenRouterOffersTheFreeRouterAndTheMostUsedTextModels() {
        let models: [ModelCatalogBuilder.OpenRouterModel] = [
            .init(id: "deepseek/deepseek-v4.1-flash", name: "DeepSeek V4.1 Flash", canonicalSlug: "deepseek/deepseek-v4.1-flash-20261017", outputsText: true),
            .init(id: "z-ai/glm-5.3-flash", name: "GLM 5.3 Flash", canonicalSlug: "z-ai/glm-5.3-flash-20260930", outputsText: true),
            .init(id: "openrouter/free", name: "Free Models Router", canonicalSlug: "openrouter/free", outputsText: true),
            .init(id: "google/image-maker", name: "Image Maker", canonicalSlug: "google/image-maker", outputsText: false),
        ]
        let rankings: [ModelCatalogBuilder.RankingRow] = [
            .init(permaslug: "deepseek/deepseek-v4.1-flash-20261017", tokens: 30), .init(permaslug: "z-ai/glm-5.3-flash-20260930", tokens: 12),
            .init(permaslug: "openrouter/free", tokens: 90), .init(permaslug: "google/image-maker", tokens: 80), .init(permaslug: "other", tokens: 500),
        ]
        let catalog = ModelCatalogBuilder.openRouter(models: models, rankings: rankings)
        XCTAssertEqual(catalog.featured.map(\.value), ["openrouter/free", "deepseek/deepseek-v4.1-flash", "z-ai/glm-5.3-flash"])
        XCTAssertTrue(catalog.allowsCustomModel)
        // Without rankings, only the built-in picks the list still has.
        XCTAssertEqual(ModelCatalogBuilder.openRouter(models: models, rankings: []).featured.map(\.value), ["openrouter/free", "deepseek/deepseek-v4.1-flash"])
    }

    // MARK: OpenRouter's full list

    /// The shape of `GET https://openrouter.ai/api/v1/models`, trimmed to the fields Sayzen reads.
    private static let openRouterFixture = Data(#"""
    {"data":[
      {"id":"openrouter/free","name":"Free Models Router","architecture":{"output_modalities":["text"]},"pricing":{"prompt":"0","completion":"0"}},
      {"id":"anthropic/claude-sonnet-5.5","name":"Anthropic: Claude Sonnet 5.5","context_length":1000000,"architecture":{"output_modalities":["text"]},"pricing":{"prompt":"0.000002"}},
      {"id":"anthropic/claude-sonnet-5.5:batch","name":"Anthropic: Claude Sonnet 5.5 (batch)","architecture":{"output_modalities":["text"]}},
      {"id":"anthropic/claude-opus-5.5","name":"Anthropic: Claude Opus 5.5","architecture":{"output_modalities":["text"]},"pricing":{"prompt":"0.000004"}},
      {"id":"google/gemma-4-31b-it:free","name":"Google: Gemma 4 31B (free)","architecture":{"output_modalities":["text"]},"pricing":{"prompt":"0","completion":"0"}},
      {"id":"black-forest-labs/flux-3","name":"FLUX 3","architecture":{"output_modalities":["image"]}},
      {"id":"","name":"Nameless"},
      {"id":"anthropic/claude-opus-5.5","name":"Duplicate entry"}
    ]}
    """#.utf8)

    func testParsingAndSearchingOpenRouterKeepWhatThePickerNeeds() throws {
        let models = try ModelCatalogBuilder.parseOpenRouterModels(Self.openRouterFixture)
        XCTAssertEqual(models.count, 6, "nameless and duplicate rows are dropped")
        XCTAssertEqual(models.filter(\.isFree).map(\.id), ["openrouter/free", "google/gemma-4-31b-it:free"])
        XCTAssertThrowsError(try ModelCatalogBuilder.parseOpenRouterModels(Data(#"{"models":[]}"#.utf8)))
        let ids = { (query: String) in ModelCatalogBuilder.searchOpenRouter(models, query: query).results.map(\.id) }
        // Base models before their variants; every word matches, in any order, ignoring case and accents.
        XCTAssertEqual(ids("sonnet"), ["anthropic/claude-sonnet-5.5", "anthropic/claude-sonnet-5.5:batch"])
        XCTAssertEqual(ids("5.5 OPUS"), ["anthropic/claude-opus-5.5"])
        XCTAssertEqual(ids("gémma free"), ["google/gemma-4-31b-it:free"])
        XCTAssertEqual(ids("flux"), [], "models that cannot answer in text are left out")
        XCTAssertEqual(ModelCatalogBuilder.searchOpenRouter(models, query: "a", limit: 2).results.count, 2)
    }

    @MainActor func testDirectoryFetchesOncePerSessionAndRetriesAfterFailure() async throws {
        let counter = FetchCounter()
        let models = try ModelCatalogBuilder.parseOpenRouterModels(Self.openRouterFixture)
        let directory = OpenRouterDirectory {
            if await counter.next() == 1 { throw URLError(.notConnectedToInternet) }
            try await Task.sleep(nanoseconds: 20_000_000)
            return models
        }
        do { _ = try await directory.all(); XCTFail("Expected the first fetch to fail") } catch {}
        async let first = directory.all(), second = directory.all()
        let (a, b) = try await (first, second)
        XCTAssertEqual(a, models); XCTAssertEqual(b, models)
        _ = try await directory.all()
        let cached = await counter.count
        XCTAssertEqual(cached, 2, "two waiting callers share one fetch")
        _ = try await directory.all(refresh: true)
        let refreshed = await counter.count
        XCTAssertEqual(refreshed, 3)
    }

    @MainActor func testSearchCommandAnswersFromTheSessionListAndNamesThePickedModel() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-search-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = AppModel(storageDirectory: folder, enableSystemIntegration: false)
        let backend = AppBackend(model: model, migration: LocalMigration(databaseURL: folder.appendingPathComponent("absent/flow.sqlite")))
        let fixture = try ModelCatalogBuilder.parseOpenRouterModels(Self.openRouterFixture)
        model.openRouterDirectory = OpenRouterDirectory { fixture }
        let found = try await backend.invoke("sayzen_search_openrouter_models", ["query": "sonnet"])
        XCTAssertEqual((found as? [String: Any])?["total"] as? Int, 2)
        _ = try await backend.invoke("sayzen_save_provider_settings", ["settings": ["openrouter_model": "anthropic/claude-opus-5.5"]])
        let picked = try await backend.invoke("sayzen_get_model_catalog", ["provider": "openrouter"])
        XCTAssertEqual((picked as? [String: Any])?["selected_label"] as? String, "Anthropic: Claude Opus 5.5")
        do { _ = try await backend.invoke("sayzen_search_openrouter_models", ["query": String(repeating: "a", count: 201)]); XCTFail("Expected rejection") }
        catch let error as LocalCommandError { XCTAssertEqual(error.code, "invalid_query") }
        model.openRouterDirectory = OpenRouterDirectory { throw URLError(.notConnectedToInternet) }
        do { _ = try await backend.invoke("sayzen_search_openrouter_models", ["query": "sonnet"]); XCTFail("Expected rejection") }
        catch let error as LocalCommandError { XCTAssertEqual(error.code, "catalog_unavailable"); XCTAssertTrue(error.retryable) }
    }
}

private actor FetchCounter {
    private(set) var count = 0
    func next() -> Int { count += 1; return count }
}
