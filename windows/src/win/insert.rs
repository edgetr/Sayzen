
//! Clipboard paste into a UIA-verified focused editor. No field values are retained or logged.
use super::focus::{editable, Automation};
use std::{sync::Mutex, time::Duration};
use windows::core::{Error, Result, HSTRING};
use windows::Win32::{
    Foundation::*,
    System::{DataExchange::*, Memory::*},
    UI::{Input::KeyboardAndMouse::*, WindowsAndMessaging::*},
};
static INSERT_LOCK: Mutex<()> = Mutex::new(());
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InsertOutcome {
    Inserted,
    Clipboard,
}
struct Clipboard(HWND, bool);
impl Clipboard {
    fn open() -> Result<Self> {
        let hwnd = unsafe {
            CreateWindowExW(
                WS_EX_TOOLWINDOW,
                windows::core::w!("STATIC"),
                windows::core::w!("Sayzen clipboard"),
                WINDOW_STYLE(0),
                0,
                0,
                0,
                0,
                None,
                None,
                None,
                None,
            )
        }?;
        for _ in 0..10 {
            if unsafe { OpenClipboard(Some(hwnd)) }.is_ok() {
                return Ok(Self(hwnd, true));
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        unsafe {
            let _ = DestroyWindow(hwnd);
        }
        Err(Error::from_thread())
    }
}
impl Clipboard {
    fn release(&mut self) {
        if self.1 { unsafe { let _ = CloseClipboard(); } self.1 = false; }
    }
}
impl Drop for Clipboard {
    fn drop(&mut self) {
        unsafe {
            self.release();
            let _ = DestroyWindow(self.0);
        }
    }
}
struct Prepared(HGLOBAL);
impl Prepared {
    fn new(bytes: &[u8]) -> Result<Self> {
        let h = unsafe { GlobalAlloc(GMEM_MOVEABLE, bytes.len().max(1)) }?;
        let owned = Self(h);
        let p = unsafe { GlobalLock(h) };
        if p.is_null() { return Err(Error::from_thread()); }
        unsafe {
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), p.cast(), bytes.len());
            let _ = GlobalUnlock(h);
        }
        Ok(owned)
    }
    fn publish(&mut self, format: u32) -> Result<()> {
        unsafe { SetClipboardData(format, Some(HANDLE(self.0.0))) }?;
        self.0 = HGLOBAL::default(); // Windows owns it only after success.
        Ok(())
    }
}
impl Drop for Prepared {
    fn drop(&mut self) { if !self.0.is_invalid() { unsafe { let _ = GlobalFree(Some(self.0)); } } }
}
fn text_bytes(text: &str) -> Vec<u8> {
    text.encode_utf16()
        .chain(Some(0))
        .flat_map(u16::to_le_bytes)
        .collect()
}
fn replacement(text: &str) -> Result<Vec<(u32, Prepared)>> {
    let mut data = vec![(13, Prepared::new(&text_bytes(text))?)];
    for name in ["ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard"] {
        let f = unsafe { RegisterClipboardFormatW(&HSTRING::from(name)) };
        if f == 0 { return Err(Error::from_thread()); }
        data.push((f, Prepared::new(&0u32.to_le_bytes())?));
    }
    Ok(data)
}
/// OpenClipboard requires an owner HWND before EmptyClipboard/SetClipboardData.
/// https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-openclipboard
pub fn copy(text: &str) -> Result<()> {
    insert_target(text, None, &Default::default(), true, false).map(|_| ())
}
/// Publish the contact sheet and narration in one item, using the same owned clipboard window and allocation rules.
pub fn copy_annotation(text:&str,png:Option<&[u8]>)->Result<()> {
    let _guard=INSERT_LOCK.lock().unwrap();
    let mut prepared=replacement(text)?;
    if let Some(png)=png {let format=unsafe{RegisterClipboardFormatW(windows::core::w!("PNG"))};if format==0{return Err(Error::from_thread())}prepared.push((format,Prepared::new(png)?));}
    let _clipboard=Clipboard::open()?;
    unsafe{EmptyClipboard()}?;
    for(format,data)in &mut prepared{data.publish(*format)?;}Ok(())
}
/// Clipboard-only fallback is intentional and durable, as is copy_to_clipboard.
pub fn insert(text: &str, copy_to_clipboard: bool, enter: bool) -> Result<InsertOutcome> {
    insert_target(text, super::focus::target().as_ref(), &Default::default(), copy_to_clipboard, enter)
}
pub fn insert_target(text: &str, destination: Option<&crate::engine::InsertionTarget>, cancel: &crate::engine::Cancellation, copy_to_clipboard: bool, enter: bool) -> Result<InsertOutcome> {
    let _guard = INSERT_LOCK.lock().unwrap();
    let a = Automation::new().ok();
    let target = a.as_ref().and_then(|a| a.focused().ok()).filter(editable).filter(|e| destination.is_some() && super::focus::identity(e).as_ref() == destination);
    let hwnd = unsafe { GetForegroundWindow() };
    if cancel.is_cancelled() { return Err(Error::from_hresult(windows::core::HRESULT(0x80004004u32 as i32))); }
    let mut clipboard = Clipboard::open()?;
    // Preserve all HGLOBAL formats. A paste puts back what was copied, so it fails before mutation for non-memory
    // formats rather than lose images/metafiles. A copy replaces the clipboard for good: there a format that can't
    // be kept (a copied picture always has one, its bitmap handle) is only left out of the rollback. It used to
    // stop the copy, and the words landed nowhere.
    let preserve = target.is_some() && !copy_to_clipboard;
    let mut saved = Vec::new();
    let mut f = unsafe { EnumClipboardFormats(0) };
    while f != 0 {
        let kept = (|| -> Result<Vec<u8>> {
            let h = unsafe { GetClipboardData(f) }?;
            let size = unsafe { GlobalSize(HGLOBAL(h.0)) };
            if size == 0 {
                return Err(Error::new(
                    windows::core::HRESULT(0x80004005u32 as i32),
                    "Clipboard format cannot be preserved",
                ));
            }
            let p = unsafe { GlobalLock(HGLOBAL(h.0)) };
            if p.is_null() {
                return Err(Error::from_thread());
            }
            let bytes = unsafe { std::slice::from_raw_parts(p.cast::<u8>(), size).to_vec() };
            unsafe {
                let _ = GlobalUnlock(HGLOBAL(h.0));
            }
            Ok(bytes)
        })();
        match kept {
            Ok(bytes) => saved.push((f, bytes)),
            Err(error) if preserve => return Err(error),
            Err(_) => {}
        }
        f = unsafe { EnumClipboardFormats(f) };
    }
    if cancel.is_cancelled() { return Err(Error::from_hresult(windows::core::HRESULT(0x80004004u32 as i32))); }
    // Allocate both replacement and rollback handles before the destructive call.
    let mut replacement = replacement(text)?;
    let mut rollback = saved.iter().map(|(f, bytes)| Ok((*f, Prepared::new(bytes)?))).collect::<Result<Vec<_>>>()?;
    let write = crate::engine::recording::clipboard::replace(
        || { if cancel.is_cancelled() { return Err(Error::from_hresult(windows::core::HRESULT(0x80004004u32 as i32))); } unsafe { EmptyClipboard() } },
        || { for (f, data) in &mut replacement { data.publish(*f)?; } Ok(()) },
        || { unsafe { EmptyClipboard()?; } for (f, data) in &mut rollback { data.publish(*f)?; } Ok(()) },
    );
    // Materialize Windows' synthesized ANSI/OEM text before taking the lease
    // sequence. Rendering a synthesized format can increment that sequence.
    // Keep our owner HWND alive until paste/restoration finishes.
    if preserve && write.is_ok() {
        unsafe { let _ = GetClipboardData(1); let _ = GetClipboardData(7); }
    }
    clipboard.release();
    let sequence = unsafe { GetClipboardSequenceNumber() };
    let outcome = (|| {
        write?;
        let Some(target) = target else {
            return Ok(InsertOutcome::Clipboard);
        };
        let a = a.as_ref().expect("A verified target requires Automation");
        let focused = a.focused()?;
        if unsafe { GetForegroundWindow() } != hwnd
            || !unsafe { a.ui.CompareElements(&target, &focused) }?.as_bool()
            || !editable(&focused)
            || super::focus::identity(&focused).as_ref() != destination
        {
            return Ok(InsertOutcome::Clipboard);
        }
        // Do not interfere with a physical chord still held down.
        if [VK_CONTROL, VK_MENU, VK_SHIFT, VK_LWIN, VK_RWIN]
            .iter()
            .any(|k| unsafe { GetAsyncKeyState(k.0 as i32) } < 0)
        {
            return Ok(InsertOutcome::Clipboard);
        }
        let mut inputs = vec![
            key(VK_CONTROL, false),
            key(VK_V, false),
            key(VK_V, true),
            key(VK_CONTROL, true),
        ];
        if enter {
            inputs.extend([key(VK_RETURN, false), key(VK_RETURN, true)]);
        }
        if cancel.is_cancelled() { return Err(Error::from_hresult(windows::core::HRESULT(0x80004004u32 as i32))); }
        if unsafe { SendInput(&inputs, std::mem::size_of::<INPUT>() as i32) } != inputs.len() as u32
        {
            return Err(Error::from_thread());
        }
        std::thread::sleep(Duration::from_millis(300));
        Ok(InsertOutcome::Inserted)
    })();
    if preserve && (matches!(outcome, Ok(InsertOutcome::Inserted)) || outcome.is_err()) {
        let _c = Clipboard::open()?;
        if unsafe { GetClipboardSequenceNumber() } == sequence
            && unsafe { GetClipboardOwner() }.ok() == Some(clipboard.0) {
            unsafe {
                EmptyClipboard()?;
            }
            for (f, data) in &mut rollback { data.publish(*f)?; }
        }
    }
    outcome
}
fn key(vk: VIRTUAL_KEY, up: bool) -> INPUT {
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: vk,
                dwFlags: if up {
                    KEYEVENTF_KEYUP
                } else {
                    KEYBD_EVENT_FLAGS(0)
                },
                ..Default::default()
            },
        },
    }
}
