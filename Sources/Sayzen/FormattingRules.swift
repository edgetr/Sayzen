import Foundation

/// Formatting rules as the engine stores and the interface edits them. Every rule has a look (`mode` raw or ai,
/// `style` formal, casual or lowercase, and optional `custom_prompt`), and `target.kind` says where it applies:
///
/// - `all_apps`: Everywhere, for apps that are nothing in particular. Exactly one; it can't be deleted.
/// - `category`: one per FormattingCategory (id `category-<kind>`). The look of every app of that kind, out of
///   the box through FormattingCatalog. These can't be deleted; turned off, their apps use Everywhere.
/// - `app` (a bundle ID) or `site` (a host, kept from older rules): the user's choice for one place. `category`
///   says what it is (null: nothing in particular). With `custom` it uses its own look, otherwise its kind's.
enum FormattingRules {
    static let everywhereID = "all-apps"
    static let styles: Set<String> = ["formal", "casual", "lowercase"]
    private static let promptLimit = 500

    static func categoryID(_ category: FormattingCategory) -> String { "category-\(category.rawValue)" }
    /// Trim and collapse whitespace, as AppBackend.cleaned does.
    private static func cleaned(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping }

    static var defaults: [[String: Any]] { [everywhereDefault] + FormattingCategory.allCases.map(categoryDefault) }
    static var everywhereDefault: [String: Any] {
        ["id": everywhereID, "name": "All apps", "target": ["kind": "all_apps"], "mode": "ai", "style": "formal", "custom_prompt": "", "enabled": true]
    }
    static func categoryDefault(_ category: FormattingCategory) -> [String: Any] {
        ["id": categoryID(category), "name": category.name, "target": ["kind": "category", "category": category.rawValue],
         "mode": "ai", "style": category.defaultStyle, "custom_prompt": "", "enabled": true]
    }

    // MARK: Migration

    /// Brings a stored rule list to the current shape without losing what the user set. Rules from before
    /// categories (`places` rules naming several apps and websites) become one `app` or `site` rule per place,
    /// keeping their look while they were on; the built-in email rule's look becomes the Email category's.
    /// Running it again changes nothing.
    static func migrate(_ stored: [[String: Any]]) -> [[String: Any]] {
        var everywhere: [String: Any]?
        var categories: [FormattingCategory: [String: Any]] = [:]
        var places: [[String: Any]] = [], keys = Set<String>()
        func addPlace(_ rule: [String: Any]) {
            guard let target = rule["target"] as? [String: Any], let key = placeKey(target), keys.insert(key).inserted else { return }
            places.append(rule)
        }
        for rule in stored {
            guard let target = rule["target"] as? [String: Any], let kind = target["kind"] as? String else { continue }
            switch kind {
            case "all_apps": if everywhere == nil { everywhere = rule }
            case "category":
                if let category = (target["category"] as? String).flatMap(FormattingCategory.init(rawValue:)), categories[category] == nil { categories[category] = rule }
            case "app", "site": addPlace(rule)
            case "places":
                let id = rule["id"] as? String ?? UUID().uuidString, enabled = rule["enabled"] as? Bool ?? true
                let mode = rule["mode"] as? String ?? "ai", style = rule["style"] as? String ?? "formal", prompt = rule["custom_prompt"] as? String ?? ""
                let scopes = (target["scopes"] as? [[String: Any]] ?? []).compactMap { try? validScope($0) }
                if id == "builtin-email" {
                    if categories[.email] == nil {
                        var email = categoryDefault(.email)
                        email["mode"] = mode; email["style"] = style; email["custom_prompt"] = prompt; email["enabled"] = enabled
                        categories[.email] = email
                    }
                    // Places the user added to the email rule stay email; Gmail and Outlook are in the catalog.
                    for (index, scope) in scopes.enumerated() where !["mail.google.com", "outlook.live.com"].contains(scope["host"] as? String ?? "") {
                        addPlace(placeRule(id: "\(id)-\(index)", scope: scope, category: .email, custom: false, mode: mode, style: style, prompt: prompt))
                    }
                } else {
                    for (index, scope) in scopes.enumerated() {
                        // A rule that was off didn't apply, so its places now follow what they are; its look is kept for later.
                        addPlace(placeRule(id: index == 0 ? id : "\(id)-\(index)", scope: scope, category: catalogCategory(scope: scope),
                                           custom: enabled, mode: mode, style: style, prompt: prompt))
                    }
                }
            default: continue
            }
        }
        return [everywhere ?? everywhereDefault] + FormattingCategory.allCases.map { categories[$0] ?? categoryDefault($0) } + places
    }

    private static func placeRule(id: String, scope: [String: Any], category: FormattingCategory?, custom: Bool, mode: String, style: String, prompt: String) -> [String: Any] {
        let name = scope["label"] as? String ?? scope["host"] as? String ?? ""
        return ["id": id, "name": name, "target": scope, "category": category?.rawValue ?? NSNull(), "custom": custom,
                "mode": ["raw", "ai"].contains(mode) ? mode : "ai", "style": styles.contains(style) ? style : "formal",
                "custom_prompt": mode == "raw" ? "" : prompt, "enabled": true]
    }

    private static func catalogCategory(scope: [String: Any]) -> FormattingCategory? {
        if scope["kind"] as? String == "site" { return FormattingCatalog.entry(host: scope["host"] as? String, path: nil)?.category }
        return FormattingCatalog.entry(bundleID: bundleID(of: scope))?.category
    }

    // MARK: Places

    /// The bundle ID a macOS `app` target names.
    static func bundleID(of target: [String: Any]) -> String? {
        guard target["kind"] as? String == "app", let identity = target["identity"] as? [String: Any],
              identity["platform"] as? String == "macos", identity["kind"] as? String == "bundle_id" else { return nil }
        return identity["value"] as? String
    }

    /// One key per place, so no app or website has two rules.
    static func placeKey(_ target: [String: Any]) -> String? {
        switch target["kind"] as? String {
        case "app":
            guard let identity = target["identity"] as? [String: Any] else { return nil }
            return "app:\(identity["platform"] as? String ?? ""):\(identity["kind"] as? String ?? ""):\(identity["value"] as? String ?? "")"
        case "site": return (target["host"] as? String).map { "site:\($0)" }
        default: return nil
        }
    }

    static func validScope(_ scope: [String: Any]) throws -> [String: Any] {
        let label = cleaned(scope["label"] as? String ?? "")
        if scope["kind"] as? String == "app", let identity = scope["identity"] as? [String: Any],
           let platform = identity["platform"] as? String, !platform.isEmpty,
           let kind = identity["kind"] as? String, !kind.isEmpty,
           let value = identity["value"] as? String, !value.isEmpty {
            return ["kind": "app", "identity": ["platform": platform, "kind": kind, "value": value], "label": label.isEmpty ? value : label]
        }
        if scope["kind"] as? String == "site", let rawHost = scope["host"] as? String {
            let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !host.isEmpty, !host.contains(where: { "/@?# ".contains($0) }), let parts = URLComponents(string: "https://" + host), let parsedHost = parts.host, !parsedHost.isEmpty else { throw LocalCommandError(message: "Enter a valid website host.") }
            return ["kind": "site", "host": host.hasPrefix("www.") ? String(host.dropFirst(4)) : host, "label": label.isEmpty ? host : label]
        }
        throw LocalCommandError(message: "Invalid formatting application or website.")
    }

    // MARK: Editing

    /// Validates an add or edit of `draft` against `rules` and returns the rule to store under `id`.
    static func validated(draft input: [String: Any], id: String, editing: [String: Any]?, in rules: [[String: Any]]) throws -> [String: Any] {
        guard let target = input["target"] as? [String: Any], let kind = target["kind"] as? String,
              let mode = input["mode"] as? String, ["raw", "ai"].contains(mode),
              let style = input["style"] as? String, styles.contains(style),
              let enabled = input["enabled"] as? Bool else { throw LocalCommandError(message: "Invalid formatting rule.") }
        let prompt = input["custom_prompt"] as? String ?? ""
        guard prompt.unicodeScalars.count <= promptLimit else { throw LocalCommandError(message: "Extra instructions can be at most 500 characters.") }
        var rule: [String: Any] = ["id": id, "mode": mode, "style": style, "custom_prompt": mode == "raw" ? "" : prompt.trimmingCharacters(in: .whitespacesAndNewlines), "enabled": enabled]
        let editingTarget = editing?["target"] as? [String: Any]
        switch kind {
        case "all_apps", "category":
            // Everywhere and the kinds are built in: they can be restyled, never added or moved.
            guard let editing, editingTarget?["kind"] as? String == kind,
                  kind == "all_apps" || editingTarget?["category"] as? String == target["category"] as? String else { throw LocalCommandError(message: "Built-in formatting rules can be changed, but not added.", code: "built_in") }
            rule["name"] = editing["name"]; rule["target"] = editingTarget
        case "app", "site":
            let scope = try validScope(target)
            guard let key = placeKey(scope) else { throw LocalCommandError(message: "Invalid formatting application or website.") }
            if let editingTarget, placeKey(editingTarget) != key { throw LocalCommandError(message: "A rule's app can't be changed.") }
            if rules.contains(where: { $0["id"] as? String != id && ($0["target"] as? [String: Any]).flatMap(placeKey) == key }) {
                throw LocalCommandError(message: "That app already has its own formatting.", code: "conflict")
            }
            let rawCategory = input["category"]
            let category = (rawCategory as? String).flatMap(FormattingCategory.init(rawValue:))
            guard rawCategory == nil || rawCategory is NSNull || category != nil else { throw LocalCommandError(message: "Invalid kind of app.") }
            let name = cleaned(input["name"] as? String ?? scope["label"] as? String ?? "")
            rule["name"] = name.isEmpty ? scope["label"] : name
            rule["target"] = scope; rule["category"] = category?.rawValue ?? NSNull(); rule["custom"] = input["custom"] as? Bool ?? false
            rule["enabled"] = true
        default: throw LocalCommandError(message: "Invalid formatting rule target.")
        }
        return rule
    }

    static func isBuiltIn(_ rule: [String: Any]) -> Bool {
        let kind = (rule["target"] as? [String: Any])?["kind"] as? String
        return kind == "all_apps" || kind == "category"
    }

    // MARK: Resolving

    /// The look that applies to one dictation, and the kind of place it goes to.
    struct Resolved: Equatable {
        let mode: String
        let style: String
        let customPrompt: String
        let category: FormattingCategory?
        /// The app or website turns pasted Markdown into formatting (FormattingCatalog.Entry.markdown).
        var markdown = false
    }

    /// Picks the look for the focused app and, in a browser, the page. The most specific wins: the user's own
    /// rule for a website, then a catalogued website (following the user's rule for its app, if any), then the
    /// user's rule for the app, then the catalogued app's kind, then Everywhere. Nil when Everywhere is off.
    static func resolve(_ rules: [[String: Any]], appBundleID: String?, websiteHost: String?, websitePath: String? = nil) -> Resolved? {
        let host = websiteHost.map { $0.lowercased().replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression) }
        // Whether the place takes Markdown is a fact about the app, whatever kind or look the user gave it.
        let markdown = (FormattingCatalog.entry(host: host, path: websitePath) ?? FormattingCatalog.entry(bundleID: appBundleID))?.markdown ?? false
        func look(_ rule: [String: Any], _ category: FormattingCategory?) -> Resolved {
            Resolved(mode: rule["mode"] as? String ?? "ai", style: rule["style"] as? String ?? "formal",
                     customPrompt: rule["custom_prompt"] as? String ?? "", category: category, markdown: markdown)
        }
        let everywhere = rules.first { ($0["target"] as? [String: Any])?["kind"] as? String == "all_apps" && $0["enabled"] as? Bool == true }.map { look($0, nil) }
        func kind(_ category: FormattingCategory) -> Resolved? {
            rules.first { rule in
                let target = rule["target"] as? [String: Any]
                return target?["kind"] as? String == "category" && target?["category"] as? String == category.rawValue && rule["enabled"] as? Bool == true
            }.map { look($0, category) } ?? everywhere
        }
        func place(_ key: String) -> [String: Any]? { rules.first { ($0["target"] as? [String: Any]).flatMap(placeKey) == key } }
        func appRule(_ bundleID: String) -> [String: Any]? { place("app:macos:bundle_id:\(bundleID)") }
        func follow(_ rule: [String: Any]) -> Resolved? {
            let category = (rule["category"] as? String).flatMap(FormattingCategory.init(rawValue:))
            if rule["custom"] as? Bool == true { return look(rule, category) }
            return category.map(kind) ?? everywhere
        }
        if let host, let rule = place("site:\(host)") { return follow(rule) }
        if let entry = FormattingCatalog.entry(host: host, path: websitePath) {
            if let rule = entry.bundleIDs.lazy.compactMap(appRule).first { return follow(rule) }
            return kind(entry.category)
        }
        if let appBundleID, !appBundleID.isEmpty, let rule = appRule(appBundleID) { return follow(rule) }
        if let entry = FormattingCatalog.entry(bundleID: appBundleID) { return kind(entry.category) }
        return everywhere
    }

    /// The cleanup prompt for a resolved look: the base, the style, the layout for the kind of place, then the
    /// user's own words (FormattingPrompt).
    static func prompt(for resolved: Resolved) -> String {
        FormattingPrompt.system(style: resolved.style, category: resolved.category, markdown: resolved.markdown, custom: resolved.customPrompt)
    }
}
