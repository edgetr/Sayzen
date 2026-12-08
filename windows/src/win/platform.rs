//! The engine's [`Platform`] on Windows.

use super::AppEvent;
use crate::engine::error::CommandError;
use crate::engine::providers::WhisperState;
use crate::engine::{Platform, Surface};
use serde_json::{json, Value};
use crate::engine::credentials::MasterKey;
use crate::engine::library::{InstalledApp, Transcript, WisprFlowRows};
use crate::engine::process::{Launch, OwnedChild, SearchPath, Shell};
use crate::engine::conversation::{speech::{Output, VoiceInfo}, Listening};
use crate::engine::recording::{Capture, FocusedField};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use tao::event_loop::EventLoopProxy;
use windows::core::{w, HSTRING, PCWSTR, PWSTR};
use windows::Win32::Foundation::{LocalFree, HLOCAL};
use windows::Win32::Security::Cryptography::{CryptProtectData, CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB};
use windows::Win32::Security::Authentication::Identity::{GetUserNameExW, NameDisplay};
use windows::Win32::System::Registry::{RegGetValueW, HKEY_CURRENT_USER, RRF_RT_REG_DWORD, RRF_RT_REG_SZ};
use windows::Win32::UI::Shell::ShellExecuteW;
use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;


pub struct WinPlatform {
    proxy: Mutex<EventLoopProxy<AppEvent>>,
    storage: PathBuf,
    hotkeys: Mutex<Option<super::hotkeys::Listener>>,
    hotkey_callback: std::sync::Arc<Mutex<Option<std::sync::Arc<dyn Fn(crate::engine::shortcuts::Action) + Send + Sync>>>>,
    speaker: super::speaking::Speaker,
    #[cfg(feature = "speech")]
    whisper: super::whisper::Whisper,
}

impl WinPlatform {
    pub fn new(proxy: EventLoopProxy<AppEvent>, storage: PathBuf) -> Self {
        super::clipboard::start();
        Self {
            proxy: Mutex::new(proxy), storage, hotkeys: Mutex::new(None), hotkey_callback: Default::default(), speaker: Default::default(),
            #[cfg(feature = "speech")]
            whisper: super::whisper::Whisper::new(),
        }
    }
    pub fn start_hotkeys(&self, settings: &Value) -> windows::core::Result<()> {
        let proxy = self.proxy.lock().unwrap().clone();
        super::hotkeys::overlay_proxy(proxy.clone());
        let callback = self.hotkey_callback.clone();
        #[cfg(all(feature = "speech", feature = "test-hooks"))]
        super::speech::test_trace("hotkeys-installed", 0);
        let listener = super::hotkeys::Listener::start(settings, move |action| {
            #[cfg(all(feature = "speech", feature = "test-hooks"))]
            super::speech::test_trace("hotkey-action", 0);
            let handler = callback.lock().unwrap().clone();
            if let Some(handler) = handler { handler(action.clone()); }
            use crate::engine::shortcuts::Action;
            let (event, payload) = match action {
                Action::Captured(binding) => { let display = crate::engine::hotkeys::display(&binding); ("hotkey-captured", json!({"binding": binding, "display_primary": display[0], "display_modifiers": display[1]})) },
                Action::CaptureCancelled => ("hotkey-capture-cancelled", Value::Null),
                // The engine's recorder handles the rest through the callback above.
                _ => return,
            };
            let _ = proxy.send_event(AppEvent::Emit { surface: Some(Surface::Main), event: event.into(), payload });
        })?;
        *self.hotkeys.lock().unwrap() = Some(listener);
        Ok(())
    }
    pub fn set_overlay_busy(&self, busy: bool) { super::conditions::set_busy(busy); }
    pub fn send(&self, event: AppEvent) { let _ = self.proxy.lock().unwrap().send_event(event); }
}

/// Reads a string value under HKEY_CURRENT_USER.
pub fn user_registry_string(key: &str, value: &str) -> Option<String> {
    let mut buffer = vec![0u16; 512];
    let mut size = (buffer.len() * 2) as u32;
    let status = unsafe {
        RegGetValueW(HKEY_CURRENT_USER, &HSTRING::from(key), &HSTRING::from(value), RRF_RT_REG_SZ, None,
                     Some(buffer.as_mut_ptr().cast()), Some(&mut size))
    };
    if status.is_err() { return None; }
    let length = (size as usize / 2).saturating_sub(1);
    Some(String::from_utf16_lossy(&buffer[..length.min(buffer.len())]))
}

/// Reads a DWORD value under HKEY_CURRENT_USER.
pub fn user_registry_dword(key: &str, value: &str) -> Option<u32> {
    let mut data = 0u32;
    let mut size = 4u32;
    let status = unsafe {
        RegGetValueW(HKEY_CURRENT_USER, &HSTRING::from(key), &HSTRING::from(value), RRF_RT_REG_DWORD, None,
                     Some((&mut data as *mut u32).cast()), Some(&mut size))
    };
    status.is_ok().then_some(data)
}

/// Settings › Personalization › Colors › Transparency effects.
pub fn transparency_enabled() -> bool {
    user_registry_dword(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "EnableTransparency") != Some(0)
}

pub fn open_url(url: &str) -> Result<(), CommandError> {
    let result = unsafe { ShellExecuteW(None, w!("open"), &HSTRING::from(url), PCWSTR::null(), PCWSTR::null(), SW_SHOWNORMAL) };
    if result.0 as isize > 32 { Ok(()) } else { Err(CommandError::invalid("The link could not be opened.")) }
}

/// Windows › Privacy & security › Microphone: off for every app, or off for desktop apps, blocks Sayzen.
fn microphone_allowed() -> bool {
    const STORE: &str = r"Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone";
    let everyone = user_registry_string(STORE, "Value");
    let desktop = user_registry_string(&format!(r"{STORE}\NonPackaged"), "Value");
    everyone.as_deref() != Some("Deny") && desktop.as_deref() != Some("Deny")
}

impl Platform for WinPlatform {
    fn copy_annotation(&self,text:&str,png:Option<&[u8]>)->Result<(),CommandError>{super::clipboard::copy_annotation(text,png)}
    fn set_annotation_recording(&self, active:bool) {
        use windows::Win32::UI::WindowsAndMessaging::*;
        unsafe { if let Ok(hwnd)=FindWindowW(w!("SayzenMainWindow"),w!("Sayzen")) {
            if SetWindowDisplayAffinity(hwnd,if active {WDA_EXCLUDEFROMCAPTURE}else{WDA_NONE}).is_err() {
                super::screen::EXCLUSION_FAILED.store(true,std::sync::atomic::Ordering::Relaxed);
            }
        }}
    }
    fn annotate_supported(&self)->bool { super::annotate::supported() }
    fn annotate_screen(&self,cancel:crate::engine::Cancellation,color:[u8;3],began:std::time::Instant)->Result<Box<dyn crate::engine::annotate::Screen>,CommandError>{super::annotate::open(cancel,color,began)}
    fn meeting_supported(&self)->bool{super::meetings::supported()}
    fn meeting_clients(&self)->Vec<crate::engine::meetings::model::Sighting>{super::meetings::clients()}
    fn meeting_loopback(&self,pid:u32)->Result<Box<dyn Listening>,CommandError>{super::meetings::Loopback::open(pid).map(|s|Box::new(s) as Box<dyn Listening>).map_err(|e|CommandError::invalid(e.to_string()))}

    fn apply_notes_access<'a>(&'a self, engine: &'a std::sync::Arc<crate::engine::Engine>) -> std::pin::Pin<Box<dyn std::future::Future<Output=()> + Send + 'a>> { Box::pin(super::notes_access::apply(engine)) }

    fn whisper_gpu_available(&self) -> Option<bool> {
        #[cfg(feature = "speech")]
        { super::speech::gpu_available() }
        #[cfg(not(feature = "speech"))]
        { None }
    }
    fn overlay_chrome(&self) -> Value { super::overlays::external_chrome() }
    fn install_update(&self, path: &Path) -> Result<(), CommandError> {
        // Force Restart Manager to close windowless MCP shims holding this installation open.
        // Our marker selects an explicit relaunch after replacement.
        let executable = std::env::current_exe()
            .map_err(|_| CommandError::invalid("The install folder could not be found."))?;
        let directory = executable.parent()
            .ok_or_else(|| CommandError::invalid("The install folder could not be found."))?;
        std::process::Command::new(path)
            // Preserve custom per-user installations instead of using Inno's last/default folder.
            .arg(format!("/DIR={}", directory.display()))
            .args(["--sayzen-update", "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART",
                "/CLOSEAPPLICATIONS", "/FORCECLOSEAPPLICATIONS", "/NORESTARTAPPLICATIONS"])
            .spawn()
            .map_err(|_| CommandError::invalid("The installer could not be started."))?;
        self.send(AppEvent::Quit);
        Ok(())
    }

    /// The display under the foreground window, named by its app (the exe; Windows gives no friendlier name here).
    fn screen_picture(&self) -> Option<crate::engine::recording::ScreenPicture> {
        let app = super::focus::context().ok().map(|context| context.executable);
        super::screen::picture(app, None)
    }

    fn assistant_may_interrupt(&self) -> bool { super::conditions::may_interrupt() }

    fn system_dark(&self) -> bool { super::appearance::apps_dark() }

    fn login_item(&self) -> Option<bool> { super::startup::enabled() }

    fn set_login_item(&self, on: bool) -> Result<(), CommandError> {
        super::startup::set(on).map_err(|message| CommandError::invalid(format!("Windows didn't change Open at login: {message}")))
    }

    fn focused_input(&self) -> bool {
        super::focus::Automation::new().map(|a| a.focused().map(|e| super::focus::editable(&e)).unwrap_or(false)).unwrap_or(false)
    }
    fn set_hotkey_callback(&self, callback: std::sync::Arc<dyn Fn(crate::engine::shortcuts::Action) + Send + Sync>) {
        *self.hotkey_callback.lock().unwrap() = Some(callback);
    }
    fn set_hotkey_session(&self, active: bool) {
        super::conditions::set_session_busy(active);
        if let Some(listener) = self.hotkeys.lock().unwrap().as_ref() { listener.matcher.lock().unwrap().set_session(active); }
    }
    fn set_hotkey_escape(&self, on: bool) {
        if let Some(listener) = self.hotkeys.lock().unwrap().as_ref() { listener.matcher.lock().unwrap().set_escape(on); }
    }
    fn hotkey_listener_ready(&self) -> bool { self.hotkeys.lock().unwrap().as_ref().is_some_and(super::hotkeys::Listener::running) }
    /// `NativeHotkeys.ensureInstalled`: a listener whose hook thread ended is started again with the current shortcuts.
    fn refresh_hotkey_listener(&self, settings: &Value) -> bool {
        if self.hotkey_listener_ready() { return true; }
        // The old listener's thread is joined outside the lock.
        let stale = self.hotkeys.lock().unwrap().take();
        drop(stale);
        self.start_hotkeys(settings).is_ok() && self.hotkey_listener_ready()
    }

    fn start_capture(&self, microphone: Option<&str>) -> Result<Box<dyn Capture>, CommandError> {
        #[cfg(any(debug_assertions, feature = "test-hooks"))]
        if let Some(path) = test_audio() {
            return WavCapture::open(&path).map(|capture| Box::new(capture) as Box<dyn Capture>)
                .map_err(|message| CommandError::coded(message, "capture_start_failed"));
        }
        super::audio::Capture::start(microphone).map(|capture| Box::new(Microphone(capture)) as Box<dyn Capture>)
            .map_err(|error| CommandError::coded(error.to_string(), "capture_start_failed"))
    }

    fn default_microphone(&self) -> Option<String> { super::audio::default_microphone() }

    fn start_listening(&self, microphone: Option<&str>) -> Result<Box<dyn Listening>, CommandError> {
        #[cfg(any(debug_assertions, feature = "test-hooks"))]
        if let Some(path) = test_audio() {
            return WavCapture::open(&path).map(|capture| Box::new(WavStream { capture, given: 0 }) as Box<dyn Listening>)
                .map_err(|message| CommandError::coded(message, "capture_start_failed"));
        }
        super::audio::Capture::listen(microphone).map(|capture| Box::new(Stream(capture)) as Box<dyn Listening>)
            .map_err(|error| CommandError::coded(error.to_string(), if error == super::audio::CaptureError::Blocked { "microphone_denied" } else { "capture_start_failed" }))
    }

    fn screen_away(&self) -> bool { super::conditions::screen_away() }
    fn battery_low(&self) -> bool { super::conditions::battery_low() }
    fn speech_voices(&self) -> Vec<VoiceInfo> { super::speaking::voices() }
    fn region(&self) -> Option<String> { super::speaking::region() }
    fn speak(&self, text: &str, voice: Option<&str>, rate: f64, output: Output, finished: std::sync::Arc<dyn Fn() + Send + Sync>) {
        self.speaker.speak(text, voice, rate, output, finished)
    }
    fn stop_speaking(&self) { self.speaker.stop() }
    fn is_speaking(&self) -> bool { self.speaker.is_speaking() }
    fn speech_interruptible(&self, microphone: Option<&str>) -> bool { super::audio::interruptible(microphone) }
    fn background_sessions(&self) -> Vec<String> { super::audio::background_sessions() }
    fn background_volume(&self, session: &str) -> Option<f32> { super::audio::background_volume(session) }
    fn set_background_volume(&self, session: &str, volume: f32) -> bool { super::audio::set_background_volume(session, volume) }

    fn play_sound(&self, cue: &str) { super::sounds::play(cue) }

    fn insertion_target(&self) -> Option<crate::engine::InsertionTarget> { super::focus::target() }
    fn insert_target(&self, text: &str, target: Option<&crate::engine::InsertionTarget>, cancel: &crate::engine::Cancellation, copy: bool, enter: bool) -> Result<bool, CommandError> {
        super::insert::insert_target(text, target, cancel, copy, enter).map(|v| v == super::insert::InsertOutcome::Inserted).map_err(|_| CommandError::invalid("Text could not be inserted."))
    }
    fn read_field(&self, target: &crate::engine::InsertionTarget, deadline: std::time::Instant) -> Option<FocusedField> {
        let result = super::focus::field(target, deadline).map(|(owner, value)| FocusedField { owner, value, caret: None });
        #[cfg(all(feature = "speech", feature = "test-hooks"))]
        super::speech::test_trace(if result.is_some() { "field-read-ok" } else { "field-read-miss" }, 1);
        result
    }

    fn focused_context(&self) -> Result<Value, CommandError> {
        super::focus::context().map(|v| serde_json::to_value(v).unwrap()).map_err(|_| CommandError::invalid("Focused app is unavailable."))
    }
    fn insert_text(&self, text: &str, copy: bool, enter: bool) -> Result<bool, CommandError> {
        super::insert::insert(text, copy, enter).map(|v| v == super::insert::InsertOutcome::Inserted).map_err(|_| CommandError::invalid("Text could not be inserted."))
    }
    fn configure_hotkeys(&self, settings: &Value) {
        if let Some(listener) = self.hotkeys.lock().unwrap().as_ref() { listener.matcher.lock().unwrap().configure(settings); }
    }
    fn capture_hotkey(&self, enabled: bool) {
        if let Some(listener) = self.hotkeys.lock().unwrap().as_ref() { listener.matcher.lock().unwrap().capture(enabled); }
    }

    fn full_user_name(&self) -> String {
        let mut size = 256u32;
        let mut buffer = vec![0u16; size as usize];
        let ok = unsafe { GetUserNameExW(NameDisplay, Some(PWSTR(buffer.as_mut_ptr())), &mut size) };
        if ok && size > 0 { return String::from_utf16_lossy(&buffer[..size as usize]); }
        std::env::var("USERNAME").unwrap_or_default()
    }

    fn permissions(&self) -> Value {
        // Windows has no Accessibility, Input Monitoring or Screen Recording permission for desktop apps.
        let microphone = microphone_allowed();
        json!({ "microphone": microphone, "accessibility": true, "microphone_granted": microphone, "accessibility_granted": true,
                "microphone_denied": !microphone, "input_monitoring": true, "screen_recording": true })
    }

    fn microphones(&self, include_virtual: bool) -> Vec<Value> {
        super::audio::input_devices(include_virtual)
    }

    fn open_url(&self, url: &str) -> Result<(), CommandError> { open_url(url) }

    fn copy_text(&self, text: &str) -> Result<(), CommandError> {
        set_clipboard_text(text).map_err(|_| CommandError::invalid("The text could not be copied."))
    }

    fn master_key(&self) -> Result<MasterKey, CommandError> { master_key(&self.storage) }

    fn emit(&self, surface: Option<Surface>, event: &str, payload: Value) {
        self.send(AppEvent::Emit { surface, event: event.to_owned(), payload });
    }

    fn overlay_snapshot(&self, surface: Surface, snapshot: Value) {
        self.send(AppEvent::Snapshot { surface, snapshot });
    }

    #[cfg(feature = "speech")]
    fn whisper_state(&self) -> WhisperState { self.whisper.state() }
    /// Built without whisper.cpp: no model is downloaded or loaded.
    #[cfg(not(feature = "speech"))]
    fn whisper_state(&self) -> WhisperState { WhisperState::none() }

    #[cfg(feature = "speech")]
    fn prepare_whisper(&self, model: &str, changed: std::sync::Arc<dyn Fn() + Send + Sync>) -> Result<(), CommandError> { self.whisper.prepare(model, changed) }
    #[cfg(feature = "speech")]
    fn cancel_whisper_preparation(&self) { self.whisper.cancel() }
    #[cfg(feature = "speech")]
    fn delete_whisper_model(&self, model: &str) -> Result<(), CommandError> { self.whisper.delete(model) }

    fn app_icon(&self, exe: &str) -> Option<String> { super::library::app_icon(exe) }
    fn clipboard_records(&self, query: &str) -> Value { super::clipboard::records(query) }
    fn clipboard_image(&self) -> Option<crate::engine::recording::ScreenPicture> { super::clipboard::image() }
    fn clipboard_text(&self) -> Option<String> { super::library::clipboard_text() }

    fn save_file_dialog(&self, suggested_name: &str, filter_name: &str, extension: &str) -> Option<PathBuf> {
        super::library::save_file_dialog(suggested_name, filter_name, extension)
    }

    #[cfg(all(feature = "speech", feature = "test-hooks"))]
    fn test_speech_event(&self, event: &str, value: u64) { super::speech::test_trace(event, value); }
    #[cfg(feature = "speech")]
    fn transcribe_cancellable(&self, samples: Vec<f32>, language: &str, cancel: crate::engine::Cancellation) -> Result<Transcript, CommandError> { self.whisper.transcribe_cancellable(samples, language, cancel) }
    #[cfg(feature = "speech")]
    fn whisper_cpu_only(&self) -> bool { self.whisper.cpu_only() }
    #[cfg(feature = "speech")]
    fn transcribe(&self, samples: Vec<f32>, language: &str) -> Result<Transcript, CommandError> { self.whisper.transcribe(samples, language) }
    /// Built without whisper.cpp (a Mac type-checking the shell): nothing is heard.
    #[cfg(not(feature = "speech"))]
    fn transcribe(&self, _samples: Vec<f32>, _language: &str) -> Result<Transcript, CommandError> {
        Err(CommandError::not_ported("transcribe"))
    }

    fn installed_apps(&self) -> Vec<InstalledApp> { super::library::installed_apps() }

    fn is_ordinary_word(&self, word: &str) -> bool { super::library::is_ordinary_word(word) }

    fn read_wispr_flow(&self) -> Result<Option<WisprFlowRows>, CommandError> { super::library::read_wispr_flow() }

    fn search_path(&self) -> SearchPath { super::process::search_path() }

    fn spawn(&self, launch: &Launch) -> std::io::Result<OwnedChild> { super::process::spawn(launch) }

    fn command_shell(&self) -> Shell { super::process::shell() }

    fn open_path(&self, path: &Path) -> Result<(), CommandError> {
        if !path.exists() { return Err(CommandError::invalid("The selected item could not be opened.")); }
        open_url(&path.to_string_lossy())
    }

    fn open_app(&self, app: &InstalledApp) -> Result<(), CommandError> { super::library::open_installed_app(app) }

    fn pick_folder(&self, start: Option<&Path>) -> Option<PathBuf> { super::library::pick_folder(start) }

    fn menu_text(&self, key: &str) -> String { super::strings::Strings::load().get(key) }


    fn keep_awake(&self, on: bool) { super::agents::keep_awake(on) }

    fn open_folder(&self, path: &Path) -> Result<(), CommandError> { super::agents::open_folder(path) }

    #[cfg(feature = "speech")]
    fn models_directory(&self) -> Option<PathBuf> { super::speech::models_directory() }

    fn reveal_in_explorer(&self, path: &Path) -> Result<(), CommandError> { super::agents::reveal(path) }

    fn run_in_terminal(&self, script: &Path) -> Result<(), CommandError> { super::agents::run_in_terminal(script) }
}

/// The microphone as the engine's recorder sees it.
struct Microphone(super::audio::Capture);

impl Capture for Microphone {
    fn level(&self) -> f32 { self.0.level() }
    fn recent(&self, seconds: f64) -> (Vec<f32>, usize) { self.0.recent((seconds * f64::from(super::audio::SAMPLE_RATE)) as usize) }
    fn lost(&self) -> bool { self.0.lost() }
    fn stop(self: Box<Self>) -> Vec<f32> { self.0.stop() }
}

/// The microphone as a conversation and "Hey Sayzen" hear it: handed over as it comes.
struct Stream(super::audio::Capture);

impl Listening for Stream {
    fn started_at(&self) -> Option<std::time::Instant> { self.0.started_at() }
    fn dropped(&mut self) -> usize { self.0.dropped() }
    fn take(&mut self) -> Vec<f32> { self.0.take() }
    fn lost(&self) -> bool { self.0.lost() }
}

/// Debug or explicit test-hooks builds only, for testing speech on a PC that must stay silent: with `SAYZEN_TEST_AUDIO` naming a 16 kHz mono
/// 16-bit PCM WAV, every recording "hears" that file instead of the microphone, at real-time speed, so live words and
/// the stop rules behave as they would. Make one with .NET's SpeechSynthesizer.SetOutputToWaveFile and a
/// SpeechAudioFormatInfo(16000, Sixteen, Mono); nothing is ever played.
///
/// Several files, separated by `;`, are heard in turn, one per opening of the microphone, starting over after the last:
/// `wake.wav;question.wav` lets "Hey Sayzen" hear the first and the conversation it starts the second. A conversation
/// or "Hey Sayzen" hears its file once, then quiet, for as long as it listens.
#[cfg(any(debug_assertions, feature = "test-hooks"))]
fn test_audio() -> Option<std::path::PathBuf> {
    static NEXT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
    let files: Vec<std::path::PathBuf> = std::env::split_paths(&std::env::var_os("SAYZEN_TEST_AUDIO")?).filter(|p| !p.as_os_str().is_empty()).collect();
    if files.is_empty() { return None; }
    let index = NEXT.fetch_add(1, std::sync::atomic::Ordering::SeqCst) % files.len();
    Some(files[index].clone())
}

#[cfg(any(debug_assertions, feature = "test-hooks"))]
struct WavCapture { samples: Vec<f32>, started: std::time::Instant }

/// The test file as a listening stream: real time, then quiet.
#[cfg(any(debug_assertions, feature = "test-hooks"))]
struct WavStream { capture: WavCapture, given: usize }

#[cfg(any(debug_assertions, feature = "test-hooks"))]
impl Listening for WavStream {
    fn take(&mut self) -> Vec<f32> {
        let now = (self.capture.started.elapsed().as_secs_f64() * 16_000.0) as usize;
        let piece = (self.given..now).map(|i| self.capture.samples.get(i).copied().unwrap_or(0.0)).collect();
        self.given = now.max(self.given);
        piece
    }
    fn lost(&self) -> bool { false }
}

#[cfg(any(debug_assertions, feature = "test-hooks"))]
impl WavCapture {
    fn open(path: &std::path::Path) -> Result<Self, String> {
        let data = std::fs::read(path).map_err(|error| format!("The test audio couldn't be read: {error}"))?;
        if data.len() < 12 || &data[0..4] != b"RIFF" || &data[8..12] != b"WAVE" { return Err("The test audio isn't a WAV file.".into()); }
        let (mut at, mut format, mut samples) = (12usize, None, None);
        while at + 8 <= data.len() {
            let size = u32::from_le_bytes(data[at + 4..at + 8].try_into().unwrap()) as usize;
            let body = &data[at + 8..(at + 8 + size).min(data.len())];
            match &data[at..at + 4] {
                b"fmt " if body.len() >= 16 => format = Some((
                    u16::from_le_bytes([body[0], body[1]]), u16::from_le_bytes([body[2], body[3]]),
                    u32::from_le_bytes(body[4..8].try_into().unwrap()), u16::from_le_bytes([body[14], body[15]]))),
                b"data" => samples = Some(body),
                _ => {}
            }
            at += 8 + size + (size & 1);
        }
        if format != Some((1, 1, 16_000, 16)) { return Err("The test audio must be 16 kHz mono 16-bit PCM.".into()); }
        let body = samples.ok_or("The test audio has no samples.")?;
        let samples: Vec<f32> = body.chunks_exact(2).map(|pair| f32::from(i16::from_le_bytes([pair[0], pair[1]])) / 32_768.0).collect();
        #[cfg(all(feature = "test-hooks", feature = "speech"))]
        super::speech::test_trace("wav-open", samples.len() as u64);
        Ok(Self { samples, started: std::time::Instant::now() })
    }
    fn heard(&self) -> usize { ((self.started.elapsed().as_secs_f64() * 16_000.0) as usize).min(self.samples.len()) }
}

#[cfg(any(debug_assertions, feature = "test-hooks"))]
impl Capture for WavCapture {
    fn level(&self) -> f32 {
        let end = self.heard();
        let window = &self.samples[end.saturating_sub(800)..end];
        let rms = (window.iter().map(|s| s * s).sum::<f32>() / window.len().max(1) as f32).sqrt();
        ((20.0 * rms.max(1e-6).log10() + 60.0) / 60.0).clamp(0.0, 1.0)
    }
    fn recent(&self, seconds: f64) -> (Vec<f32>, usize) {
        let end = self.heard();
        let start = end.saturating_sub((seconds * 16_000.0) as usize);
        (self.samples[start..end].to_vec(), end)
    }
    fn lost(&self) -> bool { false }
    fn stop(self: Box<Self>) -> Vec<f32> { self.samples }
}

pub fn set_clipboard_text(text: &str) -> windows::core::Result<()> { super::insert::copy(text) }

/// The master key lives in `master.key`, protected by DPAPI for this Windows user: another user, or the file
/// copied to another PC, cannot open it. A file that exists but won't open is never replaced, so the secrets sealed
/// under it are not lost.
pub fn master_key(storage: &std::path::Path) -> Result<MasterKey, CommandError> {
    let unavailable = || CommandError::storage("Sayzen couldn't reach its saved keys.", "credentials_unavailable");
    let path = storage.join("master.key");
    match std::fs::read(&path) {
      Ok(blob) => {
        let key = dpapi(&blob, false).ok_or_else(unavailable)?;
        return key.as_slice().try_into().map_err(|_| unavailable());
      }
      Err(e) if e.kind() == std::io::ErrorKind::NotFound => {},
      Err(_) => return Err(unavailable()),
    }
    let key: MasterKey = rand::random();
    let blob = dpapi(&key, true).ok_or_else(unavailable)?;
    crate::engine::settings::write_atomic(&path, &blob).map_err(|_| unavailable())?;
    Ok(key)
}

/// Protects (or opens) bytes with DPAPI for the current user, bound to Sayzen by its entropy.
fn dpapi(data: &[u8], protect: bool) -> Option<Vec<u8>> {
    const ENTROPY: &[u8] = b"Sayzen Credentials";
    let input = CRYPT_INTEGER_BLOB { cbData: data.len() as u32, pbData: data.as_ptr() as *mut u8 };
    let entropy = CRYPT_INTEGER_BLOB { cbData: ENTROPY.len() as u32, pbData: ENTROPY.as_ptr() as *mut u8 };
    let mut output = CRYPT_INTEGER_BLOB::default();
    unsafe {
        let result = if protect {
            CryptProtectData(&input, w!("Sayzen"), Some(&entropy), None, None, CRYPTPROTECT_UI_FORBIDDEN, &mut output)
        } else {
            CryptUnprotectData(&input, None, Some(&entropy), None, None, CRYPTPROTECT_UI_FORBIDDEN, &mut output)
        };
        result.ok()?;
        let bytes = std::slice::from_raw_parts(output.pbData, output.cbData as usize).to_vec();
        let _ = LocalFree(Some(HLOCAL(output.pbData.cast())));
        Some(bytes)
    }
}
