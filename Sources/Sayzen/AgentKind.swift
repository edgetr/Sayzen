import Foundation

/// The coding agents Sayzen can hand tasks to, and what each is called.
enum AgentKind {
    static let ids = ["claude", "codex"]

    /// The agent's own name: "Claude Code", "Codex".
    static func name(_ id: String) -> String {
        switch id {
        case "claude": return "Claude Code"
        case "codex": return "Codex"
        default: return id
        }
    }

    /// The app a task opens in.
    static func appName(_ id: String) -> String {
        switch id {
        case "claude": return "Claude"
        case "codex": return "Codex"
        default: return id
        }
    }

    /// Bundle identifiers of the agent's app, whose own icon the island shows (read at runtime, never shipped).
    static func appBundles(_ id: String) -> [String] {
        switch id {
        case "claude": return ["com.anthropic.claudefordesktop"]
        case "codex": return ["com.openai.codex", "com.openai.chat"]
        default: return []
        }
    }

    static let choiceMessage = "Choose Claude Code or Codex."
}

/// How the Install button gets an agent onto the Mac: a command Terminal runs, or the agent's download page.
enum AgentInstall: Equatable {
    case terminal(String)
    case web(URL)

    /// The command shown on the card, when there is one to run.
    var command: String? { if case .terminal(let command) = self { return command }; return nil }

    static let codexPage = URL(string: "https://developers.openai.com/codex")!

    /// Claude Code has its own install script. Codex comes from npm, else Homebrew, else its page.
    static func step(agent: String, hasNPM: Bool, hasBrew: Bool) -> AgentInstall? {
        switch agent {
        case "claude": return .terminal("curl -fsSL https://claude.ai/install.sh | bash")
        case "codex":
            if hasNPM { return .terminal("npm install -g @openai/codex") }
            if hasBrew { return .terminal("brew install --cask codex") }
            return .web(codexPage)
        default: return nil
        }
    }

    /// The step for this Mac, from the programs on the person's login PATH.
    static func step(agent: String, path: String = LoginShellPath.current) -> AgentInstall? {
        step(agent: agent, hasNPM: LoginShellPath.resolve("npm", in: path) != nil, hasBrew: LoginShellPath.resolve("brew", in: path) != nil)
    }
}
