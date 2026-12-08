//! Overlay geometry follows OverlayPlacement.swift and ToastSurface.swift. Glass shape reports follow
//! VoiceGlass.swift (pill/words) and IslandGlass. Native events never come from page invoke arguments.
use super::*;
use crate::engine::Platform;
use tao::dpi::{PhysicalPosition, PhysicalSize};
use tao::platform::windows::WindowExtWindows;
use windows::Win32::Foundation::{HWND, POINT, RECT};
use windows::Win32::Graphics::Dwm::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::UI::Accessibility::{HCF_HIGHCONTRASTON, HIGHCONTRASTW};
use windows::Win32::UI::WindowsAndMessaging::*;

#[derive(Default)]
pub(super) struct State {
    snapshots: HashMap<Surface, Value>,
    ready: std::collections::HashSet<Surface>,
    pending: Vec<(Surface, String, Value)>,
    toasts: HashMap<String, Value>,
    command_height: f64,
    leave: Option<String>,
    notice: Option<u64>,
    confirmation: bool,
    marker: (f64, f64, f64),
    monitors: HashMap<Surface, MONITORINFO>,
}
pub fn hwnd(window: &Window) -> HWND {
    HWND(window.hwnd() as _)
}
pub fn high_contrast() -> bool {
    let mut value = HIGHCONTRASTW {
        cbSize: std::mem::size_of::<HIGHCONTRASTW>() as u32,
        ..Default::default()
    };
    unsafe {
        SystemParametersInfoW(
            SPI_GETHIGHCONTRAST,
            value.cbSize,
            Some((&mut value as *mut HIGHCONTRASTW).cast()),
            SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0),
        )
        .is_ok()
            && (value.dwFlags & HCF_HIGHCONTRASTON).0 != 0
    }
}
/// WebCoordinator's external-display contract. Windows has no menu bar; native
/// placement accounts for any reserved strip at the top of the selected monitor.
pub fn external_chrome() -> Value {
    let glass = system_glass();
    json!({"glass": glass["native"], "glassEpoch": 0, "glassLook": glass["look"],
        "islandGlass": true, "islandGlassEpoch": 0, "menuBarHeight": 0,
        "notchWidth": 188, "notchHeight": 0, "agentsExpanded": false, "awake": false})
}
/// https://learn.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwm_systembackdrop_type
pub fn backdrop(window: &Window, dark: bool) -> bool {
    thread_local! { static PAINTED: std::cell::RefCell<HashMap<isize, (bool, bool, bool)>> = Default::default(); }
    let contrast = high_contrast();
    let transparent = platform::transparency_enabled();
    let state = (dark, contrast, transparent);
    let changed = PAINTED.with(|cache| cache.borrow_mut().insert(hwnd(window).0 as isize, state) != Some(state));
    if changed {
        // set_background_color invalidates and erases the parent. Repeating it
        // for every audio snapshot can paint over the transparent child WebView.
        let colour = if contrast {
            let colour = unsafe { GetSysColor(COLOR_WINDOW) };
            ((colour & 255) as u8, ((colour >> 8) & 255) as u8, ((colour >> 16) & 255) as u8, 255)
        } else if dark { (0, 0, 0, 0) } else { (255, 255, 255, 0) };
        window.set_background_color(Some(colour));
    }
    // Match the erase brush to the requested theme before DWM composes Acrylic.
    // A black client brush remains visible through light WebView transparency.
    unsafe {
        let dark_value = i32::from(dark);
        let _ = DwmSetWindowAttribute(hwnd(window), DWMWA_USE_IMMERSIVE_DARK_MODE,
            (&dark_value as *const i32).cast(), 4);
        let kind = if transparent && !contrast {
            DWMSBT_TRANSIENTWINDOW
        } else {
            DWMSBT_NONE
        };
        let applied = DwmSetWindowAttribute(
            hwnd(window),
            DWMWA_SYSTEMBACKDROP_TYPE,
            (&kind as *const DWM_SYSTEMBACKDROP_TYPE).cast(),
            4,
        );
        let corners = DWMWCP_ROUND;
        let _ = DwmSetWindowAttribute(
            hwnd(window),
            DWMWA_WINDOW_CORNER_PREFERENCE,
            (&corners as *const DWM_WINDOW_CORNER_PREFERENCE).cast(),
            4,
        );
        if changed { super::appearance::repaint(hwnd(window)); }
        applied.is_ok() && kind == DWMSBT_TRANSIENTWINDOW
    }
}
pub fn click_through(window: &Window, enabled: bool) {
    unsafe {
        let old = GetWindowLongPtrW(hwnd(window), GWL_EXSTYLE);
        let next = if enabled {
            old | WS_EX_TRANSPARENT.0 as isize
        } else {
            old & !(WS_EX_TRANSPARENT.0 as isize)
        };
        SetWindowLongPtrW(hwnd(window), GWL_EXSTYLE, next);
    }
}
fn client_offset(window: &Window) -> POINT {
    let mut origin = POINT::default();
    let mut frame = RECT::default();
    unsafe {
        if ClientToScreen(hwnd(window), &mut origin).as_bool()
            && GetWindowRect(hwnd(window), &mut frame).is_ok() {
            return POINT { x: origin.x - frame.left, y: origin.y - frame.top };
        }
    }
    POINT::default()
}
pub fn configure(window: &Window, surface: Surface) {
    unsafe {
        let style = GetWindowLongPtrW(hwnd(window), GWL_STYLE);
        SetWindowLongPtrW(
            hwnd(window),
            GWL_STYLE,
            style & !((WS_CAPTION | WS_THICKFRAME).0 as isize),
        );
        let _ = SetWindowPos(
            hwnd(window),
            None,
            0,
            0,
            0,
            0,
            SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE,
        );
        let old = GetWindowLongPtrW(hwnd(window), GWL_EXSTYLE);
        SetWindowLongPtrW(
            hwnd(window),
            GWL_EXSTYLE,
            old | (WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW).0 as isize,
        );
        // https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-setwindowdisplayaffinity
        if SetWindowDisplayAffinity(hwnd(window), WDA_EXCLUDEFROMCAPTURE).is_err() {
            super::screen::EXCLUSION_FAILED.store(true, std::sync::atomic::Ordering::Relaxed);
        }
    }
    click_through(window, surface != Surface::Command);
    let _ = backdrop(window, window.theme() == Theme::Dark);
}
/// Restrict the HWND's paint and input region to the shapes reported by its own page. Windows owns
/// the region on successful SetWindowRgn. No desktop-shaped rectangular Acrylic behind the pill.
fn glass_shapes(window: &Window, args: &Value, names: &[&str]) {
    let scale = window.scale_factor();
    // Page shapes are client-relative; SetWindowRgn is relative to the outer HWND.
    let offset = client_offset(window);
    unsafe {
        let union = CreateRectRgn(0, 0, 0, 0);
        for name in names {
            let shape = &args[*name];
            let values: Option<Vec<f64>> = ["x", "y", "width", "height"]
                .iter()
                .map(|k| shape[*k].as_f64().filter(|n| n.is_finite()))
                .collect();
            let Some(v) = values else { continue };
            if v[2] < 1.0 || v[3] < 1.0 || shape["opacity"].as_f64().unwrap_or(1.0) <= 0.01 {
                continue;
            }
            let radius = shape["radius"]
                .as_f64()
                .filter(|n| n.is_finite())
                .unwrap_or(v[2].min(v[3]) / 2.0)
                .clamp(0.0, 2000.0);
            let region = CreateRoundRectRgn(
                (v[0] * scale) as i32 + offset.x,
                (v[1] * scale) as i32 + offset.y,
                ((v[0] + v[2].min(4000.0)) * scale).ceil() as i32 + offset.x,
                ((v[1] + v[3].min(4000.0)) * scale).ceil() as i32 + offset.y,
                (radius * 2.0 * scale) as i32,
                (radius * 2.0 * scale) as i32,
            );
            CombineRgn(Some(union), Some(region), Some(union), RGN_OR);
            let _ = DeleteObject(region.into());
        }
        if SetWindowRgn(hwnd(window), Some(union), true) == 0 {
            let _ = DeleteObject(union.into());
        }
    }
}
fn monitor() -> MONITORINFO {
    let mut info = MONITORINFO {
        cbSize: std::mem::size_of::<MONITORINFO>() as u32,
        ..Default::default()
    };
    unsafe {
        let m = MonitorFromWindow(GetForegroundWindow(), MONITOR_DEFAULTTOPRIMARY);
        let _ = GetMonitorInfoW(m, &mut info);
    }
    info
}
impl Shell {
    /// Reapply the visible content's glass without replacing it with an unrelated idle snapshot.
    pub(super) fn refresh_overlay_appearance(&mut self) -> bool {
        let snapshots = self.overlays.snapshots.clone();
        let preview = snapshots.values().any(|snapshot| snapshot["turnId"] == "preview");
        for (surface, snapshot) in snapshots { self.apply_snapshot(surface, snapshot); }
        for surface in [Surface::Overlay, Surface::Command, Surface::Toast] {
            if let Some(page) = self.pages.get(&surface) {
                backdrop(&page.window, page.window.theme() == Theme::Dark);
                super::appearance::repaint(hwnd(&page.window));
            }
        }
        preview
    }
    fn place_overlay(&self, surface: Surface, height: f64) {
        let Some(page) = self.pages.get(&surface) else {
            return;
        };
        let info = self
            .overlays
            .monitors
            .get(&surface)
            .copied()
            .unwrap_or_else(monitor);
        let r = info.rcWork;
        let mut dpi_x = 96;
        let mut dpi_y = 96;
        unsafe {
            let _ = windows::Win32::UI::HiDpi::GetDpiForMonitor(
                MonitorFromRect(&info.rcMonitor, MONITOR_DEFAULTTOPRIMARY),
                windows::Win32::UI::HiDpi::MDT_EFFECTIVE_DPI,
                &mut dpi_x,
                &mut dpi_y,
            );
        }
        let scale = dpi_x as f64 / 96.0;
        let (width, height, x, y) = match surface {
            Surface::Overlay => {
                let offset = self.engine.settings()["floating_controls_vertical_offset"]
                    .as_f64()
                    .unwrap_or(0.0);
                let bottom = (r.bottom as f64 - (26.0 + offset) * scale)
                    .clamp(r.top as f64 + 52.0 * scale, r.bottom as f64);
                (
                    640.0 * scale,
                    168.0 * scale,
                    (r.left + r.right) as f64 / 2.0 - 320.0 * scale,
                    bottom - 168.0 * scale,
                )
            }
            Surface::Command => {
                let width = (576.0 * scale).min((r.right - r.left) as f64);
                (
                    width,
                    height.clamp(32.0, 480.0) * scale,
                    (r.left + r.right) as f64 / 2.0 - width / 2.0,
                    r.top as f64,
                )
            }
            Surface::Toast => {
                let width = (552.0 * scale).min((r.right - r.left) as f64 - 32.0 * scale);
                let h = height.clamp(1.0, 600.0) * scale;
                (
                    width,
                    h,
                    r.right as f64 - 16.0 * scale - width,
                    r.bottom as f64 - 16.0 * scale - h,
                )
            }
            _ => return,
        };
        page.window
            .set_inner_size(PhysicalSize::new(width as u32, height as u32));
        let offset = client_offset(&page.window);
        page.window
            .set_outer_position(PhysicalPosition::new(x as i32 - offset.x, y as i32 - offset.y));
    }
    pub(super) fn needs_overlay_tick(&self) -> bool {
        self.pages.get(&Surface::Command).is_some_and(|page| page.window.is_visible())
            && self.overlays.snapshots.get(&Surface::Command).is_some_and(|snapshot| {
                snapshot["phase"] == "idle"
                    && !snapshot["agentPermission"].is_object()
                    && self.overlays.notice.is_none()
            })
    }
    pub(super) fn overlay_tick(&mut self) {
        let Some(page) = self.pages.get(&Surface::Command) else {
            return;
        };
        if !page.window.is_visible() {
            return;
        }
        let Some(mut snapshot) = self.overlays.snapshots.get(&Surface::Command).cloned() else {
            return;
        };
        let passive = snapshot["phase"] == "idle"
            && !snapshot["agentPermission"].is_object()
            && self.overlays.notice.is_none();
        if !passive {
            return;
        }
        let mut pointer = windows::Win32::Foundation::POINT::default();
        unsafe {
            if GetCursorPos(&mut pointer).is_err() {
                return;
            }
        }
        let Ok(origin) = page.window.outer_position() else {
            return;
        };
        let size = page.window.inner_size();
        let scale = page.window.scale_factor();
        let expanded = snapshot["agentsExpanded"] == true;
        let (w, h, t) = self.overlays.marker;
        let x = pointer.x - origin.x;
        let y = pointer.y - origin.y;
        let hover = if expanded {
            x >= 0 && x < size.width as i32 && y >= 0 && y < size.height as i32
        } else {
            (x as f64 - size.width as f64 / 2.0).abs() <= w * scale / 2.0
                && y as f64 >= t * scale
                && y as f64 <= (t + h) * scale
        };
        click_through(&page.window, !hover);
        if hover != expanded {
            snapshot["agentsExpanded"] = hover.into();
            self.apply_snapshot(Surface::Command, snapshot);
        }
    }
    pub(super) fn apply_snapshot(&mut self, surface: Surface, mut snapshot: Value) {
        if !matches!(surface, Surface::Overlay | Surface::Command) {
            return;
        }
        let native = backdrop(&self.pages[&surface].window, snapshot["theme"] != "light");
        // Acrylic supplies blur, but unlike AppKit it does not supply Sayzen's
        // accent paper. Keep the island's shared page fill and rim over it.
        // islandGlass still reports geometry for native clipping independently.
        snapshot["glass"] = (native && surface != Surface::Command).into();
        snapshot["islandGlass"] = true.into();
        snapshot["glassLook"] = system_glass()["look"].clone();
        snapshot["menuBarHeight"] = 0.into();
        snapshot["notchHeight"] = 0.into();
        snapshot["notchWidth"] = 188.into();
        let phase = snapshot["phase"].as_str().unwrap_or("idle");
        let capturing = snapshot["voice"]["capturing"] == true || phase == "listening";
        let busy = matches!(
            phase,
            "listening" | "transcribing" | "thinking" | "preparing"
        );
        self.platform
            .set_overlay_busy(busy || snapshot["annotate"].is_object() || snapshot["meeting"].is_object()
                || snapshot["conversation"].is_object());
        let show = if surface == Surface::Overlay {
            (capturing
                || phase == "transcribing"
                || (snapshot["mode"] == "dictation" && phase == "thinking"))
                && snapshot["modelPreparing"] != true
                && (snapshot["mode"] != "command"
                    || capturing && snapshot["recordingInIsland"] != true)
        } else {
            (snapshot["mode"] == "command"
                && phase != "idle"
                && snapshot["modelPreparing"] != true
                && (!matches!(phase, "preparing" | "listening")
                    || snapshot["recordingInIsland"] == true))
                || snapshot["agentPermission"].is_object()
                || snapshot["annotate"].is_object() || snapshot["meeting"].is_object()
                || snapshot["conversation"].is_object()
                || snapshot["agentsWorking"]
                    .as_array()
                    .is_some_and(|a| !a.is_empty())
                || snapshot["assistantTasks"]
                    .as_array()
                    .is_some_and(|a| !a.is_empty())
        };
        self.overlays.snapshots.insert(surface, snapshot.clone());
        if !self.overlays.ready.contains(&surface) {
            return;
        }
        self.evaluate(
            surface,
            &format!("window.SayzenOverlayAdapter?.apply({snapshot})"),
        );
        if show {
            if !self.pages[&surface].window.is_visible() {
                self.overlays.monitors.insert(surface, monitor());
            }
            self.overlays.leave = None;
            self.place_overlay(surface, self.overlays.command_height.max(32.0));
            if let Some(page) = self.pages.get(&surface) {
                page.set_visible(true);
            }
        } else if surface == Surface::Command
            && self.pages[&surface].window.is_visible()
            && self.overlays.notice.is_none()
        {
            let id = uuid::Uuid::new_v4().to_string();
            self.overlays.leave = Some(id.clone());
            self.evaluate(
                surface,
                &format!("window.SayzenOverlayAdapter?.leave({})", json!(id)),
            );
        } else if surface == Surface::Overlay {
            self.pages[&surface].set_visible(false);
        }
    }
    pub(super) fn overlay_event(&mut self, surface: Option<Surface>, event: &str, payload: &Value) {
        let dictation = self
            .overlays
            .snapshots
            .get(&Surface::Overlay)
            .is_none_or(|s| s["mode"] != "command");
        let kind = match event {
            "text-copied" => Some("copied"),
            "recording-start-blocked" if payload["reason"] == "processing_in_progress" => {
                Some("still_working")
            }
            "transcription-no-speech" if dictation => Some("no_speech"),
            "correction-learning:learned" => Some("learned"),
            "transcription-error" if dictation && payload["code"] != "too_short" => {
                Some("dictation_failed")
            }
            _ => None,
        };
        if let Some(kind) = kind {
            let actions = if kind == "learned" {
                json!(["undo"])
            } else {
                json!([])
            };
            let id = if kind == "learned" {
                format!("learned-{}", payload["learnedId"].as_str().unwrap_or(""))
            } else {
                kind.into()
            };
            self.platform.emit(Some(Surface::Toast),"toast-show",json!({"id":id,"kind":kind,"variant":if kind=="dictation_failed"{"error"}else{"info"},"data":payload,"actions":actions,"durationMs":if kind=="learned"{8000}else{5000}}));
        }
        if event == "settings-changed" {
            self.platform.emit(Some(Surface::Toast),"toast-theme",json!({"theme":self.engine.resolved_theme(),"accent":payload["accent"],"glass":system_glass()["look"]}));
        }
        let target = if event.starts_with("island-") || event == "command-tool-approval-requested" {
            Some(Surface::Command)
        } else if event.starts_with("toast-") {
            Some(Surface::Toast)
        } else {
            surface
        };
        if let Some(target) = target {
            if !self.overlays.ready.contains(&target)
                && (event.starts_with("island-")
                    || event == "toast-show"
                    || event == "command-tool-approval-requested")
            {
                if self.overlays.pending.len() < 64 {
                    self.overlays
                        .pending
                        .push((target, event.into(), payload.clone()));
                }
            }
            if event == "command-tool-approval-requested" {
                self.place_overlay(target, 480.0);
                self.pages[&target].set_visible(true);
            }
            if event == "toast-show" {
                if let Some(id) = payload["id"].as_str() {
                    self.overlays.toasts.insert(id.into(), payload.clone());
                }
                self.place_overlay(target, 120.0);
                self.pages[&target].set_visible(true);
            }
            if matches!(event, "island-notice-dismiss" | "island-notice-continue") {
                self.overlays.notice = None;
                if event == "island-notice-dismiss" { self.pages[&target].set_visible(false); }
            }
            if event == "island-notice-show" {
                self.overlays.notice = payload["notice"]["id"].as_u64();
            }
        }
    }
    pub(super) fn overlay_command(
        &mut self,
        surface: Surface,
        command: &str,
        args: &Value,
    ) -> Option<Result<Value, Value>> {
        let forbidden = || {
            Err(crate::engine::error::CommandError::forbidden(
                "This command belongs to another surface.",
            )
            .payload())
        };
        if surface == Surface::Toast
            && !matches!(
                command,
                "get_settings"
                    | "mark_toast_webview_ready"
                    | "resize_toast_overlay"
                    | "hide_toast_overlay"
                    | "toast_action"
                    | "toast_dismissed"
            )
        {
            return Some(forbidden());
        }
        let expected = match command {
            "voice_glass" | "mark_overlay_webview_ready" => Some(Surface::Overlay),
            "island_glass"
            | "resize_command_modal"
            | "island_marker"
            | "island_notice_ready"
            | "island_notice_ended"
            | "command_island_left"
            | "set_island_confirmation"
            | "mark_command_modal_webview_ready" => Some(Surface::Command),
            "mark_toast_webview_ready"
            | "resize_toast_overlay"
            | "hide_toast_overlay"
            | "toast_action"
            | "toast_dismissed" => Some(Surface::Toast),
            _ => None,
        };
        if expected.is_some_and(|s| s != surface)
            || matches!(
                command,
                "island-confirm"
                    | "island-decline"
                    | "island-notice-show"
                    | "island-notice-leave"
                    | "island-notice-dismiss"
                    | "island-notice-continue"
            )
        {
            return Some(forbidden());
        }
        let value = match command {
            "cancel_recording" | "close_command_modal" | "hide_command_modal"
                if self
                    .overlays
                    .snapshots
                    .values()
                    .any(|s| s["turnId"] == "preview") =>
            {
                for target in [Surface::Overlay, Surface::Command] {
                    self.pages[&target].set_visible(false);
                }
                self.overlays.snapshots.clear();
                self.platform.set_overlay_busy(false);
                Value::Null
            }
            "close_command_modal" | "hide_command_modal" if self.overlays.notice.is_some() => {
                crate::engine::assistant::leave_notice(&self.engine);
                Value::Null
            }
            "voice_glass" | "island_glass" => {
                glass_shapes(
                    &self.pages[&surface].window,
                    args,
                    if surface == Surface::Overlay {
                        &["pill", "words"]
                    } else {
                        &["island"]
                    },
                );
                Value::Null
            }
            "mark_overlay_webview_ready"
            | "mark_command_modal_webview_ready"
            | "mark_toast_webview_ready" => {
                self.overlays.ready.insert(surface);
                if surface == Surface::Command {
                    self.engine.publish_island();
                }
                if let Some(snapshot) = self.overlays.snapshots.get(&surface).cloned() {
                    self.apply_snapshot(surface, snapshot);
                }
                let pending = std::mem::take(&mut self.overlays.pending);
                for (target, event, payload) in pending {
                    if target == surface {
                        self.evaluate(
                            target,
                            &format!("window.__sayzenEmit?.({},{})", json!(event), payload),
                        );
                    } else {
                        self.overlays.pending.push((target, event, payload));
                    }
                }
                self.evaluate(Surface::Toast,&format!("window.__sayzenEmit?.('toast-theme',{})",json!({"theme":self.engine.resolved_theme(),"accent":self.engine.settings()["accent"],"glass":system_glass()["look"]})));
                Value::Null
            }
            "resize_command_modal" => {
                let height = args["height"].as_f64().unwrap_or(480.0);
                let id = args["noticeId"].as_u64();
                if id.is_some()
                    && !self
                        .engine
                        .assistant
                        .notices
                        .lock()
                        .unwrap()
                        .resize(id.unwrap(), height)
                {
                    return Some(Ok(Value::Null));
                }
                if id.is_some() || self.overlays.notice.is_none() {
                    self.overlays.command_height = height.clamp(32.0, 480.0);
                    self.place_overlay(surface, self.overlays.command_height);
                }
                Value::Null
            }
            "set_island_confirmation" => {
                self.overlays.confirmation = args["active"] == true;
                super::hotkeys::confirmation(self.overlays.confirmation);
                Value::Null
            }
            "island_marker" => {
                let w = args["width"].as_f64().unwrap_or(0.0);
                let h = args["height"].as_f64().unwrap_or(0.0);
                let t = args["top"].as_f64().unwrap_or(0.0);
                if w.is_finite() && h.is_finite() && t.is_finite() && w > 0.0 && h > 0.0 {
                    self.overlays.marker = (w.min(1000.0), h.min(200.0), t.clamp(0.0, 120.0));
                }
                Value::Null
            }
            "command_island_left" => {
                if args["leaveId"].as_str() == self.overlays.leave.as_deref()
                    && self.overlays.leave.is_some()
                {
                    self.pages[&surface].set_visible(false);
                    self.overlays.leave = None;
                }
                Value::Null
            }
            "island_notice_ready" => {
                let h = args["height"].as_f64().unwrap_or(0.0);
                let accepted = self
                    .engine
                    .assistant
                    .notices
                    .lock()
                    .unwrap()
                    .ready(args["id"].as_u64().unwrap_or(0), h);
                if accepted {
                    self.place_overlay(surface, h);
                    self.pages[&surface].set_visible(true);
                }
                json!(accepted)
            }
            "island_notice_ended" => {
                let next = self
                    .engine
                    .assistant
                    .notices
                    .lock()
                    .unwrap()
                    .ended(args["id"].as_u64().unwrap_or(0));
                if args["id"].as_u64() == self.overlays.notice {
                    self.overlays.notice = None;
                    self.pages[&surface].set_visible(false);
                }
                self.engine.publish_island();
                if let Some(next) = next {
                    self.platform
                        .emit(Some(surface), "island-notice-show", next);
                }
                Value::Null
            }
            "resize_toast_overlay" => {
                self.place_overlay(surface, args["height"].as_f64().unwrap_or(120.0));
                click_through(&self.pages[&surface].window, false);
                Value::Null
            }
            "hide_toast_overlay" => {
                self.pages[&surface].set_visible(false);
                click_through(&self.pages[&surface].window, true);
                Value::Null
            }
            "toast_action" | "toast_dismissed" => {
                if let Some(id) = args["id"].as_str() {
                    if command == "toast_action" {
                        let action = args["action"].as_str().unwrap_or("");
                        if !self
                            .overlays
                            .toasts
                            .get(id)
                            .and_then(|n| n["actions"].as_array())
                            .is_some_and(|a| a.contains(&json!(action)))
                        {
                            return Some(forbidden());
                        }
                        match action {
                            "undo" => {
                                if let Some(learned) = self
                                    .overlays
                                    .toasts
                                    .get(id)
                                    .and_then(|n| n["data"]["learnedId"].as_str())
                                {
                                    self.engine
                                        .library
                                        .undo_learned_correction(&self.engine, learned);
                                }
                            }
                            "open_home" => self.show_main(),
                            "open_settings" => {
                                let screen = self
                                    .overlays
                                    .toasts
                                    .get(id)
                                    .and_then(|n| n["data"]["screen"].as_str())
                                    .unwrap_or("settings");
                                self.engine.request_open_screen(screen);
                                self.show_main();
                            }
                            "open_system_settings" => {
                                let _ = platform::open_url("ms-settings:privacy-microphone");
                            }
                            _ => {}
                        }
                    }
                    self.overlays.toasts.remove(id);
                }
                Value::Null
            }
            "sayzen_preview_capture" if cfg!(any(debug_assertions, feature = "test-hooks")) && surface == Surface::Main => {
                let target = match args["surface"].as_str() {
                    Some("overlay") => Surface::Overlay,
                    Some("command") => Surface::Command,
                    Some("toast") => Surface::Toast,
                    _ => return Some(forbidden()),
                };
                let affinity = if args["enabled"] == true {
                    WDA_NONE
                } else {
                    WDA_EXCLUDEFROMCAPTURE
                };
                let ok = unsafe {
                    SetWindowDisplayAffinity(hwnd(&self.pages[&target].window), affinity).is_ok()
                };
                json!(ok)
            }
            "sayzen_preview_toast" if cfg!(any(debug_assertions, feature = "test-hooks")) && surface == Surface::Main => {
                self.platform.emit(Some(Surface::Toast),"toast-show",json!({"id":"preview","kind":"copied","variant":"info","data":{},"actions":[],"durationMs":60000}));
                Value::Null
            }
            "sayzen_test_real_approval" if cfg!(feature = "test-hooks") && surface == Surface::Main => {
                let engine = self.engine.clone();
                self.runtime.spawn(async move {
                    let result = engine.tools.authorize_agent_task(&engine, &json!({"text":"Performance approval; no agent is launched"}), None, uuid::Uuid::new_v4(), None).await;
                    engine.platform.emit(Some(Surface::Main), "performance-approval-completed", json!({"allowed": result.is_ok()}));
                });
                Value::Null
            }
            "sayzen_preview_notice" if cfg!(feature = "test-hooks") && surface == Surface::Main => {
                let mut notices = self.engine.assistant.notices.lock().unwrap();
                notices.submit(json!({"taskId":"performance-probe","agent":"sayzen","outcome":"finished","line":"Performance notice","answer":"Performance notice"}));
                if let Some(payload) = notices.availability(true, false) {
                    self.platform.emit(Some(Surface::Command), "island-notice-show", payload);
                }
                Value::Null
            }
            "sayzen_preview_approval" if cfg!(feature = "test-hooks") && surface == Surface::Main => {
                self.platform.emit(Some(Surface::Command), "command-tool-approval-requested", json!({"requestId":"performance-probe","toolTitle":"Performance approval","toolName":"performance_probe","serverName":"Sayzen","arguments":{"text":"Performance argument"},"timeoutMs":60000}));
                Value::Null
            }
            "sayzen_preview_overlay" | "sayzen_preview_notch" => {
                let target = if command == "sayzen_preview_overlay" {
                    Surface::Overlay
                } else {
                    Surface::Command
                };
                self.apply_snapshot(target,json!({"mode":if target==Surface::Overlay{"dictation"}else{"command"},"phase":if target==Surface::Overlay{"listening"}else{"answer"},"theme":args["theme"].as_str().unwrap_or(self.engine.resolved_theme()),"accent":"graphite","turnId":"preview","answer":"Your answers appear here as they arrive.","liveTranscript":"Your words, as you speak","liveWords":true,"audioLevel":0.3}));
                Value::Null
            }
            _ => return None,
        };
        Some(Ok(value))
    }
}
