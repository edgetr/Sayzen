//! Windows.Graphics.Capture interop, deliberately created only after an attended start.
use crate::engine::{
    annotate::{self, Screen},
    error::CommandError,
    Cancellation,
};
use windows::{
    core::{Interface, Result},
    Graphics::{
        Capture::*,
        DirectX::{Direct3D11::IDirect3DDevice, DirectXPixelFormat},
    },
    Win32::{
        Foundation::*,
        Graphics::{Direct3D::*, Direct3D11::*, Dxgi::IDXGIDevice, Gdi::*},
        System::{
            Com::*,
            WinRT::{Direct3D11::*, Graphics::Capture::IGraphicsCaptureItemInterop},
        },
        UI::WindowsAndMessaging::*,
    },
};
pub fn supported() -> bool {
    unsafe {
        let mut version = windows::Win32::System::SystemInformation::OSVERSIONINFOW {
            dwOSVersionInfoSize: std::mem::size_of::<
                windows::Win32::System::SystemInformation::OSVERSIONINFOW,
            >() as u32,
            ..Default::default()
        };
        windows::Wdk::System::SystemServices::RtlGetVersion(&mut version).is_ok()
            && version.dwBuildNumber >= 19041
            && GraphicsCaptureSession::IsSupported().unwrap_or(false)
    }
}
pub fn open(
    cancel: Cancellation,
    color: [u8; 3],
    began: std::time::Instant,
) -> std::result::Result<Box<dyn Screen>, CommandError> {
    unsafe {
        if !supported()
            || cancel.is_cancelled()
            || super::screen::EXCLUSION_FAILED.load(std::sync::atomic::Ordering::Relaxed)
        {
            return Err(CommandError::invalid("Screen capture unavailable."));
        }
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        let mut point = POINT::default();
        GetCursorPos(&mut point).map_err(error)?;
        let monitor = MonitorFromPoint(point, MONITOR_DEFAULTTOPRIMARY);
        let interop: IGraphicsCaptureItemInterop =
            windows::core::factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>()
                .map_err(error)?;
        let item: GraphicsCaptureItem = interop.CreateForMonitor(monitor).map_err(error)?;
        let mut info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if !GetMonitorInfoW(monitor, &mut info).as_bool() {
            return Err(CommandError::invalid("Display unavailable."));
        }
        open_item(item, info.rcMonitor, cancel, color, began)
            .map(|s| Box::new(s) as Box<dyn Screen>)
            .map_err(error)
    }
}
fn error(e: windows::core::Error) -> CommandError {
    CommandError::invalid(&format!("Screen capture failed: {}", e.code()))
}
pub struct Capture {
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    pool: Direct3D11CaptureFramePool,
    session: GraphicsCaptureSession,
    item: GraphicsCaptureItem,
    width: f64,
    ink: ink::Ink,
}
// D3D device is created without SINGLETHREADED; methods are serialized by the one Screen owner.
unsafe impl Send for Capture {}
unsafe fn open_item(
    item: GraphicsCaptureItem,
    rect: RECT,
    cancel: Cancellation,
    color: [u8; 3],
    began: std::time::Instant,
) -> Result<Capture> {
    let mut device = None;
    let mut context = None;
    D3D11CreateDevice(
        None,
        D3D_DRIVER_TYPE_HARDWARE,
        HMODULE::default(),
        D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        None,
        D3D11_SDK_VERSION,
        Some(&mut device),
        None,
        Some(&mut context),
    )?;
    let device = device.unwrap();
    let context = context.unwrap();
    let dxgi: IDXGIDevice = device.cast()?;
    let rt: IDirect3DDevice = CreateDirect3D11DeviceFromDXGIDevice(&dxgi)?.cast()?;
    let pool = Direct3D11CaptureFramePool::CreateFreeThreaded(
        &rt,
        DirectXPixelFormat::B8G8R8A8UIntNormalized,
        2,
        item.Size()?,
    )?;
    let session = pool.CreateCaptureSession(&item)?;
    session.SetIsCursorCaptureEnabled(true)?;
    // Cancellation is checked immediately before StartCapture. A concurrent stop is checked again afterward.
    if cancel.is_cancelled() {
        pool.Close()?;
        return Err(windows::core::Error::from_hresult(E_ABORT));
    }
    session.StartCapture()?;
    if cancel.is_cancelled() {
        session.Close()?;
        pool.Close()?;
        return Err(windows::core::Error::from_hresult(E_ABORT));
    }
    let ink = ink::Ink::open(rect, cancel, color, began)?;
    Ok(Capture {
        device,
        context,
        pool,
        session,
        item,
        width: (rect.right - rect.left) as f64,
        ink,
    })
}
impl Screen for Capture {
    fn take(&mut self) -> Option<image::RgbaImage> {
        unsafe {
            let mut newest = None;
            while let Ok(frame) = self.pool.TryGetNextFrame() {
                if let Some(old) = newest.replace(frame) {
                    let _: Result<()> = old.Close();
                }
            }
            let frame = newest?;
            let result = (|| -> Result<image::RgbaImage> {
                let surface = frame.Surface()?;
                let access: IDirect3DDxgiInterfaceAccess = surface.cast()?;
                let texture: ID3D11Texture2D = access.GetInterface()?;
                let mut desc = D3D11_TEXTURE2D_DESC::default();
                texture.GetDesc(&mut desc);
                desc.Usage = D3D11_USAGE_STAGING;
                desc.BindFlags = 0;
                desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
                desc.MiscFlags = 0;
                let mut staging = None;
                self.device
                    .CreateTexture2D(&desc, None, Some(&mut staging))?;
                let staging = staging.unwrap();
                self.context.CopyResource(&staging, &texture);
                let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
                self.context
                    .Map(&staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))?;
                let size = frame.ContentSize()?;
                let width = (size.Width.max(0) as u32).min(desc.Width);
                let height = (size.Height.max(0) as u32).min(desc.Height);
                let mut out = image::RgbaImage::new(width, height);
                for y in 0..height {
                    let row = std::slice::from_raw_parts(
                        (mapped.pData as *const u8).add(y as usize * mapped.RowPitch as usize),
                        desc.Width as usize * 4,
                    );
                    for x in 0..width {
                        let i = x as usize * 4;
                        out.put_pixel(x, y, image::Rgba([row[i + 2], row[i + 1], row[i], 255]))
                    }
                }
                self.context.Unmap(&staging, 0);
                Ok(out)
            })();
            let _ = frame.Close();
            result.ok()
        }
    }
    fn display(&self) -> String {
        self.item
            .DisplayName()
            .map(|s| s.to_string())
            .unwrap_or_else(|_| "Display".into())
    }
    fn width(&self) -> f64 {
        self.width
    }
    fn pen(&mut self, on: bool) {
        self.ink.pen(on)
    }
    fn finish(&mut self) -> Vec<annotate::model::Stroke> {
        self.ink.finish()
    }
    fn strokes(&mut self) -> Vec<annotate::model::Stroke> {
        self.ink.take()
    }
}
impl Drop for Capture {
    fn drop(&mut self) {
        let _ = self.session.Close();
        let _ = self.pool.Close();
    }
}
mod ink;
#[cfg(test)]
mod tests;
