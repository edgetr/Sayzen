import Foundation
import os

/// One entry in a provider's model picker. Featured Anthropic and OpenAI entries use a `latest:<family>`
/// value, so a saved choice follows new releases of that family; legacy entries (the picker's "See more") pin an
/// exact model ID.
struct ModelChoice: Codable, Equatable {
    let value: String
    let label: String
    let modelID: String
}

struct ModelCatalog: Codable, Equatable {
    var featured: [ModelChoice]
    var legacy: [ModelChoice]
    var fetchedAt: Date?

    var allowsCustomModel: Bool { featured.first?.modelID == ModelCatalogBuilder.openRouterFreeRouter.modelID }

    func object(selected: String) -> [String: Any] {
        let encode = { (choices: [ModelChoice]) in choices.map { ["value": $0.value, "label": $0.label, "model_id": $0.modelID] } }
        return ["featured": encode(featured), "legacy": encode(legacy), "allows_custom": allowsCustomModel, "selected": selected,
                "fetched_at": fetchedAt.map { $0.timeIntervalSince1970 * 1000 } as Any? ?? NSNull()]
    }
}

enum ModelCatalogBuilder {
    static let latestPrefix = "latest:"

    struct Family {
        let key: String
        let fallbackID: String
        let fallbackLabel: String
        var value: String { ModelCatalogBuilder.latestPrefix + key }
    }

    // Picker order. The fallback IDs are used until the provider's model list has been fetched once.
    static let anthropicFamilies = [
        Family(key: "fable", fallbackID: "claude-fable-5-2", fallbackLabel: "Fable 5.2"),
        Family(key: "opus", fallbackID: "claude-opus-5-6", fallbackLabel: "Opus 5.6"),
        Family(key: "sonnet", fallbackID: "claude-sonnet-5-6", fallbackLabel: "Sonnet 5.6"),
        Family(key: "haiku", fallbackID: "claude-haiku-5-5", fallbackLabel: "Haiku 5.5"),
    ]
    /// The version before each family's newest, under "See more" until the model list has been fetched once. The IDs are
    /// the list's own, so one chosen here is still found in it afterwards.
    static let anthropicOlder = [
        ModelChoice(value: "claude-fable-5-1", label: "Fable 5.1", modelID: "claude-fable-5-1"),
        ModelChoice(value: "claude-opus-5-5", label: "Opus 5.5", modelID: "claude-opus-5-5"),
        ModelChoice(value: "claude-sonnet-5-5", label: "Sonnet 5.5", modelID: "claude-sonnet-5-5"),
        ModelChoice(value: "claude-haiku-4-5-20251001", label: "Haiku 4.5", modelID: "claude-haiku-4-5-20251001"),
    ]
    static let openAIFamilies = [
        Family(key: "astra", fallbackID: "gpt-6-astra", fallbackLabel: "GPT-6 Astra"),
        Family(key: "sol", fallbackID: "gpt-6.1-sol", fallbackLabel: "GPT-6.1 Sol"),
        Family(key: "terra", fallbackID: "gpt-5.6-terra", fallbackLabel: "GPT-5.6 Terra"),
        Family(key: "luna", fallbackID: "gpt-6-luna", fallbackLabel: "GPT-6 Luna"),
    ]
    static let openRouterFreeRouter = ModelChoice(value: "openrouter/free", label: "Free models router", modelID: "openrouter/free")
    static let openRouterPopularCount = 3
    /// Offered after the free router until OpenRouter's usage rankings are known (they need the user's key).
    static let openRouterRecommended = [
        ModelChoice(value: "anthropic/claude-sonnet-5.6", label: "Anthropic: Claude Sonnet 5.6", modelID: "anthropic/claude-sonnet-5.6"),
        ModelChoice(value: "google/gemini-3.5-flash", label: "Google: Gemini 3.5 Flash", modelID: "google/gemini-3.5-flash"),
        ModelChoice(value: "deepseek/deepseek-v4.1-flash", label: "DeepSeek: DeepSeek V4.1 Flash", modelID: "deepseek/deepseek-v4.1-flash"),
    ]

    static func defaultValue(for provider: LLMProvider) -> String {
        switch provider {
        // The newest Haiku and Luna: quick and inexpensive for cleanup and short answers, at medium reasoning
        // (ReasoningEffort). A `latest:` value follows each new release of the family.
        case .anthropic: return anthropicFamilies[3].value
        case .openAI: return openAIFamilies[3].value
        case .openRouter: return openRouterFreeRouter.value
        }
    }

    static func fallback(for provider: LLMProvider) -> ModelCatalog {
        let featured: [ModelChoice]
        switch provider {
        case .anthropic: featured = anthropicFamilies.map { ModelChoice(value: $0.value, label: $0.fallbackLabel, modelID: $0.fallbackID) }
        case .openAI: featured = openAIFamilies.map { ModelChoice(value: $0.value, label: $0.fallbackLabel, modelID: $0.fallbackID) }
        case .openRouter: featured = [openRouterFreeRouter] + openRouterRecommended
        }
        return ModelCatalog(featured: featured, legacy: provider == .anthropic ? anthropicOlder : [], fetchedAt: nil)
    }

    /// Turns a saved picker value into the model ID sent to the provider.
    static func resolve(_ value: String, provider: LLMProvider, catalog: ModelCatalog?) -> String {
        guard value.hasPrefix(latestPrefix) else { return value }
        let source = catalog ?? fallback(for: provider)
        if let match = source.featured.first(where: { $0.value == value }) { return match.modelID }
        return fallback(for: provider).featured.first(where: { $0.value == value })?.modelID
            ?? fallback(for: provider).featured.first?.modelID ?? value
    }

    // MARK: Anthropic

    struct AnthropicModel: Equatable {
        let id: String
        let displayName: String
        let createdAt: Date?
        /// The family as the list names it: "" for a model in none, nil where the list doesn't say.
        var line: String? = nil
    }

    /// The newest model of each family, then every other one, newest first. A family Sayzen doesn't know yet joins the
    /// newest models only when the list itself names it, and pins its exact ID: there is no built-in model to use if
    /// the list stops offering it.
    static func anthropic(_ models: [AnthropicModel], fetchedAt: Date = Date()) -> ModelCatalog {
        let newestFirst = releasedNewestFirst(models)
        let label = { (model: AnthropicModel) in model.displayName.hasPrefix("Claude ") ? String(model.displayName.dropFirst(7)) : model.displayName }
        var featured = anthropicFamilies.map { family -> ModelChoice in
            guard let newest = newestFirst.first(where: { anthropicFamily(of: $0) == family.key }) else {
                return ModelChoice(value: family.value, label: family.fallbackLabel, modelID: family.fallbackID)
            }
            return ModelChoice(value: family.value, label: label(newest), modelID: newest.id)
        }
        var seen = Set(anthropicFamilies.map(\.key))
        for model in newestFirst {
            guard let line = model.line, !line.isEmpty, seen.insert(line).inserted else { continue }
            featured.append(ModelChoice(value: model.id, label: label(model), modelID: model.id))
        }
        let featuredIDs = Set(featured.map(\.modelID))
        let legacy = newestFirst.filter { !featuredIDs.contains($0.id) }
            .map { ModelChoice(value: $0.id, label: label($0), modelID: $0.id) }
        return ModelCatalog(featured: featured, legacy: legacy, fetchedAt: fetchedAt)
    }

    /// By release date, newest first. The list comes in that order and gives a model whose date isn't known the epoch,
    /// so such a model keeps its place after the one listed before it instead of dropping to the end.
    private static func releasedNewestFirst(_ models: [AnthropicModel]) -> [AnthropicModel] {
        var before = Date.distantFuture
        let dated = models.enumerated().map { index, model in
            if let date = model.createdAt, date.timeIntervalSince1970 > 0 { before = date }
            return (model: model, date: before, index: index)
        }
        return dated.sorted { $0.date != $1.date ? $0.date > $1.date : $0.index < $1.index }.map(\.model)
    }

    /// The list's own word for the family. Without one, "Claude Opus 5.5" -> "opus", or the ID's words for unusual
    /// display names.
    private static func anthropicFamily(of model: AnthropicModel) -> String? {
        if let line = model.line { return line }
        let keys = Set(anthropicFamilies.map(\.key))
        let words = model.displayName.lowercased().split(separator: " ").map(String.init)
        return words.first(where: keys.contains) ?? model.id.split(separator: "-").map(String.init).first(where: keys.contains)
    }

    // MARK: OpenAI

    struct OpenAIModel: Equatable {
        let id: String
        let created: Int
    }

    /// Chat-capable families only; audio, image, embedding and similar endpoints are left out.
    private static let openAIExcluded = ["image", "realtime", "audio", "tts", "transcribe", "whisper", "embedding",
                                         "moderation", "search", "dall-e", "live", "codex", "instruct", "translate"]

    static func openAI(_ models: [OpenAIModel], fetchedAt: Date = Date()) -> ModelCatalog {
        var newest: [String: (version: [Int], model: OpenAIModel)] = [:]
        for model in models {
            guard let match = model.id.wholeMatch(of: #/gpt-(\d+(?:\.\d+)*)-(\w+)/#),
                  openAIFamilies.contains(where: { $0.key == String(match.2) }) else { continue }
            let version = match.1.split(separator: ".").compactMap { Int($0) }
            let key = String(match.2)
            if let current = newest[key], !isNewer(version, model.created, than: current.version, current.model.created) { continue }
            newest[key] = (version, model)
        }
        let featured = openAIFamilies.map { family -> ModelChoice in
            guard let model = newest[family.key]?.model else { return ModelChoice(value: family.value, label: family.fallbackLabel, modelID: family.fallbackID) }
            return ModelChoice(value: family.value, label: openAILabel(model.id), modelID: model.id)
        }
        let featuredIDs = Set(featured.map(\.modelID))
        let legacy = models
            .filter { model in
                let id = model.id.lowercased()
                return (id.hasPrefix("gpt-") || id.wholeMatch(of: #/o\d.*/#) != nil) && !featuredIDs.contains(model.id)
                    && !openAIExcluded.contains(where: id.contains)
            }
            .sorted { $0.created != $1.created ? $0.created > $1.created : $0.id < $1.id }
            .map { ModelChoice(value: $0.id, label: openAILabel($0.id), modelID: $0.id) }
        return ModelCatalog(featured: featured, legacy: legacy, fetchedAt: fetchedAt)
    }

    private static func isNewer(_ version: [Int], _ created: Int, than other: [Int], _ otherCreated: Int) -> Bool {
        for index in 0..<max(version.count, other.count) {
            let a = index < version.count ? version[index] : 0, b = index < other.count ? other[index] : 0
            if a != b { return a > b }
        }
        return created > otherCreated
    }

    /// "gpt-6.1-sol" -> "GPT-6.1 Sol", "gpt-6-astra-2026-09-03" -> "GPT-6 Astra (2026-09-03)", "o4-mini" -> "o4 Mini".
    static func openAILabel(_ id: String) -> String {
        var parts = id.split(separator: "-").map(String.init)
        var date = ""
        if parts.count >= 3, let last3 = Optional(parts.suffix(3)), last3.allSatisfy({ Int($0) != nil }), last3.first?.count == 4 {
            date = " (" + last3.joined(separator: "-") + ")"
            parts.removeLast(3)
        }
        guard let first = parts.first else { return id }
        var head = first.lowercased() == "gpt" && parts.count > 1 ? "GPT-" + parts[1] : first
        let rest = parts.dropFirst(first.lowercased() == "gpt" && parts.count > 1 ? 2 : 1)
        for word in rest { head += " " + word.prefix(1).uppercased() + word.dropFirst() }
        return head + date
    }

    // MARK: OpenRouter

    struct OpenRouterModel: Equatable {
        let id: String
        let name: String
        let canonicalSlug: String?
        let outputsText: Bool
        var contextLength: Int? = nil
        var isFree = false
    }

    /// Reads OpenRouter's `GET /api/v1/models` list. Entries without an ID are skipped; repeated IDs keep the first.
    static func parseOpenRouterModels(_ data: Data) throws -> [OpenRouterModel] {
        struct Models: Decodable {
            struct Model: Decodable {
                struct Architecture: Decodable { let output_modalities: [String]? }
                struct Pricing: Decodable { let prompt: String?; let completion: String? }
                let id: String; let name: String?; let canonical_slug: String?; let architecture: Architecture?
                let context_length: Int?; let pricing: Pricing?
            }
            let data: [Model]
        }
        guard let result = try? JSONDecoder().decode(Models.self, from: data) else { throw ChatCompletionError.invalidResponse }
        var seen = Set<String>()
        return result.data.filter { !$0.id.isEmpty && $0.id.count <= 256 && seen.insert($0.id).inserted }.map { model in
            let zero = { (price: String?) in price.flatMap(Double.init) == 0 }
            let name = model.name.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : String($0.prefix(200)) } ?? model.id
            return OpenRouterModel(id: model.id, name: name, canonicalSlug: model.canonical_slug,
                                   outputsText: model.architecture?.output_modalities?.contains("text") ?? true,
                                   contextLength: model.context_length.flatMap { $0 > 0 ? $0 : nil },
                                   isFree: model.id.hasSuffix(":free") || (zero(model.pricing?.prompt) && zero(model.pricing?.completion)))
        }
    }

    /// Filters OpenRouter's list as the user types. Every word of the query must appear in the model's name or ID;
    /// exact and leading matches come first, then base models before their `:free`-style variants, then by name.
    static func searchOpenRouter(_ models: [OpenRouterModel], query: String, limit: Int = 40) -> (results: [OpenRouterModel], total: Int) {
        let fold = { (text: String) in text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        let phrase = fold(query).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !phrase.isEmpty else { return ([], 0) }
        let terms = phrase.split(separator: " ").map(String.init)
        let afterVendor = { (text: String, separator: String) in text.range(of: separator).map { String(text[$0.upperBound...]) } ?? text }
        var matches: [(model: OpenRouterModel, rank: Int, variant: Bool)] = []
        for model in models where model.outputsText {
            let id = fold(model.id), name = fold(model.name)
            let haystack = id + " " + name
            guard terms.allSatisfy(haystack.contains) else { continue }
            let rank: Int
            if id == phrase || afterVendor(id, "/") == phrase { rank = 0 }
            else if [id, name, afterVendor(id, "/"), afterVendor(name, ": ")].contains(where: { $0.hasPrefix(phrase) }) { rank = 1 }
            else if haystack.contains(phrase) { rank = 2 }
            else { rank = 3 }
            matches.append((model, rank, model.id.contains(":")))
        }
        matches.sort { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            if a.variant != b.variant { return !a.variant }
            let order = a.model.name.localizedStandardCompare(b.model.name)
            return order == .orderedSame ? a.model.id < b.model.id : order == .orderedAscending
        }
        return (matches.prefix(max(0, limit)).map(\.model), matches.count)
    }

    struct RankingRow: Equatable {
        let permaslug: String
        let tokens: Double
    }

    static func openRouter(models: [OpenRouterModel], rankings: [RankingRow], fetchedAt: Date = Date()) -> ModelCatalog {
        var totals: [String: Double] = [:]
        for row in rankings where row.permaslug != "other" {
            // Variants such as ":free" count toward their base model.
            let base = String(row.permaslug.split(separator: ":").first ?? "")
            totals[base, default: 0] += row.tokens
        }
        var bySlug: [String: OpenRouterModel] = [:]
        for model in models where model.outputsText && !model.id.hasPrefix("openrouter/") && !model.id.contains(":") {
            bySlug[model.canonicalSlug ?? model.id] = model
            bySlug[model.id] = bySlug[model.id] ?? model
        }
        var seen = Set<String>()
        let popular = totals.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .compactMap { bySlug[$0.key] }
            .filter { seen.insert($0.id).inserted }
            .prefix(openRouterPopularCount)
            .map { ModelChoice(value: $0.id, label: $0.name, modelID: $0.id) }
        // Without rankings, the built-in picks that OpenRouter still lists, under its current names.
        let listed = Dictionary(models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let recommended = popular.isEmpty
            ? openRouterRecommended.compactMap { choice in listed[choice.modelID].map { ModelChoice(value: $0.id, label: $0.name, modelID: $0.id) } }
            : Array(popular)
        return ModelCatalog(featured: [openRouterFreeRouter] + recommended, legacy: [], fetchedAt: fetchedAt)
    }
}

/// Every model OpenRouter offers, from its public list (fetched without a key) and kept for this session, so
/// Settings can search all of them as the user types.
@MainActor final class OpenRouterDirectory {
    typealias Fetch = @Sendable () async throws -> [ModelCatalogBuilder.OpenRouterModel]
    private let fetch: Fetch
    private(set) var models: [ModelCatalogBuilder.OpenRouterModel]?
    private var loading: Task<[ModelCatalogBuilder.OpenRouterModel], Error>?

    init(fetch: @escaping Fetch = { try await ChatCompletionClient(provider: .openRouter).openRouterPublicModels() }) { self.fetch = fetch }

    /// The cached list, fetched on first use. Concurrent callers share one request; a failure is not cached.
    func all(refresh: Bool = false) async throws -> [ModelCatalogBuilder.OpenRouterModel] {
        if !refresh, let models { return models }
        if let loading { return try await loading.value }
        let task = Task { [fetch] in try await fetch() }
        loading = task
        defer { loading = nil }
        let result = try await task.value
        models = result
        return result
    }

    func name(of id: String) -> String? { models?.first(where: { $0.id == id })?.name }
}

/// Keeps the last fetched catalog per provider, so pickers and "latest" choices work offline and at launch.
@MainActor final class ModelCatalogStore {
    typealias Fetch = @MainActor (LLMProvider) async throws -> ModelCatalog
    static let staleAfter: TimeInterval = 6 * 60 * 60

    private let defaults: UserDefaults
    private var catalogs: [LLMProvider: ModelCatalog] = [:]
    private var refreshes: [LLMProvider: Task<ModelCatalog, Error>] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        for provider in LLMProvider.allCases {
            if let data = defaults.data(forKey: Self.key(provider)), let catalog = try? JSONDecoder().decode(ModelCatalog.self, from: data) {
                catalogs[provider] = catalog
            }
        }
    }

    func catalog(for provider: LLMProvider) -> ModelCatalog { catalogs[provider] ?? ModelCatalogBuilder.fallback(for: provider) }

    func isStale(_ provider: LLMProvider, now: Date = Date()) -> Bool {
        guard let fetched = catalogs[provider]?.fetchedAt else { return true }
        return now.timeIntervalSince(fetched) > Self.staleAfter
    }

    /// Fetches the provider's current models. Concurrent callers share one request.
    @discardableResult func refresh(_ provider: LLMProvider, using fetch: @escaping Fetch) async throws -> ModelCatalog {
        if let running = refreshes[provider] { return try await running.value }
        let task = Task { @MainActor in try await fetch(provider) }
        refreshes[provider] = task
        defer { refreshes[provider] = nil }
        let catalog = try await task.value
        catalogs[provider] = catalog
        if let data = try? JSONEncoder().encode(catalog) { defaults.set(data, forKey: Self.key(provider)) }
        return catalog
    }

    private static func key(_ provider: LLMProvider) -> String { "model-catalog.\(provider.rawValue)" }
}

/// How hard the model reasons before it answers, chosen per provider in Settings › AI (medium until then: enough for
/// cleanup and short answers without the wait of high). Older models, which don't take the setting, get none, and an
/// OpenAI model that refuses a level is asked without one until another level is chosen.
enum ReasoningEffort {
    static let defaultLevel = "medium"
    /// What Claude 5 and later accept in `output_config.effort`.
    static let anthropicLevels = ["low", "medium", "high", "xhigh", "max"]
    /// The `reasoning_effort` values every GPT family Sayzen sends one to accepts.
    static let openAILevels = ["low", "medium", "high"]
    private struct State { var anthropic = defaultLevel; var openAI = defaultLevel; var refused = Set<String>() }
    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// Follows the levels saved in the preferences; a missing or unknown one is medium.
    static func adopt(_ preferences: Preferences) {
        let anthropic = preferences.anthropicReasoning.flatMap { anthropicLevels.contains($0) ? $0 : nil } ?? defaultLevel
        let openAI = preferences.openAIReasoning.flatMap { openAILevels.contains($0) ? $0 : nil } ?? defaultLevel
        state.withLock { $0.anthropic = anthropic; $0.openAI = openAI }
    }

    /// `output_config.effort` for Claude Fable, Opus, Sonnet and Haiku 5 and later.
    static func anthropic(_ model: String) -> String? {
        guard let match = model.lowercased().wholeMatch(of: #/claude-(?:fable|opus|sonnet|haiku)-(\d+)(?:-\d+)*/#),
              let major = Int(match.1), major >= 5 else { return nil }
        return state.withLock { $0.anthropic }
    }

    /// `reasoning_effort` for the GPT Astra, Sol, Terra and Luna families, version 5 and later.
    static func openAI(_ model: String) -> String? {
        guard let match = model.lowercased().wholeMatch(of: #/gpt-(\d+)(?:\.\d+)*-(?:astra|sol|terra|luna)(?:-[\w-]+)?/#),
              let major = Int(match.1), major >= 5 else { return nil }
        return state.withLock { $0.refused.contains("\(model) \($0.openAI)") ? nil : $0.openAI }
    }

    /// The model turned down `level`; it is asked without one until another level is chosen.
    static func refuse(_ model: String, level: String) { state.withLock { _ = $0.refused.insert("\(model) \(level)") } }
}
