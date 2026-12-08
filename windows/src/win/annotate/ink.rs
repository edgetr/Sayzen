//! An owned, nonactivating layered ink window. Its thread owns the HWND and all GDI resources.
use super::*;
use annotate::model::{Point, Stroke};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};
use windows::core::{w, Result, BOOL};
use windows::Win32::UI::Input::KeyboardAndMouse::{GetAsyncKeyState, VK_LBUTTON};
pub struct Ink {
    pen: Arc<AtomicBool>,
    stop: Arc<AtomicBool>,
    strokes: Arc<Mutex<Vec<Stroke>>>,
    thread: Option<std::thread::JoinHandle<()>>,
}
impl Ink {
    pub fn open(
        rect: RECT,
        cancel: Cancellation,
        color: [u8; 3],
        began: std::time::Instant,
    ) -> Result<Self> {
        let pen = Arc::new(AtomicBool::new(false));
        let stop = Arc::new(AtomicBool::new(false));
        let strokes = Arc::new(Mutex::new(vec![]));
        let (p, s, out) = (pen.clone(), stop.clone(), strokes.clone());
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let thread = std::thread::spawn(move || unsafe {
            let class = w!("SayzenAnnotationInk");
            let wc = WNDCLASSW {
                lpfnWndProc: Some(proc),
                lpszClassName: class,
                ..Default::default()
            };
            RegisterClassW(&wc);
            let hwnd = CreateWindowExW(
                WS_EX_LAYERED
                    | WS_EX_TRANSPARENT
                    | WS_EX_TOPMOST
                    | WS_EX_TOOLWINDOW
                    | WS_EX_NOACTIVATE,
                class,
                w!("Sayzen annotation ink"),
                WS_POPUP,
                rect.left,
                rect.top,
                rect.right - rect.left,
                rect.bottom - rect.top,
                None,
                None,
                None,
                None,
            );
            let Ok(hwnd) = hwnd else {
                let _ = tx.send(Err(windows::core::Error::from_thread()));
                return;
            };
            if let Err(e) = SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE) {
                let _ = tx.send(Err(e));
                let _ = DestroyWindow(hwnd);
                return;
            }
            let _ = tx.send(Ok(()));
            let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            let width = (rect.right - rect.left) as u32;
            let height = (rect.bottom - rect.top) as u32;
            let mut image = image::RgbaImage::new(width, height);
            let mut layer = image::RgbaImage::new(width, height);
            let Ok(mut painter) = Painter::new(width, height) else {
                let _ = DestroyWindow(hwnd);
                return;
            };
            let full = RECT {
                left: 0,
                top: 0,
                right: width as i32,
                bottom: height as i32,
            };
            let mut previous_dirty = RECT::default();
            let mut repaint = true;
            let mut last_paint = std::time::Instant::now();
            let mut current: Option<Stroke> = None;
            let mut drawn: Vec<Stroke> = vec![];
            let mut previous_pen = false;
            while !s.load(Ordering::SeqCst) && !cancel.is_cancelled() {
                let mut msg = MSG::default();
                while PeekMessageW(&mut msg, None, 0, 0, PM_REMOVE).as_bool() {
                    let _ = TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }
                let mut point = POINT::default();
                let _ = GetCursorPos(&mut point);
                let on = p.load(Ordering::SeqCst) && !own_ui(point, hwnd);
                let toggled = on != previous_pen;
                if toggled {
                    repaint = true;
                    let style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
                    SetWindowLongPtrW(
                        hwnd,
                        GWL_EXSTYLE,
                        if on {
                            style & !(WS_EX_TRANSPARENT.0 as isize)
                        } else {
                            style | WS_EX_TRANSPARENT.0 as isize
                        },
                    );
                    previous_pen = on
                }
                let now = began.elapsed().as_secs_f64();
                let down = on && GetAsyncKeyState(VK_LBUTTON.0 as i32) < 0;
                if down && !own_ui(point, hwnd) {
                    let stroke = current.get_or_insert_with(|| Stroke { points: vec![] });
                    if stroke.points.last().is_none_or(|last| {
                        (last.x * width as f64 - (point.x - rect.left) as f64).abs() > 0.5
                            || (last.y * height as f64 - (point.y - rect.top) as f64).abs() > 0.5
                    }) {
                        repaint = true;
                        stroke.points.push(Point {
                            x: ((point.x - rect.left) as f64 / (rect.right - rect.left) as f64)
                                .clamp(0., 1.),
                            y: ((point.y - rect.top) as f64 / (rect.bottom - rect.top) as f64)
                                .clamp(0., 1.),
                            t: now,
                        });
                    }
                } else if let Some(stroke) = current.take() {
                    repaint = true;
                    out.lock().unwrap().push(stroke.clone());
                    drawn.push(stroke)
                }
                if toggled
                    || (last_paint.elapsed().as_millis() >= 30 && (repaint || !drawn.is_empty()))
                {
                    let mut bounds = RECT::default();
                    for stroke in drawn.iter().chain(current.iter()) {
                        for point in &stroke.points {
                            let x = (point.x * width as f64) as i32;
                            let y = (point.y * height as f64) as i32;
                            union(
                                &mut bounds,
                                RECT {
                                    left: x - 5,
                                    top: y - 5,
                                    right: x + 6,
                                    bottom: y + 6,
                                },
                            );
                        }
                    }
                    let mut dirty = previous_dirty;
                    union(&mut dirty, bounds);
                    if toggled {
                        dirty = full;
                    }
                    dirty.left = dirty.left.max(0);
                    dirty.top = dirty.top.max(0);
                    dirty.right = dirty.right.min(width as i32);
                    dirty.bottom = dirty.bottom.min(height as i32);
                    drawn.retain(|st| st.opacity(now) > 0.);
                    for y in dirty.top..dirty.bottom {
                        for x in dirty.left..dirty.right {
                            image.put_pixel(
                                x as u32,
                                y as u32,
                                image::Rgba([0, 0, 0, if on { 1 } else { 0 }]),
                            );
                        }
                    }
                    for stroke in drawn.iter().chain(current.iter()) {
                        for y in dirty.top..dirty.bottom {
                            for x in dirty.left..dirty.right {
                                layer.put_pixel(x as u32, y as u32, image::Rgba([0, 0, 0, 0]));
                            }
                        }
                        annotate::pictures::composite(
                            &mut layer,
                            std::slice::from_ref(stroke),
                            color,
                            width as f64,
                        );
                        let opacity = if current.as_ref().is_some_and(|c| std::ptr::eq(c, stroke)) {
                            1.
                        } else {
                            stroke.opacity(now)
                        };
                        for y in dirty.top..dirty.bottom {
                            for x in dirty.left..dirty.right {
                                let pixel = layer.get_pixel(x as u32, y as u32);
                                if pixel[3] > 0 {
                                    let mut pixel = *pixel;
                                    pixel[3] = (pixel[3] as f64 * opacity) as u8;
                                    image.put_pixel(x as u32, y as u32, pixel);
                                }
                            }
                        }
                    }
                    if dirty.right > dirty.left && dirty.bottom > dirty.top {
                        let _ = painter.paint(hwnd, &rect, &image, dirty);
                    }
                    previous_dirty = if drawn.is_empty() && current.is_none() {
                        RECT::default()
                    } else {
                        bounds
                    };
                    repaint = false;
                    last_paint = std::time::Instant::now();
                }
                std::thread::sleep(std::time::Duration::from_millis(8));
            }
            if let Some(stroke) = current.take() {
                out.lock().unwrap().push(stroke);
            }
            let _ = DestroyWindow(hwnd);
        });
        rx.recv()
            .map_err(|_| windows::core::Error::from_hresult(E_ABORT))??;
        Ok(Self {
            pen,
            stop,
            strokes,
            thread: Some(thread),
        })
    }
    pub fn finish(&mut self) -> Vec<Stroke> {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
        self.take()
    }
    pub fn pen(&self, on: bool) {
        self.pen.store(on, Ordering::SeqCst)
    }
    pub fn take(&self) -> Vec<Stroke> {
        std::mem::take(&mut *self.strokes.lock().unwrap())
    }
}
impl Drop for Ink {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}
unsafe extern "system" fn proc(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    if msg == WM_MOUSEACTIVATE {
        return LRESULT(MA_NOACTIVATE as isize);
    }
    if msg == WM_NCHITTEST {
        let point = POINT {
            x: (l.0 as u16 as i16) as i32,
            y: ((l.0 >> 16) as u16 as i16) as i32,
        };
        if own_ui(point, hwnd) {
            return LRESULT(HTTRANSPARENT as isize);
        }
    }
    DefWindowProcW(hwnd, msg, w, l)
}
fn union(a: &mut RECT, b: RECT) {
    if b.right <= b.left || b.bottom <= b.top {
        return;
    }
    if a.right <= a.left || a.bottom <= a.top {
        *a = b;
    } else {
        a.left = a.left.min(b.left);
        a.top = a.top.min(b.top);
        a.right = a.right.max(b.right);
        a.bottom = a.bottom.max(b.bottom);
    }
}
struct Painter {
    screen: HDC,
    dc: HDC,
    bitmap: HBITMAP,
    old: HGDIOBJ,
    bits: *mut u8,
    width: u32,
}
impl Painter {
    unsafe fn new(width: u32, height: u32) -> Result<Self> {
        let screen = GetDC(None);
        let dc = CreateCompatibleDC(Some(screen));
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: width as i32,
                biHeight: -(height as i32),
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        let mut bits = std::ptr::null_mut();
        let bitmap = match CreateDIBSection(Some(dc), &info, DIB_RGB_COLORS, &mut bits, None, 0) {
            Ok(b) => b,
            Err(e) => {
                let _ = DeleteDC(dc);
                ReleaseDC(None, screen);
                return Err(e);
            }
        };
        let old = SelectObject(dc, bitmap.into());
        Ok(Self {
            screen,
            dc,
            bitmap,
            old,
            bits: bits as *mut u8,
            width,
        })
    }
    unsafe fn paint(
        &mut self,
        hwnd: HWND,
        rect: &RECT,
        image: &image::RgbaImage,
        dirty: RECT,
    ) -> Result<()> {
        for y in dirty.top..dirty.bottom {
            for x in dirty.left..dirty.right {
                let src = image.get_pixel(x as u32, y as u32);
                let a = src[3] as u16;
                let dst = std::slice::from_raw_parts_mut(
                    self.bits
                        .add((y as usize * self.width as usize + x as usize) * 4),
                    4,
                );
                dst.copy_from_slice(&[
                    ((src[2] as u16 * a) / 255) as u8,
                    ((src[1] as u16 * a) / 255) as u8,
                    ((src[0] as u16 * a) / 255) as u8,
                    src[3],
                ]);
            }
        }
        let dest = POINT {
            x: rect.left,
            y: rect.top,
        };
        let source = POINT::default();
        let size = SIZE {
            cx: image.width() as i32,
            cy: image.height() as i32,
        };
        let blend = BLENDFUNCTION {
            BlendOp: AC_SRC_OVER as u8,
            SourceConstantAlpha: 255,
            AlphaFormat: AC_SRC_ALPHA as u8,
            ..Default::default()
        };
        UpdateLayeredWindowIndirect(
            hwnd,
            &UPDATELAYEREDWINDOWINFO {
                cbSize: std::mem::size_of::<UPDATELAYEREDWINDOWINFO>() as u32,
                hdcDst: self.screen,
                pptDst: &dest,
                psize: &size,
                hdcSrc: self.dc,
                pptSrc: &source,
                pblend: &blend,
                dwFlags: ULW_ALPHA,
                prcDirty: &dirty,
                ..Default::default()
            },
        )
        .ok()
    }
}
impl Drop for Painter {
    fn drop(&mut self) {
        unsafe {
            SelectObject(self.dc, self.old);
            let _ = DeleteObject(self.bitmap.into());
            let _ = DeleteDC(self.dc);
            ReleaseDC(None, self.screen);
        }
    }
}

pub(super) unsafe fn own_ui(point: POINT, ink: HWND) -> bool {
    struct Check {
        point: POINT,
        ink: HWND,
        found: bool,
    }
    unsafe extern "system" fn visit(hwnd: HWND, data: LPARAM) -> BOOL {
        let c = &mut *(data.0 as *mut Check);
        if hwnd != c.ink && IsWindowVisible(hwnd).as_bool() {
            let mut pid = 0;
            GetWindowThreadProcessId(hwnd, Some(&mut pid));
            {
                let mut rect = RECT::default();
                if GetWindowRect(hwnd, &mut rect).is_ok()
                    && c.point.x >= rect.left
                    && c.point.x < rect.right
                    && c.point.y >= rect.top
                    && c.point.y < rect.bottom
                {
                    c.found = pid == std::process::id();
                    return BOOL(0);
                }
            }
        }
        BOOL(1)
    }
    let mut check = Check {
        point,
        ink,
        found: false,
    };
    let _ = EnumWindows(Some(visit), LPARAM((&mut check as *mut Check) as isize));
    check.found
}
