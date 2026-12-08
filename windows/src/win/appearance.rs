//! Windows' look changing under Sayzen: light or dark, Settings › Personalization › Colors › Transparency effects, and
//! Accessibility › Contrast themes. The Mac's `SystemGlassMonitor` and `effectiveAppearance` observer.
//!
//! Windows tells every top-level window: `WM_SETTINGCHANGE` with "ImmersiveColorSet" for colours and transparency, or
//! with `SPI_SETHIGHCONTRAST` for contrast themes, `WM_SYSCOLORCHANGE` and `WM_THEMECHANGED` for contrast and visual
//! styles, and `WM_DWMCOMPOSITIONCHANGED` (https://learn.microsoft.com/windows/win32/winmsg/wm-settingchange,
//! https://learn.microsoft.com/windows/win32/winmsg/wm-themechanged). The main window's subclass only signals; the
//! shell compares the look before acting, since `WM_SETTINGCHANGE` also comes for much else.

use super::AppEvent;
use std::sync::{Mutex, OnceLock};
use tao::event_loop::EventLoopProxy;
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::UI::Shell::{DefSubclassProc, SetWindowSubclass};
use windows::Win32::UI::WindowsAndMessaging::{WM_DWMCOMPOSITIONCHANGED, WM_SETTINGCHANGE, WM_SYSCOLORCHANGE, WM_THEMECHANGED};

static PROXY: OnceLock<Mutex<EventLoopProxy<AppEvent>>> = OnceLock::new();

/// Repaint the WebView child too after the parent's erase brush or DWM material changes.
/// https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-redrawwindow
pub fn repaint(hwnd: HWND) {
    use windows::Win32::Graphics::Gdi::{RedrawWindow, RDW_ALLCHILDREN, RDW_ERASE, RDW_FRAME, RDW_INVALIDATE};
    unsafe { let _ = RedrawWindow(Some(hwnd), None, None, RDW_INVALIDATE | RDW_ERASE | RDW_FRAME | RDW_ALLCHILDREN); }
}

/// The subclass's id on the main window (`conditions` uses 71).
const SUBCLASS: usize = 72;

unsafe extern "system" fn message(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM, _: usize, _: usize) -> LRESULT {
    if matches!(msg, WM_SETTINGCHANGE | WM_SYSCOLORCHANGE | WM_THEMECHANGED | WM_DWMCOMPOSITIONCHANGED) {
        if let Some(proxy) = PROXY.get() { let _ = proxy.lock().unwrap().send_event(AppEvent::Appearance); }
    }
    unsafe { DefSubclassProc(hwnd, msg, wp, lp) }
}

/// Watches the look through the main window, which lives as long as Sayzen. Without it, pages keep the look they
/// started with until they ask again.
pub fn watch(hwnd: HWND, proxy: EventLoopProxy<AppEvent>) {
    let _ = PROXY.set(Mutex::new(proxy));
    unsafe { let _ = SetWindowSubclass(hwnd, Some(message), SUBCLASS, 0); }
}

/// Whether Windows' apps are dark (Settings › Personalization › Colors › Choose your app mode).
pub fn apps_dark() -> bool {
    super::platform::user_registry_dword(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "AppsUseLightTheme") == Some(0)
}
