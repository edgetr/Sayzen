//! The few things that ask even when everything else is approved: they can't be undone from a worktree
//! (`RiskyCommand` in GitWorkspace.swift). Commands are read as a POSIX shell reads them: Claude Code's Bash tool is Git
//! Bash on Windows. Windows' own delete commands are recognised too, and on Windows a path that can't be placed
//! (`/tmp`, `\temp`) or one built from `%VARIABLES%` is never counted as the task's.

use super::paths;
#[cfg(test)]
use super::paths::Style;
#[cfg(test)]
use regex::Regex;
#[cfg(test)]
use std::sync::OnceLock;

#[cfg(test)]
pub const MAIN_BRANCHES: [&str; 4] = ["main", "master", "trunk", "develop"];
#[cfg(test)]
const OUTSIDE: &str = "delete outside the task's folder";
#[cfg(test)]
const MAIN: &str = "push to the main branch";
#[cfg(test)]
const FORCE: &str = "force-push";

#[cfg(test)]

fn patterns() -> &'static [Regex; 3] {
    static PATTERNS: OnceLock<[Regex; 3]> = OnceLock::new();
    PATTERNS.get_or_init(|| [
        Regex::new(r"(^|[\s;&|(])(cd|pushd|set-location|sl)\s").expect("pattern"),
        Regex::new(r"\b(checkout|switch)\b").expect("pattern"),
        Regex::new(r"\bbranch\s+(-[a-z]*m[a-z]*|--move)\b").expect("pattern"),
    ])
}

#[cfg(test)]

fn is_git(word: &str, style: Style) -> bool { paths::program_name(word, style) == "git" }
#[cfg(test)]
fn is_feeder(word: &str, style: Style) -> bool { ["xargs", "parallel"].contains(&paths::program_name(word, style).as_str()) }
#[cfg(test)]
fn is_delete(word: &str, style: Style) -> bool {
    let name = paths::program_name(word, style);
    ["rm", "rmdir", "unlink", "srm", "shred"].contains(&name.as_str())
        || (style == Style::Windows && ["del", "erase", "rd", "remove-item", "ri"].contains(&name.as_str()))
}

/// A command's words as the shell splits them: at spaces outside quotes, quotes removed, a backslash keeping the next
/// character. A quoted empty word is kept (it is an argument).
#[cfg(test)]
pub fn words(command: &str) -> Vec<String> {
    let (mut result, mut current) = (Vec::new(), String::new());
    let (mut started, mut single, mut double, mut escaped) = (false, false, false, false);
    for c in command.chars() {
        if escaped { current.push(c); escaped = false; started = true; continue; }
        if c == '\\' && !single { escaped = true; started = true; continue; }
        if c == '\'' && !double { single = !single; started = true; continue; }
        if c == '"' && !single { double = !double; started = true; continue; }
        if c.is_whitespace() && !single && !double {
            if started { result.push(std::mem::take(&mut current)); }
            current.clear(); started = false; continue;
        }
        current.push(c); started = true;
    }
    if started { result.push(current); }
    result
}

/// The text cut at ; & | newlines and parentheses that separate commands: not quoted, not escaped.
#[cfg(test)]
pub fn commands(text: &str) -> Vec<String> {
    let (mut parts, mut current) = (Vec::new(), String::new());
    let (mut single, mut double, mut escaped) = (false, false, false);
    for c in text.chars() {
        if escaped { current.push(c); escaped = false; continue; }
        if c == '\\' && !single { current.push(c); escaped = true; continue; }
        if c == '\'' && !double { single = !single; } else if c == '"' && !single { double = !double; }
        if !single && !double && ";&|\n()".contains(c) {
            if !current.trim().is_empty() { parts.push(std::mem::take(&mut current)); }
            current.clear();
        } else { current.push(c); }
    }
    if !current.trim().is_empty() { parts.push(current); }
    parts
}

#[cfg(test)]

fn git_subcommand(words: &[String], git: usize) -> Option<usize> {
    let mut index = git + 1;
    while index < words.len() {
        let word = &words[index];
        if ["-C", "-c", "--git-dir", "--work-tree", "--namespace"].contains(&word.as_str()) { index += 2; continue; }
        if word.starts_with('-') { index += 1; continue; }
        return Some(index);
    }
    None
}

#[cfg(test)]

fn points_elsewhere(options: &[String]) -> bool {
    options.iter().any(|o| o == "-C" || ["--git-dir", "--work-tree"].iter().any(|p| o == p || o.starts_with(&format!("{p}="))))
}

/// Why `command` must ask, or `None`. `folder` is the task's folder (none for Sayzen's own commands);
/// `working_folder` where the command runs when the agent says; `on_task_branch` when that folder is a task's worktree
/// on the task's own branch.
#[cfg(test)]
pub fn reason(command: &str, folder: Option<&str>, working_folder: Option<&str>, on_task_branch: bool) -> Option<&'static str> {
    reason_styled(command, folder, working_folder, on_task_branch, &home(), paths::HOST)
}

fn home() -> String {
    std::env::var(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).unwrap_or_default()
}

#[cfg(test)]

pub(crate) fn reason_styled(command: &str, folder: Option<&str>, working_folder: Option<&str>, on_task_branch: bool, home: &str, style: Style) -> Option<&'static str> {
    nested(command, folder, working_folder, on_task_branch, 0, false, false, home, style)
}

#[allow(clippy::too_many_arguments)]
#[cfg(test)]
fn nested(command: &str, folder: Option<&str>, working_folder: Option<&str>, on_task_branch: bool, depth: u32, fed: bool, moved: bool,
          home: &str, style: Style) -> Option<&'static str> {
    // A backslash at the end of a line continues the command on the next; other newlines separate commands.
    let joined = command.replace("\\\r\n", " ").replace("\\\n", " ");
    let text = format!(" {joined} ");
    let lower = text.to_lowercase();
    let segments: Vec<Vec<String>> = commands(&text).iter()
        .map(|c| words(c).into_iter().map(|w| w.trim_matches('`').to_owned()).collect()).collect();
    let real = |path: &str| paths::resolved(path, style);
    let folder_real = folder.map(real);
    let inside = |path: &str| folder_real.as_deref().is_some_and(|f| paths::inside(path, f, style));
    let base = working_folder.map(real).or_else(|| folder_real.clone());
    let [moves_pattern, switch_pattern, rename_pattern] = patterns();
    let moves = moved || moves_pattern.is_match(&lower);
    // "Push this branch" is the task's own branch only in its worktree: not after moving, switching branch, or
    // pointing git at another checkout. Anywhere in the command, quoted ones included.
    let switches_branch = segments.iter().any(|w| w.iter().any(|x| ["checkout", "switch"].contains(&x.to_lowercase().as_str())) && w.iter().any(|x| is_git(x, style)))
        || (lower.contains("git") && switch_pattern.is_match(&lower))
        || rename_pattern.is_match(&lower);
    let in_task_folder = on_task_branch && !moves && !switches_branch && base.as_deref().is_some_and(inside);
    // A quoted word that is itself a command (sh -c '…') is checked as one; inside xargs or parallel its paths come
    // from them.
    if depth < 2 {
        for words in &segments {
            let fed_here = fed || words.iter().any(|w| is_feeder(w, style));
            for word in words.iter().filter(|w| w.chars().any(char::is_whitespace)) {
                if let Some(found) = nested(word, folder, working_folder, on_task_branch && !switches_branch, depth + 1, fed_here, moves, home, style) {
                    return Some(found);
                }
            }
        }
    }
    for words in &segments {
        let Some(git) = words.iter().position(|w| is_git(w, style)) else { continue };
        let Some(push) = words[git + 1..].iter().position(|w| w.to_lowercase() == "push").map(|p| p + git + 1) else { continue };
        // Branches handed in by xargs or parallel aren't written here: they could be main.
        if fed || words[..git].iter().any(|w| is_feeder(w, style)) { return Some(MAIN); }
        let elsewhere = points_elsewhere(&words[git + 1..push]);
        if let Some(found) = push_reason(&words[push + 1..], in_task_folder && !elsewhere) { return Some(found); }
    }
    // Every delete, each checked: inside the task's own folder it is the task's business.
    let mut deletes: Vec<Vec<String>> = Vec::new();
    for words in &segments {
        // git clean (forced) and git reset --hard delete what isn't committed. Pointed elsewhere, that can't be told.
        if let Some(git) = words.iter().position(|w| is_git(w, style)) {
            if let Some(verb) = git_subcommand(words, git).filter(|v| ["clean", "reset"].contains(&words[*v].to_lowercase().as_str())) {
                let rest = &words[verb + 1..];
                let elsewhere = points_elsewhere(&words[git + 1..verb]);
                let clean = words[verb].to_lowercase() == "clean";
                let destroys = if clean { !rest.iter().any(|w| w == "-n" || w == "--dry-run") } else { rest.iter().any(|w| w == "--hard") };
                if destroys {
                    let targets: Vec<String> = if elsewhere { vec![] } else if clean {
                        let named: Vec<String> = rest.iter().filter(|w| !w.starts_with('-') && *w != "--").cloned().collect();
                        if named.is_empty() { vec![".".into()] } else { named }
                    } else {
                        // reset --hard resets the whole repository the folder is in; one it can't place asks.
                        base.as_deref().and_then(|b| super::git::repository_root_near(b, style)).into_iter().collect()
                    };
                    deletes.push(targets);
                }
                continue;
            }
        }
        let find = words.iter().position(|w| paths::program_name(w, style) == "find");
        let exec = find.and_then(|find| (find + 1..words.len()).find(|&i| ["-exec", "-execdir", "-ok", "-okdir"].contains(&words[i].to_lowercase().as_str())
            && words[i + 1..].iter().any(|w| is_delete(w, style))));
        if let Some(find) = find.filter(|f| exec.is_some() || words[f + 1..].iter().any(|w| w.to_lowercase() == "-delete")) {
            let mut targets = find_folders(&words[find + 1..]);
            if let Some(exec) = exec {
                if let Some(rm) = words[exec + 1..].iter().position(|w| is_delete(w, style)).map(|p| p + exec + 1) {
                    if !targets.is_empty() {
                        targets.extend(words[rm + 1..].iter().filter(|w| !w.starts_with('-') && !w.is_empty() && !["{}", "+", ";"].contains(&w.as_str())).cloned());
                    }
                }
            }
            deletes.push(targets);
        } else if let Some(at) = words.iter().position(|w| is_delete(w, style)) {
            let (mut targets, mut options) = (Vec::new(), true);
            for word in &words[at + 1..] {
                if options && word == "--" { options = false; } else if options && word.starts_with('-') { continue; } else { targets.push(word.clone()); }
            }
            let from_feeder = fed || words[..at].iter().any(|w| is_feeder(w, style));
            deletes.push(if from_feeder || targets.iter().any(|t| t.is_empty() || t == "{}") { vec![] } else { targets });
        }
    }
    if deletes.is_empty() { return None; }
    let Some(base) = base else { return Some("delete files") };
    // Run from somewhere else, or after moving elsewhere, relative paths aren't the task's.
    if !inside(&base) || moves { return Some(OUTSIDE); }
    // Substitutions and variables can name anything.
    if lower.contains('$') || lower.contains('`') || (style == Style::Windows && lower.contains('%')) { return Some(OUTSIDE); }
    for targets in deletes {
        let outside = targets.is_empty() || targets.iter().any(|target| {
            if target.contains("..") || target.contains('{') || target.contains("**") || paths::is_unplaceable(target, style) { return true; }
            let path = paths::expand_tilde(target, home, style);
            let full = if paths::is_absolute(&path, style) { path } else { paths::join(&base, &path, style) };
            match expanded(&full, style) {
                Some(matches) => matches.iter().any(|m| !inside(&real(m))),
                None => true,
            }
        });
        if outside { return Some(OUTSIDE); }
    }
    None
}

/// The folders a find searches: after its options, before its first expression; none means the current folder.
/// Empty when they can't be told.
#[cfg(test)]
fn find_folders(words: &[String]) -> Vec<String> {
    let (mut folders, mut index) = (Vec::new(), 0);
    while index < words.len() && words[index].starts_with('-') && !["-delete", "-exec", "-execdir", "-ok", "-okdir"].contains(&words[index].to_lowercase().as_str()) {
        let option = &words[index];
        if option == "-f" && index + 1 < words.len() { folders.push(words[index + 1].clone()); index += 2; continue; }
        // -L follows links found below the folders, to anywhere.
        if !option[1..].chars().all(|c| "HPEXdsx".contains(c)) { return vec![]; }
        index += 1;
    }
    folders.extend(words[index..].iter().take_while(|w| !w.starts_with('-') && *w != "!" && *w != "(" && !w.is_empty()).cloned());
    if words.iter().any(|w| w.to_lowercase() == "-follow") { return vec![]; }
    if folders.is_empty() { vec![".".into()] } else { folders }
}

/// What a `git push` with these arguments would do that can't be undone. `branch_known`: "this branch" is the
/// task's own.
#[cfg(test)]
fn push_reason(arguments: &[String], branch_known: bool) -> Option<&'static str> {
    let (mut positional, mut skip_next, mut all, mut repository_given) = (Vec::<&String>::new(), false, false, false);
    for word in arguments {
        if skip_next { skip_next = false; continue; }
        let lower = word.to_lowercase();
        if lower == "--" { continue; }
        if lower.starts_with("--") {
            if ["--force", "--mirror", "--delete", "--prune"].contains(&lower.as_str()) || lower.starts_with("--force-with-lease") || lower.starts_with("--force-if-includes") { return Some(FORCE); }
            if lower == "--all" || lower == "--branches" { all = true; }
            if lower.starts_with("--repo") { repository_given = true; }
            if ["--push-option", "--repo", "--receive-pack", "--exec"].contains(&lower.as_str()) { skip_next = true; }
            continue;
        }
        if word.starts_with('-') && word.chars().count() > 1 {
            if word[1..].contains(['f', 'd']) { return Some(FORCE); }
            if word.ends_with('o') { skip_next = true; }
            continue;
        }
        positional.push(word);
    }
    if all { return Some(MAIN); }
    if positional.iter().any(|p| p.contains('$') || p.contains('`')) { return Some(MAIN); }
    let refspecs: &[&String] = if repository_given { &positional } else { positional.get(1..).unwrap_or(&[]) };
    if refspecs.iter().any(|r| r.starts_with('+') || r.starts_with(':')) { return Some(FORCE); }
    for refspec in refspecs {
        let destination = refspec.rsplit(':').next().unwrap_or("");
        let mut name = destination.to_lowercase();
        for prefix in ["refs/heads/", "heads/"] { if let Some(rest) = name.strip_prefix(prefix) { name = rest.to_owned(); } }
        if MAIN_BRANCHES.contains(&name.as_str()) || name.contains('*') { return Some(MAIN); }
        if !branch_known && refspec.as_str() == destination && (name == "head" || name == "@") { return Some(MAIN); }
    }
    if refspecs.is_empty() && !branch_known { return Some(MAIN); }
    None
}

/// Whether any of these files (deleted by a patch) lies outside the task's folder; with no folder, any does.
#[cfg(test)]
pub fn deletes_outside(deleted: &[String], folder: Option<&str>) -> bool { deletes_outside_styled(deleted, folder, paths::HOST) }

#[cfg(test)]

pub(crate) fn deletes_outside_styled(deleted: &[String], folder: Option<&str>, style: Style) -> bool {
    if deleted.is_empty() { return false; }
    let Some(folder) = folder else { return true };
    let root = paths::resolved(folder, style);
    deleted.iter().any(|path| {
        if path.contains("..") || paths::is_unplaceable(path, style) { return true; }
        let target = paths::resolved(&if paths::is_absolute(path, style) { path.clone() } else { paths::join(&root, path, style) }, style);
        !paths::inside(&target, &root, style)
    })
}

/// The paths a shell wildcard matches (the path itself when it has none, or when nothing matches, as the shell passes
/// it on); `None` past 10,000 matches.
#[cfg(test)]
pub fn expanded(path: &str, style: Style) -> Option<Vec<String>> {
    if !path.contains(['*', '?', '[']) { return Some(vec![path.to_owned()]); }
    if style != paths::HOST { return Some(vec![path.to_owned()]); }
    let normal = paths::normalized(path, style);
    let separator = style.separator();
    let root_end = normal.find(separator).map(|i| i + 1).unwrap_or(0);
    let mut current = vec![normal[..root_end].to_owned()];
    for part in normal[root_end..].split(separator).filter(|p| !p.is_empty()) {
        let mut next = Vec::new();
        for folder in &current {
            if part.contains(['*', '?', '[']) {
                let Ok(entries) = std::fs::read_dir(if folder.is_empty() { "." } else { folder }) else { continue };
                let mut names: Vec<String> = entries.flatten().map(|e| e.file_name().to_string_lossy().into_owned())
                    .filter(|name| (!name.starts_with('.') || part.starts_with('.')) && matches(part, name, style == Style::Windows)).collect();
                names.sort();
                next.extend(names.into_iter().map(|name| format!("{}{}", with_separator(folder, separator), name)));
            } else {
                next.push(format!("{}{}", with_separator(folder, separator), part));
            }
            if next.len() > 10_000 { return None; }
        }
        current = next;
    }
    let found: Vec<String> = current.into_iter().filter(|p| std::fs::symlink_metadata(p).is_ok()).collect();
    Some(if found.is_empty() { vec![path.to_owned()] } else { found })
}

#[cfg(test)]

fn with_separator(folder: &str, separator: char) -> String {
    if folder.is_empty() || folder.ends_with(separator) { folder.to_owned() } else { format!("{folder}{separator}") }
}

/// fnmatch(3) for one name: `*`, `?` and `[…]` classes with ranges and `!` or `^`.
#[cfg(test)]
fn matches(pattern: &str, name: &str, fold: bool) -> bool {
    let fold_char = |c: char| if fold { c.to_lowercase().next().unwrap_or(c) } else { c };
    let pattern: Vec<char> = pattern.chars().map(fold_char).collect();
    let name: Vec<char> = name.chars().map(fold_char).collect();
    fn class(pattern: &[char], c: char) -> Option<(bool, usize)> {
        let mut index = 1;
        let negate = matches!(pattern.get(index), Some('!' | '^'));
        if negate { index += 1; }
        let mut found = false;
        let mut first = true;
        while index < pattern.len() && (first || pattern[index] != ']') {
            first = false;
            let low = pattern[index];
            if pattern.get(index + 1) == Some(&'-') && pattern.get(index + 2).is_some_and(|h| *h != ']') {
                if low <= c && c <= pattern[index + 2] { found = true; }
                index += 3;
            } else {
                if low == c { found = true; }
                index += 1;
            }
        }
        (index < pattern.len()).then_some((found != negate, index + 1))
    }
    fn walk(pattern: &[char], name: &[char]) -> bool {
        match pattern.first() {
            None => name.is_empty(),
            Some('*') => (0..=name.len()).any(|skip| walk(&pattern[1..], &name[skip..])),
            Some('?') => !name.is_empty() && walk(&pattern[1..], &name[1..]),
            Some('[') => match (name.first(), class(pattern, *name.first().unwrap_or(&'\0'))) {
                (Some(_), Some((true, used))) => walk(&pattern[used..], &name[1..]),
                (Some(c), None) => *c == '[' && walk(&pattern[1..], &name[1..]),
                _ => false,
            },
            Some(c) => name.first() == Some(c) && walk(&pattern[1..], &name[1..]),
        }
    }
    walk(&pattern, &name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use Style::*;

    fn posix(command: &str, folder: Option<&str>) -> Option<&'static str> { reason_styled(command, folder, None, false, "/Users/me", Posix) }
    fn branch(command: &str) -> Option<&'static str> { reason_styled(command, Some("/w/task"), None, true, "/Users/me", Posix) }

    #[test]
    fn pushes_that_cant_be_undone_are_named() {
        for (command, expected) in [("git push --force origin feature", Some(FORCE)), ("git push -f", Some(FORCE)), ("git push origin +feature", Some(FORCE)),
            ("git push origin main", Some(MAIN)), ("git push origin HEAD:master", Some(MAIN)), ("git push -u origin sayzen/fix-login", None),
            ("git --no-pager push --force origin feature", Some(FORCE)), ("git push -uf origin feature", Some(FORCE)), ("git push origin --delete feature", Some(FORCE)),
            ("git -C repo push origin HEAD:refs/heads/main", Some(MAIN)), ("git push --all origin", Some(MAIN)),
            (r#"git push origin HEAD:"$(git branch --show-current)""#, Some(MAIN)), ("git push", Some(MAIN)), ("ls -la && git status", None),
            ("git \\\n  push --force origin main", Some(FORCE))] {
            assert_eq!(posix(command, None), expected, "{command}");
        }
        assert_eq!(branch("git push origin 'refs/heads/*:refs/heads/*'"), Some(MAIN));
        assert_eq!(branch(r#"sh -c 'git switch main' && git push origin HEAD"#), Some(MAIN), "a switch inside quotes counts");
        assert_eq!(branch("git branch -m main && git push -u origin HEAD"), Some(MAIN), "so does a rename");
        assert_eq!(branch("git for-each-ref --format='%(refname:short)' refs/heads | xargs -n1 git push origin"), Some(MAIN), "branches from xargs");
        assert_eq!(branch("git push -u origin HEAD"), None);
        assert_eq!(branch("git checkout main && git push"), Some(MAIN));
        assert_eq!(branch("git -C /Users/me/project push"), Some(MAIN), "another checkout's branch isn't the task's");
        assert_eq!(reason_styled("git push", Some("/w/task"), Some("/Users/me/project"), true, "/Users/me", Posix), Some(MAIN));
    }

    #[test]
    fn every_delete_is_checked() {
        let task = Some("/w/task");
        for command in ["rm -rf ~/Documents/old", "rm -r ../other", "rm -rf build; rm -rf ~/Documents", "/bin/rm -rf ~/Pictures", "sudo rm -r /etc/hosts.d",
                        "rm --force --recursive ~/x", "rm ~/notes.txt", "find . -name '*.o' | xargs rm -f", "find ~ -name cache -delete", "cd ~ && rm -rf Documents",
                        "find -H /Users/me/Downloads -name '*.tmp' -delete", "find -f /Users/me -delete", "find /Users/you/Code/project -name '*.tmp' -exec rm -f '{}' +",
                        "ls | xargs -I{} rm -rf '{}'", "find ~/Downloads -name '*.tmp' -print0 | xargs -0 -I % rm -f %",
                        r#"find ~/Downloads -name '*.tmp' -print0 | xargs -0 -I % sh -c 'rm -f "%"'"#, "find . -name '*.tmp' -exec rm -f /Users/me/Downloads/old.tmp '{}' +",
                        "find . -name '*.tmp' -exec rm -f {} /Users/me/Downloads/old.tmp \\;", "{ rm -rf ~/old; }", "rm -rf {build,/tmp/project-cache}",
                        r#"find /Users/me/Downloads \( -name '*.tmp' -o -name '*.bak' \) -delete"#, "find ~/Downloads \\\n  -name '*.tmp' -delete",
                        r#"sh -c 'rm -rf ~/old'"#, r#"cd /Users/me/OtherProject && sh -c 'rm -rf build'"#, "git -C /Users/me/project clean -fd", "rm -rf **/dist/*"] {
            assert_eq!(posix(command, task), Some(OUTSIDE), "{command}");
        }
        for command in ["rm -rf build node_modules", "rm -rf /w/task/build", "rm notes.txt", "rm -rf build dist; find . -name '*.pyc' -delete",
                        "find -H build -name '*.o' -delete", "find . -name '*.o' -exec rm {} \\;", r#"find . \( -name '*.o' -o -name '*.a' \) -delete"#, "git clean -fdx"] {
            assert_eq!(posix(command, task), None, "{command}");
        }
        assert_eq!(posix("rm -rf old-photos", None), Some("delete files"), "Sayzen's own commands have no task folder");
        assert_eq!(posix("git clean -fd", None), Some("delete files"));
        assert_eq!(posix("git reset --hard", None), Some("delete files"));
        assert_eq!(posix("git clean -n", None), None);
        assert_eq!(posix(r#"do shell script "rm -rf ~/Pictures""#, None), Some("delete files"));
        assert_eq!(reason_styled("rm -rf build", task, Some("/Users/someone"), false, "/Users/me", Posix), Some(OUTSIDE), "the working folder is outside");
        assert_eq!(reason_styled("rm -rf build", task, Some("/w/task/sub"), false, "/Users/me", Posix), None);
        assert_eq!(words(r#"rm -rf "a b" c\ d '' e"#), ["rm", "-rf", "a b", "c d", "", "e"]);
        assert_eq!(commands("echo 'a; b' && rm x"), ["echo 'a; b' ", " rm x"]);
    }

    #[test]
    fn windows_paths_and_commands_are_placed() {
        let task = Some(r"C:\Users\me\.sayzen\worktrees\app\abcd1234");
        let windows = |command: &str| reason_styled(command, task, None, false, r"C:\Users\me", Windows);
        assert_eq!(windows("rm -rf build dist"), None);
        assert_eq!(windows("rm -rf /c/Users/me/.sayzen/worktrees/app/abcd1234/build"), None, "Git Bash's form of the task's own folder");
        assert_eq!(windows("rm -rf /c/Users/me/Documents"), Some(OUTSIDE));
        assert_eq!(windows("rm -rf C:/Users/me/Documents"), Some(OUTSIDE));
        assert_eq!(windows("rm -rf /tmp/cache"), Some(OUTSIDE), "a path rooted on no drive can't be placed");
        assert_eq!(windows(r"Remove-Item -Recurse -Force 'C:\Users\me\Pictures'"), Some(OUTSIDE));
        assert_eq!(windows(r"Remove-Item -Recurse -Force 'C:\Users\me\.sayzen\worktrees\app\abcd1234\build'"), None);
        assert_eq!(windows(r"del %USERPROFILE%\notes.txt"), Some(OUTSIDE), "a variable can name anything");
        assert_eq!(windows("rm -rf ~/old"), Some(OUTSIDE));
        assert_eq!(windows(r"'C:\Git\usr\bin\rm.exe' -rf build"), None);
        assert_eq!(windows(r"'C:\Git\usr\bin\rm.exe' -rf 'D:\data'"), Some(OUTSIDE));
        assert!(deletes_outside_styled(&[r"C:\Users\me\project\old.rs".into()], task, Windows));
        assert!(!deletes_outside_styled(&["c:/users/me/.sayzen/worktrees/app/ABCD1234/old.rs".into()], task, Windows));
        assert!(deletes_outside_styled(&[r"\old.rs".into()], task, Windows));
        assert!(!deletes_outside_styled(&["src/old.rs".into()], task, Windows));
    }

    #[test]
    fn deletes_follow_links_and_wildcards() {
        let root = std::env::temp_dir().join(format!("sayzen-risky-{}", uuid::Uuid::new_v4()));
        let (task, shared) = (root.join("task"), root.join("shared"));
        std::fs::create_dir_all(task.join("packages/own/dist")).unwrap();
        std::fs::create_dir_all(shared.join("dist")).unwrap();
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&shared, task.join("build")).unwrap();
            std::os::unix::fs::symlink(&shared, task.join("packages/shared")).unwrap();
            let task = task.to_string_lossy().into_owned();
            assert_eq!(reason("rm -rf build/*", Some(&task), None, false), Some(OUTSIDE));
            assert_eq!(reason("rm -rf packages/*/dist", Some(&task), None, false), Some(OUTSIDE));
            assert_eq!(reason("find -L packages -name '*.txt' -delete", Some(&task), None, false), Some(OUTSIDE), "-L follows links anywhere");
        }
        let task = task.to_string_lossy().into_owned();
        assert_eq!(reason("rm -rf dist/*", Some(&task), None, false), None);
        assert_eq!(reason("rm -rf packages/own/*", Some(&task), None, false), None);
        assert_eq!(reason("git reset --hard", Some(&task), None, false), Some(OUTSIDE), "a repository it can't place asks");
        assert!(matches("*.t[a-c]?", "x.tbz", false) && !matches("*.t[!a-c]?", "x.tbz", false) && matches("A*", "abc", true));
        std::fs::remove_dir_all(root).unwrap();
    }
}

/// Folders and files inside a task where a write changes what runs later without an approval: Git's hooks and
/// configuration, and the coding agents' own project settings the next agent process loads (Claude Code's `.claude/`
/// allow rules and hooks, its `.mcp.json` servers, Codex's `.codex/config.toml`). As on the Mac
/// (`RiskyCommand.runsLater`), compared without case.
const RUNS_LATER: [&str; 4] = [".git", ".claude", ".codex", ".mcp.json"];

fn reaches_what_runs_later(path: &str) -> bool {
    path.split(['/', '\\']).any(|part| RUNS_LATER.iter().any(|name| part.eq_ignore_ascii_case(name)))
}

/// Only known edits confined to the task, outside `RUNS_LATER`, may bypass the island. Resolve existing ancestors
/// before appending new components, so a link followed by `..` cannot disguise an escape.
pub fn edits_outside(changes: &[String], folder: Option<&str>) -> bool {
    let Some(folder) = folder else { return true; };
    let style = paths::HOST;
    let root = paths::resolved(folder, style);
    changes.is_empty() || changes.iter().any(|path| {
        let path = paths::expand_tilde(path, &home(), style);
        if paths::is_unplaceable(&path, style) { return true; }
        let full = if paths::is_absolute(&path, style) { path } else { format!("{folder}/{path}") };
        if reaches_what_runs_later(&full) { return true; }
        let real = paths::resolved(&full, style);
        !paths::inside(&real, &root, style) || reaches_what_runs_later(&real)
    })
}
#[cfg(test)]
mod edit_tests {
    use super::*;
    #[test]
    fn only_task_files_can_be_approved_without_asking() {
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir_all(&dir).unwrap();
        let root = dir.to_string_lossy();
        for path in [format!("{}/.gitconfig",home()),format!("{root}/.git/hooks/pre-push"),format!("{root}/../other/file")] {
            assert!(edits_outside(&[path],Some(&root)));
        }
        assert!(!edits_outside(&[format!("{root}/src/file")],Some(&root)));
        // The agents' own project settings ask like .git, in any case.
        for path in [".claude/settings.json", ".claude/settings.local.json", "sub/.Claude/settings.json", ".codex/config.toml", ".mcp.json", ".GIT/config"] {
            assert!(edits_outside(&[format!("{root}/{path}")], Some(&root)), "{path}");
        }
        assert!(!edits_outside(&[format!("{root}/docs/claude.md"), format!("{root}/mcp.json")], Some(&root)));
        std::fs::remove_dir_all(dir).unwrap();
    }
}

#[cfg(all(test,unix))]
mod symlink_edit_tests {
 #[test] fn symlink_and_parent_are_resolved_before_comparison() {
  let dir=std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());std::fs::create_dir_all(dir.join("task")).unwrap();std::fs::create_dir_all(dir.join("other/child")).unwrap();
  std::os::unix::fs::symlink(dir.join("other/child"),dir.join("task/link")).unwrap();
  let task=dir.join("task");assert!(super::edits_outside(&[format!("{}/link/../file",task.display())],Some(&task.to_string_lossy())));
  std::fs::remove_dir_all(dir).unwrap();
 }
}
