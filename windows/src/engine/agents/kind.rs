//! The coding agents Sayzen can hand tasks to (`AgentKind.swift`), and how the Install button gets each onto this PC.

pub const IDS: [&str; 2] = ["claude", "codex"];

pub const CHOICE_MESSAGE: &str = "Choose Claude Code or Codex.";

/// The agent's own name: "Claude Code", "Codex".
pub fn name(id: &str) -> &str {
    match id { "claude" => "Claude Code", "codex" => "Codex", other => other }
}

/// The app a task opens in.
pub fn app_name(id: &str) -> &str {
    match id { "claude" => "Claude", "codex" => "Codex", other => other }
}

pub const CODEX_PAGE: &str = "https://developers.openai.com/codex";

/// A command PowerShell runs, or the agent's download page.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Install { Terminal(String), Web(&'static str) }

/// Claude Code has its own PowerShell installer. Codex comes from npm when Node is installed, else its page.
pub fn install_step(agent: &str, has_npm: bool) -> Option<Install> {
    Some(match agent {
        "claude" => Install::Terminal("irm https://claude.ai/install.ps1 | iex".into()),
        "codex" if has_npm => Install::Terminal("npm install -g @openai/codex".into()),
        "codex" => Install::Web(CODEX_PAGE),
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn install_step_for_each_agent() {
        assert_eq!(install_step("unknown", true), None);
        assert_eq!(install_step("claude", false), Some(Install::Terminal("irm https://claude.ai/install.ps1 | iex".into())));
        assert_eq!(install_step("codex", true), Some(Install::Terminal("npm install -g @openai/codex".into())));
        assert_eq!(install_step("codex", false), Some(Install::Web(CODEX_PAGE)));
        assert_eq!((name("codex"), app_name("claude")), ("Codex", "Claude"));
    }
}
