//! What the coding agents need from Windows besides starting programs (`super::process`): keeping the PC awake, Explorer, and a PowerShell window for an agent's install or sign-in.

use crate::engine::error::CommandError;
use std::os::windows::process::CommandExt;
use std::path::Path;
use std::sync::mpsc::{channel, Sender};
use std::sync::{Mutex, OnceLock};
use windows::core::{w, HSTRING, PCWSTR};
use windows::Win32::System::Power::{SetThreadExecutionState, ES_CONTINUOUS, ES_SYSTEM_REQUIRED};
use windows::Win32::System::Threading::CREATE_NEW_CONSOLE;
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED};
use windows::Win32::UI::Shell::{ILCreateFromPathW, ILFree, SHOpenFolderAndSelectItems, ShellExecuteW};
use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

/// Keeps the PC from idle sleep. The state belongs to the thread that set it, so one thread of its own holds it.
pub fn keep_awake(on: bool) {
    static AWAKE: OnceLock<Mutex<Sender<bool>>> = OnceLock::new();
    let sender = AWAKE.get_or_init(|| {
        let (sender, receiver) = channel::<bool>();
        std::thread::Builder::new().name("Sayzen keep awake".into()).spawn(move || {
            for on in receiver {
                let flags = if on { ES_CONTINUOUS | ES_SYSTEM_REQUIRED } else { ES_CONTINUOUS };
                unsafe { SetThreadExecutionState(flags); }
            }
        }).expect("keep-awake thread");
        Mutex::new(sender)
    });
    let _ = sender.lock().unwrap().send(on);
}

pub fn open_folder(path: &Path) -> Result<(), CommandError> {
    let result = unsafe { ShellExecuteW(None, w!("open"), &HSTRING::from(path.as_os_str()), PCWSTR::null(), PCWSTR::null(), SW_SHOWNORMAL) };
    if result.0 as isize > 32 { Ok(()) } else { Err(CommandError::invalid("The folder could not be opened.")) }
}

/// File Explorer on the folder holding `path`, with it selected: `ILCreateFromPathW` and `SHOpenFolderAndSelectItems`
/// with no children, which selects the item a full ID list names
/// (https://learn.microsoft.com/windows/win32/api/shlobj_core/nf-shlobj_core-shopenfolderandselectitems). The shell
/// wants COM on the calling thread, so it runs on a thread of its own in a single-threaded apartment.
pub fn reveal(path: &Path) -> Result<(), CommandError> {
    let path = HSTRING::from(path.as_os_str());
    let shown = std::thread::spawn(move || unsafe {
        let joined = CoInitializeEx(None, COINIT_APARTMENTTHREADED).is_ok();
        let item = ILCreateFromPathW(&path);
        let shown = !item.is_null() && SHOpenFolderAndSelectItems(item, None, 0).is_ok();
        if !item.is_null() { ILFree(Some(item)); }
        if joined { CoUninitialize(); }
        shown
    }).join().unwrap_or(false);
    if shown { Ok(()) } else { Err(CommandError::invalid("File Explorer could not show it.")) }
}

/// A PowerShell window of its own, left open so the person can follow and answer the install or sign-in.
pub fn run_in_terminal(script: &Path) -> Result<(), CommandError> {
    let system = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into());
    let powershell = Path::new(&system).join("System32").join("WindowsPowerShell").join("v1.0").join("powershell.exe");
    std::process::Command::new(powershell)
        .args(["-NoProfile", "-NoExit", "-ExecutionPolicy", "Bypass", "-File"]).arg(script)
        .env("PATH", super::process::search_path().joined()).creation_flags(CREATE_NEW_CONSOLE.0).spawn()
        .map(|_| ()).map_err(|_| CommandError::invalid("PowerShell could not be opened."))
}
