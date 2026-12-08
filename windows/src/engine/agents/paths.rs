//! Paths as the agents name them. On Windows a task's folder is `C:\Users\me\…`, while Claude Code's Bash tool (Git
//! Bash) writes `/c/Users/me/…` or `C:/Users/me/…`: all three are the same place, and a path that can't be placed
//! (`/tmp`, `\temp`) is never taken for one inside the task. The rules are written for both styles so the Windows
//! ones are tested on any machine; only `resolved` touches the file system, and only in the host's style.

use std::path::{Path, PathBuf};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Style { Posix, Windows }

pub const HOST: Style = if cfg!(windows) { Style::Windows } else { Style::Posix };

impl Style {
    pub fn separator(self) -> char { if self == Style::Windows { '\\' } else { '/' } }
    fn is_separator(self, c: char) -> bool { c == '/' || (self == Style::Windows && c == '\\') }
}

/// The `\\?\` form `canonicalize` gives on Windows, back to the one people and tools use.
pub fn simplified(path: &str) -> String {
    if let Some(rest) = path.strip_prefix(r"\\?\UNC\") { return format!(r"\\{rest}"); }
    path.strip_prefix(r"\\?\").unwrap_or(path).to_owned()
}

/// `/c/Users` (Git Bash) as `C:\Users`.
fn from_msys(path: &str) -> Option<String> {
    let bytes = path.as_bytes();
    if bytes.len() >= 2 && bytes[0] == b'/' && bytes[1].is_ascii_alphabetic() && (bytes.len() == 2 || bytes[2] == b'/') {
        return Some(format!("{}:\\{}", (bytes[1] as char).to_ascii_uppercase(), path.get(3..).unwrap_or("")));
    }
    None
}

/// Whether the path names one place wherever it is used from. A Windows path rooted without a drive is relative to
/// whichever drive is current, so it is not.
pub fn is_absolute(path: &str, style: Style) -> bool {
    match style {
        Style::Posix => path.starts_with('/'),
        Style::Windows => {
            let bytes = path.as_bytes();
            (bytes.len() >= 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && (bytes[2] == b'\\' || bytes[2] == b'/'))
                || path.starts_with(r"\\") || from_msys(path).is_some()
        }
    }
}

/// Rooted but placed nowhere in particular: `/tmp` or `\temp` on Windows.
pub fn is_unplaceable(path: &str, style: Style) -> bool {
    style == Style::Windows && !is_absolute(path, style) && path.starts_with(['/', '\\'])
}

/// The path written one way: separators unified, `.` and `..` worked out, no trailing separator; on Windows the
/// drive in capitals and Git Bash's form turned into Windows'.
pub fn normalized(path: &str, style: Style) -> String {
    let path = simplified(path);
    let (root, rest) = match style {
        Style::Posix => if path.starts_with('/') { ("/".to_owned(), path.as_str()) } else { (String::new(), path.as_str()) },
        Style::Windows => {
            if let Some(converted) = from_msys(&path) { return normalized(&converted, style); }
            let bytes = path.as_bytes();
            if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
                let drive = format!("{}:", (bytes[0] as char).to_ascii_uppercase());
                let rest = &path[2..];
                if rest.starts_with(['/', '\\']) { (format!("{drive}\\"), rest) } else { (drive, rest) }
            } else if path.starts_with(r"\\") || path.starts_with("//") { (r"\\".to_owned(), &path[2..]) }
            else if path.starts_with(['/', '\\']) { ("\\".to_owned(), path.as_str()) }
            else { (String::new(), path.as_str()) }
        }
    };
    let mut parts: Vec<&str> = Vec::new();
    for part in rest.split(|c| style.is_separator(c)) {
        match part {
            "" | "." => {}
            ".." => { if parts.last().is_some_and(|last| *last != "..") { parts.pop(); } else if root.is_empty() { parts.push(".."); } }
            _ => parts.push(part),
        }
    }
    let joined = parts.join(&style.separator().to_string());
    if root.is_empty() && joined.is_empty() { ".".into() } else { root + &joined }
}

/// `relative` from `base`, unless it is absolute itself.
pub fn join(base: &str, relative: &str, style: Style) -> String {
    if is_absolute(relative, style) { return normalized(relative, style); }
    normalized(&format!("{base}{}{relative}", style.separator()), style)
}

/// Whether `path` is `folder` or inside it. Windows compares without case, as its file systems do.
pub fn inside(path: &str, folder: &str, style: Style) -> bool {
    let (mut path, mut folder) = (normalized(path, style), normalized(folder, style));
    if style == Style::Windows { path = path.to_lowercase(); folder = folder.to_lowercase(); }
    let separator = style.separator();
    path == folder || path.starts_with(&if folder.ends_with(separator) { folder.clone() } else { format!("{folder}{separator}") })
}

/// The last component: a program's name without its folder (`/bin/rm` is `rm`, `C:\Git\usr\bin\rm.exe` is `rm`).
#[cfg(test)]
pub fn program_name(word: &str, style: Style) -> String {
    let last = word.rsplit(|c| style.is_separator(c)).next().unwrap_or(word).to_lowercase();
    if style == Style::Windows { last.strip_suffix(".exe").map(str::to_owned).unwrap_or(last) } else { last }
}

pub fn last_component(path: &str, style: Style) -> String {
    let normalized = normalized(path, style);
    normalized.rsplit(|c| style.is_separator(c)).find(|part| !part.is_empty()).unwrap_or("").to_owned()
}

pub fn parent(path: &str, style: Style) -> String { normalized(&format!("{path}{}..", style.separator()), style) }

/// `~` and `~/…` (or `~\…`) in the person's home folder.
pub fn expand_tilde(path: &str, home: &str, style: Style) -> String {
    if path == "~" { return home.to_owned(); }
    match path.strip_prefix('~') {
        Some(rest) if rest.starts_with(|c| style.is_separator(c)) => format!("{home}{rest}"),
        _ => path.to_owned(),
    }
}

/// The path with its links followed: the nearest folder of it that exists is resolved, and what doesn't exist yet (a
/// file about to be deleted, a wildcard) is appended as written. Only the host's paths reach the file system.
pub fn resolved(path: &str, style: Style) -> String {
    let normal = normalized(path, style);
    if style != HOST || !is_absolute(&normal, style) { return normal; }
    let raw = if style == Style::Windows { from_msys(path).unwrap_or_else(||simplified(path)) } else { path.to_owned() };
    let mut existing = PathBuf::from(&raw);
    let mut rest: Vec<String> = Vec::new();
    loop {
        if let Ok(real) = std::fs::canonicalize(&existing) {
            let mut base = simplified(&real.to_string_lossy());
            for part in rest.iter().rev() { base = format!("{base}{}{part}", style.separator()); }
            return normalized(&base, style);
        }
        let Some(name) = existing.file_name().map(|n| n.to_string_lossy().into_owned()) else { return normal };
        rest.push(name);
        if !existing.pop() { return normal; }
    }
}

/// A real folder's canonical path, without Windows' `\\?\`.
pub fn real_directory(path: &Path) -> Option<PathBuf> {
    let real = std::fs::canonicalize(path).ok()?;
    real.is_dir().then(|| PathBuf::from(simplified(&real.to_string_lossy())))
}

#[cfg(test)]
mod tests {
    use super::*;
    use Style::*;

    #[test]
    fn windows_paths_are_one_place_however_they_are_written() {
        assert_eq!(normalized("/c/Users/me/task/", Windows), r"C:\Users\me\task");
        assert_eq!(normalized("c:/Users/me/../me/./task", Windows), r"C:\Users\me\task");
        assert_eq!(normalized(r"\\?\C:\Users\me", Windows), r"C:\Users\me");
        assert_eq!(normalized(r"\\?\UNC\server\share\x", Windows), r"\\server\share\x");
        assert!(inside(r"c:\users\ME\task\build", r"C:\Users\me\task", Windows));
        assert!(inside("/c/Users/me/task/build", r"C:\Users\me\task", Windows));
        assert!(!inside(r"C:\Users\me\task-other", r"C:\Users\me\task", Windows));
        assert!(inside(r"C:\anything", r"C:\", Windows));
        assert!(is_absolute(r"C:\x", Windows) && is_absolute("C:/x", Windows) && is_absolute(r"\\server\share", Windows));
        assert!(!is_absolute(r"\temp", Windows) && is_unplaceable("/tmp/x", Windows) && !is_unplaceable("build", Windows));
        assert_eq!(join(r"C:\w\task", "build/out", Windows), r"C:\w\task\build\out");
        assert_eq!(program_name(r"C:\Program Files\Git\usr\bin\RM.EXE", Windows), "rm");
        assert_eq!(expand_tilde(r"~\Documents", r"C:\Users\me", Windows), r"C:\Users\me\Documents");
    }

    #[test]
    fn posix_paths_keep_their_rules() {
        assert_eq!(normalized("/w/task/../task/./b/", Posix), "/w/task/b");
        assert!(inside("/w/task/b", "/w/task", Posix) && !inside("/w/taskb", "/w/task", Posix));
        assert!(inside("/anything", "/", Posix));
        assert!(!inside("/W/task/b", "/w/task", Posix), "case counts on POSIX");
        assert_eq!(parent("/w/task", Posix), "/w");
        assert_eq!(last_component("/w/task/", Posix), "task");
    }
}
