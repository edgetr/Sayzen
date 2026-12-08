//! Finds the person's local projects and the names they would say for them, so the Dictionary can teach Whisper
//! "Volplane" and "Sayzen", with the Mac's rules (Sources/Sayzen/ProjectNames.swift). The scan is bounded (folders,
//! entries, time and a project cap), stays inside the home folder, never follows a link or junction, never opens a
//! cloud-only folder, and reads only folder listings, small manifests and a README heading. It returns names alone.

use std::collections::HashSet;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, UNIX_EPOCH};
use unicode_normalization::char::is_combining_mark;
use unicode_normalization::UnicodeNormalization;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Found {
    pub name: String,
    pub last_used_ms: i64,
}

/// A project folder an agent has worked in, with when. `name` is set instead of a path when only the project's name
/// is known: a T3 Code or Codex worktree that has since been removed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Known {
    pub path: PathBuf,
    pub last_used_ms: i64,
    pub name: Option<String>,
}

#[derive(Clone, Debug)]
pub struct Limits {
    pub projects: usize,
    pub directories: usize,
    pub entries_per_directory: usize,
    pub duration: Duration,
    pub manifest_bytes: u64,
}

impl Default for Limits {
    fn default() -> Self {
        Self { projects: 200, directories: 4_000, entries_per_directory: 2_000, duration: Duration::from_secs(8), manifest_bytes: 262_144 }
    }
}

/// Folders people keep their code in, relative to home, each looked into one and two levels deep. `source` is
/// Visual Studio's own (`source\repos`).
pub const COMMON_ROOTS: &[&str] = &["Developer", "Projects", "Code", "code", "src", "source", "Sites", "GitHub", "Repositories", "repos", "dev", "Workspace", "workspace"];
/// Folders right under home that are never opened: application data, and OneDrive, whose files may live only in
/// the cloud and would be downloaded by reading them. A project inside one that an agent has worked in still gives
/// its folder's name, read from the agent's own records.
pub const GUARDED_FOLDERS: &[&str] = &["appdata", "application data", "local settings", "onedrive", "iclouddrive", "icloud drive", "dropbox", "google drive"];
/// Folders never worth opening: dependencies, build output, system and media folders.
pub const SKIPPED_FOLDERS: &[&str] = &[
    "node_modules", "library", "applications", "movies", "music", "pictures", "videos", "public", "pods", "carthage",
    "deriveddata", "build", "dist", "out", "target", "vendor", "venv", "env", "__pycache__", "site-packages",
    "miniconda3", "anaconda3", "opt", "virtualbox vms", "parallels", "go", "sdk", "appdata", "bin", "obj", "packages",
];
pub const SKIPPED_EXTENSIONS: &[&str] = &["app", "bundle", "framework", "photoslibrary", "musiclibrary", "tvlibrary", "xcodeproj", "xcworkspace", "playground", "lproj"];
pub const MARKERS: &[&str] = &[
    ".git", "package.json", "Package.swift", "Cargo.toml", "pyproject.toml", "go.mod", "Gemfile", "pom.xml", "build.gradle",
    "build.gradle.kts", "composer.json", "deno.json", "pubspec.yaml", "mix.exs", "CMakeLists.txt", "vercel.json",
];

pub struct Scanner {
    pub home: PathBuf,
    /// Folders the agents already know as projects. They count as projects, and their parent folders are looked into.
    pub known_projects: Vec<Known>,
    pub limits: Limits,
}

struct Project { names: Vec<String>, last_used_ms: i64, order: usize }

struct Walk<'a> {
    scanner: &'a Scanner,
    home: PathBuf,
    visited: HashSet<PathBuf>,
    projects: Vec<Project>,
    listed: usize,
    deadline: Instant,
}

impl Scanner {
    pub fn new(home: PathBuf, known_projects: Vec<Known>) -> Self { Self { home, known_projects, limits: Limits::default() } }

    pub fn scan(&self) -> Vec<Found> {
        let Some(home) = real_path(&self.home) else { return vec![] };
        let mut walk = Walk { scanner: self, home: home.clone(), visited: HashSet::new(), projects: vec![], listed: 0,
                              deadline: Instant::now() + self.limits.duration };
        let mut known = self.known_projects.clone();
        known.sort_by(|a, b| b.last_used_ms.cmp(&a.last_used_ms));
        let mut roots: Vec<PathBuf> = Vec::new();
        for project in known {
            if let Some(name) = &project.name { walk.record(name, project.last_used_ms); continue; }
            // A project in a guarded folder is named from its path alone; the folder is never opened.
            if is_guarded(&project.path, &[self.home.clone(), home.clone()]) {
                if let Some(name) = project.path.file_name() { walk.record(&name.to_string_lossy(), project.last_used_ms); }
                continue;
            }
            let Some(path) = walk.inside_home(&project.path) else { continue };
            walk.consider(&path, 0, 0, project.last_used_ms);
            if let Some(parent) = path.parent() {
                if parent != home && walk.inside_home(parent).is_some() && !roots.iter().any(|r| r == parent) { roots.push(parent.to_owned()); }
            }
        }
        // The roots go before home's own folders, which are only checked for being projects themselves.
        for root in COMMON_ROOTS.iter().map(|r| home.join(r)).chain(roots) {
            let Some(path) = walk.inside_home(&root) else { continue };
            walk.consider(&path, -1, 1, 0);
        }
        walk.consider(&home, -1, 0, 0);
        let mut projects = walk.projects;
        projects.sort_by(|a, b| b.last_used_ms.cmp(&a.last_used_ms).then(a.order.cmp(&b.order)));
        let mut seen = HashSet::new();
        let mut names = Vec::new();
        for project in projects {
            for name in project.names {
                if seen.insert(key(&name)) { names.push(Found { name, last_used_ms: project.last_used_ms }); }
            }
        }
        names
    }
}

impl Walk<'_> {
    fn full(&self) -> bool { self.projects.len() >= self.scanner.limits.projects }
    fn exhausted(&self) -> bool { self.full() || self.listed >= self.scanner.limits.directories || Instant::now() >= self.deadline }

    /// A project known by its name alone. It costs no file access, so the time limit doesn't apply.
    fn record(&mut self, raw: &str, last_used_ms: i64) {
        if self.full() { return; }
        let Some(name) = spoken_name(raw) else { return };
        let order = self.projects.len();
        self.projects.push(Project { names: vec![name], last_used_ms, order });
    }

    /// The folder's real path when it lies inside home (home itself excluded) and outside its guarded folders, and no
    /// part of it below home is hidden.
    fn inside_home(&self, path: &Path) -> Option<PathBuf> {
        if !path.is_absolute() || is_guarded(path, &[self.scanner.home.clone(), self.home.clone()]) { return None; }
        let real = real_path(path)?;
        let below = real.strip_prefix(&self.home).ok()?;
        if below.as_os_str().is_empty() || is_guarded(&real, std::slice::from_ref(&self.home)) { return None; }
        if below.components().any(|c| c.as_os_str().to_string_lossy().starts_with('.')) { return None; }
        Some(real)
    }

    /// Records `path` as a project if it is one; otherwise, above `max_depth`, looks into its subfolders. Only real,
    /// local directories are opened.
    fn consider(&mut self, path: &Path, depth: i32, max_depth: i32, last_used_ms: i64) {
        if self.exhausted() || is_guarded(path, std::slice::from_ref(&self.home)) || !self.visited.insert(path.to_owned()) || !is_local_directory(path) { return; }
        let Some(children) = list_directory(path) else { return };
        self.listed += 1;
        if depth >= 0 && is_project(&children) {
            let names = names_for_project(path, &children, self.scanner.limits.manifest_bytes);
            if !names.is_empty() {
                let used = last_used_ms.max(last_modified_ms(path, &children));
                let order = self.projects.len();
                self.projects.push(Project { names, last_used_ms: used, order });
            }
            return;
        }
        if depth >= max_depth || children.len() > self.scanner.limits.entries_per_directory { return; }
        let mut sorted = children;
        sorted.sort();
        for child in sorted.iter().filter(|c| !skips(c)) {
            if self.exhausted() { return; }
            self.consider(&path.join(child), depth + 1, max_depth, 0);
        }
    }
}

/// Whether `path`, read as written, lies in one of home's guarded folders.
pub fn is_guarded(path: &Path, homes: &[PathBuf]) -> bool {
    homes.iter().any(|home| {
        let Some(first) = strip_prefix_folded(path, home).and_then(|below| below.components().next().map(|c| c.as_os_str().to_string_lossy().to_lowercase())) else {
            return false;
        };
        GUARDED_FOLDERS.contains(&first.as_str()) || first.starts_with("onedrive")
    })
}

/// Windows paths compare without regard to case.
fn strip_prefix_folded(path: &Path, base: &Path) -> Option<PathBuf> {
    if let Ok(below) = path.strip_prefix(base) { return Some(below.to_owned()); }
    let (lower_path, lower_base) = (path.to_string_lossy().to_lowercase(), base.to_string_lossy().to_lowercase());
    let below = Path::new(&lower_path).strip_prefix(Path::new(&lower_base)).ok()?;
    let count = below.components().count();
    let all: Vec<_> = path.components().collect();
    Some(all[all.len() - count..].iter().collect())
}

pub fn skips(name: &str) -> bool {
    let lower = name.to_lowercase();
    let extension = Path::new(name).extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    name.starts_with('.') || SKIPPED_FOLDERS.contains(&lower.as_str()) || SKIPPED_EXTENSIONS.contains(&extension.as_str())
}

/// A folder with a manifest, a Git repository, or a Visual Studio solution.
pub fn is_project(children: &[String]) -> bool {
    children.iter().any(|c| MARKERS.contains(&c.as_str()) || has_extension(c, "xcodeproj") || has_extension(c, "sln"))
}

fn has_extension(name: &str, extension: &str) -> bool {
    Path::new(name).extension().is_some_and(|e| e.to_string_lossy().eq_ignore_ascii_case(extension))
}

/// The canonical path, without the `\\?\` prefix Windows adds, so it compares with home as written.
pub fn real_path(path: &Path) -> Option<PathBuf> {
    let real = std::fs::canonicalize(path).ok()?;
    let text = real.to_string_lossy();
    match text.strip_prefix(r"\\?\") {
        Some(rest) if !rest.starts_with("UNC\\") => Some(PathBuf::from(rest)),
        _ => Some(real),
    }
}

fn list_directory(path: &Path) -> Option<Vec<String>> {
    Some(std::fs::read_dir(path).ok()?.flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect())
}

/// A directory itself (not a link or junction) whose contents are on this PC.
fn is_local_directory(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|m| m.is_dir() && !m.file_type().is_symlink() && !cloud_only(&m))
}

fn is_local_file(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|m| m.is_file() && !cloud_only(&m))
}

/// OneDrive and other cloud providers mark files that live only online; reading one downloads it.
#[cfg(windows)]
fn cloud_only(metadata: &std::fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    const RECALL_ON_OPEN: u32 = 0x0004_0000;
    const RECALL_ON_DATA_ACCESS: u32 = 0x0040_0000;
    const OFFLINE: u32 = 0x0000_1000;
    metadata.file_attributes() & (RECALL_ON_OPEN | RECALL_ON_DATA_ACCESS | OFFLINE) != 0
}

#[cfg(not(windows))]
fn cloud_only(_metadata: &std::fs::Metadata) -> bool { false }

fn modified_ms(path: &Path) -> i64 {
    std::fs::symlink_metadata(path).ok().and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_millis() as i64).unwrap_or(0)
}

/// When the project last changed: the folder itself, or Git's index and HEAD, which move with every commit.
pub fn last_modified_ms(path: &Path, children: &[String]) -> i64 {
    let mut paths = vec![path.to_owned()];
    if children.iter().any(|c| c == ".git") { paths.extend(["index", "HEAD"].iter().map(|f| path.join(".git").join(f))); }
    paths.iter().map(|p| modified_ms(p)).max().unwrap_or(0)
}

fn read_prefix(path: &Path, limit: u64) -> Option<String> {
    if !is_local_file(path) { return None; }
    let mut data = Vec::new();
    std::fs::File::open(path).ok()?.take(limit).read_to_end(&mut data).ok()?;
    Some(String::from_utf8_lossy(&data).into_owned())
}

/// The names a person would say for the project: its product name (package.json productName, then the Xcode,
/// Visual Studio or SwiftPM product, then a short README or AGENTS.md title, then the package name), and the
/// folder's name when that differs.
pub fn names_for_project(path: &Path, children: &[String], manifest_bytes: u64) -> Vec<String> {
    let read = |name: &str| children.iter().any(|c| c == name).then(|| read_prefix(&path.join(name), manifest_bytes)).flatten();
    let package: Option<serde_json::Value> = read("package.json").and_then(|t| serde_json::from_str(&t).ok());
    let package_text = |key: &str| package.as_ref().and_then(|p| p.get(key)).and_then(|v| v.as_str()).map(str::to_owned);
    let readme = children.iter().find(|c| matches!(c.to_lowercase().as_str(), "readme.md" | "readme")).cloned();
    let stem = |extension: &str| children.iter().find(|c| has_extension(c, extension))
        .and_then(|c| Path::new(c).file_stem().map(|s| s.to_string_lossy().into_owned()));
    let tiers: Vec<Vec<Option<String>>> = vec![
        vec![package_text("productName"),
             package.as_ref().and_then(|p| p.get("build")).and_then(|b| b.get("productName")).and_then(|v| v.as_str()).map(str::to_owned)],
        vec![stem("xcodeproj"), stem("sln"), read("Package.swift").and_then(|t| swift_package_name(&t))],
        vec![readme.and_then(|r| read(&r)).and_then(|t| heading_name(&t)), read("AGENTS.md").and_then(|t| heading_name(&t))],
        vec![package_text("name"), read("Cargo.toml").and_then(|t| toml_name(&t, &["package"])),
             read("pyproject.toml").and_then(|t| toml_name(&t, &["project", "tool.poetry"]))],
    ];
    let folder = path.file_name().and_then(|n| spoken_name(&n.to_string_lossy()));
    let product = tiers.into_iter().find_map(|tier| tier.into_iter().flatten().find_map(|n| spoken_name(&n)));
    let mut names: Vec<String> = Vec::new();
    for name in [product, folder].into_iter().flatten() {
        let joined = |text: &str| key(text).replace(' ', "");
        if let Some(index) = names.iter().position(|n| joined(n) == joined(&name)) {
            // The same name twice: one is enough. Of a spelling that differs only in capitals, keep the capitalised one.
            if key(&name) == key(&names[index]) && capitals(&name) > capitals(&names[index]) { names[index] = name; }
        } else {
            names.push(name);
        }
    }
    names
}

/// The Dictionary's matching form: collapsed whitespace, lowercased.
pub fn key(name: &str) -> String { name.split_whitespace().collect::<Vec<_>>().join(" ").nfc().collect::<String>().to_lowercase() }

fn capitals(text: &str) -> usize { text.chars().filter(|c| c.is_uppercase()).count() }

/// Words that name a part of a project rather than the project.
const TECHNICAL_WORDS: &[&str] = &[
    "app", "apps", "web", "www", "site", "website", "src", "source", "test", "tests", "testing", "demo", "example",
    "examples", "sample", "samples", "doc", "docs", "lib", "libs", "core", "api", "server", "client", "frontend",
    "backend", "main", "master", "dev", "build", "dist", "tmp", "temp", "scratch", "project", "projects", "untitled",
    "new", "old", "backup", "copy", "workspace", "monorepo", "code", "repo", "repos", "package", "packages", "mobile",
    "desktop", "ios", "android", "macos", "cli", "tool", "tools", "script", "scripts", "config", "configs",
    "dotfiles", "playground", "sandbox", "extension", "extensions", "plugin", "plugins", "my", "the", "a", "and", "of", "for", "github", "git", "node", "npm",
    "windows",
];

/// The name as a person would say it, or `None` when it isn't one: kebab-case and snake_case become words, capitals
/// stay as written, and technical or version-like names are dropped.
pub fn spoken_name(raw: &str) -> Option<String> {
    let mut text = raw.trim().to_owned();
    if text.starts_with('@') {
        if let Some(slash) = text.find('/') { text = text[slash + 1..].to_owned(); }
    }
    for suffix in [".xcodeproj", ".app", ".git", ".swift", ".js", ".ts", ".sln", ".exe"] {
        if text.to_lowercase().ends_with(suffix) && text.chars().count() > suffix.len() { text.truncate(text.len() - suffix.len()); }
    }
    let text = text.replace(['-', '_'], " ");
    let words: Vec<&str> = text.split_whitespace().collect();
    if words.is_empty() || words.len() > 3 { return None; }
    let name: String = words.join(" ").nfc().collect();
    let allowed = |c: char| c.is_alphabetic() || is_combining_mark(c) || c.is_numeric() || " .&+'".contains(c);
    if name.chars().count() > 32 || !name.chars().all(allowed) || !name.chars().any(char::is_alphabetic) { return None; }
    if words.iter().any(|w| is_hash_like(w)) || words.iter().all(|w| is_noise(w)) { return None; }
    Some(name)
}

fn is_noise(word: &str) -> bool {
    let lower = word.to_lowercase();
    let version = regex::Regex::new(r"^v?\d+(\.\d+)*[a-z]?$").expect("valid version pattern");
    TECHNICAL_WORDS.contains(&lower.as_str()) || version.is_match(&lower)
}

/// Commit-hash and generated-id fragments, as in worktree folders ("t3-02d201d1").
fn is_hash_like(word: &str) -> bool {
    word.chars().count() >= 6 && word.chars().all(|c| c.is_ascii_hexdigit())
        && word.chars().any(|c| c.is_ascii_digit()) && word.chars().any(|c| c.is_ascii_alphabetic())
}

/// A Markdown file's first heading when it reads as a short proper name: "# Volplane — project and agent guide" gives
/// "Volplane", a sentence or a badge gives nothing.
pub fn heading_name(text: &str) -> Option<String> {
    let link = regex::Regex::new(r"\[([^\]]*)\]\([^)]*\)").expect("valid link pattern");
    for line in text.lines().filter(|l| !l.is_empty()).take(40) {
        let trimmed = line.trim_matches([' ', '\t']);
        let Some(rest) = trimmed.strip_prefix("# ") else { continue };
        let mut heading = rest.trim_matches(|c: char| c == '#' || c == ' ' || c == '\t').to_owned();
        heading = link.replace_all(&heading, "$1").replace("**", "").replace('`', "");
        if heading.contains('<') || heading.contains("![") { return None; }
        for separator in [" — ", " – ", " - ", ": ", " | ", " · ", " ("] {
            if let Some(index) = heading.find(separator) { heading.truncate(index); }
        }
        let first = heading.chars().next()?;
        if !(first.is_uppercase() || first.is_ascii_digit()) || heading.split(' ').filter(|w| !w.is_empty()).count() > 3 { return None; }
        return Some(heading);
    }
    None
}

/// `Package(name: "Sayzen", …)` in a Package.swift.
pub fn swift_package_name(text: &str) -> Option<String> {
    let pattern = regex::Regex::new(r#"Package\s*\(\s*name\s*:\s*"([^"\n]+)""#).expect("valid package pattern");
    pattern.captures(text).map(|c| c[1].to_owned())
}

/// `name = "…"` inside one of `tables` of a TOML manifest (Cargo.toml's [package], pyproject's [project]).
pub fn toml_name(text: &str, tables: &[&str]) -> Option<String> {
    let mut inside = false;
    for raw in text.lines() {
        let line = raw.trim_matches([' ', '\t']);
        if line.starts_with('[') { inside = tables.contains(&line.trim_matches(['[', ']', ' '])); continue; }
        let Some((left, right)) = line.split_once('=') else { continue };
        if !inside || left.trim() != "name" { continue; }
        let value = right.trim();
        let quote = value.chars().next().filter(|q| *q == '"' || *q == '\'')?;
        let end = value[1..].find(quote)?;
        return Some(value[1..1 + end].to_owned());
    }
    None
}

/// Every project Claude Code, Codex and T3 Code have worked in, from their own records: Claude Code's sessions,
/// Codex's trusted projects and recent sessions, and T3 Code's worktrees, each worktree folded into its main
/// repository. A removed worktree still names its project. `temporary_roots` defaults to the system's temporary folder.
pub fn agent_projects(home: &Path, codex_home: Option<PathBuf>, temporary_roots: Option<Vec<PathBuf>>) -> Vec<Known> {
    let mut candidates = claude_candidates(home);
    let codex = codex_home.unwrap_or_else(|| home.join(".codex"));
    if let Some(text) = read_prefix(&codex.join("config.toml"), 1_048_576) {
        candidates.extend(codex_trusted_projects(&text).into_iter().map(|path| (path, 0)));
    }
    candidates.extend(codex_session_projects(&codex.join("sessions"), 300, 65_536));
    candidates.extend(t3_worktrees(&home.join(".t3").join("worktrees"), 200));

    let mut known: Vec<Known> = Vec::new();
    let mut kept: Vec<(PathBuf, i64)> = Vec::new();
    for (path, last_used_ms) in candidates {
        if let Some(repository) = claude_worktree_repository(&path) {
            kept.push((repository, last_used_ms));
        } else if let Some(name) = worktree_project_name(&path, home).filter(|_| !path.exists()) {
            if let Some(existing) = known.iter_mut().find(|k| k.name.as_deref() == Some(name.as_str())) {
                existing.last_used_ms = existing.last_used_ms.max(last_used_ms);
            } else {
                known.push(Known { path: PathBuf::new(), last_used_ms, name: Some(name) });
            }
        } else {
            kept.push((path, last_used_ms));
        }
    }
    // Chats without a project live in the agents' own folders: not projects.
    let documents = home.join("Documents");
    let mut excluded = vec![documents.join("Codex"), documents.join("Claude"), documents.join("T3 Code")];
    excluded.extend(temporary_roots.unwrap_or_else(|| vec![std::env::temp_dir()]));
    let mut entries: Vec<(PathBuf, i64)> = Vec::new();
    let mut worktree_roots: Vec<(PathBuf, i64)> = Vec::new();
    let merge = |rows: &mut Vec<(PathBuf, i64)>, path: PathBuf, used: i64| {
        match rows.iter_mut().find(|(p, _)| *p == path) {
            Some(row) => row.1 = row.1.max(used),
            None => rows.push((path, used)),
        }
    };
    for (path, used) in kept {
        if !allows(&path, home, &excluded) { continue; }
        if let Some(root) = main_repository(&path) {
            if allows(&root, home, &excluded) && !is_worktree_storage(&root) && main_repository(&root).is_none() { merge(&mut worktree_roots, root, used); }
        } else if !is_worktree_storage(&path) {
            merge(&mut entries, path, used);
        }
    }
    // A directly used repository takes priority over a supplementary worktree.
    for (path, used) in worktree_roots {
        if !entries.iter().any(|(p, _)| *p == path) { entries.push((path, used)); }
    }
    entries.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
    known.extend(entries.into_iter().take(1_000).map(|(path, last_used_ms)| Known { path, last_used_ms, name: None }));
    known
}

/// A folder that exists, isn't home or above it, and isn't a system, temporary or projectless folder.
fn allows(path: &Path, home: &Path, excluded: &[PathBuf]) -> bool {
    if !path.is_absolute() || !path.is_dir() || home.starts_with(path) { return false; }
    let system: Vec<PathBuf> = ["SystemRoot", "ProgramFiles", "ProgramFiles(x86)", "ProgramData"].iter()
        .filter_map(|v| std::env::var_os(v)).map(PathBuf::from).collect();
    !excluded.iter().chain(system.iter()).any(|root| strip_prefix_folded(path, root).is_some())
}

fn is_worktree_storage(path: &Path) -> bool {
    let parts: Vec<String> = path.components().map(|c| c.as_os_str().to_string_lossy().into_owned()).collect();
    parts.windows(2).any(|pair| pair[0].starts_with('.') && pair[1] == "worktrees")
}

/// The main repository a Git worktree's folder belongs to, from its `.git` file; `None` for a repository itself or a
/// folder outside Git.
fn main_repository(path: &Path) -> Option<PathBuf> {
    let mut folder = Some(path);
    while let Some(current) = folder {
        let git = current.join(".git");
        if git.is_dir() { return None; }
        if git.is_file() {
            let text = read_prefix(&git, 65_536)?;
            let target = text.lines().find_map(|l| l.strip_prefix("gitdir:"))?.trim();
            if target.is_empty() { return None; }
            let resolved = if Path::new(target).is_absolute() { PathBuf::from(target) } else { real_path(&current.join(target))? };
            let worktrees = resolved.parent()?;
            let common = worktrees.parent()?;
            if worktrees.file_name()? != "worktrees" || common.file_name()? != ".git" { return None; }
            return common.parent().map(Path::to_owned);
        }
        folder = current.parent();
    }
    None
}

/// The repository a Claude Code worktree (`<repository>\.claude\worktrees\<name>`) belongs to, from its path.
pub fn claude_worktree_repository(path: &Path) -> Option<PathBuf> {
    let text = path.to_string_lossy();
    let index = text.find("/.claude/worktrees/").or_else(|| text.find("\\.claude\\worktrees\\"))?;
    (index > 0).then(|| PathBuf::from(&text[..index]))
}

/// The project a T3 Code worktree (`~\.t3\worktrees\<project>\<id>`) or a Codex worktree
/// (`~\.codex\worktrees\<id>\<project>`) is for, from its path.
pub fn worktree_project_name(path: &Path, home: &Path) -> Option<String> {
    for (prefix, index) in [([".t3", "worktrees"], 0), ([".codex", "worktrees"], 1)] {
        let base = home.join(prefix[0]).join(prefix[1]);
        if let Some(below) = strip_prefix_folded(path, &base) {
            return below.components().nth(index).map(|c| c.as_os_str().to_string_lossy().into_owned());
        }
    }
    None
}

/// T3 Code's worktrees: one folder per project, holding one folder per worktree.
pub fn t3_worktrees(folder: &Path, limit: usize) -> Vec<(PathBuf, i64)> {
    let mut result = Vec::new();
    let mut projects = list_directory(folder).unwrap_or_default();
    projects.sort();
    for project in projects.iter().filter(|p| !skips(p)) {
        let project_path = folder.join(project);
        if !is_local_directory(&project_path) { continue; }
        let mut worktrees = list_directory(&project_path).unwrap_or_default();
        worktrees.sort();
        for worktree in worktrees.iter().filter(|w| !w.starts_with('.')) {
            let path = project_path.join(worktree);
            if result.len() < limit && is_local_directory(&path) { result.push((path.clone(), last_modified_ms(&path, &[]))); }
        }
    }
    result
}

/// Claude Code's projects: each folder under `~\.claude\projects` holds its sessions, whose lines name the folder
/// they ran in. The newest session of each is read.
fn claude_candidates(home: &Path) -> Vec<(PathBuf, i64)> {
    let projects = home.join(".claude").join("projects");
    let mut result = Vec::new();
    for folder in list_directory(&projects).unwrap_or_default() {
        let folder = projects.join(folder);
        if !is_local_directory(&folder) { continue; }
        let newest = list_directory(&folder).unwrap_or_default().into_iter().filter(|f| f.ends_with(".jsonl"))
            .map(|f| { let path = folder.join(f); let modified = modified_ms(&path); (path, modified) })
            .max_by_key(|(_, modified)| *modified);
        let Some((file, modified)) = newest else { continue };
        if let Some(cwd) = read_prefix(&file, 65_536).and_then(|t| working_directory(&t)) { result.push((PathBuf::from(cwd), modified)); }
    }
    result
}

/// The first `"cwd": "…"` in a session log's opening lines.
pub fn working_directory(prefix: &str) -> Option<String> {
    for line in prefix.split('\n').take(200) {
        let Some(index) = line.find("\"cwd\"") else { continue };
        let tail = line[index + 5..].trim_start();
        let Some(value) = tail.strip_prefix(':') else { continue };
        let value = value.trim_start();
        if !value.starts_with('"') { continue; }
        let mut escaped = false;
        for (offset, c) in value.char_indices().skip(1) {
            if escaped { escaped = false; continue; }
            if c == '\\' { escaped = true; continue; }
            if c == '"' {
                if let Ok(cwd) = serde_json::from_str::<String>(&value[..=offset]) { if !cwd.is_empty() { return Some(cwd); } }
                break;
            }
        }
    }
    None
}

/// The working folders of Codex's most recent sessions (`sessions\<year>\<month>\<day>\rollout-….jsonl`), newest first.
pub fn codex_session_projects(sessions: &Path, limit: usize, prefix_bytes: u64) -> Vec<(PathBuf, i64)> {
    let entries = |path: &Path| -> Vec<PathBuf> {
        let mut names: Vec<String> = list_directory(path).unwrap_or_default().into_iter().filter(|n| !n.starts_with('.')).collect();
        names.sort_by(|a, b| b.cmp(a));
        names.into_iter().map(|n| path.join(n)).collect()
    };
    let mut files: Vec<PathBuf> = Vec::new();
    'search: for year in entries(sessions).into_iter().filter(|p| is_local_directory(p)) {
        for month in entries(&year).into_iter().filter(|p| is_local_directory(p)) {
            for day in entries(&month).into_iter().filter(|p| is_local_directory(p)) {
                files.extend(entries(&day).into_iter().filter(|f| f.to_string_lossy().ends_with(".jsonl") && is_local_file(f)));
                if files.len() >= limit { break 'search; }
            }
        }
    }
    let mut seen = HashSet::new();
    let mut result = Vec::new();
    for file in files.into_iter().take(limit) {
        let Some(cwd) = read_prefix(&file, prefix_bytes).and_then(|t| working_directory(&t)) else { continue };
        if seen.insert(cwd.clone()) { result.push((PathBuf::from(cwd), modified_ms(&file))); }
    }
    result
}

/// The paths of Codex's `[projects.'C:\path']` tables.
pub fn codex_trusted_projects(text: &str) -> Vec<PathBuf> {
    text.lines().filter_map(|raw| {
        let line = raw.trim_matches([' ', '\t']);
        let value = line.strip_prefix("[projects.")?.strip_suffix(']')?;
        let quote = value.chars().next().filter(|q| *q == '"' || *q == '\'')?;
        if value.len() <= 2 || !value.ends_with(quote) { return None; }
        let inner = &value[1..value.len() - 1];
        // A basic (double-quoted) TOML string escapes its backslashes.
        let path = if quote == '"' { inner.replace("\\\\", "\\") } else { inner.to_owned() };
        Path::new(&path).is_absolute().then(|| PathBuf::from(path))
    }).collect()
}

/// The person's home folder: `%USERPROFILE%` on Windows.
pub fn home_directory() -> Option<PathBuf> {
    std::env::var_os("USERPROFILE").or_else(|| std::env::var_os("HOME")).map(PathBuf::from)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Home(PathBuf);
    impl Drop for Home { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); } }

    fn home() -> Home {
        let path = std::env::temp_dir().join(format!("sayzen-home-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&path).unwrap();
        Home(real_path(&path).unwrap())
    }

    fn project(at: &Path, files: &[(&str, &str)]) {
        std::fs::create_dir_all(at).unwrap();
        for (name, text) in files { std::fs::write(at.join(name), text).unwrap(); }
    }

    #[test]
    fn names_come_from_manifests_and_folders() {
        assert_eq!(spoken_name("glide-web"), Some("glide web".into()));
        assert_eq!(spoken_name("t3-02d201d1"), None);
        assert_eq!(spoken_name("v2.1"), None);
        assert_eq!(spoken_name("@acme/FitLink"), Some("FitLink".into()));
        assert_eq!(heading_name("# Volplane — project and agent guide\ntext"), Some("Volplane".into()));
        assert_eq!(heading_name("# this is a sentence about things"), None);
        assert_eq!(toml_name("[package]\nname = \"sayzen\"\n", &["package"]), Some("sayzen".into()));
        // Only paths absolute on this system count: `C:\x` on Windows, `/Users/a/b` where the tests also run.
        let expected = if cfg!(windows) { "C:\\x" } else { "/Users/a/b" };
        assert_eq!(codex_trusted_projects("[projects.'/Users/a/b']\n[projects.\"C:\\\\x\"]"), vec![PathBuf::from(expected)]);
    }

    #[test]
    fn a_scan_finds_projects_in_common_roots_and_skips_guarded_folders() {
        let home = home();
        project(&home.0.join("source").join("repos").join("Glide"), &[("package.json", r#"{"name":"glide","productName":"Volplane"}"#)]);
        project(&home.0.join("Projects").join("fit-link"), &[("Cargo.toml", "[package]\nname = \"FitLink\"\n")]);
        project(&home.0.join("OneDrive").join("Projects").join("Hidden"), &[("package.json", "{}")]);
        project(&home.0.join("Projects").join("node_modules").join("Dep"), &[("package.json", "{}")]);
        let names: Vec<String> = Scanner::new(home.0.clone(), vec![]).scan().into_iter().map(|f| f.name).collect();
        assert!(names.contains(&"Volplane".into()) && names.contains(&"Glide".into()));
        assert!(names.contains(&"FitLink".into()));
        assert!(!names.iter().any(|n| n == "Hidden" || n == "Dep"));
    }

    #[test]
    fn agents_records_name_projects_and_removed_worktrees() {
        let home = home();
        let repo = home.0.join("work").join("Sayzen");
        project(&repo, &[("package.json", "{}")]);
        std::fs::create_dir_all(repo.join(".git")).unwrap();
        let sessions = home.0.join(".claude").join("projects").join("x");
        std::fs::create_dir_all(&sessions).unwrap();
        std::fs::write(sessions.join("a.jsonl"), format!("{{\"cwd\": {}}}\n", serde_json::to_string(&repo.to_string_lossy()).unwrap())).unwrap();
        let gone = home.0.join(".t3").join("worktrees").join("Carvis").join("t3-1234abcd");
        std::fs::create_dir_all(&gone).unwrap();
        let known = agent_projects(&home.0, None, Some(vec![]));
        assert!(known.iter().any(|k| k.path == repo));
        // The worktree still exists, so it is kept as a path; the main repository can't be found from it.
        assert!(known.iter().all(|k| k.name.is_none()));
        let found: Vec<String> = Scanner::new(home.0.clone(), known).scan().into_iter().map(|f| f.name).collect();
        assert!(found.contains(&"Sayzen".into()));
    }
}
