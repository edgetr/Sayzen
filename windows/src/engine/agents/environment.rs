//! Where an agent's program is found. On Windows Sayzen started from the Start menu inherits Explorer's PATH, which
//! misses folders added since; the platform builds the PATH a new terminal would get (`Platform::search_path`), and the
//! agents and their tools run with it, so they find the same `node`, `git` and `gh` the person's terminal does
//! (`LoginShellPath.swift` on the Mac). The environment they get is the launcher's allowlist
//! (`crate::engine::process::environment`).

use super::paths::Style;
use crate::engine::process::is_program;
use std::path::{Path, PathBuf};

/// The program called `name` along `path`, as the shell finds it. With `pathext` (Windows) only files with one of its
/// extensions count: npm's extensionless `claude` beside `claude.cmd` is a script for Git Bash, not a program.
pub fn resolve(name: &str, path: &str, pathext: &str, style: Style) -> Option<PathBuf> {
    let separator = if style == Style::Windows { ';' } else { ':' };
    let extensions: Vec<String> = pathext.split(';').map(|e| e.trim().to_lowercase()).filter(|e| e.starts_with('.')).collect();
    let names: Vec<String> = if extensions.is_empty() || extensions.iter().any(|e| name.to_lowercase().ends_with(e)) { vec![name.to_owned()] }
        else { extensions.iter().map(|e| format!("{name}{e}")).collect() };
    path.split(separator).filter(|folder| !folder.is_empty()).flat_map(|folder| names.iter().map(move |n| Path::new(folder).join(n)))
        .find(|candidate| is_program(candidate, !extensions.is_empty()))
}

/// The usual install places, after the search path: Claude Code's own installer, the Codex app's copy (newest version
/// first), npm's global folder and T3 Code's launcher.
pub fn install_candidates(agent: &str, home: &Path, appdata: Option<&Path>, local_appdata: Option<&Path>) -> Vec<PathBuf> {
    let mut candidates = Vec::new();
    match agent {
        "claude" => candidates.push(home.join(".local").join("bin").join("claude.exe")),
        "codex" => if let Some(local) = local_appdata {
            let root = local.join("OpenAI").join("Codex").join("bin");
            let mut versions: Vec<PathBuf> = std::fs::read_dir(&root).into_iter().flatten().flatten().map(|e| e.path()).filter(|p| p.is_dir()).collect();
            let key = |p: &PathBuf| p.file_name().map(|n| n.to_string_lossy().split(['.', '-']).map(|x| x.parse::<u64>().unwrap_or(0)).collect::<Vec<_>>()).unwrap_or_default();
            versions.sort_by_key(|p| std::cmp::Reverse(key(p)));
            candidates.extend(versions.into_iter().map(|v| v.join("codex.exe")));
            candidates.push(root.join("codex.exe"));
        },
        "t3" => candidates.push(home.join(".t3").join("bin").join("t3.cmd")),
        _ => {}
    }
    if agent != "t3" { if let Some(appdata) = appdata { candidates.push(appdata.join("npm").join(format!("{agent}.cmd"))); } }
    candidates
}

/// A string as one literal argument in PowerShell: single quotes, with any inside doubled.
pub fn powershell_quote(value: &str) -> String { format!("'{}'", value.replace('\'', "''")) }

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn programs_are_found_by_their_extension() {
        let root = std::env::temp_dir().join(format!("sayzen-path-{}", uuid::Uuid::new_v4()));
        let (npm, bin) = (root.join("npm"), root.join("bin"));
        std::fs::create_dir_all(&npm).unwrap();
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::write(npm.join("codex"), "#!/bin/sh").unwrap();
        std::fs::write(npm.join("codex.cmd"), "@echo off").unwrap();
        std::fs::write(bin.join("git.EXE"), "").unwrap();
        let path = format!("{};{}", npm.display(), bin.display());
        assert_eq!(resolve("codex", &path, ".COM;.EXE;.BAT;.CMD", Style::Windows), Some(npm.join("codex.cmd")), "never npm's extensionless script");
        assert!(resolve("git", &path, ".COM;.EXE;.BAT;.CMD", Style::Windows).is_some_and(|p| p.starts_with(&bin)));
        assert_eq!(resolve("codex.cmd", &path, ".COM;.EXE;.BAT;.CMD", Style::Windows), Some(npm.join("codex.cmd")));
        assert_eq!(resolve("claude", &path, ".COM;.EXE", Style::Windows), None);
        let local = root.join("Local");
        std::fs::create_dir_all(local.join("OpenAI/Codex/bin/1.2.0")).unwrap();
        std::fs::create_dir_all(local.join("OpenAI/Codex/bin/1.10.0")).unwrap();
        let candidates = install_candidates("codex", &root, Some(&root), Some(&local));
        assert!(candidates[0].ends_with("1.10.0/codex.exe") && candidates[1].ends_with("1.2.0/codex.exe"), "newest first: {candidates:?}");
        assert_eq!(candidates.last(), Some(&root.join("npm").join("codex.cmd")));
        assert_eq!(install_candidates("t3", &root, Some(&root), None), [root.join(".t3").join("bin").join("t3.cmd")]);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn powershell_arguments_stay_literal() {
        assert_eq!(powershell_quote(r"C:\Users\O'Neil\claude.exe"), r"'C:\Users\O''Neil\claude.exe'");
    }
}
