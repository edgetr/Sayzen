//! Foreground identity and UI Automation. All COM objects stay on the calling MTA thread.
use windows::core::{Result, PWSTR, BOOL};
use windows::Win32::{
    Foundation::*,
    Storage::Packaging::Appx::GetPackageFamilyName,
    System::{Com::*, Threading::*},
    UI::{Accessibility::*, WindowsAndMessaging::*},
};
#[derive(Debug, Clone, Default, serde::Serialize)]
pub struct FocusContext {
    pub executable: String,
    pub package_family: Option<String>,
    pub site: Option<String>,
    pub selected_text: Option<String>,
    pub title: String,
}
pub struct Automation {
    pub ui: std::mem::ManuallyDrop<IUIAutomation>,
}
impl Automation {
    pub fn new() -> Result<Self> {
        unsafe {
            CoInitializeEx(None, COINIT_MULTITHREADED).ok()?;
            match CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER) {
                Ok(ui) => Ok(Self {
                    ui: std::mem::ManuallyDrop::new(ui),
                }),
                Err(e) => {
                    CoUninitialize();
                    Err(e)
                }
            }
        }
    }
    pub fn focused(&self) -> Result<IUIAutomationElement> {
        unsafe { self.ui.GetFocusedElement() }
    }
}
impl Drop for Automation {
    fn drop(&mut self) {
        unsafe {
            std::mem::ManuallyDrop::drop(&mut self.ui);
            CoUninitialize()
        }
    }
}
pub fn editable(element: &IUIAutomationElement) -> bool {
    unsafe {
        // Unknown password/enabled/focus state is a refusal. CurrentIsPassword is UIA_IsPasswordPropertyId's getter.
        if element
            .CurrentIsPassword()
            .map(|v| v.as_bool())
            .unwrap_or(true)
            || !element
                .CurrentIsEnabled()
                .map(|v| v.as_bool())
                .unwrap_or(false)
            || !element
                .CurrentHasKeyboardFocus()
                .map(|v| v.as_bool())
                .unwrap_or(false)
        {
            return false;
        }
        if let Ok(value) =
            element.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
        {
            return value
                .CurrentIsReadOnly()
                .map(|v| !v.as_bool())
                .unwrap_or(false);
        }
        // Document editors can expose TextPattern without ValuePattern; require TextEditPattern as proof of editing.
        element
            .GetCurrentPatternAs::<IUIAutomationTextEditPattern>(UIA_TextEditPatternId)
            .is_ok()
    }
}
/// The focused text field's value and an identity that stays the same while the same field keeps focus in the same
/// window (its UI Automation runtime ID), for learning from corrections. None for a password field, a field that
/// isn't editable, or one without a value. Nothing is kept or logged.
pub fn field(target: &crate::engine::InsertionTarget, deadline: std::time::Instant) -> Option<(String, String)> {
    let automation = Automation::new().ok()?;
    let element = automation.focused().ok()?;
    if identity(&element).as_ref() != Some(target) { return None; }
    unsafe {
        let pattern = element.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId).ok()?;
        // All potentially blocking preparation precedes this final gate. Never read a different/secure field.
        if identity(&element).as_ref() != Some(target) || std::time::Instant::now() >= deadline { return None; }
        let value = pattern.CurrentValue().ok()?.to_string();
        Some((target.field.clone(), value))
    }
}

/// A UI Automation runtime ID (a one-dimensional SAFEARRAY of i32) as text; the array is freed.
unsafe fn runtime_id(array: *mut SAFEARRAY) -> Option<String> {
    if array.is_null() { return None; }
    let ids = unsafe {
        let header = &*array;
        let text = if header.cDims == 1 && !header.pvData.is_null() {
            std::slice::from_raw_parts(header.pvData as *const i32, header.rgsabound[0].cElements as usize)
                .iter().map(i32::to_string).collect::<Vec<_>>().join(".")
        } else { String::new() };
        let _ = windows::Win32::System::Ole::SafeArrayDestroy(array);
        text
    };
    (!ids.is_empty()).then_some(ids)
}

/// GetRuntimeId is opaque and desktop-local; compare only within this turn.
/// https://learn.microsoft.com/en-us/windows/win32/api/uiautomationclient/nf-uiautomationclient-iuiautomationelement-getruntimeid
pub fn identity(element: &IUIAutomationElement) -> Option<crate::engine::InsertionTarget> {
    if !editable(element) { return None; }
    unsafe {
        let window = GetForegroundWindow().0 as usize;
        let field = runtime_id(element.GetRuntimeId().ok()?)?;
        (window != 0 && window == GetForegroundWindow().0 as usize).then_some(crate::engine::InsertionTarget { window, field })
    }
}
pub fn target() -> Option<crate::engine::InsertionTarget> {
    let a = Automation::new().ok()?;
    identity(&a.focused().ok()?)
}

pub fn context() -> Result<FocusContext> { read_context(true,None) }
fn read_context(selection:bool,window:Option<HWND>) -> Result<FocusContext> {
    unsafe {
        let hwnd = window.unwrap_or_else(||GetForegroundWindow());
        let mut pid = 0;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid)?;
        let mut buffer = vec![0u16; 32768];
        let mut len = buffer.len() as u32;
        let image = QueryFullProcessImageNameW(
            process,
            PROCESS_NAME_WIN32,
            PWSTR(buffer.as_mut_ptr()),
            &mut len,
        );
        let mut family_len = 0;
        let _ = GetPackageFamilyName(process, &mut family_len, None);
        let family = if family_len > 0 {
            let mut b = vec![0u16; family_len as usize];
            GetPackageFamilyName(process, &mut family_len, Some(PWSTR(b.as_mut_ptr())))
                .is_ok()
                .then(|| String::from_utf16_lossy(&b[..family_len.saturating_sub(1) as usize]))
        } else {
            None
        };
        let _ = CloseHandle(process);
        image?;
        let executable = String::from_utf16_lossy(&buffer[..len as usize])
            .rsplit('\\')
            .next()
            .unwrap_or("")
            .to_lowercase();
        let mut result = FocusContext {
            executable,
            package_family: family,
            ..Default::default()
        };
        if !selection && !["chrome.exe","msedge.exe","brave.exe","firefox.exe","comet.exe"].contains(&result.executable.as_str()) { return Ok(result); }
        let Ok(a) = Automation::new() else {
            return Ok(result);
        };
        if selection { if let Ok(e) = a.focused() {
            if !e.CurrentIsPassword().map(|v| v.as_bool()).unwrap_or(true) {
                if let Ok(p) = e.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId)
                {
                    if let Ok(ranges) = p.GetSelection() {
                        let mut selected = String::new();
                        for i in 0..ranges.Length()?.min(32) {
                            selected.push_str(&ranges.GetElement(i)?.GetText(65536)?.to_string());
                        }
                        if !selected.is_empty() {
                            result.selected_text = Some(selected)
                        }
                    }
                }
            }
        }
        }
        let mut title=vec![0u16;1024];let len=GetWindowTextW(hwnd,&mut title);result.title=String::from_utf16_lossy(&title[..len.max(0) as usize]);
        // Locate browser chrome structurally: an Edit under a ToolBar, outside web Documents.
        // No localized labels or unverified browser automation IDs are assumed.
        if [
            "chrome.exe",
            "msedge.exe",
            "brave.exe",
            "firefox.exe",
            "comet.exe",
        ]
        .contains(&result.executable.as_str())
        {
            let root = a.ui.ElementFromHandle(hwnd)?;
            // Walk browser chrome only. Documents (and their entire web content) are pruned.
            let walker = a.ui.ControlViewWalker()?;
            let mut pending = vec![root];
            let mut edits = Vec::new();
            let mut visited = 0;
            while let Some(node) = pending.pop() {
                visited += 1;
                if visited > 256 { break; }
                let kind = node.CurrentControlType()?;
                if kind == UIA_DocumentControlTypeId { continue; }
                if kind == UIA_EditControlTypeId { edits.push(node.clone()); }
                if let Ok(mut child) = walker.GetFirstChildElement(&node) {
                    for _ in 0..256usize.saturating_sub(visited + pending.len()) {
                        pending.push(child.clone());
                        let Ok(next) = walker.GetNextSiblingElement(&child) else { break; };
                        child = next;
                    }
                }
            }
            let mut sites = Vec::new();
            for e in edits {
                if e.CurrentIsPassword().map(|v| v.as_bool()).unwrap_or(true) {
                    continue;
                }
                let mut parent = e.clone();
                let mut toolbar = false;
                for _ in 0..16 {
                    let Ok(p) = walker.GetParentElement(&parent) else {
                        break;
                    };
                    let kind = p.CurrentControlType()?;
                    if kind == UIA_DocumentControlTypeId {
                        break;
                    }
                    if kind == UIA_ToolBarControlTypeId {
                        toolbar = true;
                        break;
                    }
                    parent = p;
                }
                if !toolbar {
                    continue;
                }
                if let Ok(v) =
                    e.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
                {
                    let value = v.CurrentValue()?.to_string();
                    let candidate = if value.contains("://") {
                        value
                    } else {
                        format!("https://{value}")
                    };
                    if let Ok(url) = url::Url::parse(&candidate) {
                        if ["http", "https"].contains(&url.scheme()) {
                            if let Some(host) = url
                                .host_str()
                                .filter(|h| h.contains('.') || *h == "localhost")
                            {
                                sites.push(format!("{}{}", host, url.path()));
                            }
                        }
                    }
                }
            }
            sites.sort();
            sites.dedup();
            if sites.len() == 1 {
                result.site = sites.pop();
            }
        }
        Ok(result)
    }
}

/// Front tab of each visible browser window, using the same address-bar structure as dictation context.
pub fn meeting_pages()->Vec<FocusContext>{
 unsafe extern "system" fn collect(hwnd:HWND,param:LPARAM)->BOOL{if IsWindowVisible(hwnd).as_bool(){(*(param.0 as *mut Vec<HWND>)).push(hwnd);}BOOL(1)}
 let mut windows: Vec<HWND>=vec![];unsafe{let _=EnumWindows(Some(collect),LPARAM((&mut windows as *mut Vec<HWND>)as isize));}
 // Cache only confirmed call pages; unconfirmed pages are re-read on the next detection.
 static CACHE: std::sync::OnceLock<std::sync::Mutex<std::collections::HashMap<isize, FocusContext>>> = std::sync::OnceLock::new();
 let mut cache = CACHE.get_or_init(Default::default).lock().unwrap();
 cache.retain(|id,_| windows.iter().any(|w| w.0 as isize == *id));
 windows.into_iter().take(128).filter_map(|hwnd| {
     let mut title = vec![0u16;1024];
     let len = unsafe { GetWindowTextW(hwnd, &mut title) };
     let title = String::from_utf16_lossy(&title[..len.max(0) as usize]);
     let id = hwnd.0 as isize;
     if let Some(p) = cache.get(&id).filter(|p| p.title == title) { return Some(p.clone()); }
     cache.remove(&id);
     let p = read_context(false,Some(hwnd)).ok()?;
     if !["chrome.exe","msedge.exe","brave.exe","firefox.exe","comet.exe"].contains(&p.executable.as_str()) { return None; }
     if crate::engine::meetings::model::site(&p.site.as_ref().map(|s|format!("https://{s}")).unwrap_or_default(), &p.title).is_some() { cache.insert(id,p.clone()); }
     Some(p)
 }).collect()
}
