//! The coding agents Sayzen can hand tasks to (`AgentKind.swift`), and how the Install button gets each onto this PC.

pub const IDS: [&str; 3] = ["claude", "codex", "t3"];

pub const CHOICE_MESSAGE: &str = "Choose Claude Code, Codex or T3 Code.";

/// The agent's own name: "Claude Code", "Codex", "T3 Code".
pub fn name(id: &str) -> &str {
    match id { "claude" => "Claude Code", "codex" => "Codex", "t3" => "T3 Code", other => other }
}

/// The app a task opens in.
pub fn app_name(id: &str) -> &str {
    match id { "claude" => "Claude", "codex" => "Codex", "t3" => "T3 Code", other => other }
}

pub const CODEX_PAGE: &str = "https://developers.openai.com/codex";
pub const T3_PAGE: &str = "https://t3.codes";

/// A command PowerShell runs, or the agent's download page.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Install { Terminal(String), Web(&'static str) }

/// Claude Code has its own PowerShell installer. Codex comes from npm when Node is installed, else its page. T3 Code is
/// a desktop app with an installer of its own: its page (opening it once writes its `t3` command).
pub fn install_step(agent: &str, has_npm: bool) -> Install {
    match agent {
        "claude" => Install::Terminal("irm https://claude.ai/install.ps1 | iex".into()),
        "codex" if has_npm => Install::Terminal("npm install -g @openai/codex".into()),
        "codex" => Install::Web(CODEX_PAGE),
        _ => Install::Web(T3_PAGE),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn install_step_for_each_agent() {
        assert_eq!(install_step("claude", false), Install::Terminal("irm https://claude.ai/install.ps1 | iex".into()));
        assert_eq!(install_step("codex", true), Install::Terminal("npm install -g @openai/codex".into()));
        assert_eq!(install_step("codex", false), Install::Web(CODEX_PAGE));
        assert_eq!(install_step("t3", true), Install::Web(T3_PAGE));
        assert_eq!((name("t3"), app_name("claude")), ("T3 Code", "Claude"));
    }
}
