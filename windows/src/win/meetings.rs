//! Capture endpoint sessions identify microphone users without opening the microphone.
//! Them: Microsoft ApplicationLoopback API, scoped to the selected process tree; never the system mix.
use crate::engine::{
    conversation::Listening,
    meetings::model::{site, Sighting, SERVICES},
};
use std::{
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, Arc, Mutex,
    },
    time::Duration,
};
use windows::{
    core::*,
    Win32::{
        Foundation::*,
        Media::{Audio::*, Multimedia::WAVE_FORMAT_IEEE_FLOAT},
        System::{
            Com::StructuredStorage::*, Com::*, Diagnostics::ToolHelp::*, SystemInformation::*,
            Threading::*, Variant::VT_BLOB,
        },
    },
};
struct Com;
impl Drop for Com {
    fn drop(&mut self) {
        unsafe { CoUninitialize() }
    }
}
pub fn supported() -> bool {
    unsafe {
        let mut v = OSVERSIONINFOW::default();
        v.dwOSVersionInfoSize = std::mem::size_of_val(&v) as u32; // RtlGetVersion avoids manifest-dependent GetVersionEx.
        #[link(name = "ntdll")]
        unsafe extern "system" {
            fn RtlGetVersion(v: *mut OSVERSIONINFOW) -> i32;
        }
        RtlGetVersion(&mut v) == 0 && v.dwBuildNumber >= 20348
    }
}
fn processes() -> Vec<(u32, u32, String)> {
    unsafe {
        let Ok(h) = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) else {
            return vec![];
        };
        let mut e = PROCESSENTRY32W::default();
        e.dwSize = std::mem::size_of_val(&e) as u32;
        let mut out = vec![];
        if Process32FirstW(h, &mut e).is_ok() {
            loop {
                let n = e
                    .szExeFile
                    .iter()
                    .position(|c| *c == 0)
                    .unwrap_or(e.szExeFile.len());
                out.push((
                    e.th32ProcessID,
                    e.th32ParentProcessID,
                    String::from_utf16_lossy(&e.szExeFile[..n]).to_lowercase(),
                ));
                if Process32NextW(h, &mut e).is_err() {
                    break;
                }
            }
        }
        let _ = CloseHandle(h);
        out
    }
}
pub fn clients() -> Vec<Sighting> {
    unsafe {
        let initialized = CoInitializeEx(None, COINIT_MULTITHREADED);
        let _com = initialized.is_ok().then_some(Com);
        let Ok(enumerator) =
            CoCreateInstance::<_, IMMDeviceEnumerator>(&MMDeviceEnumerator, None, CLSCTX_ALL)
        else {
            return vec![];
        };
        let Ok(devices) = enumerator.EnumAudioEndpoints(eCapture, DEVICE_STATE_ACTIVE) else {
            return vec![];
        };
        let processes = processes();
        let mut pages = None;
        let mut out = vec![];
        for i in 0..devices.GetCount().unwrap_or(0) {
            let Ok(d) = devices.Item(i) else { continue };
            let Ok(manager) = d.Activate::<IAudioSessionManager2>(CLSCTX_ALL, None) else {
                continue;
            };
            let Ok(sessions) = manager.GetSessionEnumerator() else {
                continue;
            };
            for j in 0..sessions.GetCount().unwrap_or(0) {
                let Ok(c) = sessions.GetSession(j) else {
                    continue;
                };
                if c.GetState().ok() != Some(AudioSessionStateActive) {
                    continue;
                }
                let Ok(c) = c.cast::<IAudioSessionControl2>() else {
                    continue;
                };
                let Ok(mut pid) = c.GetProcessId() else {
                    continue;
                };
                if pid == std::process::id() {
                    continue;
                }
                let mut found = None;
                for _ in 0..5 {
                    let Some((id, parent, exe)) = processes.iter().find(|p| p.0 == pid) else {
                        break;
                    };
                    if let Some(service) = SERVICES
                        .iter()
                        .find(|s| s.executables.contains(&exe.as_str()))
                    {
                        found = Some(Sighting {
                            service: service.id.into(),
                            app: exe.clone(),
                            pid: *id,
                            page: None,
                        });
                        break;
                    }
                    if [
                        "chrome.exe",
                        "msedge.exe",
                        "brave.exe",
                        "firefox.exe",
                        "comet.exe",
                    ]
                    .contains(&exe.as_str())
                    {
                        for p in pages.get_or_insert_with(super::focus::meeting_pages).iter().filter(|p| p.executable == *exe) {
                            if let Some(s) = site(
                                &p.site
                                    .as_ref()
                                    .map(|s| format!("https://{s}"))
                                    .unwrap_or_default(),
                                &p.title,
                            ) {
                                found = Some(Sighting {
                                    service: s.id.into(),
                                    app: exe.clone(),
                                    pid: *id,
                                    page: p.site.clone(),
                                });
                            }
                        }
                    }
                    if *parent == pid {
                        break;
                    }
                    pid = *parent;
                }
                if let Some(mut s) = found {
                    for _ in 0..4 {
                        let Some((_, parent, _)) = processes.iter().find(|p| p.0 == s.pid) else {
                            break;
                        };
                        let Some((id, _, exe)) =
                            processes.iter().find(|p| p.0 == *parent && p.2 == s.app)
                        else {
                            break;
                        };
                        s.pid = *id;
                        s.app = exe.clone();
                    }
                    if !out.iter().any(|x: &Sighting| x.service == s.service) {
                        out.push(s)
                    }
                }
            }
        }
        out
    }
}
#[implement(IActivateAudioInterfaceCompletionHandler, IAgileObject)]
struct Activated(Mutex<mpsc::Sender<Result<IAudioClient>>>);
impl IAgileObject_Impl for Activated_Impl {}
impl IActivateAudioInterfaceCompletionHandler_Impl for Activated_Impl {
    fn ActivateCompleted(&self, op: Ref<IActivateAudioInterfaceAsyncOperation>) -> Result<()> {
        unsafe {
            let mut result = HRESULT(0);
            let mut object = None;
            let activated = (|| {
                op.ok()?.GetActivateResult(&mut result, &mut object)?;
                result.ok()?;
                object
                    .ok_or_else(|| Error::from_hresult(E_FAIL))?
                    .cast::<IAudioClient>()
            })();
            let _ = self.0.lock().unwrap().send(activated);
            Ok(())
        }
    }
}
pub struct Loopback {
    run: Arc<AtomicBool>,
    lost: Arc<AtomicBool>,
    samples: Arc<Mutex<Vec<f32>>>,
    dropped: Arc<std::sync::atomic::AtomicUsize>,
    thread: Option<std::thread::JoinHandle<()>>,
}
impl Loopback {
    pub fn open(pid: u32) -> Result<Self> {
        if !supported() {
            return Err(Error::from_hresult(E_NOTIMPL));
        }
        let run = Arc::new(AtomicBool::new(true));
        let lost = Arc::new(AtomicBool::new(false));
        let samples = Arc::new(Mutex::new(vec![]));
        let dropped = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let loss = dropped.clone();
        let (tx, rx) = mpsc::channel();
        let (r, l, s) = (run.clone(), lost.clone(), samples.clone());
        let thread = std::thread::spawn(move || {
            let result = unsafe { capture(pid, &r, &s, &loss, tx.clone()) };
            if let Err(e) = result {
                let _ = tx.send(Err(e));
            }
            l.store(true, Ordering::Relaxed);
        });
        match rx.recv_timeout(Duration::from_secs(10)) {
            Ok(Ok(())) => Ok(Self {
                run,
                lost,
                samples,
                dropped,
                thread: Some(thread),
            }),
            _ => {
                run.store(false, Ordering::Relaxed);
                Err(Error::from_hresult(E_FAIL))
            }
        }
    }
}
impl Listening for Loopback {
    fn dropped(&mut self) -> usize { self.dropped.swap(0, Ordering::Relaxed) }
    fn take(&mut self) -> Vec<f32> {
        std::mem::take(&mut *self.samples.lock().unwrap())
    }
    fn lost(&self) -> bool {
        self.lost.load(Ordering::Relaxed)
    }
}
impl Drop for Loopback {
    fn drop(&mut self) {
        self.run.store(false, Ordering::Relaxed);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}
unsafe fn capture(
    pid: u32,
    run: &AtomicBool,
    samples: &Mutex<Vec<f32>>,
    dropped: &std::sync::atomic::AtomicUsize,
    ready: mpsc::Sender<Result<()>>,
) -> Result<()> {
    CoInitializeEx(None, COINIT_MULTITHREADED).ok()?;
    let _com = Com;
    let (tx, rx) = mpsc::channel();
    let callback: IActivateAudioInterfaceCompletionHandler = Activated(Mutex::new(tx)).into();
    let mut params = AUDIOCLIENT_ACTIVATION_PARAMS {
        ActivationType: AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK,
        Anonymous: AUDIOCLIENT_ACTIVATION_PARAMS_0 {
            ProcessLoopbackParams: AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS {
                TargetProcessId: pid,
                ProcessLoopbackMode: PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE,
            },
        },
    };
    // Borrowed blob: do not PropVariantClear this stack-backed variant.
    let variant = std::mem::ManuallyDrop::new(PROPVARIANT {
        Anonymous: PROPVARIANT_0 {
            Anonymous: std::mem::ManuallyDrop::new(PROPVARIANT_0_0 {
                vt: VT_BLOB,
                Anonymous: PROPVARIANT_0_0_0 {
                    blob: BLOB {
                        cbSize: std::mem::size_of_val(&params) as u32,
                        pBlobData: (&mut params as *mut AUDIOCLIENT_ACTIVATION_PARAMS).cast(),
                    },
                },
                ..Default::default()
            }),
        },
    });
    let _op = ActivateAudioInterfaceAsync(
        VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK,
        &IAudioClient::IID,
        Some(&*variant),
        &callback,
    )?;
    let client = rx
        .recv_timeout(Duration::from_secs(8))
        .map_err(|_| Error::from_hresult(E_FAIL))??;
    let format = WAVEFORMATEX {
        wFormatTag: WAVE_FORMAT_IEEE_FLOAT as u16,
        nChannels: 1,
        nSamplesPerSec: 16000,
        nAvgBytesPerSec: 64000,
        nBlockAlign: 4,
        wBitsPerSample: 32,
        cbSize: 0,
    };
    client.Initialize(
        AUDCLNT_SHAREMODE_SHARED,
        AUDCLNT_STREAMFLAGS_LOOPBACK
            | AUDCLNT_STREAMFLAGS_EVENTCALLBACK
            | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM,
        2000000,
        0,
        &format,
        None,
    )?;
    let event = CreateEventW(None, false, false, None)?;
    client.SetEventHandle(event)?;
    let capture: IAudioCaptureClient = client.GetService()?;
    client.Start()?;
    let _ = ready.send(Ok(()));
    let result = (|| -> Result<()> {
        while run.load(Ordering::Relaxed) {
            if WaitForSingleObject(event, 100) != WAIT_OBJECT_0 {
                continue;
            }
            while capture.GetNextPacketSize()? > 0 {
                let mut data = std::ptr::null_mut();
                let mut frames = 0;
                let mut flags = 0;
                capture.GetBuffer(&mut data, &mut frames, &mut flags, None, None)?;
                let block = if data.is_null() || flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0 {
                    vec![0.; frames as usize]
                } else {
                    std::slice::from_raw_parts(data.cast::<f32>(), frames as usize)
                        .iter()
                        .map(|s| if s.is_finite() { s.clamp(-1., 1.) } else { 0. })
                        .collect()
                };
                capture.ReleaseBuffer(frames)?;
                let mut out = samples.lock().unwrap();
                out.extend(block);
                if out.len() > 480000 {
                    let n = out.len() - 480000;
                    out.drain(..n);
                    dropped.fetch_add(n, Ordering::Relaxed);
                }
            }
        }
        Ok(())
    })();
    let _ = client.Stop();
    let _ = CloseHandle(event);
    result
}
