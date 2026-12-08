import Foundation

/// What an app is, for formatting. Each kind has its own built-in way of writing, which the user can restyle.
enum FormattingCategory: String, CaseIterable, Sendable {
    case email, messages, code, notes

    /// The rule name stored with the category's rule. The interface shows its own translated name.
    var name: String {
        switch self {
        case .email: "Email"
        case .messages: "Messages"
        case .code: "Code"
        case .notes: "Notes and documents"
        }
    }

    /// The look a category starts with: messages read casual, everything else polished.
    var defaultStyle: String { self == .messages ? "casual" : "formal" }

    /// The layout added to the cleanup prompt whenever text for this kind of app goes through AI (FormattingPrompt).
    func instruction(markdown: Bool) -> String { FormattingPrompt.layout(self, markdown: markdown) }
    /// The layout for an app that takes pasted text as it is.
    var instruction: String { instruction(markdown: false) }
}

/// The apps and websites Sayzen formats out of the box, by what they are. A website belongs to its app: the
/// app's category, and any change the user makes to the app, apply on the website too.
enum FormattingCatalog {
    struct Entry: Sendable {
        let category: FormattingCategory
        let bundleIDs: [String]
        /// "host" or "host/path": a path matches itself and everything under it.
        let sites: [String]
        /// The app turns pasted Markdown into formatting (headings, checklists), so notes may use it.
        var markdown = false
    }

    static let entries: [Entry] = [
        // Email
        .init(category: .email, bundleIDs: ["com.apple.mail"], sites: ["icloud.com/mail"]),
        .init(category: .email, bundleIDs: [], sites: ["mail.google.com"]),
        .init(category: .email, bundleIDs: ["com.microsoft.Outlook"], sites: ["outlook.live.com", "outlook.office.com", "outlook.office365.com", "outlook.cloud.microsoft"]),
        .init(category: .email, bundleIDs: ["com.readdle.SparkDesktop", "com.readdle.smartemail-Mac"], sites: []),
        .init(category: .email, bundleIDs: ["com.superhuman.electron"], sites: ["mail.superhuman.com"]),
        .init(category: .email, bundleIDs: ["ch.protonmail.desktop"], sites: ["mail.proton.me"]),
        .init(category: .email, bundleIDs: ["com.hey.app.desktop"], sites: ["app.hey.com"]),
        .init(category: .email, bundleIDs: ["com.mimestream.Mimestream"], sites: []),
        .init(category: .email, bundleIDs: ["it.bloop.airmail2"], sites: []),
        .init(category: .email, bundleIDs: ["io.canarymail.mac"], sites: []),
        .init(category: .email, bundleIDs: ["org.mozilla.thunderbird"], sites: []),
        .init(category: .email, bundleIDs: [], sites: ["mail.yahoo.com", "app.fastmail.com"]),
        // Messages
        .init(category: .messages, bundleIDs: ["com.tinyspeck.slackmacgap"], sites: ["app.slack.com"]),
        .init(category: .messages, bundleIDs: ["com.hnc.Discord", "com.hnc.DiscordPTB", "com.hnc.DiscordCanary"], sites: ["discord.com/channels"]),
        .init(category: .messages, bundleIDs: ["net.whatsapp.WhatsApp", "desktop.WhatsApp"], sites: ["web.whatsapp.com"]),
        .init(category: .messages, bundleIDs: ["ru.keepcoder.Telegram", "org.telegram.desktop"], sites: ["web.telegram.org"]),
        .init(category: .messages, bundleIDs: ["com.apple.MobileSMS"], sites: []),
        .init(category: .messages, bundleIDs: ["org.whispersystems.signal-desktop"], sites: []),
        .init(category: .messages, bundleIDs: ["com.microsoft.teams2", "com.microsoft.teams"], sites: ["teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft"]),
        .init(category: .messages, bundleIDs: ["com.facebook.archon", "com.facebook.archon.developerID"], sites: ["messenger.com", "facebook.com/messages"]),
        .init(category: .messages, bundleIDs: [], sites: ["chat.google.com", "mail.google.com/chat"]),
        // Code: coding agents (Claude Code, Codex and OpenCode run in the terminals below), editors and terminals
        .init(category: .code, bundleIDs: ["com.anthropic.claudefordesktop"], sites: ["claude.ai/code"]),
        .init(category: .code, bundleIDs: ["com.openai.codex"], sites: ["chatgpt.com/codex"]),
        .init(category: .code, bundleIDs: ["com.t3tools.t3code"], sites: []),
        .init(category: .code, bundleIDs: ["ai.opencode.desktop"], sites: []),
        .init(category: .code, bundleIDs: ["com.todesktop.230313mzl4w4u92"], sites: []),
        .init(category: .code, bundleIDs: ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"], sites: ["vscode.dev"]),
        .init(category: .code, bundleIDs: ["com.exafunction.windsurf"], sites: []),
        .init(category: .code, bundleIDs: ["dev.zed.Zed", "dev.zed.Zed-Preview"], sites: []),
        .init(category: .code, bundleIDs: ["com.apple.dt.Xcode"], sites: []),
        .init(category: .code, bundleIDs: ["com.panic.Nova"], sites: []),
        .init(category: .code, bundleIDs: ["com.google.antigravity", "com.google.antigravity-ide"], sites: []),
        .init(category: .code, bundleIDs: ["com.sublimetext.4"], sites: []),
        .init(category: .code, bundleIDs: ["com.jetbrains.intellij", "com.jetbrains.intellij.ce", "com.jetbrains.pycharm", "com.jetbrains.pycharm.ce", "com.jetbrains.WebStorm", "com.google.android.studio"], sites: []),
        .init(category: .code, bundleIDs: ["com.apple.Terminal"], sites: []),
        .init(category: .code, bundleIDs: ["com.googlecode.iterm2"], sites: []),
        .init(category: .code, bundleIDs: ["com.mitchellh.ghostty"], sites: []),
        .init(category: .code, bundleIDs: ["dev.warp.Warp-Stable", "dev.warp.Warp-Preview"], sites: []),
        .init(category: .code, bundleIDs: ["net.kovidgoyal.kitty"], sites: []),
        .init(category: .code, bundleIDs: ["org.alacritty"], sites: []),
        .init(category: .code, bundleIDs: ["com.github.wez.wezterm"], sites: []),
        .init(category: .code, bundleIDs: ["com.cmuxterm.app"], sites: []),
        .init(category: .code, bundleIDs: [], sites: ["github.com"]),
        // Notes and documents. Notion, Obsidian, Bear and Craft turn pasted Markdown into formatting; the others paste it as is.
        .init(category: .notes, bundleIDs: ["com.apple.Notes"], sites: ["icloud.com/notes"]),
        .init(category: .notes, bundleIDs: ["notion.id"], sites: ["notion.so", "notion.com"], markdown: true),
        .init(category: .notes, bundleIDs: ["md.obsidian"], sites: [], markdown: true),
        .init(category: .notes, bundleIDs: ["net.shinyfrog.bear"], sites: [], markdown: true),
        .init(category: .notes, bundleIDs: ["com.apple.iWork.Pages"], sites: []),
        .init(category: .notes, bundleIDs: ["com.google.drivefs.shortcuts.docs"], sites: ["docs.google.com/document"]),
        .init(category: .notes, bundleIDs: ["com.microsoft.Word"], sites: []),
        .init(category: .notes, bundleIDs: ["com.apple.TextEdit"], sites: []),
        .init(category: .notes, bundleIDs: ["com.lukilabs.lukiapp"], sites: [], markdown: true),
        .init(category: .notes, bundleIDs: ["com.evernote.Evernote"], sites: []),
    ]

    /// Every catalogued bundle ID, in catalog order.
    static var bundleIDs: [String] { entries.flatMap(\.bundleIDs) }

    static func entry(bundleID: String?) -> Entry? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        return entries.first { $0.bundleIDs.contains(bundleID) }
    }

    /// The catalog entry for a page. `host` is a FormattingSiteIdentity host; the longest matching site wins,
    /// so mail.google.com/chat is Messages while the rest of mail.google.com is Email.
    static func entry(host: String?, path: String?) -> Entry? {
        guard let host = host.map(normalizedHost), !host.isEmpty else { return nil }
        let path = (path ?? "").lowercased()
        var best: (entry: Entry, length: Int)?
        for entry in entries {
            for site in entry.sites {
                let parts = site.split(separator: "/", maxSplits: 1)
                guard String(parts[0]) == host else { continue }
                let prefix = parts.count > 1 ? "/" + parts[1] : ""
                guard prefix.isEmpty || path == prefix || path.hasPrefix(prefix + "/") else { continue }
                if site.count > best?.length ?? -1 { best = (entry, site.count) }
            }
        }
        return best?.entry
    }

    private static func normalizedHost(_ host: String) -> String {
        let lower = host.lowercased()
        return lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
    }
}
