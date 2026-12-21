//! The projects a task can name (`get_agent_projects`): the folders Claude Code and Codex last worked in, Sayzen's
//! own tasks and default folders, normalized to one entry per repository (`AgentProjectCatalog.swift`), and where a
//! task without a project gets its folder (`AgentProjectWorkspaceRoots.swift`).

use super::paths::{self, HOST};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::Read;
use std::path::{Path, PathBuf};

pub const CLAUDE_PREFIX_BYTES: usize = 524_288;
pub const CLAUDE_LINE_LIMIT: usize = 10;
pub const MAXIMUM_ENTRIES: usize = 30;
pub const CODEX_THREAD_LIMIT: u64 = 50;
pub const FULL_CACHE_LIFETIME_SECONDS: f64 = 300.0;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Candidate { pub path: String, pub last_used_ms: i64 }

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry { pub path: String, pub name: String, pub last_used_ms: i64 }

impl Entry {
    pub fn object(&self) -> Value { json!({"path": self.path, "name": self.name, "lastUsedMs": self.last_used_ms}) }
}

/// Folders never offered as projects: the home folder and its ancestors, temporary folders, the system's own, and
/// the folders tasks without a project are given.
#[derive(Debug, Clone, Default)]
pub struct Policy {
    pub home: Option<PathBuf>,
    pub temporary_roots: Vec<PathBuf>,
    pub excluded_roots: Vec<PathBuf>,
    pub additional_excluded_roots: Vec<PathBuf>,
}

impl Policy {
    pub fn local(home: Option<PathBuf>) -> Self {
        let mut temporary = vec![std::env::temp_dir()];
        let excluded: Vec<PathBuf> = if cfg!(windows) {
            let system = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into());
            temporary.push(Path::new(&system).join("Temp"));
            [system, std::env::var("ProgramFiles").unwrap_or_else(|_| r"C:\Program Files".into()),
             std::env::var("ProgramFiles(x86)").unwrap_or_else(|_| r"C:\Program Files (x86)".into()),
             std::env::var("ProgramData").unwrap_or_else(|_| r"C:\ProgramData".into())].into_iter().map(PathBuf::from).collect()
        } else {
            temporary.extend(["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"].map(PathBuf::from));
            ["/System", "/Library", "/usr", "/bin", "/sbin", "/etc", "/private/etc", "/dev", "/cores", "/private/var/db", "/private/var/root"].map(PathBuf::from).to_vec()
        };
        Self { home, temporary_roots: temporary, excluded_roots: excluded, additional_excluded_roots: vec![] }
    }

    pub fn allows(&self, path: &str) -> bool {
        // Never a drive's or the file system's root, whose parent is itself.
        if !paths::is_absolute(path, HOST) || path.contains('\0') || paths::parent(path, HOST) == paths::normalized(path, HOST) { return false; }
        let Some(canonical) = paths::real_directory(Path::new(path)) else { return false };
        let original = paths::normalized(path, HOST);
        let resolved = paths::normalized(&canonical.to_string_lossy(), HOST);
        if let Some(home) = &self.home {
            let home = paths::normalized(&home.to_string_lossy(), HOST);
            if paths::inside(&home, &original, HOST) || paths::inside(&home, &resolved, HOST) { return false; }
        }
        for root in self.temporary_roots.iter().chain(&self.excluded_roots).chain(&self.additional_excluded_roots) {
            let lexical = paths::normalized(&root.to_string_lossy(), HOST);
            if paths::inside(&original, &lexical, HOST) || paths::inside(&resolved, &lexical, HOST) { return false; }
            if let Some(alias) = paths::real_directory(root).map(|a| paths::normalized(&a.to_string_lossy(), HOST)) {
                if paths::inside(&original, &alias, HOST) || paths::inside(&resolved, &alias, HOST) { return false; }
            }
        }
        true
    }
}

fn modified_ms(path: &Path) -> Option<i64> {
    let modified = std::fs::metadata(path).ok()?.modified().ok()?;
    let ms = modified.duration_since(std::time::UNIX_EPOCH).ok()?.as_millis();
    i64::try_from(ms).ok()
}

/// Each Claude Code project folder's newest session names its working folder in its first lines.
pub fn claude_candidates(base: Option<&Path>) -> Vec<Candidate> {
    let Some(base) = base else { return vec![] };
    let mut result = Vec::new();
    for folder in std::fs::read_dir(base.join(".claude").join("projects")).into_iter().flatten().flatten() {
        if !folder.file_type().is_ok_and(|t| t.is_dir()) { continue; }
        let latest = std::fs::read_dir(folder.path()).into_iter().flatten().flatten()
            .filter(|f| f.path().extension().is_some_and(|e| e == "jsonl"))
            .filter_map(|f| modified_ms(&f.path()).map(|m| (f.path(), m)))
            .fold(None::<(PathBuf, i64)>, |best, next| match best { Some(b) if b.1 >= next.1 => Some(b), _ => Some(next) });
        let Some((file, modified)) = latest else { continue };
        let mut prefix = Vec::new();
        let Ok(handle) = std::fs::File::open(&file) else { continue };
        if handle.take(CLAUDE_PREFIX_BYTES as u64).read_to_end(&mut prefix).is_err() { continue; }
        if let Some(cwd) = claude_working_directory(&prefix) { result.push(Candidate { path: cwd, last_used_ms: modified }); }
    }
    result
}

pub fn claude_working_directory(prefix: &[u8]) -> Option<String> {
    for line in prefix[..prefix.len().min(CLAUDE_PREFIX_BYTES)].split(|b| *b == b'\n').take(CLAUDE_LINE_LIMIT) {
        let text = String::from_utf8_lossy(line);
        let Some(at) = text.find("\"cwd\"") else { continue };
        let Some(value) = text[at + 5..].trim_start().strip_prefix(':') else { continue };
        let value = value.trim_start();
        if !value.starts_with('"') { continue; }
        // The JSON string alone, wherever it ends.
        let (mut escaped, mut end) = (false, None);
        for (index, c) in value.char_indices().skip(1) {
            if escaped { escaped = false; continue; }
            if c == '\\' { escaped = true; continue; }
            if c == '"' { end = Some(index); break; }
        }
        let Some(end) = end else { continue };
        if let Ok(cwd) = serde_json::from_str::<String>(&value[..=end]) { if !cwd.is_empty() { return Some(cwd); } }
    }
    None
}

/// Codex's `thread/list`: each thread's folder and when it was last used.
pub fn codex_candidates(result: &Value) -> Vec<Candidate> {
    result.get("data").and_then(Value::as_array).into_iter().flatten().filter_map(|row| {
        let cwd = row.get("cwd").and_then(Value::as_str)
            .or_else(|| row.get("environments").and_then(Value::as_array).and_then(|e| e.first()).and_then(|e| e.get("cwd")).and_then(Value::as_str))?;
        let stamp = row.get("updatedAt").or(row.get("createdAt"));
        let seconds = stamp.and_then(|s| if s.is_i64() || s.is_u64() { s.as_i64() } else { None }).filter(|s| *s >= 0 && *s < i64::MAX / 1000).unwrap_or(0);
        Some(Candidate { path: cwd.into(), last_used_ms: seconds * 1000 })
    }).collect()
}

/// A folder inside a `.something\worktrees` folder: another tool's (or Sayzen's) copy of a project, not the project.
pub fn is_worktree_storage_path(path: &str) -> bool {
    let parts: Vec<&str> = path.split(['/', '\\']).collect();
    parts.windows(2).any(|pair| pair[0].starts_with('.') && pair[1] == "worktrees")
}

/// The main repository a linked worktree belongs to, read from its `.git` file; `None` for anything else.
fn main_repository(path: &str) -> Option<String> {
    let mut folder = PathBuf::from(paths::normalized(path, HOST));
    loop {
        let git = folder.join(".git");
        if git.is_dir() { return None; }
        if git.is_file() {
            let mut data = Vec::new();
            std::fs::File::open(&git).ok()?.take(65_536).read_to_end(&mut data).ok()?;
            let text = String::from_utf8(data).ok()?;
            let target = text.lines().find(|l| l.starts_with("gitdir:"))?[7..].trim().to_owned();
            if target.is_empty() { return None; }
            let resolved = if Path::new(&target).is_absolute() { PathBuf::from(paths::normalized(&target, HOST)) } else { paths::real_directory(&folder.join(&target))? };
            let worktrees = resolved.parent()?;
            let common = worktrees.parent()?;
            if worktrees.file_name()? != "worktrees" || common.file_name()? != ".git" { return None; }
            return Some(common.parent()?.to_string_lossy().into_owned());
        }
        if !folder.pop() { return None; }
    }
}

/// Allowed candidates, a linked worktree counting as its main repository, newest first, at most `limit`.
pub fn entries(candidates: &[Candidate], policy: &Policy, limit: usize) -> Vec<Entry> {
    let (mut primary, mut worktree_roots): (HashMap<String, i64>, HashMap<String, i64>) = (HashMap::new(), HashMap::new());
    let merge = |rows: &mut HashMap<String, i64>, path: String, last: i64| { let slot = rows.entry(path).or_insert(i64::MIN); *slot = (*slot).max(last); };
    for candidate in candidates {
        if !policy.allows(&candidate.path) { continue; }
        if let Some(root) = main_repository(&candidate.path) {
            if !policy.allows(&root) || is_worktree_storage_path(&root) || main_repository(&root).is_some() { continue; }
            merge(&mut worktree_roots, root, candidate.last_used_ms);
        } else if !is_worktree_storage_path(&candidate.path) {
            merge(&mut primary, candidate.path.clone(), candidate.last_used_ms);
        }
    }
    // A repository used directly takes priority over a supplementary worktree.
    for (path, last) in worktree_roots {
        // Windows accepts mixed separators and case; a worktree must not duplicate its directly used repository.
        if primary.keys().any(|existing| paths::inside(existing, &path, HOST) && paths::inside(&path, existing, HOST)) { continue; }
        primary.entry(path).or_insert(last);
    }
    let mut rows: Vec<(String, i64)> = primary.into_iter().collect();
    rows.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    rows.into_iter().filter_map(|(path, last)| {
        let name = paths::last_component(&path, HOST);
        (!name.is_empty()).then_some(Entry { path, name, last_used_ms: last })
    }).take(limit).collect()
}

/// Codex's own folder for tasks without a project (`[desktop] projectlessWorkspaceRoot` in its config), if set.
pub fn configured_codex_root(text: &str) -> Option<String> {
    let mut desktop = false;
    for raw in text.split('\n') {
        let line = raw.trim();
        if let Some(rest) = line.strip_prefix('[') {
            desktop = rest.find(']').is_some_and(|end| rest[..end].replace(['"', '\''], "").trim() == "desktop");
            continue;
        }
        let Some(separator) = line.find('=').filter(|_| desktop) else { continue };
        if line[..separator].trim().trim_matches(['"', '\'']) != "projectlessWorkspaceRoot" { continue; }
        let value = line[separator + 1..].trim();
        let quote = value.chars().next().filter(|q| *q == '"' || *q == '\'')?;
        let end = value[1..].find(quote)? + 1;
        let path = value[1..end].trim();
        return paths::is_absolute(path, HOST).then(|| path.to_owned());
    }
    None
}

/// Where a task for `agent` without a project gets its folder: Codex's own setting, else `default_root`.
pub fn projectless_root(agent: &str, home: &Path, codex_home: Option<&str>, default_root: PathBuf) -> PathBuf {
    if agent != "codex" { return default_root; }
    let file = match codex_home.filter(|h| paths::is_absolute(h, HOST)) { Some(h) => Path::new(h).join("config.toml"), None => home.join(".codex").join("config.toml") };
    let mut text = Vec::new();
    let read = std::fs::File::open(file).and_then(|f| f.take(1_048_576).read_to_end(&mut text));
    if read.is_err() { return default_root; }
    String::from_utf8(text).ok().and_then(|t| configured_codex_root(&t)).map(PathBuf::from).unwrap_or(default_root)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn claude_sessions_name_their_folder() {
        assert_eq!(claude_working_directory(b"{\"type\":\"summary\"}\n{\"cwd\": \"C:\\\\Users\\\\me\\\\app\", \"x\": \"\\\"\"}\n").as_deref(), Some(r"C:\Users\me\app"));
        assert_eq!(claude_working_directory(b"{\"cwd\":\"\"}\n{\"cwd\":\"/p\\\"q\"}"), Some("/p\"q".into()));
        let mut far = b"{}\n".repeat(CLAUDE_LINE_LIMIT);
        far.extend_from_slice(b"{\"cwd\":\"/late\"}");
        assert_eq!(claude_working_directory(&far), None, "only the first lines are read");
    }

    #[test]
    fn codex_threads_and_workspace_roots() {
        let rows = codex_candidates(&json!({"data": [{"cwd": "/a", "updatedAt": 10}, {"environments": [{"cwd": "/b"}], "createdAt": 2.5}, {"updatedAt": 1}, {"cwd": "/c", "updatedAt": true}]}));
        assert_eq!(rows, [Candidate { path: "/a".into(), last_used_ms: 10_000 }, Candidate { path: "/b".into(), last_used_ms: 0 }, Candidate { path: "/c".into(), last_used_ms: 0 }]);
        let root = if cfg!(windows) { r"C:\Codex Work" } else { "/Codex Work" };
        let config = format!("projectlessWorkspaceRoot = \"/top\"\n[ \"desktop\" ]\r\nother = 1\nprojectlessWorkspaceRoot = '{root}' # mine\n");
        assert_eq!(configured_codex_root(&config).as_deref(), Some(root));
        assert_eq!(configured_codex_root("[desktop]\nprojectlessWorkspaceRoot = \"relative\"\n"), None);
        assert!(is_worktree_storage_path(r"C:\Users\me\.sayzen\worktrees\app\1") && is_worktree_storage_path("/u/.codex/worktrees/x") && !is_worktree_storage_path("/u/worktrees"));
    }

    #[test]
    fn entries_are_allowed_projects_newest_first() {
        let root = paths::real_directory(&std::env::temp_dir()).unwrap().join(format!("sayzen-catalog-{}", uuid::Uuid::new_v4()));
        let (app, site, linked) = (root.join("code/app"), root.join("code/site"), root.join("code/app-linked"));
        for folder in [&app, &site, &linked] { std::fs::create_dir_all(folder).unwrap(); }
        std::fs::create_dir_all(app.join(".git/worktrees/linked")).unwrap();
        std::fs::write(linked.join(".git"), format!("gitdir: {}\n", app.join(".git/worktrees/linked").display())).unwrap();
        let policy = Policy { home: Some(root.join("code")), temporary_roots: vec![], excluded_roots: vec![], additional_excluded_roots: vec![root.join("code/site")] };
        let text = |p: &PathBuf| p.to_string_lossy().into_owned();
        let candidates = [Candidate { path: text(&linked), last_used_ms: 30 }, Candidate { path: text(&app), last_used_ms: 10 },
                          Candidate { path: text(&site), last_used_ms: 50 }, Candidate { path: text(&root.join("code")), last_used_ms: 60 },
                          Candidate { path: text(&root.join("missing")), last_used_ms: 70 }];
        let found = entries(&candidates, &policy, MAXIMUM_ENTRIES);
        assert_eq!(found, [Entry { path: text(&app), name: "app".into(), last_used_ms: 10 }], "a used repository wins over its linked worktree; the home folder, excluded and missing folders never show");
        assert_eq!(entries(&candidates[..1], &policy, MAXIMUM_ENTRIES)[0].last_used_ms, 30, "a worktree alone stands for its repository");
        std::fs::remove_dir_all(root).unwrap();
    }
}
