import Foundation

/// Request-owned mutable attachment. Only the matching approval can remove it;
/// the captured bytes never follow subsequent clipboard or focus changes.
@MainActor final class AgentTaskAttachment {
    var image: CommandImageContext?
    private var context: [String: String]
    init(_ image: CommandImageContext?, userWords: String = "", selection: String = "", pageURL: String? = nil) {
        self.image = image
        context = [:]
        if !userWords.isEmpty { context["userWords"] = String(userWords.prefix(32_000)) }
        if !selection.isEmpty { context["selection"] = String(selection.prefix(32_000)) }
        if let pageURL { context["pageURL"] = pageURL }
    }
    func remove(_ field: String) { context[field] = nil }
    func preview(adding prepared: [String: Any], application: String? = nil) -> [String: Any] {
        var shown = prepared.filter { !$0.key.hasPrefix("_") }
        for (key, value) in context { shown[key] = value }
        if context["selection"] != nil { shown["selectionApp"] = application as Any? ?? NSNull() }
        return shown
    }
    func applying(to arguments: [String: Any]) -> [String: Any] {
        var input = arguments
        for field in ["userWords", "selection", "pageURL"] { input["_" + field] = context[field] }
        if let image { input["_image"] = ["mediaType": image.mediaType, "data": image.data] }
        else { input["attach_image"] = false }
        return input
    }
}
