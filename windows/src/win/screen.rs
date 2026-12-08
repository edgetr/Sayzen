//! One ephemeral PNG of the foreground monitor. Caller must check Commands' screen-context setting
//! before calling; no image is persisted here. ScreenContext.swift caps the long side at 1568.
//! GDI capture recipe: https://learn.microsoft.com/windows/win32/gdi/capturing-an-image
//! Overlay HWNDs use WDA_EXCLUDEFROMCAPTURE; fail closed if exclusion was not installed.
use std::sync::atomic::{AtomicBool, Ordering};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::UI::WindowsAndMessaging::GetForegroundWindow;
pub(super) static EXCLUSION_FAILED: AtomicBool = AtomicBool::new(false);
/// PNG bytes, in memory for one Commands turn only. Never call this for unattended work.
pub fn capture_foreground_monitor() -> Option<Vec<u8>> {
    if EXCLUSION_FAILED.load(Ordering::Relaxed) {
        return None;
    }
    unsafe {
        let mut monitor = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if !GetMonitorInfoW(
            MonitorFromWindow(GetForegroundWindow(), MONITOR_DEFAULTTOPRIMARY),
            &mut monitor,
        )
        .as_bool()
        {
            return None;
        }
        let r = monitor.rcMonitor;
        let source_width = r.right - r.left;
        let source_height = r.bottom - r.top;
        if source_width <= 0 || source_height <= 0 {
            return None;
        }
        let fit = (1568.0 / source_width.max(source_height) as f64).min(1.0);
        let width = (source_width as f64 * fit).round() as i32;
        let height = (source_height as f64 * fit).round() as i32;
        let screen = GetDC(None);
        if screen.is_invalid() {
            return None;
        }
        let dc = CreateCompatibleDC(Some(screen));
        if dc.is_invalid() {
            ReleaseDC(None, screen);
            return None;
        }
        let bitmap = CreateCompatibleBitmap(screen, width, height);
        if bitmap.is_invalid() {
            let _ = DeleteDC(dc);
            ReleaseDC(None, screen);
            return None;
        }
        let previous = SelectObject(dc, bitmap.into());
        SetStretchBltMode(dc, HALFTONE);
        let copied = StretchBlt(
            dc,
            0,
            0,
            width,
            height,
            Some(screen),
            r.left,
            r.top,
            source_width,
            source_height,
            SRCCOPY,
        )
        .as_bool();
        SelectObject(dc, previous);
        let mut pixels = vec![0u8; width as usize * height as usize * 4];
        let mut info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: width,
                biHeight: -height,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        let read = copied
            && GetDIBits(
                dc,
                bitmap,
                0,
                height as u32,
                Some(pixels.as_mut_ptr().cast()),
                &mut info,
                DIB_RGB_COLORS,
            ) == height;
        let _ = DeleteObject(bitmap.into());
        let _ = DeleteDC(dc);
        ReleaseDC(None, screen);
        if !read {
            return None;
        }
        for pixel in pixels.chunks_exact_mut(4) {
            pixel.swap(0, 2);
            pixel[3] = 255;
        }
        let mut bytes = Vec::new();
        {
            let mut encoder = png::Encoder::new(&mut bytes, width as u32, height as u32);
            encoder.set_color(png::ColorType::Rgba);
            encoder.set_depth(png::BitDepth::Eight);
            encoder
                .write_header()
                .ok()?
                .write_image_data(&pixels)
                .ok()?;
        }
        Some(bytes)
    }
}

/// The picture a spoken Commands question sends (`ScreenPicture`): the capture above as PNG, a thumbnail at most 320
/// pixels on its long side for the island and History (the Mac's `ImageContext` size), and the picture's digest as its
/// identity. Over 5 MB it is left out, as the Mac leaves out a picture over that limit.
pub fn picture(app_name: Option<String>, window_title: Option<String>) -> Option<crate::engine::recording::ScreenPicture> {
    use base64::Engine as _;
    use sha2::{Digest, Sha256};
    let png_bytes = capture_foreground_monitor()?;
    if png_bytes.len() > 5_000_000 { return None; }
    let thumbnail = thumbnail(&png_bytes, 320)?;
    let encode = |bytes: &[u8]| base64::engine::general_purpose::STANDARD.encode(bytes);
    let identity = Sha256::digest(&png_bytes).iter().map(|byte| format!("{byte:02x}")).collect();
    Some(crate::engine::recording::ScreenPicture {
        media_type: "image/png".into(),
        data: encode(&png_bytes),
        thumbnail: format!("data:image/png;base64,{}", encode(&thumbnail)),
        identity,
        app_name,
        window_title,
    })
}

/// Averages blocks of pixels down to `long_side`, then encodes the result as PNG.
fn thumbnail(png_bytes: &[u8], long_side: u32) -> Option<Vec<u8>> {
    let mut reader = png::Decoder::new(std::io::Cursor::new(png_bytes)).read_info().ok()?;
    let mut pixels = vec![0; reader.output_buffer_size()];
    let info = reader.next_frame(&mut pixels).ok()?;
    if info.color_type != png::ColorType::Rgba || info.bit_depth != png::BitDepth::Eight { return None; }
    let (width, height) = (info.width, info.height);
    let scale = (long_side as f64 / width.max(height) as f64).min(1.0);
    let (out_width, out_height) = (((width as f64 * scale).round() as u32).max(1), ((height as f64 * scale).round() as u32).max(1));
    let mut out = vec![0u8; (out_width * out_height * 4) as usize];
    for y in 0..out_height {
        let (top, bottom) = (y * height / out_height, ((y + 1) * height / out_height).max(y * height / out_height + 1));
        for x in 0..out_width {
            let (left, right) = (x * width / out_width, ((x + 1) * width / out_width).max(x * width / out_width + 1));
            let mut sum = [0u32; 4];
            for sy in top..bottom.min(height) {
                for sx in left..right.min(width) {
                    let at = ((sy * width + sx) * 4) as usize;
                    for channel in 0..4 { sum[channel] += pixels[at + channel] as u32; }
                }
            }
            let count = ((bottom.min(height) - top) * (right.min(width) - left)).max(1);
            let at = ((y * out_width + x) * 4) as usize;
            for channel in 0..4 { out[at + channel] = (sum[channel] / count) as u8; }
        }
    }
    let mut bytes = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut bytes, out_width, out_height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        encoder.write_header().ok()?.write_image_data(&out).ok()?;
    }
    Some(bytes)
}
