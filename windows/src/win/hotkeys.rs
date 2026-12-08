//! Dedicated WH_KEYBOARD_LL thread. The hook only reduces events and sends to a channel; callbacks run elsewhere.
use crate::engine::shortcuts::{Action, Matcher};
use serde_json::Value;
use std::{
    cell::{Cell, RefCell},
    sync::{mpsc, Arc, Mutex},
    thread::{self, JoinHandle},
    time::Instant,
};
use windows::Win32::{
    Foundation::*, System::Threading::GetCurrentThreadId, UI::WindowsAndMessaging::*,
};
static CONFIRMATION: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static ANSWER_HELD: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static OVERLAY_PROXY: Mutex<Option<tao::event_loop::EventLoopProxy<super::AppEvent>>> =
    Mutex::new(None);
pub fn confirmation(active: bool) {
    CONFIRMATION.store(active, std::sync::atomic::Ordering::Relaxed);
}
pub fn overlay_proxy(proxy: tao::event_loop::EventLoopProxy<super::AppEvent>) {
    *OVERLAY_PROXY.lock().unwrap() = Some(proxy);
}
thread_local! {static TIMER: Cell<usize> = const { Cell::new(0) };}
thread_local! {static STATE:RefCell<Option<(Arc<Mutex<Matcher>>,mpsc::Sender<Action>,Instant)>>=const{RefCell::new(None)};}
pub struct Listener {
    pub matcher: Arc<Mutex<Matcher>>,
    id: u32,
    thread: Option<JoinHandle<()>>,
    callback: Option<JoinHandle<()>>,
}
impl Listener {
    pub fn start(
        settings: &Value,
        callback: impl Fn(Action) + Send + 'static,
    ) -> windows::core::Result<Self> {
        let mut m = Matcher::default();
        m.configure(settings);
        let matcher = Arc::new(Mutex::new(m));
        let state = matcher.clone();
        let (tx, rx) = mpsc::channel();
        let (ready, started) = mpsc::sync_channel(1);
        let thread = thread::Builder::new().name("Sayzen-hotkeys".into()).spawn(move || unsafe {
            let mut msg = MSG::default();
            let _ = PeekMessageW(&mut msg, None, 0, 0, PM_NOREMOVE);
            STATE.with(|s| *s.borrow_mut() = Some((state, tx, Instant::now())));
            let hook = match SetWindowsHookExW(WH_KEYBOARD_LL, Some(hook), None, 0) {
                Ok(h) => h,
                Err(e) => {
                    let _ = ready.send(Err(e));
                    STATE.with(|s| *s.borrow_mut() = None);
                    return;
                }
            };
            let _ = ready.send(Ok(GetCurrentThreadId()));
            while GetMessageW(&mut msg, None, 0, 0).0 > 0 {
                if msg.message == WM_TIMER {
                    STATE.with(|s| {
                        if let Some((m, tx, start)) = &*s.borrow() {
                            for a in m
                                .lock()
                                .unwrap()
                                .tick(start.elapsed().as_millis() as u64)
                                .actions
                            {
                                let _ = tx.send(a);
                            }
                        }
                    });
                    update_timer();
                } else {
                    let _ = TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }
            }
            TIMER.with(|timer| { if timer.get() != 0 { let _ = KillTimer(None, timer.replace(0)); } });
            let _ = UnhookWindowsHookEx(hook);
            STATE.with(|s| *s.borrow_mut() = None);
        }).map_err(|_| windows::core::Error::from_thread())?;
        let id = started
            .recv()
            .map_err(|_| windows::core::Error::from_thread())??;
        let callback = thread::spawn(move || {
            // Explicit acceptance builds can observe native hook decisions without
            // invoking speech, loading a model or contacting a provider.
            #[cfg(feature = "test-hooks")]
            let trace = std::env::var_os("SAYZEN_TEST_HOTKEY_ACTIONS");
            for action in rx {
                #[cfg(feature = "test-hooks")]
                if let Some(path) = &trace {
                    use std::io::Write;
                    if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
                        let _ = writeln!(file, "{action:?}");
                    }
                    continue;
                }
                callback(action)
            }
        });
        Ok(Self {
            matcher,
            id,
            thread: Some(thread),
            callback: Some(callback),
        })
    }
}
impl Listener {
    /// Whether the hook's thread still runs its message loop: it ends when installing the hook or its timer failed.
    pub fn running(&self) -> bool { self.thread.as_ref().is_some_and(|thread| !thread.is_finished()) }
}
impl Drop for Listener {
    fn drop(&mut self) {
        unsafe {
            let _ = PostThreadMessageW(self.id, WM_QUIT, WPARAM(0), LPARAM(0));
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
        if let Some(t) = self.callback.take() {
            let _ = t.join();
        }
    }
}
/// Debug or explicit test-hooks builds only, for testing on a PC nobody is typing at: `SAYZEN_ACCEPT_INJECTED_KEYS=1` lets synthetic key
/// presses (`SendInput`) work the shortcuts. Normally they never do, so Sayzen's own typing can't start a recording.
fn accepts_injected_keys() -> bool {
    static ACCEPT: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    cfg!(any(debug_assertions, feature = "test-hooks")) && *ACCEPT.get_or_init(|| std::env::var("SAYZEN_ACCEPT_INJECTED_KEYS").as_deref() == Ok("1"))
}

/// The timer belongs to the hook thread, including calls made inside its callback.
fn update_timer() {
    let needed = STATE.with(|s| s.borrow().as_ref().is_some_and(|(m, _, start)|
        m.lock().unwrap().needs_timer(start.elapsed().as_millis() as u64)));
    TIMER.with(|timer| unsafe {
        if needed && timer.get() == 0 {
            timer.set(SetTimer(None, 0, 20, None));
            if timer.get() == 0 { let _ = PostThreadMessageW(GetCurrentThreadId(), WM_QUIT, WPARAM(0), LPARAM(0)); }
        } else if !needed && timer.get() != 0 {
            let _ = KillTimer(None, timer.replace(0));
        }
    });
}

unsafe extern "system" fn hook(code: i32, w: WPARAM, l: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 {
        let event = unsafe { &*(l.0 as *const KBDLLHOOKSTRUCT) };
        // On a layout with AltGr (German and French among them), Windows sends a Left Ctrl alongside each Right Alt press, since
        // AltGr is Ctrl+Alt (learn.microsoft.com/windows/powertoys/keyboard-manager). That companion carries scan code
        // 0x21D, where a real Left Ctrl key sends 0x1D (seen in this laptop's low-level trace, docs/windows/
        // performance-timer-webviews.md). It is no key the person pressed: it must neither clear a pending double tap of
        // Right Alt nor count as typing after a held shortcut key, however Windows flags it.
        let altgr_companion = event.vkCode == 0xA2 && event.scanCode == 0x21D;
        if !altgr_companion && (event.flags & LLKHF_INJECTED == KBDLLHOOKSTRUCT_FLAGS(0) || accepts_injected_keys()) {
            let down = matches!(w.0 as u32, WM_KEYDOWN | WM_SYSKEYDOWN);
            if matches!(event.vkCode, 0x0D | 0x1B) {
                use std::sync::atomic::Ordering;
                if !down && ANSWER_HELD.swap(false, Ordering::Relaxed) {
                    return LRESULT(1);
                }
                if CONFIRMATION.load(Ordering::Relaxed) {
                    if down && !ANSWER_HELD.swap(true, Ordering::Relaxed) {
                        if let Some(proxy) = OVERLAY_PROXY.lock().unwrap().as_ref() {
                            let _ = proxy.send_event(super::AppEvent::Emit {
                                surface: Some(crate::engine::Surface::Command),
                                event: if event.vkCode == 0x0D {
                                    "island-confirm"
                                } else {
                                    "island-decline"
                                }
                                .into(),
                                payload: serde_json::Value::Null,
                            });
                        }
                    }
                    return LRESULT(1);
                }
            }
            let swallow = STATE.with(|s| {
                let state = s.borrow();
                let Some((m, tx, start)) = &*state else {
                    return false;
                };
                let o = m.lock().unwrap().event(
                    event.vkCode,
                    down,
                    start.elapsed().as_millis() as u64,
                    false,
                );
                for a in o.actions {
                    let _ = tx.send(a);
                }
                o.swallow
            });
            update_timer();
            if swallow {
                return LRESULT(1);
            }
        }
    }
    unsafe { CallNextHookEx(None, code, w, l) }
}
