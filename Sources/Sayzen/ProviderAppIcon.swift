import Foundation

/// Which installed app a name stands for (`get_provider_app_icon`): a validated name matched against app bundles' file
/// names, never a fixed map.
enum ProviderAppIcon {
    private static let cache = ProviderIconLookupCache()
    static func validatedName(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.count <= 60, !name.hasPrefix("."), !name.contains(where: { "/:\\".contains($0) }),
              !name.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) else { return nil }
        return name
    }
    static func bundleIdentifier(for provider: String, applicationRoots: [URL]? = nil) async -> String? {
        guard !Task.isCancelled, let name = validatedName(provider) else { return nil }
        let roots = applicationRoots ?? [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications"), FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        let key = roots.map(\.path).joined(separator: "\u{0}") + "\u{0}" + name.lowercased()
        if let cached = await cache.value(for: key) { return Task.isCancelled ? nil : cached.bundleIdentifier }
        let worker = Task.detached(priority: .utility) { findBundleIdentifier(name: name, roots: roots) }
        return await withTaskCancellationHandler(operation: {
            let result = await worker.value
            guard !Task.isCancelled else { return nil }
            await cache.set(ProviderIconLookup(bundleIdentifier: result), for: key)
            return Task.isCancelled ? nil : result
        }, onCancel: { worker.cancel() })
    }
    private static func findBundleIdentifier(name: String, roots: [URL]) -> String? {
        let expected = name.lowercased()
        for root in roots {
            guard !Task.isCancelled, let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            var examined = 0
            while let file = files.nextObject() as? URL {
                guard !Task.isCancelled, examined < 2000 else { break }; examined += 1
                guard file.pathExtension == "app", file.deletingPathExtension().lastPathComponent.lowercased() == expected,
                      (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                return Bundle(url: file)?.bundleIdentifier
            }
        }
        return nil
    }
}

/// A small cache that keeps what was asked for most recently.
struct RecentLookups<Key: Hashable, Value> {
    private let capacity: Int
    private var entries: [Key: Value] = [:]
    private var order: [Key] = []
    init(capacity: Int) { self.capacity = max(1, capacity) }
    mutating func value(for key: Key) -> Value? {
        guard let value = entries[key] else { return nil }
        order.removeAll { $0 == key }; order.append(key)
        return value
    }
    mutating func set(_ value: Value, for key: Key) {
        entries[key] = value; order.removeAll { $0 == key }; order.append(key)
        if order.count > capacity { entries.removeValue(forKey: order.removeFirst()) }
    }
}
private struct ProviderIconLookup { let bundleIdentifier: String? }
private actor ProviderIconLookupCache {
    private var cache = RecentLookups<String, ProviderIconLookup>(capacity: 32)
    func value(for key: String) -> ProviderIconLookup? { cache.value(for: key) }
    func set(_ value: ProviderIconLookup, for key: String) { cache.set(value, for: key) }
}
