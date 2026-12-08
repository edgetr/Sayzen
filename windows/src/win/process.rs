//! Every program Sayzen starts (agents, git, gh, `t3`, MCP servers, `run_command`): started suspended, put in a job
//! object that ends it and everything it started when Sayzen lets go of it (the task stops, Sayzen quits or crashes),
//! then resumed, with no console window, as a process group does on the Mac. A batch file goes through the system's
//! `cmd.exe` with Rust's batch escaping. PATH comes from the registry, so a program installed after Sayzen started is
//! found as a new terminal would find it.

use crate::engine::agents::home_directory;
use crate::engine::agents::paths::Style;
use crate::engine::process::{batch_command_line, combined_path, expand_variables, is_batch, Launch, OwnedChild, ProcessTree, SearchPath, Shell};
use std::ffi::c_void;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use windows::core::{HSTRING, PCWSTR};
use windows::Win32::Foundation::{CloseHandle, HANDLE};
use windows::Win32::System::Diagnostics::ToolHelp::{CreateToolhelp32Snapshot, Thread32First, Thread32Next, TH32CS_SNAPTHREAD, THREADENTRY32};
use windows::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation, SetInformationJobObject, TerminateJobObject,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows::Win32::System::Registry::{RegGetValueW, HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, RRF_NOEXPAND, RRF_RT_REG_EXPAND_SZ, RRF_RT_REG_SZ};
use windows::Win32::System::Threading::{OpenThread, ResumeThread, CREATE_NO_WINDOW, CREATE_SUSPENDED, THREAD_SUSPEND_RESUME};

/// A job object that kills every process in it when it is closed, or at once when the tree is killed.
struct Job(HANDLE);

// The handle is owned here alone and only passed to the kernel, from any thread.
unsafe impl Send for Job {}
unsafe impl Sync for Job {}

impl Job {
    fn new() -> std::io::Result<Self> {
        unsafe {
            let job = Job(CreateJobObjectW(None, PCWSTR::null())?);
            let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
            limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            SetInformationJobObject(job.0, JobObjectExtendedLimitInformation, &limits as *const _ as *const c_void,
                                    std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32)?;
            Ok(job)
        }
    }
}

impl ProcessTree for Job {
    fn kill(&self) { unsafe { let _ = TerminateJobObject(self.0, 1); } }
}

impl Drop for Job {
    fn drop(&mut self) { unsafe { let _ = CloseHandle(self.0); } }
}

/// `cmd.exe` from the system folder, never one found along the PATH.
fn command_interpreter() -> PathBuf {
    Path::new(&std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into())).join("System32").join("cmd.exe")
}

/// Resumes a process started suspended, now that it is in its job: nothing it starts can escape the job first. It
/// fails when no thread could be resumed, so a program that would never run isn't handed back as started.
fn resume(pid: u32) -> std::io::Result<()> {
    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0)?;
        let mut entry = THREADENTRY32 { dwSize: std::mem::size_of::<THREADENTRY32>() as u32, ..Default::default() };
        let mut resumed = false;
        if Thread32First(snapshot, &mut entry).is_ok() {
            loop {
                if entry.th32OwnerProcessID == pid {
                    if let Ok(thread) = OpenThread(THREAD_SUSPEND_RESUME, false, entry.th32ThreadID) {
                        resumed |= ResumeThread(thread) != u32::MAX;
                        let _ = CloseHandle(thread);
                    }
                }
                if Thread32Next(snapshot, &mut entry).is_err() { break; }
            }
        }
        let _ = CloseHandle(snapshot);
        if resumed { Ok(()) } else { Err(std::io::Error::other("The program could not be resumed.")) }
    }
}

/// Starts a program as Sayzen owns its children: its own job, no window, only the given environment.
pub fn spawn(launch: &Launch) -> std::io::Result<OwnedChild> {
    let mut command = if is_batch(&launch.program) {
        let line = batch_command_line(&launch.program.to_string_lossy(), &launch.arguments)
            .map_err(|message| std::io::Error::new(std::io::ErrorKind::InvalidInput, message))?;
        let mut command = tokio::process::Command::new(command_interpreter());
        command.raw_arg(line);
        command
    } else {
        let mut command = tokio::process::Command::new(&launch.program);
        command.args(&launch.arguments);
        command
    };
    command.env_clear().envs(launch.environment.iter().map(|(k, v)| (k, v)))
        .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true)
        .creation_flags(CREATE_NO_WINDOW.0 | CREATE_SUSPENDED.0);
    if let Some(directory) = &launch.directory { command.current_dir(directory); }
    let job = Job::new()?;
    let mut child = command.spawn()?;
    let attached = match child.raw_handle() {
        Some(handle) => unsafe { AssignProcessToJobObject(job.0, HANDLE(handle)) }.map_err(std::io::Error::from)
            .and_then(|_| resume(child.id().unwrap_or(0))),
        None => Err(std::io::Error::other("The program ended before it started.")),
    };
    if let Err(error) = attached { let _ = child.start_kill(); return Err(error); }
    Ok(OwnedChild::new(child, Arc::new(job)))
}

/// A string value, without `%VARIABLES%` expanded: the caller expands them, as Windows does for a new process.
fn registry_text(root: HKEY, key: &str, value: &str) -> Option<String> {
    let (key, value) = (HSTRING::from(key), HSTRING::from(value));
    let flags = RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ | RRF_NOEXPAND;
    let mut size = 0u32;
    unsafe { RegGetValueW(root, &key, &value, flags, None, None, Some(&mut size)) }.ok().ok()?;
    let mut buffer = vec![0u16; (size as usize).div_ceil(2) + 1];
    let mut size = (buffer.len() * 2) as u32;
    unsafe { RegGetValueW(root, &key, &value, flags, None, Some(buffer.as_mut_ptr().cast()), Some(&mut size)) }.ok().ok()?;
    let length = buffer.iter().position(|c| *c == 0).unwrap_or(buffer.len());
    Some(String::from_utf16_lossy(&buffer[..length]))
}

/// The PATH a new terminal gets: the machine's `Path`, then the user's, from the registry with their variables
/// expanded; then Sayzen's own, and the places the CLIs and their tools usually install to. Relative folders never
/// count. Programs are found by `PATHEXT`.
pub fn search_path() -> SearchPath {
    let lookup = |name: &str| std::env::var(name).ok();
    let expand = |text: Option<String>| text.map(|t| expand_variables(&t, lookup));
    let machine = expand(registry_text(HKEY_LOCAL_MACHINE, r"SYSTEM\CurrentControlSet\Control\Session Manager\Environment", "Path"));
    let user = expand(registry_text(HKEY_CURRENT_USER, "Environment", "Path"));
    let inherited = std::env::var("PATH").ok();
    let home = home_directory();
    let mut usual = vec![home.join(".local").join("bin"), home.join(".t3").join("bin")];
    if let Some(appdata) = std::env::var_os("APPDATA") { usual.push(Path::new(&appdata).join("npm")); }
    let programs = std::env::var("ProgramFiles").unwrap_or_else(|_| r"C:\Program Files".into());
    usual.extend([Path::new(&programs).join("Git").join("cmd"), Path::new(&programs).join("GitHub CLI"), Path::new(&programs).join("nodejs")]);
    let usual = usual.iter().map(|p| p.to_string_lossy().into_owned()).collect::<Vec<_>>().join(";");
    let joined = combined_path(&[machine.as_deref(), user.as_deref(), inherited.as_deref(), Some(&usual)], Style::Windows);
    SearchPath::parse(&joined, &std::env::var("PATHEXT").unwrap_or_else(|_| ".COM;.EXE;.BAT;.CMD".into()))
}

/// PowerShell 7 when installed, else Windows PowerShell from the system folder. Output is UTF-8, so accented text
/// comes back whole.
pub fn shell() -> Shell {
    let system = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into());
    let program = search_path().resolve("pwsh")
        .unwrap_or_else(|| PathBuf::from(system).join(r"System32\WindowsPowerShell\v1.0\powershell.exe"));
    Shell {
        program,
        args: vec!["-NoLogo".into(), "-NoProfile".into(), "-NonInteractive".into(), "-Command".into()],
        prefix: "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; $OutputEncoding = [System.Text.Encoding]::UTF8; ".into(),
    }
}
