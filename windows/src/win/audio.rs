//! Microphones and capture through WASAPI.
//!
//! Capture asks Windows' shared-mode engine for 16 kHz mono 32-bit float directly (`AUTOCONVERTPCM`), so whatever the
//! microphone's own format is, Whisper gets the samples it reads without a resampler of ours.

use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use windows::core::{HSTRING, PWSTR};
use windows::core::Interface;
use windows::Win32::Devices::FunctionDiscovery::{PKEY_Device_ContainerId, PKEY_Device_EnumeratorName, PKEY_Device_FriendlyName};
use windows::Win32::Foundation::{CloseHandle, E_ACCESSDENIED, PROPERTYKEY, WAIT_OBJECT_0};
use windows::Win32::Media::Audio::{
    eCapture, eConsole, eRender, AudioSessionStateExpired, EDataFlow, ERole, IAudioCaptureClient, IAudioClient, IAudioSessionControl2,
    IAudioSessionManager2, IMMDevice, IMMDeviceEnumerator, IMMNotificationClient, IMMNotificationClient_Impl, ISimpleAudioVolume,
    MMDeviceEnumerator, DEVICE_STATE,
    AUDCLNT_BUFFERFLAGS_SILENT, AUDCLNT_E_DEVICE_INVALIDATED, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM,
    AUDCLNT_STREAMFLAGS_EVENTCALLBACK, AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY, DEVICE_STATE_ACTIVE, WAVEFORMATEX,
};
use windows::Win32::Media::Multimedia::WAVE_FORMAT_IEEE_FLOAT;
use windows::Win32::System::Com::StructuredStorage::PropVariantToStringAlloc;
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoTaskMemFree, CLSCTX_ALL, COINIT_MULTITHREADED, STGM_READ};
use windows::Win32::System::Threading::{CreateEventW, WaitForSingleObject};

/// What capture hands over: 16 kHz mono, the rate Whisper reads.
pub const SAMPLE_RATE: u32 = 16_000;
/// The level meter's window, 50 ms, as on the Mac (`MicrophoneLevelMeter`).
const LEVEL_WINDOW: usize = SAMPLE_RATE as usize / 20;

/// Joins COM's multithreaded apartment on this thread. A thread already in another apartment keeps it; COM still works.
fn join_com() { unsafe { let _ = CoInitializeEx(None, COINIT_MULTITHREADED); } }

fn enumerator() -> windows::core::Result<IMMDeviceEnumerator> {
    join_com();
    unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL) }
}

fn take_wide(value: PWSTR) -> Option<String> {
    if value.is_null() { return None; }
    let text = unsafe { value.to_string().ok() };
    unsafe { CoTaskMemFree(Some(value.0 as _)) };
    text
}

fn device_id(device: &IMMDevice) -> Option<String> { unsafe { device.GetId().ok() }.and_then(take_wide) }

fn property(device: &IMMDevice, key: &PROPERTYKEY) -> Option<String> {
    unsafe {
        let store = device.OpenPropertyStore(STGM_READ).ok()?;
        let value = store.GetValue(key).ok()?;
        take_wide(PropVariantToStringAlloc(&value).ok()?).filter(|text| !text.is_empty())
    }
}

/// The bus a microphone hangs off, from its endpoint's enumerator: `BTHENUM` and `BTHLEDEVICE` are Bluetooth;
/// `ROOT` and `SWD` are software devices (virtual cables, streaming and effect microphones). USB and HD Audio are neither.
fn transport(device: &IMMDevice) -> (bool, bool) {
    let enumerator = property(device, &PKEY_Device_EnumeratorName).unwrap_or_default().to_ascii_uppercase();
    let bluetooth = enumerator.starts_with("BTH");
    let virtual_device = enumerator == "ROOT" || enumerator == "SWD";
    (bluetooth, virtual_device)
}

fn default_input(enumerator: &IMMDeviceEnumerator) -> Option<IMMDevice> {
    unsafe { enumerator.GetDefaultAudioEndpoint(eCapture, eConsole).ok() }
}

/// Current endpoint identity without opening capture, so long-lived listeners follow the default.
pub fn default_microphone() -> Option<String> {
    default_input(&enumerator().ok()?).and_then(|input| device_id(&input))
}

/// The microphones Settings lists, in the Mac's shape (`MicrophoneDevices.list`): `id` (the endpoint's ID, stable
/// across launches), `name`, `is_default`, `is_bluetooth` and `is_virtual`. The system input comes first and is
/// always listed, even when virtual microphones are hidden; the rest follow by name. Listing opens nothing.
pub fn input_devices(include_virtual: bool) -> Vec<Value> {
    let Ok(enumerator) = enumerator() else { return Vec::new() };
    let default_id = default_input(&enumerator).and_then(|device| device_id(&device));
    let Ok(collection) = (unsafe { enumerator.EnumAudioEndpoints(eCapture, DEVICE_STATE_ACTIVE) }) else { return Vec::new() };
    let count = unsafe { collection.GetCount() }.unwrap_or(0);
    let mut devices: Vec<(bool, String, Value)> = (0..count)
        .filter_map(|index| {
            let device = unsafe { collection.Item(index) }.ok()?;
            let id = device_id(&device)?;
            let name = property(&device, &PKEY_Device_FriendlyName)?;
            let (bluetooth, virtual_device) = transport(&device);
            let is_default = default_id.as_deref() == Some(id.as_str());
            if virtual_device && !include_virtual && !is_default { return None; }
            let entry = json!({ "id": id, "name": name, "is_default": is_default, "is_bluetooth": bluetooth, "is_virtual": virtual_device });
            Some((is_default, name.to_lowercase(), entry))
        })
        .collect();
    devices.sort_by(|left, right| right.0.cmp(&left.0).then_with(|| left.1.cmp(&right.1)));
    devices.into_iter().map(|(_, _, entry)| entry).collect()
}

/// Why a microphone could not start. The messages are the Mac's (`MicrophoneDeviceError`), in Windows' words.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CaptureError {
    /// Windows has no input selected.
    NoSystemInput,
    /// The microphone the person picked is gone.
    Unavailable,
    /// Settings › Privacy & security › Microphone blocks desktop apps.
    Blocked,
    Failed(String),
}

impl std::fmt::Display for CaptureError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NoSystemInput => f.write_str("This PC has no microphone selected. Choose one in Windows Settings › System › Sound › Input, or pick a microphone in Settings."),
            Self::Unavailable => f.write_str("The selected microphone is unavailable. Reconnect it or choose another input in Settings."),
            Self::Blocked => f.write_str("Windows is blocking the microphone. Turn on microphone access for desktop apps in Windows Settings › Privacy & security › Microphone."),
            Self::Failed(message) => write!(f, "The microphone could not start: {message}"),
        }
    }
}

impl std::error::Error for CaptureError {}

fn failed(error: windows::core::Error) -> CaptureError {
    if error.code() == E_ACCESSDENIED { CaptureError::Blocked } else { CaptureError::Failed(error.message()) }
}

/// A running microphone. Samples collect until [`Capture::stop`]; [`Capture::level`] is the meter, 0…1.
pub struct Capture {
    running: Arc<AtomicBool>,
    shared: Arc<Shared>,
    thread: Option<JoinHandle<()>>,
}

struct Shared {
    samples: Mutex<Vec<f32>>,
    /// At most this many samples are held: a listening stream hands its samples over as they come, and a consumer that
    /// falls behind loses the oldest rather than the memory growing.
    keep: usize,
    dropped: std::sync::atomic::AtomicUsize,
    /// The latest 50 ms window's level as f32 bits, and when it was measured.
    level: AtomicU32,
    measured: Mutex<Option<Instant>>,
    started: Mutex<Option<Instant>>,
    /// Set when the device disappears mid-recording (unplugged, disabled).
    lost: AtomicBool,
}

impl Capture {
    /// Opens the system input (`None`) or the microphone with this endpoint ID, and starts recording. A picked
    /// microphone that is gone is reported, never silently replaced, as on the Mac.
    pub fn start(device: Option<&str>) -> Result<Self, CaptureError> { Self::open(device, usize::MAX) }

    /// Opens the microphone for listening that goes on (a conversation, "Hey Sayzen"): its samples are taken with
    /// [`Capture::take`] as they come, and no more than 30 seconds are ever held.
    pub fn listen(device: Option<&str>) -> Result<Self, CaptureError> { Self::open(device, SAMPLE_RATE as usize * 30) }

    fn open(device: Option<&str>, keep: usize) -> Result<Self, CaptureError> {
        let running = Arc::new(AtomicBool::new(true));
        let shared = Arc::new(Shared { samples: Mutex::new(Vec::new()), dropped: std::sync::atomic::AtomicUsize::new(0), keep, level: AtomicU32::new(0), measured: Mutex::new(None), started: Mutex::new(None), lost: AtomicBool::new(false) });
        let (ready, started) = mpsc::channel();
        let device = device.map(str::to_owned);
        let thread = {
            let (running, shared) = (running.clone(), shared.clone());
            std::thread::Builder::new()
                .name("sayzen-capture".into())
                .spawn(move || capture_thread(device, running, shared, ready))
                .map_err(|error| CaptureError::Failed(error.to_string()))?
        };
        match started.recv() {
            Ok(Ok(())) => Ok(Self { running, shared, thread: Some(thread) }),
            Ok(Err(error)) => { let _ = thread.join(); Err(error) }
            Err(_) => { let _ = thread.join(); Err(CaptureError::Failed("the capture thread ended".into())) }
        }
    }

    /// The meter, 0…1: the last 50 ms window's RMS on a −60…0 dB scale. Zero once samples stop arriving.
    pub fn level(&self) -> f32 {
        let fresh = self.shared.measured.lock().unwrap().is_some_and(|at| at.elapsed() < Duration::from_millis(200));
        if fresh { f32::from_bits(self.shared.level.load(Ordering::Relaxed)) } else { 0.0 }
    }

    /// Samples discarded by the bounded input buffer since the last drain.
    pub fn started_at(&self) -> Option<Instant> { *self.shared.started.lock().unwrap() }
    pub fn dropped(&self) -> usize { self.shared.dropped.swap(0, Ordering::Relaxed) }
    /// Whether the microphone went away while recording.
    pub fn lost(&self) -> bool { self.shared.lost.load(Ordering::Relaxed) }

    /// The latest `count` samples, and how many were recorded in all, leaving recording running.
    pub fn recent(&self, count: usize) -> (Vec<f32>, usize) {
        let samples = self.shared.samples.lock().unwrap();
        (samples[samples.len().saturating_sub(count)..].to_vec(), samples.len())
    }

    /// The samples since the last call, leaving recording running.
    pub fn take(&self) -> Vec<f32> { std::mem::take(&mut *self.shared.samples.lock().unwrap()) }

    /// Stops the microphone and returns everything it recorded.
    pub fn stop(mut self) -> Vec<f32> {
        self.finish();
        std::mem::take(&mut *self.shared.samples.lock().unwrap())
    }

    fn finish(&mut self) {
        self.running.store(false, Ordering::Relaxed);
        if let Some(thread) = self.thread.take() { let _ = thread.join(); }
    }
}

impl Drop for Capture {
    fn drop(&mut self) { self.finish(); }
}

fn open_device(device: Option<&str>) -> Result<IMMDevice, CaptureError> {
    let enumerator = enumerator().map_err(failed)?;
    match device {
        None => default_input(&enumerator).ok_or(CaptureError::NoSystemInput),
        Some(id) => {
            let device = unsafe { enumerator.GetDevice(&HSTRING::from(id)) }.map_err(|_| CaptureError::Unavailable)?;
            let state = unsafe { device.GetState() }.map_err(|_| CaptureError::Unavailable)?;
            if state != DEVICE_STATE_ACTIVE { return Err(CaptureError::Unavailable); }
            Ok(device)
        }
    }
}

fn capture_thread(device: Option<String>, running: Arc<AtomicBool>, shared: Arc<Shared>, ready: mpsc::Sender<Result<(), CaptureError>>) {
    let opened = (|| -> Result<(IAudioClient, IAudioCaptureClient, windows::Win32::Foundation::HANDLE), CaptureError> {
        let device = open_device(device.as_deref())?;
        unsafe {
            let client: IAudioClient = device.Activate(CLSCTX_ALL, None).map_err(failed)?;
            let format = WAVEFORMATEX {
                wFormatTag: WAVE_FORMAT_IEEE_FLOAT as u16,
                nChannels: 1,
                nSamplesPerSec: SAMPLE_RATE,
                nAvgBytesPerSec: SAMPLE_RATE * 4,
                nBlockAlign: 4,
                wBitsPerSample: 32,
                cbSize: 0,
            };
            let flags = AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
            // A 200 ms buffer, in 100 ns units.
            client.Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 2_000_000, 0, &format, None).map_err(failed)?;
            let event = CreateEventW(None, false, false, None).map_err(failed)?;
            client.SetEventHandle(event).map_err(failed)?;
            let capture: IAudioCaptureClient = client.GetService().map_err(failed)?;
            *shared.started.lock().unwrap() = Some(Instant::now());
            client.Start().map_err(failed)?;
            Ok((client, capture, event))
        }
    })();
    let (client, capture, event) = match opened {
        Ok(opened) => { let _ = ready.send(Ok(())); opened }
        Err(error) => { let _ = ready.send(Err(error)); return; }
    };

    // Any unexpected thread exit must reach Listening::lost, not just DEVICE_INVALIDATED.
    // Otherwise GetBuffer/other WASAPI errors leave a conversation waiting on a dead stream.
    let _exit = crate::engine::conversation::capture_health::CaptureExit { running: &running, lost: &shared.lost };
    let mut window: Vec<f32> = Vec::with_capacity(LEVEL_WINDOW);
    'outer: while running.load(Ordering::Relaxed) {
        if unsafe { WaitForSingleObject(event, 100) } != WAIT_OBJECT_0 { continue; }
        loop {
            let packet = match unsafe { capture.GetNextPacketSize() } {
                Ok(packet) => packet,
                Err(error) => {
                    if error.code() == AUDCLNT_E_DEVICE_INVALIDATED { shared.lost.store(true, Ordering::Relaxed); }
                    break 'outer;
                }
            };
            if packet == 0 { break; }
            let mut data = std::ptr::null_mut();
            let mut frames = 0u32;
            let mut flags = 0u32;
            if unsafe { capture.GetBuffer(&mut data, &mut frames, &mut flags, None, None) }.is_err() { break 'outer; }
            let silent = flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0;
            let block: Vec<f32> = if silent || data.is_null() {
                vec![0.0; frames as usize]
            } else {
                unsafe { std::slice::from_raw_parts(data as *const f32, frames as usize) }
                    .iter().map(|sample| if sample.is_finite() { sample.clamp(-1.0, 1.0) } else { 0.0 }).collect()
            };
            let _ = unsafe { capture.ReleaseBuffer(frames) };
            for &sample in &block {
                window.push(sample);
                if window.len() == LEVEL_WINDOW {
                    shared.level.store(level(&window).to_bits(), Ordering::Relaxed);
                    *shared.measured.lock().unwrap() = Some(Instant::now());
                    window.clear();
                }
            }
            let mut samples = shared.samples.lock().unwrap();
            samples.extend_from_slice(&block);
            if samples.len() > shared.keep { let extra = samples.len() - shared.keep; samples.drain(..extra); shared.dropped.fetch_add(extra, Ordering::Relaxed); }
        }
    }
    unsafe {
        let _ = client.Stop();
        let _ = CloseHandle(event);
    }
}

/// Tells `changed` when an audio device comes, goes or changes state, or Windows' input changes, as the Mac's
/// `MicrophoneChangeObserver` does for the device list and the default input. Windows calls an
/// `IMMNotificationClient` (https://learn.microsoft.com/windows/win32/api/mmdeviceapi/nn-mmdeviceapi-immnotificationclient)
/// on threads of its own and asks that it never wait there, so the client only signals; a thread of Sayzen's waits until
/// the notifications of one plug or switch settle (they come several at once) and calls `changed`. It runs as long as
/// Sayzen does.
pub fn watch_devices(changed: impl Fn() + Send + 'static) {
    let _ = std::thread::Builder::new().name("sayzen-devices".into()).spawn(move || {
        let (signal, signals) = mpsc::channel();
        let Ok(enumerator) = enumerator() else { return };
        let client: IMMNotificationClient = DeviceChanges(Mutex::new(signal)).into();
        if unsafe { enumerator.RegisterEndpointNotificationCallback(&client) }.is_err() { return; }
        while signals.recv().is_ok() {
            while signals.recv_timeout(Duration::from_millis(250)).is_ok() {}
            changed();
        }
    });
}

#[windows::core::implement(IMMNotificationClient)]
struct DeviceChanges(Mutex<mpsc::Sender<()>>);

impl DeviceChanges {
    fn signal(&self) -> windows::core::Result<()> {
        if let Ok(signal) = self.0.lock() { let _ = signal.send(()); }
        Ok(())
    }
}

#[allow(non_snake_case)]
impl IMMNotificationClient_Impl for DeviceChanges_Impl {
    fn OnDeviceStateChanged(&self, _device: &windows::core::PCWSTR, _state: DEVICE_STATE) -> windows::core::Result<()> { self.signal() }
    fn OnDeviceAdded(&self, _device: &windows::core::PCWSTR) -> windows::core::Result<()> { self.signal() }
    fn OnDeviceRemoved(&self, _device: &windows::core::PCWSTR) -> windows::core::Result<()> { self.signal() }
    /// Only the input Sayzen follows (`GetDefaultAudioEndpoint(eCapture, eConsole)`); the output's changes don't move it.
    fn OnDefaultDeviceChanged(&self, flow: EDataFlow, role: ERole, _device: &windows::core::PCWSTR) -> windows::core::Result<()> {
        if flow == eCapture && role == eConsole { self.signal() } else { Ok(()) }
    }
    /// A name or format changing is no new microphone.
    fn OnPropertyValueChanged(&self, _device: &windows::core::PCWSTR, _key: &PROPERTYKEY) -> windows::core::Result<()> { Ok(()) }
}

/// Whether speech may interrupt a spoken answer (`MicrophoneDevices.canInterruptSpeech`): the microphone (the system's,
/// or the one picked) is a Bluetooth headset by its name, and Windows' output is the same headset. A Bluetooth
/// headset's microphone and speaker are two endpoints of one device, so "the same" is the same container ID
/// (https://learn.microsoft.com/windows-hardware/drivers/install/container-ids), or else the same name. Speakers are
/// never matched: Sayzen would hear itself.
pub fn interruptible(device: Option<&str>) -> bool {
    let Ok(enumerator) = enumerator() else { return false };
    let Ok(input) = (match device {
        None => default_input(&enumerator).ok_or(()),
        Some(id) => unsafe { enumerator.GetDevice(&HSTRING::from(id)) }.map_err(|_| ()),
    }) else { return false };
    let Some(name) = property(&input, &PKEY_Device_FriendlyName).map(|n| n.to_lowercase()) else { return false };
    if !transport(&input).0 || !["airpods", "headset", "headphone", "earbud", "beats"].iter().any(|word| name.contains(word)) { return false; }
    let Ok(output) = (unsafe { enumerator.GetDefaultAudioEndpoint(eRender, eConsole) }) else { return false };
    if !transport(&output).0 { return false; }
    let container = |device: &IMMDevice| property(device, &PKEY_Device_ContainerId);
    match (container(&input), container(&output)) {
        (Some(a), Some(b)) if a == b => true,
        _ => property(&output, &PKEY_Device_FriendlyName).map(|n| n.to_lowercase()) == Some(name),
    }
}

/// Other apps' audio sessions on Windows' output, through `IAudioSessionManager2`
/// (https://learn.microsoft.com/windows/win32/api/audiopolicy/nn-audiopolicy-iaudiosessionmanager2), each with its own
/// `ISimpleAudioVolume` (https://learn.microsoft.com/windows/win32/api/audioclient/nn-audioclient-isimpleaudiovolume):
/// the per-app volume of Windows' mixer, never the master volume. Sayzen's own sessions, the system sounds and expired
/// sessions are left out. A session's id is its instance identifier.
fn other_sessions() -> Vec<(String, ISimpleAudioVolume)> {
    let Ok(enumerator) = enumerator() else { return vec![] };
    let own = std::process::id();
    unsafe {
        let Ok(output) = enumerator.GetDefaultAudioEndpoint(eRender, eConsole) else { return vec![] };
        let Ok(manager) = output.Activate::<IAudioSessionManager2>(CLSCTX_ALL, None) else { return vec![] };
        let Ok(sessions) = manager.GetSessionEnumerator() else { return vec![] };
        (0..sessions.GetCount().unwrap_or(0)).filter_map(|index| {
            let control = sessions.GetSession(index).ok()?;
            if control.GetState().ok()? == AudioSessionStateExpired { return None; }
            let session: IAudioSessionControl2 = control.cast().ok()?;
            if session.IsSystemSoundsSession().0 == 0 || session.GetProcessId().ok()? == own { return None; }
            let id = take_wide(session.GetSessionInstanceIdentifier().ok()?)?;
            Some((id, control.cast::<ISimpleAudioVolume>().ok()?))
        }).collect()
    }
}

pub fn background_sessions() -> Vec<String> { other_sessions().into_iter().map(|(id, _)| id).collect() }

pub fn background_volume(session: &str) -> Option<f32> {
    let (_, volume) = other_sessions().into_iter().find(|(id, _)| id == session)?;
    unsafe { volume.GetMasterVolume() }.ok()
}

pub fn set_background_volume(session: &str, level: f32) -> bool {
    let Some((_, volume)) = other_sessions().into_iter().find(|(id, _)| id == session) else { return false };
    unsafe { volume.SetMasterVolume(level.clamp(0.0, 1.0), std::ptr::null()) }.is_ok()
}

/// RMS on the Mac's meter scale (`AudioSignalMeter.normalized`): −60 dB and below is 0, 0 dB is 1.
pub fn level(samples: &[f32]) -> f32 {
    if samples.is_empty() { return 0.0; }
    let square: f64 = samples.iter().map(|&sample| f64::from(sample) * f64::from(sample)).sum();
    let rms = (square / samples.len() as f64).sqrt() as f32;
    if rms <= 0.0 { return 0.0; }
    ((20.0 * rms.log10() + 60.0) / 60.0).clamp(0.0, 1.0)
}

#[cfg(test)]
mod tests {
    use super::level;

    #[test]
    fn meter_follows_the_macs_decibel_scale() {
        assert_eq!(level(&[]), 0.0);
        assert_eq!(level(&[0.0; 800]), 0.0);
        assert!((level(&[1.0; 800]) - 1.0).abs() < 1e-6);
        // 0.001 is −60 dB, the floor.
        assert!(level(&[0.001; 800]) < 1e-4);
        // 0.0316 is about −30 dB, half way.
        assert!((level(&[0.031_622_8; 800]) - 0.5).abs() < 1e-3);
    }
}
