//! Agent tasks in git projects work on their own branch, in their own worktree beside the person's checkout, so several
//! can run in one repository, the person's uncommitted work is never touched, and "undo that" is throwing the worktree
//! away. When a task finishes, its work leaves by the project's rule (a pull request by default) and the worktree is
//! removed (`GitWorkspace.swift`). Worktrees live in `%USERPROFILE%\.sayzen\worktrees`; every git call allows long
//! paths, which Windows' 260-character limit would otherwise break deep inside a project.

use super::paths::{self, Style, HOST};
use super::Host;
use crate::engine::error::CommandError;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::time::Duration;
use unicode_normalization::UnicodeNormalization;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FinishRule {
    /// Push the branch and open a pull request against the branch the task started from.
    PullRequest,
    /// Push the branch only.
    Push,
    /// Push straight onto the branch the task started from (fast-forward only).
    Main,
    /// Keep the branch on this PC; push nothing.
    Local,
}

impl FinishRule {
    pub fn parse(value: &str) -> Option<Self> {
        match value { "pr" => Some(Self::PullRequest), "push" => Some(Self::Push), "main" => Some(Self::Main), "local" => Some(Self::Local), _ => None }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Worktree {
    pub repository: String,
    pub path: String,
    pub branch: String,
    /// The branch the task started from, which a pull request targets.
    pub base: String,
    /// Whether the person's checkout had uncommitted changes, which the worktree doesn't include.
    pub checkout_was_dirty: bool,
    /// The commit the task started from: its work is counted from here, whatever happens to the base branch.
    pub base_commit: Option<String>,
    /// The project's folder inside the repository (`services\api`), where the agent works.
    pub subpath: String,
}

impl Worktree {
    pub fn working_folder(&self) -> String {
        if self.subpath.is_empty() { self.path.clone() } else { paths::join(&self.path, &self.subpath, HOST) }
    }

    /// As a task row keeps it.
    pub fn row(&self) -> Value {
        json!({"repository": self.repository, "path": self.path, "branch": self.branch, "base": self.base, "dirty": self.checkout_was_dirty,
               "baseCommit": self.base_commit, "subpath": self.subpath})
    }

    pub fn from_row(value: &Value) -> Option<Self> {
        let text = |key: &str| value.get(key).and_then(Value::as_str).map(str::to_owned);
        Some(Self { repository: text("repository")?, path: text("path")?, branch: text("branch")?, base: text("base")?,
                    checkout_was_dirty: value["dirty"].as_bool().unwrap_or(false), base_commit: text("baseCommit"), subpath: text("subpath").unwrap_or_default() })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State { PullRequest, Pushed, Merged, Kept, NoChanges, Failed }

impl State {
    pub fn as_str(self) -> &'static str {
        match self { Self::PullRequest => "pr_opened", Self::Pushed => "pushed", Self::Merged => "merged", Self::Kept => "kept", Self::NoChanges => "no_changes", Self::Failed => "failed" }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome { pub state: State, pub url: Option<String>, pub detail: String }

impl Outcome {
    fn new(state: State, detail: impl Into<String>) -> Self { Self { state, url: None, detail: detail.into() } }
    pub fn delivery(&self) -> Value { json!({"state": self.state.as_str(), "detail": self.detail, "url": self.url}) }
}

fn worktree_error(message: impl Into<String>) -> CommandError {
    CommandError { message: message.into(), kind: "agent", code: "worktree", retryable: false }
}

/// The arguments git is run with: long paths allowed, in `directory`.
pub fn arguments(directory: &str, rest: &[&str]) -> Vec<String> {
    ["-c", "core.longpaths=true", "-C", directory].iter().chain(rest).map(|s| s.to_string()).collect()
}

pub async fn git(host: &Host, rest: &[&str], directory: &str, timeout: u64) -> Result<super::process::ProcessResult, CommandError> {
    let program = host.which("git").ok_or_else(|| worktree_error("Git isn't installed, so the task can't get its own branch."))?;
    host.run(&program, arguments(directory, rest), None, None, Duration::from_secs(timeout), 64_000, &[]).await
}

async fn output(host: &Host, rest: &[&str], directory: &str) -> Result<Option<String>, CommandError> {
    let result = git(host, rest, directory, 60).await?;
    Ok((result.status == 0).then(|| result.output.trim().to_owned()))
}

fn prefix(text: &str, count: usize) -> String { text.chars().take(count).collect() }

/// A git repository with no commit yet: there is nothing to branch from.
pub async fn has_no_commit(host: &Host, folder: &str) -> bool {
    let Ok(Some(top)) = output(host, &["rev-parse", "--show-toplevel"], folder).await else { return false };
    if top.is_empty() { return false; }
    matches!(output(host, &["rev-parse", "--verify", "HEAD"], &paths::normalized(&top, HOST)).await, Ok(None))
}

/// The branch a worktree has checked out, read from its HEAD (no git process: it is asked mid-approval).
pub fn current_branch(path: &str) -> Option<String> {
    let dot_git = Path::new(path).join(".git");
    let metadata = std::fs::metadata(&dot_git).ok()?;
    let git_directory = if metadata.is_dir() { dot_git } else {
        let link = std::fs::read_to_string(&dot_git).ok()?;
        let target = link.strip_prefix("gitdir: ")?.trim();
        if Path::new(target).is_absolute() { PathBuf::from(target) } else { Path::new(path).join(target) }
    };
    let head = std::fs::read_to_string(git_directory.join("HEAD")).ok()?;
    head.strip_prefix("ref: refs/heads/").map(|b| b.trim().to_owned())
}

/// The nearest folder at or above `path` that holds a `.git`, without running git; never the home folder or above.
pub fn repository_root_near(path: &str, style: Style) -> Option<String> {
    if style != HOST { return None; }
    let home = super::home_directory();
    let home = paths::resolved(&home.to_string_lossy(), HOST);
    let mut folder = paths::resolved(path, HOST);
    loop {
        if paths::inside(&home, &folder, HOST) || !paths::is_absolute(&folder, HOST) { return None; }
        if Path::new(&folder).join(".git").exists() { return Some(folder); }
        let up = paths::parent(&folder, HOST);
        if up == folder { return None; }
        folder = up;
    }
}

/// The top of the repository `folder` is in, if it is one, has a commit, and isn't one of Sayzen's own worktrees or a
/// home folder kept in git.
pub async fn repository(host: &Host, folder: &str) -> Option<String> {
    let top = output(host, &["rev-parse", "--show-toplevel"], folder).await.ok()??;
    if top.is_empty() { return None; }
    let top = paths::normalized(&top, HOST);
    if paths::inside(&top, &host.worktrees.to_string_lossy(), HOST) { return None; }
    let home = paths::resolved(&host.home.to_string_lossy(), HOST);
    if paths::inside(&home, &top, HOST) { return None; }
    output(host, &["rev-parse", "--verify", "HEAD"], &top).await.ok()??;
    Some(top)
}

/// `sayzen/<up to six words of the title>-<six hex digits of the id>`.
pub fn branch_name(title: &str, id: &str) -> String {
    let folded: String = title.to_lowercase().nfd().filter(|c| !unicode_normalization::char::is_combining_mark(*c)).collect();
    let words: Vec<&str> = folded.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).take(6).collect();
    let slug = words.join("-");
    let hex: String = id.to_lowercase().chars().filter(char::is_ascii_hexdigit).take(6).collect();
    format!("sayzen/{}-{hex}", if slug.is_empty() { "task".to_owned() } else { prefix(&slug, 48) })
}

/// Makes the task's branch and worktree from what the checkout has committed now.
pub async fn create(host: &Host, repository: &str, task_id: &str, title: &str, project: Option<&str>) -> Result<Worktree, CommandError> {
    let name = paths::last_component(repository, HOST);
    let branch = branch_name(title, task_id);
    let folder = host.worktrees.join(&name).join(prefix(&task_id.to_lowercase(), 8));
    let path = folder.to_string_lossy().into_owned();
    std::fs::create_dir_all(host.worktrees.join(&name)).map_err(|e| worktree_error(format!("A worktree for this task could not be made: {e}")))?;
    let current = output(host, &["symbolic-ref", "--quiet", "--short", "HEAD"], repository).await?.filter(|c| !c.is_empty());
    let base = current.clone().unwrap_or_else(|| "main".into());
    // The base branch's own commit, not HEAD, which moves if the person switches branch meanwhile.
    let reference = current.as_ref().map(|c| format!("refs/heads/{c}^{{commit}}")).unwrap_or_else(|| "HEAD^{commit}".into());
    let commit = output(host, &["rev-parse", "--verify", &reference], repository).await?
        .ok_or_else(|| worktree_error("The project's current commit could not be read."))?;
    let dirty = !output(host, &["status", "--porcelain"], repository).await?.unwrap_or_default().is_empty();
    let subpath = project.and_then(|p| paths::real_directory(Path::new(p))).map(|real| paths::normalized(&real.to_string_lossy(), HOST))
        .filter(|real| paths::inside(real, repository, HOST) && !paths::inside(repository, real, HOST))
        .map(|real| real[paths::normalized(repository, HOST).len()..].trim_start_matches(['/', '\\']).to_owned()).unwrap_or_default();
    let made = git(host, &["worktree", "add", "-b", &branch, &path, &commit], repository, 120).await?;
    if made.status != 0 { return Err(worktree_error(format!("A worktree for this task could not be made: {}", made.errors.trim()))); }
    Ok(Worktree { repository: repository.into(), path, branch, base, checkout_was_dirty: dirty, base_commit: Some(commit), subpath })
}

/// Brings a finished task's worktree back for a follow-up, on the same branch. `or_from_base`: with no branch left (a
/// task that changed nothing), it is made again at the commit the task started from.
pub async fn restore(host: &Host, worktree: &Worktree, or_from_base: bool) -> Result<(), CommandError> {
    if Path::new(&worktree.path).exists() { return Ok(()); }
    if let Some(parent) = Path::new(&worktree.path).parent() { let _ = std::fs::create_dir_all(parent); }
    let _ = git(host, &["worktree", "prune"], &worktree.repository, 60).await;
    let mut made = git(host, &["worktree", "add", &worktree.path, &worktree.branch], &worktree.repository, 120).await?;
    if made.status != 0 {
        // The local branch was removed after its push: take it back from the remote.
        let remote = format!("origin/{}", worktree.branch);
        made = git(host, &["worktree", "add", "-b", &worktree.branch, &worktree.path, &remote], &worktree.repository, 120).await?;
    }
    if made.status != 0 && or_from_base {
        if let Some(base) = &worktree.base_commit {
            made = git(host, &["worktree", "add", "-b", &worktree.branch, &worktree.path, base], &worktree.repository, 120).await?;
        }
    }
    if made.status != 0 { return Err(worktree_error("The task's worktree could not be restored.")); }
    Ok(())
}

/// The task's work leaves by `rule`; then the worktree is removed (the branch too when it holds nothing new).
/// `still_wanted` is asked before anything leaves the PC: false (discarded meanwhile) stops there, the work kept.
pub async fn finish(host: &Host, worktree: &Worktree, title: &str, summary: &str, rule: FinishRule, still_wanted: &(dyn Fn() -> bool + Send + Sync)) -> Outcome {
    let outcome = deliver(host, worktree, title, summary, rule, still_wanted).await.unwrap_or_else(|error| Outcome::new(State::Failed, error.message));
    // Anything that went wrong keeps the worktree and its branch as they are.
    if outcome.state != State::Failed { remove(host, worktree, outcome.state != State::NoChanges).await; }
    outcome
}

fn clip(text: &str) -> String { prefix(text, 300) }

async fn deliver(host: &Host, worktree: &Worktree, title: &str, summary: &str, rule: FinishRule, still_wanted: &(dyn Fn() -> bool + Send + Sync)) -> Result<Outcome, CommandError> {
    let discarded = Outcome::new(State::Kept, format!("Stopped before it was delivered: the work stays on branch {}.", worktree.branch));
    if !Path::new(&worktree.path).exists() { return Ok(Outcome::new(State::Failed, format!("The task's worktree is missing; its branch {} is kept.", worktree.branch))); }
    // Delivered only from the task's own branch: elsewhere the work isn't where it is pushed from.
    if current_branch(&worktree.path).as_deref() != Some(worktree.branch.as_str()) {
        return Ok(Outcome::new(State::Failed, format!("The worktree isn't on the task's branch {} any more, so it is kept as it is.", worktree.branch)));
    }
    let Some(status) = output(host, &["status", "--porcelain"], &worktree.path).await? else { return Ok(Outcome::new(State::Failed, "The worktree could not be read; it is kept.")) };
    if !status.is_empty() {
        let staged = git(host, &["add", "-A"], &worktree.path, 120).await?;
        if staged.status != 0 { return Ok(Outcome::new(State::Failed, format!("The changes could not be staged, so the worktree is kept: {}", clip(&staged.errors)))); }
        // The project's hooks can't run in a fresh worktree; a pull request's checks still will.
        let committed = git(host, &["commit", "--no-verify", "-m", title, "-m", "Made with Sayzen."], &worktree.path, 120).await?;
        if committed.status != 0 { return Ok(Outcome::new(State::Failed, format!("The changes could not be committed, so the worktree is kept: {}", clip(&committed.errors)))); }
        if output(host, &["status", "--porcelain"], &worktree.path).await?.as_deref() != Some("") {
            return Ok(Outcome::new(State::Failed, "Some changes couldn't be committed, so the worktree is kept."));
        }
    }
    let range = format!("{}..HEAD", worktree.base_commit.as_deref().unwrap_or(&worktree.base));
    let Some(ahead) = output(host, &["rev-list", "--count", &range], &worktree.path).await?.and_then(|c| c.parse::<u64>().ok()) else {
        return Ok(Outcome::new(State::Failed, "The task's commits could not be counted, so its worktree is kept."));
    };
    if ahead == 0 { return Ok(Outcome::new(State::NoChanges, "No changes were made.")); }
    let remotes = output(host, &["remote"], &worktree.repository).await?.unwrap_or_default();
    if rule == FinishRule::Local || !remotes.lines().any(|r| r.trim() == "origin") { return Ok(Outcome::new(State::Kept, format!("The work is on branch {}.", worktree.branch))); }
    if !still_wanted() { return Ok(discarded); }
    if rule == FinishRule::Main {
        let target = format!("HEAD:{}", worktree.base);
        let pushed = git(host, &["push", "origin", &target], &worktree.path, 180).await?;
        if pushed.status == 0 { return Ok(Outcome::new(State::Merged, format!("Pushed to {}.", worktree.base))); }
        // The base moved on meanwhile: a pull request instead of overwriting anything.
    }
    if !still_wanted() { return Ok(discarded); }
    let pushed = git(host, &["push", "-u", "origin", &worktree.branch], &worktree.path, 180).await?;
    if pushed.status != 0 { return Ok(Outcome::new(State::Kept, format!("The branch {} could not be pushed: {}", worktree.branch, clip(&pushed.errors)))); }
    if rule == FinishRule::Push { return Ok(Outcome::new(State::Pushed, format!("Pushed {}.", worktree.branch))); }
    let Some(gh) = host.which("gh") else {
        return Ok(Outcome::new(State::Pushed, format!("Pushed {}; install the GitHub CLI (gh) to open pull requests.", worktree.branch)));
    };
    if !still_wanted() { return Ok(discarded); }
    let body = format!("{}\n\nMade with Sayzen.", prefix(summary, 4_000));
    let opened = host.run(&gh, pull_request_arguments(worktree, title, &body), None, Some(Path::new(&worktree.path)), Duration::from_secs(120), 64_000, &[]).await?;
    let url = opened.output.lines().last().map(|l| l.trim().to_owned()).filter(|u| u.starts_with("https://"));
    match url {
        Some(url) if opened.status == 0 => Ok(Outcome { state: State::PullRequest, url: Some(url), detail: "Opened a pull request.".into() }),
        _ => Ok(Outcome::new(State::Pushed, format!("Pushed {}; the pull request could not be opened: {}", worktree.branch, clip(&opened.errors)))),
    }
}

pub fn pull_request_arguments(worktree: &Worktree, title: &str, body: &str) -> Vec<String> {
    ["pr", "create", "--head", &worktree.branch, "--base", &worktree.base, "--title", title, "--body", body].iter().map(|s| s.to_string()).collect()
}

/// Removes the worktree. Without `keep_branch` the branch goes too (discarding the task's work).
pub async fn remove(host: &Host, worktree: &Worktree, keep_branch: bool) {
    let _ = git(host, &["worktree", "remove", "--force", &worktree.path], &worktree.repository, 60).await;
    if Path::new(&worktree.path).exists() { let _ = std::fs::remove_dir_all(&worktree.path); }
    let _ = git(host, &["worktree", "prune"], &worktree.repository, 60).await;
    if !keep_branch { let _ = git(host, &["branch", "-D", &worktree.branch], &worktree.repository, 60).await; }
}

/// Discards a task's work: its worktree, its branch (on origin too, when pushed), and its pull request. False when the
/// branch on origin is still there.
pub async fn discard(host: &Host, worktree: &Worktree, pull_request: Option<&str>) -> bool {
    remove(host, worktree, false).await;
    if let (Some(pull_request), Some(gh)) = (pull_request, host.which("gh")) {
        // Without --delete-branch: gh would switch the person's checkout off the branch if they had it checked out.
        let _ = host.run(&gh, vec!["pr".into(), "close".into(), pull_request.into()], None, Some(Path::new(&worktree.repository)), Duration::from_secs(60), 64_000, &[]).await;
    }
    // Only a branch Sayzen named for a task is ever deleted from origin.
    if !worktree.branch.starts_with("sayzen/") { return true; }
    let remotes = output(host, &["remote"], &worktree.repository).await.ok().flatten().unwrap_or_default();
    if !remotes.lines().any(|r| r.trim() == "origin") { return true; }
    let Ok(found) = git(host, &["ls-remote", "--exit-code", "--heads", "origin", &worktree.branch], &worktree.repository, 60).await else { return false };
    if found.status == 2 { return true; }
    if found.status != 0 { return false; }
    git(host, &["push", "origin", "--delete", &worktree.branch], &worktree.repository, 60).await.is_ok_and(|r| r.status == 0)
}

/// Worktrees Sayzen made that no task owns any more, removed so they don't pile up. Work still in one is committed to
/// its branch first; one whose work can't be kept that way stays.
pub async fn sweep(host: &Host, keeping: &[String]) {
    // Windows' paths compare without case.
    let same = |a: &str, b: &str| {
        let (a, b) = (paths::normalized(a, HOST), paths::normalized(b, HOST));
        if cfg!(windows) { a.to_lowercase() == b.to_lowercase() } else { a == b }
    };
    let kept = |path: &str| keeping.iter().any(|k| same(k, path));
    for repository in std::fs::read_dir(&host.worktrees).into_iter().flatten().flatten() {
        for folder in std::fs::read_dir(repository.path()).into_iter().flatten().flatten() {
            let path = folder.path().to_string_lossy().into_owned();
            if kept(&path) { continue; }
            let Ok(Some(common)) = output(host, &["rev-parse", "--path-format=absolute", "--git-common-dir"], &path).await else {
                // No longer a worktree (its repository went): only an empty folder is removed.
                if std::fs::read_dir(&path).is_ok_and(|mut entries| entries.next().is_none()) { let _ = std::fs::remove_dir(&path); }
                continue;
            };
            if !commit_leftovers(host, &path).await { continue; }
            let main = paths::parent(&paths::normalized(&common, HOST), HOST);
            let _ = git(host, &["worktree", "remove", "--force", &path], &main, 60).await;
            let _ = git(host, &["worktree", "prune"], &main, 60).await;
            if Path::new(&path).exists() { let _ = std::fs::remove_dir_all(&path); }
        }
    }
}

/// Commits what is uncommitted in a worktree to its branch: true once nothing is left outside a branch.
async fn commit_leftovers(host: &Host, path: &str) -> bool {
    // A detached HEAD keeps its commits only in the worktree: a branch for them first.
    if matches!(output(host, &["symbolic-ref", "--quiet", "HEAD"], path).await, Ok(None)) {
        let branch = format!("sayzen/rescued-{}", paths::last_component(path, HOST));
        if !git(host, &["switch", "-c", &branch], path, 60).await.is_ok_and(|r| r.status == 0) { return false; }
    }
    let Ok(Some(status)) = output(host, &["status", "--porcelain"], path).await else { return false };
    if status.is_empty() { return true; }
    if !git(host, &["add", "-A"], path, 120).await.is_ok_and(|r| r.status == 0) { return false; }
    if !git(host, &["commit", "--no-verify", "-m", "Work left by a Sayzen task", "-m", "Made with Sayzen."], path, 120).await.is_ok_and(|r| r.status == 0) { return false; }
    matches!(output(host, &["status", "--porcelain"], path).await, Ok(Some(s)) if s.is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_and_arguments() {
        assert_eq!(branch_name("Fix the login page", "ABCDEF12-0000"), "sayzen/fix-the-login-page-abcdef");
        assert_eq!(branch_name("Çalışma alanını düzelt!", "9f8e7d6c"), "sayzen/calısma-alanını-duzelt-9f8e7d");
        assert_eq!(branch_name("—", "zzzz"), "sayzen/task-");
        assert_eq!(arguments(r"C:\Users\me\repo", &["status", "--porcelain"]), ["-c", "core.longpaths=true", "-C", r"C:\Users\me\repo", "status", "--porcelain"]);
        let worktree = Worktree { repository: "/r".into(), path: "/w/x".into(), branch: "sayzen/a-1".into(), base: "main".into(), checkout_was_dirty: true,
                                  base_commit: Some("abc".into()), subpath: "services/api".into() };
        assert_eq!(Worktree::from_row(&worktree.row()), Some(worktree.clone()));
        assert_eq!(pull_request_arguments(&worktree, "Fix", "Body"), ["pr", "create", "--head", "sayzen/a-1", "--base", "main", "--title", "Fix", "--body", "Body"]);
        assert_eq!(FinishRule::parse("pr"), Some(FinishRule::PullRequest));
        assert_eq!(FinishRule::parse("nope"), None);
    }

    /// Against a real repository in a temporary folder, with a bare one as its remote.
    #[cfg(unix)]
    mod real {
        use super::*;
        use crate::engine::agents::tests::host_for;

        async fn sh(host: &Host, script: &str, directory: &Path) -> String {
            let result = host.run(Path::new("/bin/sh"), vec!["-c".into(), script.into()], None, Some(directory), Duration::from_secs(60), 64_000, &[]).await.unwrap();
            assert_eq!(result.status, 0, "{script}: {}", result.errors);
            result.output.trim().to_owned()
        }

        async fn fixture() -> (Host, PathBuf, String, std::path::PathBuf) {
            let (host, dir) = host_for();
            let folder = paths::real_directory(&dir).unwrap();
            sh(&host, "git init -q -b main Volplane && cd Volplane && git config user.email t@example.com && git config user.name Test && mkdir -p services/api && echo one > a.txt && echo one > services/api/b.txt && git add . && git commit -qm first", &folder).await;
            sh(&host, "git init -q --bare remote.git && cd Volplane && git remote add origin \"$(cd .. && pwd)/remote.git\" && git push -q origin main", &folder).await;
            let repository = folder.join("Volplane").to_string_lossy().into_owned();
            (host, folder, repository, dir)
        }

        #[tokio::test]
        async fn a_task_works_on_its_own_branch_and_its_work_is_pushed() {
            let (host, folder, repository, dir) = fixture().await;
            assert_eq!(super::repository(&host, &format!("{repository}/services")).await.as_deref(), Some(repository.as_str()));
            std::fs::write(format!("{repository}/scratch.txt"), "uncommitted").unwrap();
            let worktree = create(&host, &repository, "ABCDEF12-0000", "Fix the login page", Some(&format!("{repository}/services/api"))).await.unwrap();
            assert_eq!((worktree.branch.as_str(), worktree.base.as_str(), worktree.subpath.as_str()), ("sayzen/fix-the-login-page-abcdef", "main", "services/api"));
            assert!(worktree.checkout_was_dirty && !Path::new(&worktree.path).join("scratch.txt").exists(), "the person's uncommitted work stays in their checkout");
            assert!(Path::new(&worktree.working_folder()).join("b.txt").exists());
            assert_eq!(current_branch(&worktree.path).as_deref(), Some(worktree.branch.as_str()));
            std::fs::write(Path::new(&worktree.path).join("a.txt"), "two").unwrap();
            let outcome = finish(&host, &worktree, "Fix the login page", "Fixed it.", FinishRule::Push, &|| true).await;
            assert_eq!(outcome.state, State::Pushed, "{}", outcome.detail);
            assert!(!Path::new(&worktree.path).exists(), "the worktree goes once its work has left it");
            assert_eq!(sh(&host, &format!("git --git-dir=remote.git log --format=%s -1 {}", worktree.branch), &folder).await, "Fix the login page");
            assert_eq!(sh(&host, "git status --porcelain", Path::new(&repository)).await, "?? scratch.txt", "the checkout is as it was");
            // A follow-up brings it back on the same branch.
            restore(&host, &worktree, false).await.unwrap();
            assert_eq!(std::fs::read_to_string(Path::new(&worktree.path).join("a.txt")).unwrap(), "two");
            assert!(discard(&host, &worktree, None).await);
            assert_eq!(sh(&host, "git --git-dir=remote.git branch --list 'sayzen/*'", &folder).await, "");
            std::fs::remove_dir_all(dir).unwrap();
        }

        #[tokio::test]
        async fn nothing_leaves_when_nothing_changed_or_the_task_was_discarded() {
            let (host, folder, repository, dir) = fixture().await;
            let worktree = create(&host, &repository, "11112222", "Look around", None).await.unwrap();
            assert_eq!(finish(&host, &worktree, "Look around", "", FinishRule::PullRequest, &|| true).await.state, State::NoChanges);
            assert_eq!(sh(&host, "git branch --list 'sayzen/*'", Path::new(&repository)).await, "");
            restore(&host, &worktree, true).await.unwrap();
            assert!(Path::new(&worktree.path).join("a.txt").exists(), "made again where it started");
            discard(&host, &worktree, None).await;
            let other = create(&host, &repository, "66667777", "Discard me", None).await.unwrap();
            std::fs::write(Path::new(&other.path).join("a.txt"), "two").unwrap();
            let outcome = finish(&host, &other, "Discard me", "", FinishRule::Main, &|| false).await;
            assert!(outcome.detail.starts_with("Stopped before it was delivered"), "{}", outcome.detail);
            assert_eq!(sh(&host, "git --git-dir=remote.git log --format=%s -1 main", &folder).await, "first", "nothing reached main");
            let main = create(&host, &repository, "33334444", "Update readme", None).await.unwrap();
            std::fs::write(Path::new(&main.path).join("README.md"), "readme").unwrap();
            assert_eq!(finish(&host, &main, "Update readme", "", FinishRule::Main, &|| true).await.state, State::Merged);
            assert_eq!(sh(&host, "git --git-dir=remote.git log --format=%s -1 main", &folder).await, "Update readme");
            std::fs::remove_dir_all(dir).unwrap();
        }

        #[tokio::test]
        async fn work_is_never_thrown_away() {
            let (host, _folder, repository, dir) = fixture().await;
            let wandered = create(&host, &repository, "8888BBBB", "Wandered", None).await.unwrap();
            sh(&host, "git switch -q --detach", Path::new(&wandered.path)).await;
            std::fs::write(Path::new(&wandered.path).join("a.txt"), "two").unwrap();
            assert_eq!(finish(&host, &wandered, "Wandered", "", FinishRule::Local, &|| true).await.state, State::Failed, "work off the task's branch would be lost");
            assert_eq!(std::fs::read_to_string(Path::new(&wandered.path).join("a.txt")).unwrap(), "two");
            sh(&host, "git commit -qam 'detached fix'", Path::new(&wandered.path)).await;
            // No task owns it any more: the sweep gives its commit a branch before the worktree goes.
            sweep(&host, &[]).await;
            assert!(!Path::new(&wandered.path).exists());
            let rescued = format!("git log --format=%s -1 sayzen/rescued-{}", paths::last_component(&wandered.path, HOST));
            assert_eq!(sh(&host, &rescued, Path::new(&repository)).await, "detached fix");
            let kept = create(&host, &repository, "9999AAAA", "Kept", None).await.unwrap();
            sweep(&host, std::slice::from_ref(&kept.path)).await;
            assert!(Path::new(&kept.path).exists(), "a task's own worktree stays");
            assert!(has_no_commit(&host, &repository).await == false);
            std::fs::remove_dir_all(dir).unwrap();
        }
    }
}
