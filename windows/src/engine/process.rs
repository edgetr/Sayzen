//! Every program Sayzen starts: the coding agents, git, gh and `t3`, MCP servers and `run_command`. The engine says
//! what to run ([`Launch`]); the [`Platform`](crate::engine::Platform) starts it, on Windows suspended, in a job
//! object that ends it and everything it started, then resumed, with no console window; a batch file goes through
//! `cmd.exe` with Rust's own batch escaping (`OwnedProcess` and `LocalProcess` on the Mac). This module also holds what
//! every child gets: the allowlisted environment (`AgentEnvironment`), the search path a new terminal would have
//! (`LoginShellPath`), and a bounded run.

use crate::engine::agents::paths::{self, Style};
use crate::engine::error::CommandError;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::process::Child;

/// What to start: the program, its arguments, its folder and its whole environment (nothing else is inherited).
/// Standard input, output and error are always pipes.
#[derive(Debug, Clone, PartialEq)]
pub struct Launch {
    pub program: PathBuf,
    pub arguments: Vec<String>,
    pub directory: Option<PathBuf>,
    pub environment: Vec<(String, String)>,
}

/// Everything a started program runs, ended together: its job object on Windows.
pub trait ProcessTree: Send + Sync {
    fn kill(&self);
}

/// A started program. Dropping it (or [`OwnedChild::stop`]) ends it and everything it started.
pub struct OwnedChild {
    pub child: Child,
    tree: Arc<dyn ProcessTree>,
}

impl OwnedChild {
    pub fn new(child: Child, tree: Arc<dyn ProcessTree>) -> Self { Self { child, tree } }

    /// The program's tree, to end it from elsewhere while the child is being waited on.
    pub fn tree(&self) -> Arc<dyn ProcessTree> { self.tree.clone() }

    pub fn stop(&mut self) {
        self.tree.kill();
        let _ = self.child.start_kill();
    }
}

impl Drop for OwnedChild {
    fn drop(&mut self) { self.stop(); }
}

pub fn start_failed() -> CommandError { CommandError::invalid("The program could not be started.") }

// MARK: Environment

/// What a CLI, a shell and their tools need to run, and nothing else: Sayzen started from a terminal would otherwise
/// hand every token in it (cloud keys, other providers' API keys) to the agent, the server or the command, and to
/// everything they run (`AgentEnvironment`). Names compare without case, as Windows' do. PATH is never inherited:
/// it is the search path.
const ALLOWED_KEYS: &[&str] = &[
    "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "TERM", "TZ", "__CF_USER_TEXT_ENCODING",
    "SSH_AUTH_SOCK", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS",
    // Windows' own: programs fail in odd ways without them (no SystemRoot, no sockets; no APPDATA, no settings).
    "SYSTEMROOT", "WINDIR", "SYSTEMDRIVE", "COMSPEC", "PATHEXT", "TEMP", "TMP", "USERPROFILE", "USERNAME", "USERDOMAIN",
    "USERDOMAIN_ROAMINGPROFILE", "COMPUTERNAME", "APPDATA", "LOCALAPPDATA", "PROGRAMDATA", "ALLUSERSPROFILE", "PUBLIC",
    "PROGRAMFILES", "PROGRAMFILES(X86)", "PROGRAMW6432", "COMMONPROGRAMFILES", "COMMONPROGRAMFILES(X86)", "COMMONPROGRAMW6432",
    "HOMEDRIVE", "HOMEPATH", "OS", "PROCESSOR_ARCHITECTURE", "PROCESSOR_IDENTIFIER", "PROCESSOR_LEVEL", "PROCESSOR_REVISION",
    "NUMBER_OF_PROCESSORS", "PSMODULEPATH", "DRIVERDATA",
];
const ALLOWED_PREFIXES: [&str; 2] = ["LC_", "XDG_"];

/// Sayzen's own environment, leaving out anything that isn't text (it could only be passed on garbled).
pub fn inherited() -> impl Iterator<Item = (String, String)> {
    std::env::vars_os().filter_map(|(k, v)| Some((k.into_string().ok()?, v.into_string().ok()?)))
}

/// The environment a child gets: the allowlist and the program's own `prefixes` (`CLAUDE_`, `CODEX_`), minus
/// `removed`, with `path` as its only PATH.
pub fn environment(variables: impl IntoIterator<Item = (String, String)>, prefixes: &[&str], removed: &[&str], path: &str) -> Vec<(String, String)> {
    let mut environment: Vec<(String, String)> = variables.into_iter().filter(|(key, _)| {
        let upper = key.to_ascii_uppercase();
        upper != "PATH" && !removed.iter().any(|r| r.eq_ignore_ascii_case(key))
            && (ALLOWED_KEYS.contains(&upper.as_str()) || ALLOWED_PREFIXES.iter().chain(prefixes).any(|p| upper.starts_with(&p.to_ascii_uppercase())))
    }).collect();
    environment.push(("PATH".into(), path.to_owned()));
    environment
}

// MARK: Search path

/// Where programs are looked up and what PATH children get: folders in order, and the extensions a bare name may
/// take (`PATHEXT` on Windows; none elsewhere).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct SearchPath {
    pub folders: Vec<PathBuf>,
    pub extensions: Vec<String>,
}

const SEPARATOR: char = if cfg!(windows) { ';' } else { ':' };

impl SearchPath {
    /// A PATH-style list (`;` on Windows) and a `PATHEXT`-style one.
    pub fn parse(list: &str, pathext: &str) -> Self {
        let folders = list.split(SEPARATOR).filter(|p| !p.is_empty()).map(PathBuf::from).collect();
        let extensions = pathext.split(';').map(str::trim).filter(|e| e.starts_with('.')).map(str::to_owned).collect();
        Self { folders, extensions }
    }

    /// The `PATH` a child gets.
    pub fn joined(&self) -> String {
        self.folders.iter().map(|p| p.to_string_lossy().into_owned()).filter(|p| !p.contains(SEPARATOR)).collect::<Vec<_>>().join(&SEPARATOR.to_string())
    }

    /// `PATHEXT` as a list (`.COM;.EXE;…`).
    pub fn pathext(&self) -> String { self.extensions.join(";") }

    /// A program by name (`npx`, `uvx.exe`) or absolute path. Relative paths were made absolute when the
    /// configuration was read, so any other path is refused rather than resolved against Sayzen's own folder. With
    /// extensions (Windows) only a file with one of them counts: npm's extensionless `claude` beside `claude.cmd` is a
    /// script for Git Bash, not a program; elsewhere the file must be executable.
    pub fn resolve(&self, value: &str) -> Option<PathBuf> {
        if value.is_empty() { return None; }
        let path = Path::new(value);
        if path.is_absolute() { return self.candidates(path).into_iter().find(|p| self.is_program(p)); }
        if value.contains(['/', '\\']) { return None; }
        self.folders.iter().filter(|f| f.is_absolute()).flat_map(|folder| self.candidates(&folder.join(value))).find(|p| self.is_program(p))
    }

    fn is_program(&self, path: &Path) -> bool { is_program(path, !self.extensions.is_empty()) }

    fn candidates(&self, path: &Path) -> Vec<PathBuf> {
        let has_extension = path.extension().is_some_and(|ext| {
            let ext = format!(".{}", ext.to_string_lossy());
            self.extensions.is_empty() || self.extensions.iter().any(|known| known.eq_ignore_ascii_case(&ext))
        });
        let mut list = Vec::new();
        if has_extension || self.extensions.is_empty() { list.push(path.to_path_buf()); }
        for ext in &self.extensions {
            let mut name = path.as_os_str().to_owned();
            name.push(ext);
            list.push(PathBuf::from(name));
        }
        list
    }
}

/// A file that can be run: on Windows by its extension, elsewhere by its execute bit.
pub fn is_program(path: &Path, by_extension: bool) -> bool {
    let Ok(metadata) = std::fs::metadata(path) else { return false };
    if !metadata.is_file() { return false; }
    #[cfg(unix)]
    if !by_extension {
        use std::os::unix::fs::PermissionsExt;
        return metadata.permissions().mode() & 0o111 != 0;
    }
    let _ = by_extension;
    true
}

/// `%NAME%` replaced by its value, as Windows expands a `REG_EXPAND_SZ`. An unknown name, or a lone `%`, stays.
pub fn expand_variables(text: &str, lookup: impl Fn(&str) -> Option<String>) -> String {
    let mut result = String::new();
    let mut rest = text;
    while let Some(start) = rest.find('%') {
        result.push_str(&rest[..start]);
        let after = &rest[start + 1..];
        match after.find('%') {
            Some(end) if end > 0 => match lookup(&after[..end]) {
                Some(value) => { result.push_str(&value); rest = &after[end + 1..]; }
                None => { result.push('%'); rest = after; }
            },
            _ => { result.push('%'); rest = after; }
        }
    }
    result.push_str(rest);
    result
}

/// The lists' folders in order, each once (without case on Windows), absolute ones only, without quotes or a trailing
/// separator. A relative folder (`.`, `bin`) would find programs in whatever folder a child runs in, so it never counts.
pub fn combined_path(lists: &[Option<&str>], style: Style) -> String {
    let separator = if style == Style::Windows { ';' } else { ':' };
    let (mut seen, mut folders) = (Vec::<String>::new(), Vec::<String>::new());
    for list in lists.iter().flatten() {
        for part in list.split(separator) {
            let part = part.trim().trim_matches('"');
            if !paths::is_absolute(part, style) || (style == Style::Windows && part.starts_with('/')) { continue; }
            let trimmed = part.trim_end_matches(['/', '\\']);
            let folder = if trimmed.is_empty() || trimmed.ends_with(':') { part } else { trimmed };
            let key = if style == Style::Windows { folder.to_lowercase() } else { folder.to_owned() };
            if !seen.contains(&key) { seen.push(key); folders.push(folder.to_owned()); }
        }
    }
    folders.join(&separator.to_string())
}

// MARK: Batch files

/// A batch file (`t3.cmd`, npm's `codex.cmd`, `npx.cmd`): CreateProcess can't start it, cmd.exe has to.
pub fn is_batch(path: &Path) -> bool {
    path.extension().and_then(|e| e.to_str()).is_some_and(|e| e.eq_ignore_ascii_case("cmd") || e.eq_ignore_ascii_case("bat"))
}

/// The command line after `cmd.exe` that runs a batch file with these arguments, each arriving as written. This is
/// the escaping Rust's own `Command` uses for batch files (the "BatBadBut" fix): every argument with a character cmd
/// treats specially is quoted, quotes are doubled, and `%` becomes `%%cd:~,%`, which cmd expands to nothing, so no
/// `%VARIABLE%` is ever expanded. Line breaks can't be passed through cmd at all and are refused.
pub fn batch_command_line(script: &str, arguments: &[String]) -> Result<String, &'static str> {
    if script.contains('"') || script.ends_with('\\') || script.contains(['\r', '\n', '\0']) { return Err("The batch file's path can't be passed to cmd."); }
    let mut line = format!("/e:ON /v:OFF /d /c \"\"{script}\"");
    for argument in arguments {
        if argument.contains(['\r', '\n', '\0']) { return Err("A line break can't be passed to a batch file."); }
        line.push(' ');
        let quote = argument.is_empty() || argument.ends_with('\\')
            || argument.chars().any(|c| (c.is_ascii() && !(c.is_ascii_alphanumeric() || r"#$*+-./:?@\_".contains(c))) || c.is_control());
        if quote { line.push('"'); }
        let mut backslashes = 0;
        for c in argument.chars() {
            if c == '\\' { backslashes += 1; } else {
                if c == '"' { line.extend(std::iter::repeat_n('\\', backslashes)); line.push('"'); }
                else if c == '%' { line.push_str("%%cd:~,"); }
                backslashes = 0;
            }
            line.push(c);
        }
        if quote { line.extend(std::iter::repeat_n('\\', backslashes)); line.push('"'); }
    }
    line.push('"');
    Ok(line)
}

// MARK: Shell

/// The shell `run_command` uses, and how a command is handed to it: PowerShell on Windows.
#[derive(Debug, Clone, PartialEq)]
pub struct Shell {
    pub program: PathBuf,
    /// Arguments before the command (`-NoProfile -NonInteractive -Command`).
    pub args: Vec<String>,
    /// Put before the person's command, never shown as theirs (PowerShell's output encoding).
    pub prefix: String,
}

// MARK: Running to the end

/// How a bounded run ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcessResult {
    pub status: i32,
    pub output: String,
    pub errors: String,
    pub timed_out: bool,
}

fn exit_code(status: std::io::Result<std::process::ExitStatus>) -> i32 {
    let Ok(status) = status else { return -1 };
    if let Some(code) = status.code() { return code; }
    #[cfg(unix)]
    { use std::os::unix::process::ExitStatusExt; if let Some(signal) = status.signal() { return 128 + signal; } }
    -1
}

async fn read_bounded(mut pipe: impl AsyncRead + Unpin, limit: usize) -> Vec<u8> {
    let (mut data, mut buffer) = (Vec::new(), vec![0u8; 16 * 1024]);
    loop {
        match pipe.read(&mut buffer).await {
            Ok(0) | Err(_) => return data,
            Ok(n) => if data.len() < limit { data.extend_from_slice(&buffer[..n.min(limit - data.len())]); },
        }
    }
}

/// Runs a started program to its end with `input` on standard input, keeping at most `limit` bytes of each output.
/// Past `timeout` it is stopped and the result says so; whatever it left running goes with it, so its pipes close and
/// the readers finish. Input is written alongside the run, so a program that reads slowly can't stall on a full pipe.
pub async fn run(mut owned: OwnedChild, input: Option<&str>, timeout: Duration, limit: usize) -> ProcessResult {
    if let Some(mut stdin) = owned.child.stdin.take() {
        let bytes = input.unwrap_or("").as_bytes().to_vec();
        tokio::spawn(async move { if !bytes.is_empty() { let _ = stdin.write_all(&bytes).await; } let _ = stdin.shutdown().await; });
    }
    let output = owned.child.stdout.take().map(|pipe| tokio::spawn(read_bounded(pipe, limit)));
    let errors = owned.child.stderr.take().map(|pipe| tokio::spawn(read_bounded(pipe, limit)));
    let (status, timed_out) = match tokio::time::timeout(timeout, owned.child.wait()).await {
        Ok(status) => (exit_code(status), false),
        Err(_) => { owned.stop(); (exit_code(owned.child.wait().await), true) }
    };
    drop(owned);
    let text = |data: Vec<u8>| String::from_utf8_lossy(&data).into_owned();
    let output = match output { Some(task) => text(task.await.unwrap_or_default()), None => String::new() };
    let errors = match errors { Some(task) => text(task.await.unwrap_or_default()), None => String::new() };
    ProcessResult { status, output, errors, timed_out }
}

/// Starts programs as plain children in a process group of their own: the engine's tests, on any machine, run small
/// fake agents, servers and commands through it.
#[cfg(test)]
pub mod local {
    use super::*;

    struct Group(Option<u32>);
    impl ProcessTree for Group {
        fn kill(&self) {
            #[cfg(unix)]
            if let Some(pid) = self.0 { let _ = std::process::Command::new("/bin/kill").args(["-KILL", "--", &format!("-{pid}")]).stderr(std::process::Stdio::null()).status(); }
        }
    }

    pub fn spawn(launch: &Launch) -> std::io::Result<OwnedChild> {
        let mut command = tokio::process::Command::new(&launch.program);
        command.args(&launch.arguments).env_clear().envs(launch.environment.iter().map(|(k, v)| (k, v)))
            .stdin(std::process::Stdio::piped()).stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::piped()).kill_on_drop(true);
        #[cfg(unix)]
        command.process_group(0);
        if let Some(directory) = &launch.directory { command.current_dir(directory); }
        let child = command.spawn()?;
        let id = child.id();
        Ok(OwnedChild::new(child, Arc::new(Group(id))))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn keys(list: Vec<(String, String)>) -> Vec<String> { let mut keys: Vec<String> = list.into_iter().map(|(k, _)| k).collect(); keys.sort(); keys }

    #[test]
    fn children_get_only_the_allowlist_and_the_search_path() {
        let shell: Vec<(String, String)> = [("HOME", "/Users/me"), ("Path", r"C:\evil"), ("LC_ALL", "en_US.UTF-8"), ("SystemRoot", r"C:\Windows"),
            ("AWS_SECRET_ACCESS_KEY", "aws"), ("OPENAI_API_KEY", "sk"), ("GITHUB_TOKEN", "ghp"), ("ANTHROPIC_API_KEY", "sk-ant"), ("SECRET_TOKEN", "x"),
            ("CLAUDE_CODE_GIT_BASH_PATH", r"C:\Git\bin\bash.exe"), ("CODEX_HOME", "/x"), ("APPDATA", r"C:\Users\me\AppData\Roaming"), ("xdg_config_home", "/c")]
            .iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        // Tools (MCP servers, run_command) get no agent's prefix.
        let tool = environment(shell.clone(), &[], &[], "/usr/bin");
        assert_eq!(keys(tool.clone()), ["APPDATA", "HOME", "LC_ALL", "PATH", "SystemRoot", "xdg_config_home"]);
        assert_eq!(tool.iter().filter(|(k, _)| k.eq_ignore_ascii_case("PATH")).collect::<Vec<_>>(), [&("PATH".to_owned(), "/usr/bin".to_owned())], "one PATH, never the inherited one");
        // An agent gets its own prefix, minus what Sayzen removes.
        assert_eq!(keys(environment(shell.clone(), &["CLAUDE_"], &["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"], "p")),
                   ["APPDATA", "CLAUDE_CODE_GIT_BASH_PATH", "HOME", "LC_ALL", "PATH", "SystemRoot", "xdg_config_home"]);
        assert_eq!(keys(environment(shell, &["CODEX_"], &[], "p")), ["APPDATA", "CODEX_HOME", "HOME", "LC_ALL", "PATH", "SystemRoot", "xdg_config_home"]);
    }

    #[test]
    fn the_path_is_built_like_a_new_terminals() {
        let lookup = |name: &str| match name.to_ascii_uppercase().as_str() {
            "SYSTEMROOT" => Some(r"C:\Windows".to_owned()), "USERPROFILE" => Some(r"C:\Users\me".to_owned()), _ => None };
        let machine = expand_variables(r"%SystemRoot%\system32;%SystemRoot%;C:\Program Files\Git\cmd;%NOPE%\bin;100%", lookup);
        assert_eq!(machine, r"C:\Windows\system32;C:\Windows;C:\Program Files\Git\cmd;%NOPE%\bin;100%");
        let user = expand_variables(r#"%USERPROFILE%\.local\bin;"C:\Program Files\nodejs\";relative;.;C:\WINDOWS\System32\"#, lookup);
        let inherited = r"C:\Windows\System32;C:\Tools";
        // The machine's, then the user's, then Sayzen's own, then the usual install folders; relative ones never.
        let path = combined_path(&[Some(&machine), Some(&user), Some(inherited), Some(r"C:\Users\me\AppData\Roaming\npm;/usr/bin")], Style::Windows);
        assert_eq!(path, r"C:\Windows\system32;C:\Windows;C:\Program Files\Git\cmd;C:\Users\me\.local\bin;C:\Program Files\nodejs;C:\Tools;C:\Users\me\AppData\Roaming\npm");
        assert_eq!(combined_path(&[Some("/opt/homebrew/bin:/usr/bin/"), Some("/usr/bin:bin:.")], Style::Posix), "/opt/homebrew/bin:/usr/bin");
    }

    #[test]
    fn programs_resolve_by_name_with_extensions_and_never_relative() {
        let dir = std::env::temp_dir().join(format!("sayzen-path-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("npx.CMD"), "").unwrap();
        std::fs::write(dir.join("uvx"), "").unwrap();
        std::fs::write(dir.join("plain"), "").unwrap();
        #[cfg(unix)]
        { use std::os::unix::fs::PermissionsExt; std::fs::set_permissions(dir.join("uvx"), std::fs::Permissions::from_mode(0o755)).unwrap(); }
        let windows = SearchPath { folders: vec![dir.clone()], extensions: vec![".EXE".into(), ".CMD".into()] };
        assert_eq!(windows.resolve("npx"), Some(dir.join("npx.CMD")));
        assert_eq!(windows.resolve("uvx"), None, "never an extensionless script");
        let unix = SearchPath { folders: vec![dir.clone(), PathBuf::from("relative")], extensions: vec![] };
        assert_eq!(unix.resolve("uvx"), Some(dir.join("uvx")));
        assert_eq!(unix.resolve("bin/uvx"), None);
        assert_eq!(unix.resolve(dir.join("uvx").to_str().unwrap()), Some(dir.join("uvx")));
        #[cfg(unix)]
        assert_eq!(unix.resolve("plain"), None, "a file that can't run isn't a program");
        assert_eq!(SearchPath::parse(&unix.joined(), ".EXE; .cmd;junk").extensions, [".EXE", ".cmd"]);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn batch_arguments_arrive_as_written() {
        let line = batch_command_line(r"C:\Users\me\.t3\bin\t3.cmd", &["thread".into(), "start".into(), "--title".into(), r#"Fix "quotes" & 100% <done>"#.into(),
            r"C:\Users\me\My Project\".into(), "".into(), "-".into(), "%PATH%|^".into()]).unwrap();
        assert_eq!(line, r#"/e:ON /v:OFF /d /c ""C:\Users\me\.t3\bin\t3.cmd" thread start --title "Fix ""quotes"" & 100%%cd:~,% <done>" "C:\Users\me\My Project\\" "" - "%%cd:~,%PATH%%cd:~,%|^"""#);
        assert!(batch_command_line("t3.cmd", &["two\nlines".into()]).is_err());
        assert!(batch_command_line(r#"C:\a"b.cmd"#, &[]).is_err());
        assert!(batch_command_line(r"C:\dir\", &[]).is_err());
        assert!(is_batch(Path::new("codex.cmd")) && is_batch(Path::new("T3.BAT")) && !is_batch(Path::new("claude.exe")));
    }

    #[cfg(unix)]
    fn shell(script: &str) -> Launch {
        Launch { program: "/bin/sh".into(), arguments: vec!["-c".into(), script.into()], directory: Some(std::env::temp_dir()),
                 environment: vec![("PATH".into(), "/usr/bin:/bin".into())] }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn runs_are_bounded_and_stopped_in_time() {
        let result = run(local::spawn(&shell("cat; echo oops >&2; exit 3")).unwrap(), Some("hello"), Duration::from_secs(5), 3).await;
        assert_eq!(result, ProcessResult { status: 3, output: "hel".into(), errors: "oop".into(), timed_out: false });
        let started = std::time::Instant::now();
        // A descendant holding the pipes goes with the program, so the readers finish.
        let slow = run(local::spawn(&shell("(sleep 5) & sleep 5")).unwrap(), None, Duration::from_millis(100), 100).await;
        assert!(slow.timed_out && started.elapsed() < Duration::from_secs(3));
    }
}
