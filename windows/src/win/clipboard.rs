//! A message-only listener: no polling and no initial capture of pre-launch contents.
use crate::engine::clipboard::{History, Item, private};
use crate::engine::recording::ScreenPicture;
use std::{collections::HashMap, sync::{LazyLock, Mutex, Once}};
use windows::{core::{w, HSTRING}, Win32::{Foundation::*, System::{DataExchange::*, Memory::*}, UI::{WindowsAndMessaging::*, Shell::DragQueryFileW}}};
static HISTORY: LazyLock<Mutex<History>> = LazyLock::new(Default::default);
static START: Once = Once::new();
unsafe fn bytes(format: u32, limit: usize) -> Option<Vec<u8>> {
    let h = HGLOBAL(unsafe { GetClipboardData(format).ok()? }.0);
    let size = unsafe { GlobalSize(h) }; if size == 0 || size > limit { return None; }
    let p = unsafe { GlobalLock(h) }; if p.is_null() { return None; }
    let result = unsafe { std::slice::from_raw_parts(p.cast::<u8>(),size).to_vec() }; let _ = unsafe { GlobalUnlock(h) }; Some(result)
}
unsafe fn snapshot() -> Option<(HashMap<String,Vec<u8>>,Item)> {
    unsafe { OpenClipboard(None).ok()?; }
    struct Close; impl Drop for Close { fn drop(&mut self) { let _ = unsafe { CloseClipboard() }; } } let _close = Close;
    let mut formats = HashMap::new();
    for name in ["ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "Clipboard Viewer Ignore"] {
        let id = unsafe { RegisterClipboardFormatW(&HSTRING::from(name)) };
        if unsafe { IsClipboardFormatAvailable(id) }.is_ok() { formats.insert(name.into(), unsafe { bytes(id, 4) }.unwrap_or_default()); }
    }
    if private(&formats) { return Some((formats, Item::default())); }
    let text = unsafe { bytes(13,256_002) }.and_then(|b| { let units:Vec<u16> = b.chunks_exact(2).map(|c| u16::from_le_bytes([c[0],c[1]])).take_while(|c| *c != 0).collect(); String::from_utf16(&units).ok() });
    let mut files = vec![];
    if let Ok(h) = unsafe { GetClipboardData(15) } { let h = windows::Win32::UI::Shell::HDROP(h.0);
        for i in 0..unsafe { DragQueryFileW(h,u32::MAX,None) }.min(20) { let mut path = vec![0u16;32768]; let n = unsafe { DragQueryFileW(h,i,Some(&mut path)) }; if n>0 && (n as usize)<path.len() { files.push(String::from_utf16_lossy(&path[..n as usize])); } }
    }
    let png = unsafe { RegisterClipboardFormatW(w!("PNG")) };
    let image = unsafe { bytes(png,5_000_000) }.and_then(picture).or_else(|| unsafe { bytes(8,5_000_000) }.and_then(dib));
    Some((formats,Item{text,files,image,..Default::default()}))
}
fn picture(data: Vec<u8>) -> Option<ScreenPicture> {
    use base64::Engine;
    let mut decoder = png::Decoder::new(data.as_slice()); decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16); let mut reader = decoder.read_info().ok()?; let info = reader.info();
    if info.width == 0 || info.height == 0 || info.width > 4096 || info.height > 4096 { return None; }
    let mut pixels = vec![0;reader.output_buffer_size()]; let output = reader.next_frame(&mut pixels).ok()?;
    let (width,height)=(output.width as usize,output.height as usize); let channels=output.color_type.samples();
    let (tw,th)=if width>=height {(width.min(64),(height*width.min(64)/width).max(1))}else{((width*height.min(64)/height).max(1),height.min(64))};
    let mut rgb=vec![]; for y in 0..th { for x in 0..tw { let i=((y*height/th)*width+x*width/tw)*channels; if channels<=2 {rgb.extend_from_slice(&[pixels[i];3]);}else{rgb.extend_from_slice(&pixels[i..i+3]);} } }
    let mut thumb=vec![]; {let mut encoder=png::Encoder::new(&mut thumb,tw as u32,th as u32); encoder.set_color(png::ColorType::Rgb); encoder.set_depth(png::BitDepth::Eight); encoder.write_header().ok()?.write_image_data(&rgb).ok()?;}
    let thumbnail=format!("data:image/png;base64,{}",base64::engine::general_purpose::STANDARD.encode(thumb));
    let data = base64::engine::general_purpose::STANDARD.encode(data);
    Some(ScreenPicture{identity:uuid::Uuid::new_v4().to_string(),thumbnail,data,media_type:"image/png".into(),app_name:None,window_title:None})
}
fn dib(data: Vec<u8>) -> Option<ScreenPicture> {
    if data.len()<40 { return None; } let u32at=|i| u32::from_le_bytes(data[i..i+4].try_into().unwrap());
    let header=u32at(0) as usize; let width=u32at(4) as i32; let height=u32at(8) as i32; let bits=u16::from_le_bytes([data[14],data[15]]) as usize;
    if header<40 || width<=0 || width>4096 || height==0 || height.unsigned_abs()>4096 || ![24,32].contains(&bits) || u32at(16)!=0 { return None; }
    let (w,h)=(width as usize,height.unsigned_abs() as usize); let stride=(w*bits).div_ceil(32)*4;
    if header.checked_add(stride*h)? > data.len() { return None; } let mut rgb=Vec::with_capacity(w*h*3);
    for y in 0..h { let row=if height>0 {h-1-y} else {y}; for x in 0..w { let i=header+row*stride+x*(bits/8); rgb.extend_from_slice(&[data[i+2],data[i+1],data[i]]); } }
    let mut png=vec![]; { let mut encoder=png::Encoder::new(&mut png,w as u32,h as u32); encoder.set_color(png::ColorType::Rgb); encoder.set_depth(png::BitDepth::Eight); encoder.write_header().ok()?.write_image_data(&rgb).ok()?; } picture(png)
}
unsafe extern "system" fn procedure(hwnd: HWND, msg:u32, wp:WPARAM, lp:LPARAM)->LRESULT {
    if msg==WM_CLIPBOARDUPDATE { if let Some((formats,item))=unsafe{snapshot()} { HISTORY.lock().unwrap().observe(&formats,item); } return LRESULT(0); }
    unsafe{DefWindowProcW(hwnd,msg,wp,lp)}
}
pub fn start() { START.call_once(|| { std::thread::spawn(|| unsafe {
    let class=WNDCLASSW{lpfnWndProc:Some(procedure),lpszClassName:w!("SayzenClipboardListener"),..Default::default()};
    if RegisterClassW(&class)==0 { return; }
    let Ok(hwnd)=CreateWindowExW(Default::default(),w!("SayzenClipboardListener"),w!(""),Default::default(),0,0,0,0,Some(HWND_MESSAGE),None,None,None) else{return};
    if AddClipboardFormatListener(hwnd).is_err() { let _=DestroyWindow(hwnd); return; }
    let mut msg=MSG::default(); while GetMessageW(&mut msg,None,0,0).as_bool() { DispatchMessageW(&msg); }
    let _=RemoveClipboardFormatListener(hwnd); let _=DestroyWindow(hwnd);
}); }); }
pub fn records(query:&str)->serde_json::Value { HISTORY.lock().unwrap().records(query) }
pub fn image()->Option<ScreenPicture> { unsafe{snapshot()}.and_then(|(_,item)|item.image) }

pub fn copy_annotation(text:&str,png:Option<&[u8]>)->Result<(),crate::engine::error::CommandError>{
    super::insert::copy_annotation(text,png).map_err(|_|crate::engine::error::CommandError::invalid("The annotation could not be copied."))
}
