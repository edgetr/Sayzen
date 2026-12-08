//! "Open at login" on Windows: the per-user Run key Microsoft documents ("Run and RunOnce Registry Keys",
//! learn.microsoft.com/windows/win32/setupapi/run-and-runonce-registry-keys), and the switch Task Manager › Startup apps
//! and Settings › Apps › Startup show for it. That switch lives in Explorer's StartupApproved\Run; Microsoft doesn't
//! document it, so Sayzen reads it the way Electron's `app.getLoginItemSettings` does (shell/browser/browser_win.cc): a
//! binary value whose first byte is 0x00 or 0x02 is on, anything else off. Sayzen never writes it, and when the person
//! turns Open at login on in Sayzen it removes it, as Electron does, so an earlier "off" in Task Manager doesn't win.

use windows::core::HSTRING;
use windows::Win32::System::Registry::{
    RegDeleteKeyValueW, RegGetValueW, RegSetKeyValueW, HKEY_CURRENT_USER, REG_SZ, RRF_RT_REG_BINARY, RRF_RT_REG_SZ,
};

const RUN: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
const APPROVED: &str = r"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";
const NAME: &str = "Sayzen";
/// Microsoft's limit for a Run entry's command line.
const COMMAND_LIMIT: usize = 260;

fn command_line() -> Option<String> {
    let exe = std::env::current_exe().ok()?;
    let line = format!("\"{}\"", exe.to_string_lossy());
    (line.chars().count() <= COMMAND_LIMIT).then_some(line)
}

fn run_entry() -> Option<String> {
    let mut buffer = vec![0u16; 1024];
    let mut size = (buffer.len() * 2) as u32;
    let status = unsafe {
        RegGetValueW(HKEY_CURRENT_USER, &HSTRING::from(RUN), &HSTRING::from(NAME), RRF_RT_REG_SZ, None,
                     Some(buffer.as_mut_ptr().cast()), Some(&mut size))
    };
    if status.is_err() { return None; }
    let length = (size as usize / 2).saturating_sub(1).min(buffer.len());
    Some(String::from_utf16_lossy(&buffer[..length]))
}

/// Whether Task Manager's switch for Sayzen is on. No value at all means on.
fn approved() -> bool {
    let mut data = [0u8; 64];
    let mut size = data.len() as u32;
    let status = unsafe {
        RegGetValueW(HKEY_CURRENT_USER, &HSTRING::from(APPROVED), &HSTRING::from(NAME), RRF_RT_REG_BINARY, None,
                     Some(data.as_mut_ptr().cast()), Some(&mut size))
    };
    if status.is_err() || size == 0 { return true; }
    matches!(data[0], 0x00 | 0x02)
}

/// Whether Windows starts this Sayzen at sign-in: its Run entry names this executable and Task Manager hasn't switched
/// it off. `None` when Sayzen can't manage it (a path too long for a Run entry).
pub fn enabled() -> Option<bool> {
    let ours = command_line()?;
    Some(run_entry().is_some_and(|entry| entry.eq_ignore_ascii_case(&ours)) && approved())
}

pub fn set(on: bool) -> Result<(), String> {
    unsafe {
        if on {
            let line = command_line().ok_or("Sayzen's location is too long for Windows to start it at sign-in.")?;
            let wide: Vec<u16> = line.encode_utf16().chain(std::iter::once(0)).collect();
            RegSetKeyValueW(HKEY_CURRENT_USER, &HSTRING::from(RUN), &HSTRING::from(NAME), REG_SZ.0,
                            Some(wide.as_ptr().cast()), (wide.len() * 2) as u32)
                .ok().map_err(|error| error.message())?;
            let _ = RegDeleteKeyValueW(HKEY_CURRENT_USER, &HSTRING::from(APPROVED), &HSTRING::from(NAME));
        } else {
            let status = RegDeleteKeyValueW(HKEY_CURRENT_USER, &HSTRING::from(RUN), &HSTRING::from(NAME));
            // Already absent is what was asked for.
            if status.is_err() && status != windows::Win32::Foundation::ERROR_FILE_NOT_FOUND {
                return Err(status.to_hresult().message());
            }
        }
    }
    Ok(())
}
