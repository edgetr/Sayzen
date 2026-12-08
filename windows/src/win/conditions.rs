//! WakeWord.swift: locked/asleep/low battery prevents listening. WebCoordinator+Autonomy.swift:
//! no active voice session; AssistantAutonomy.swift: idle <600 seconds.
use std::sync::atomic::{AtomicBool, Ordering};
use windows::Win32::Foundation::*;
use windows::Win32::System::{
    Power::*, RemoteDesktop::*, SystemInformation::GetTickCount,
    SystemServices::GUID_CONSOLE_DISPLAY_STATE,
};
use windows::Win32::UI::{Input::KeyboardAndMouse::*, Shell::*, WindowsAndMessaging::*};
static LOCKED: AtomicBool = AtomicBool::new(false);
static DISPLAY: AtomicBool = AtomicBool::new(false);
static READY: AtomicBool = AtomicBool::new(false);
static SESSION_BUSY: AtomicBool = AtomicBool::new(false);
pub fn set_session_busy(busy: bool) {
    SESSION_BUSY.store(busy, Ordering::Relaxed);
}
static BUSY: AtomicBool = AtomicBool::new(false);
pub fn set_busy(busy: bool) {
    BUSY.store(busy, Ordering::Relaxed);
}
unsafe extern "system" fn message(
    hwnd: HWND,
    msg: u32,
    wp: WPARAM,
    lp: LPARAM,
    _: usize,
    _: usize,
) -> LRESULT {
    if msg == WM_WTSSESSION_CHANGE {
        match wp.0 as u32 {
            WTS_SESSION_LOCK | WTS_REMOTE_DISCONNECT => LOCKED.store(true, Ordering::Relaxed),
            WTS_SESSION_UNLOCK | WTS_SESSION_LOGON => LOCKED.store(false, Ordering::Relaxed),
            _ => {}
        }
    }
    if msg == WM_POWERBROADCAST && wp.0 as u32 == PBT_POWERSETTINGCHANGE && lp.0 != 0 {
        let setting = &*(lp.0 as *const POWERBROADCAST_SETTING);
        if setting.PowerSetting == GUID_CONSOLE_DISPLAY_STATE && setting.DataLength == 4 {
            DISPLAY.store(
                std::ptr::read_unaligned(setting.Data.as_ptr().cast::<u32>()) == 1,
                Ordering::Relaxed,
            );
        }
    }
    DefSubclassProc(hwnd, msg, wp, lp)
}
/// Registration failures leave interruption disabled. Windows sends the current display state after registration.
/// https://learn.microsoft.com/windows/win32/power/registering-for-power-events
pub fn register(hwnd: HWND) {
    unsafe {
        if SetWindowSubclass(hwnd, Some(message), 71, 0).as_bool()
            && WTSRegisterSessionNotification(hwnd, NOTIFY_FOR_THIS_SESSION).is_ok()
            && RegisterPowerSettingNotification(
                HANDLE(hwnd.0),
                &GUID_CONSOLE_DISPLAY_STATE,
                DEVICE_NOTIFY_WINDOW_HANDLE,
            )
            .is_ok()
        {
            READY.store(true, Ordering::Relaxed);
        }
    }
}
pub fn may_interrupt() -> bool {
    if !READY.load(Ordering::Relaxed)
        || LOCKED.load(Ordering::Relaxed)
        || !DISPLAY.load(Ordering::Relaxed)
        || BUSY.load(Ordering::Relaxed)
        || SESSION_BUSY.load(Ordering::Relaxed)
    {
        return false;
    }
    unsafe {
        if SHQueryUserNotificationState().ok() != Some(QUNS_ACCEPTS_NOTIFICATIONS) {
            return false;
        }
        let mut idle = LASTINPUTINFO {
            cbSize: std::mem::size_of::<LASTINPUTINFO>() as u32,
            ..Default::default()
        };
        if !GetLastInputInfo(&mut idle).as_bool()
            || GetTickCount().wrapping_sub(idle.dwTime) >= 600_000
        {
            return false;
        }
        let mut power = SYSTEM_POWER_STATUS::default();
        if GetSystemPowerStatus(&mut power).is_err() {
            return false;
        }
        !(power.ACLineStatus == 0 && power.BatteryLifePercent < 20)
    }
}
/// `ListeningConditions`: the session locked or disconnected, or the console display off (asleep). Before the
/// window's registration has worked, this can't be known, and counts as away.
pub fn screen_away() -> bool {
    !READY.load(Ordering::Relaxed) || LOCKED.load(Ordering::Relaxed) || !DISPLAY.load(Ordering::Relaxed)
}
/// On battery below a fifth (`ListeningConditions.batteryLow`). 255 is an unknown level, which is not low.
pub fn battery_low() -> bool {
    let mut power = SYSTEM_POWER_STATUS::default();
    if unsafe { GetSystemPowerStatus(&mut power) }.is_err() {
        return false;
    }
    power.ACLineStatus == 0 && power.BatteryLifePercent < 20
}
