//! Sayzen's Windows engine: the commands the shared React pages send through `window.sayzen.invoke`, answered
//! with the same shapes as the Mac engine (Sources/Sayzen). Nothing in this module touches Windows directly;
//! the shell (`crate::win`) hands it a [`Platform`], so it builds and is tested on any machine.

pub mod annotate;
mod async_work;
pub mod account;
pub mod account_relay;
pub mod artwork;
pub mod clipboard;
pub mod agents;
pub mod assistant;
pub mod connections;
pub mod conversation;
pub mod credentials;
pub mod error;
pub mod hotkeys;
pub mod shortcuts;
pub mod library;
pub mod locations;
pub mod monitor;
pub mod meetings;
pub mod notes;
pub mod notes_access;
pub mod process;
pub mod providers;
pub mod recording;
pub mod settings;
pub mod tools;
pub mod updates;

use credentials::CredentialStore;
use error::{CommandError, CommandResult};
use serde_json::{json, Value};
use settings::SettingsStore;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

/// Which page sent a command. Each page is a surface, as on the Mac (`WebCoordinator`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Surface { Main, Overlay, Command, Toast }

impl Surface {
    pub fn label(self) -> &'static str {
        match self { Surface::Main => "main", Surface::Overlay => "overlay", Surface::Command => "command", Surface::Toast => "toast" }
    }
    pub fn page(self) -> &'static str {
        match self { Surface::Main => "app/index.html", Surface::Overlay => "app/voice.html", Surface::Command => "app/island.html", Surface::Toast => "app/toast.html" }
    }
}

/// What the engine needs from Windows.
/// Shared with blocking native operations; async owners cancel on drop.
#[derive(Clone, Default)]
pub struct Cancellation(std::sync::Arc<std::sync::atomic::AtomicBool>);
impl Cancellation {
    pub fn cancel(&self) { self.0.store(true, std::sync::atomic::Ordering::SeqCst); }
    pub fn is_cancelled(&self) -> bool { self.0.load(std::sync::atomic::Ordering::SeqCst) }
    pub fn guard(&self) -> CancelOnDrop { CancelOnDrop(self.clone()) }
}
pub struct CancelOnDrop(Cancellation);
impl Drop for CancelOnDrop { fn drop(&mut self) { self.0.cancel(); } }

/// Opaque, turn-local destination; no field contents cross this boundary.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InsertionTarget {
    pub window: usize,
    pub field: String,
}

pub trait Platform: Send + Sync {
    fn copy_annotation(&self,text:&str,_png:Option<&[u8]>)->Result<(),CommandError>{self.copy_text(text)}
    fn annotate_supported(&self)->bool {false}
    fn annotate_screen(&self,_cancel:Cancellation,_color:[u8;3],_began:std::time::Instant)->Result<Box<dyn annotate::Screen>,CommandError>{Err(CommandError::not_ported("annotate_screen"))}

    fn meeting_clients(&self) -> Vec<meetings::model::Sighting> { vec![] }
    fn meeting_supported(&self) -> bool { false }
    fn meeting_loopback(&self, _pid:u32) -> Result<Box<dyn conversation::Listening>,CommandError> { Err(CommandError::invalid("Process loopback is unavailable.")) }
    fn apply_notes_access<'a>(&'a self, _engine: &'a Arc<Engine>) -> std::pin::Pin<Box<dyn std::future::Future<Output=()> + Send + 'a>> { Box::pin(async {}) }

    fn app_icon(&self, _exe: &str) -> Option<String> { None }
    fn clipboard_records(&self, _query: &str) -> Value { json!([]) }
    fn clipboard_image(&self) -> Option<recording::ScreenPicture> { None }
    /// Implementations must validate identity, secure/focus state and deadline before reading any value.
    fn read_field(&self, _target: &InsertionTarget, _deadline: std::time::Instant) -> Option<recording::FocusedField> { None }
    fn insertion_target(&self) -> Option<InsertionTarget> { None }
    fn insert_target(&self, text: &str, target: Option<&InsertionTarget>, cancel: &Cancellation, copy: bool, enter: bool) -> Result<bool, CommandError> {
        if cancel.is_cancelled() { return Err(CommandError::invalid("Insertion cancelled.")); }
        if target.is_none() || self.insertion_target().as_ref() != target {
            self.copy_text(text)?;
            return Ok(false);
        }
        self.insert_text(text, copy, enter)
    }
    /// Launches the verified installer and exits only after launch succeeds.
    fn install_update(&self, _path: &Path) -> Result<(), CommandError> { Err(CommandError::invalid("Installer unavailable.")) }

    /// Blocking native input services. Call from a worker, never the window thread.
    fn focused_context(&self) -> Result<Value, CommandError> { Err(CommandError::not_ported("focused_context")) }
    fn insert_text(&self, _text: &str, _copy: bool, _enter: bool) -> Result<bool, CommandError> { Err(CommandError::not_ported("insert_text")) }
    fn configure_hotkeys(&self, _settings: &Value) {}
    fn capture_hotkey(&self, _enabled: bool) {}
    fn focused_input(&self) -> bool { false }
    fn set_hotkey_callback(&self, _callback: std::sync::Arc<dyn Fn(shortcuts::Action) + Send + Sync>) {}
    fn set_annotation_recording(&self, _active: bool) {}
    fn set_hotkey_session(&self, _active: bool) {}
    /// Esc belongs to a conversation on screen even while nothing records: the shortcuts take it then
    /// (`conversationTakesEscape`) and send `Action::Escape`.
    fn set_hotkey_escape(&self, _on: bool) {}
    /// Whether the shortcut listener runs (Settings' `get_fn_key_usage`).
    fn hotkey_listener_ready(&self) -> bool { false }
    /// Starts the shortcut listener again when it isn't running (`NativeHotkeys.refreshListener`), and says whether it
    /// runs now.
    fn refresh_hotkey_listener(&self, _settings: &Value) -> bool { self.hotkey_listener_ready() }

    /// Opens the microphone (the system's input, or the endpoint `microphone` names) and records 16 kHz mono. It
    /// blocks until the stream runs: call it off the async threads.
    fn start_capture(&self, _microphone: Option<&str>) -> Result<Box<dyn recording::Capture>, CommandError> { Err(CommandError::not_ported("start_capture")) }
    /// Downloads the model if needed and loads it, in the background, calling `changed` whenever `whisper_state` moves
    /// on (progress, ready, failed). A recording made meanwhile waits for it.
    fn prepare_whisper(&self, _model: &str, _changed: Arc<dyn Fn() + Send + Sync>) -> Result<(), CommandError> { Err(CommandError::not_ported("sayzen_load_whisper")) }
    /// Stops a download or load under way; a stopped download leaves no partial file.
    fn cancel_whisper_preparation(&self) {}
    /// Deletes a downloaded model, unloading it first when it is the one loaded.
    fn delete_whisper_model(&self, _model: &str) -> Result<(), CommandError> { Err(CommandError::not_ported("sayzen_delete_whisper_model")) }
    /// Opens the microphone for listening that goes on, a conversation or "Hey Sayzen": 16 kHz mono handed over as it
    /// arrives and kept nowhere. It blocks until the stream runs: call it off the async threads.
    fn default_microphone(&self) -> Option<String> { None }
    fn start_listening(&self, _microphone: Option<&str>) -> Result<Box<dyn conversation::Listening>, CommandError> { Err(CommandError::not_ported("start_listening")) }
    /// The screen is locked or off (or the session disconnected): nothing listens, and nothing is said to the room.
    /// Unknown counts as away.
    fn screen_away(&self) -> bool { true }
    /// On battery below a fifth: "Hey Sayzen" doesn't listen.
    fn battery_low(&self) -> bool { false }
    /// The PC's voices for reading answers aloud.
    fn speech_voices(&self) -> Vec<conversation::speech::VoiceInfo> { vec![] }
    /// The person's region ("GB"), for an English voice from where they live.
    fn region(&self) -> Option<String> { None }
    /// Says `text` in `voice` (Windows' choice when `None`) at `rate` (1 is normal), after anything already being said,
    /// without waiting. `Output::Nowhere` synthesizes it and plays nothing. `finished` is called once it was said or
    /// stopped.
    fn speak(&self, _text: &str, _voice: Option<&str>, _rate: f64, _output: conversation::speech::Output, _finished: Arc<dyn Fn() + Send + Sync>) {}
    /// Stops what is being said and what waits to be.
    fn stop_speaking(&self) {}
    fn is_speaking(&self) -> bool { false }
    /// Whether speech may interrupt a spoken answer: the microphone (`None` for the system's) is a Bluetooth headset
    /// that is also the output, so Sayzen's voice doesn't reach it (`MicrophoneDevices.canInterruptSpeech`).
    fn speech_interruptible(&self, _microphone: Option<&str>) -> bool { false }
    /// Other apps' audio sessions on the output, by a stable identifier. Never Sayzen's own, never the master volume.
    fn background_sessions(&self) -> Vec<String> { vec![] }
    /// A session's own volume, 0…1, or `None` when it is gone.
    fn background_volume(&self, _session: &str) -> Option<f32> { None }
    /// Sets a session's own volume; false when it is gone or refused.
    fn set_background_volume(&self, _session: &str, _volume: f32) -> bool { false }
    /// Plays one of `Resources/Sounds` (`recording-start`, `recording-stop`, `recording-blocked`) without waiting.
    /// Nothing plays while `SAYZEN_SILENT=1` is set.
    fn play_sound(&self, _cue: &str) {}
    /// One picture of the display under the foreground window, Sayzen's own windows left out; `None` when it can't be
    /// taken. It blocks.
    fn screen_picture(&self) -> Option<recording::ScreenPicture> { None }
    /// The focused text field's value, for learning from corrections; `None` for a password field or none. It blocks.
    #[cfg(test)]
    fn focused_field(&self) -> Option<recording::FocusedField> { None }
    /// The overlay snapshot's fields only the shell knows: its glass, the island's shape and the marker's state.
    fn overlay_chrome(&self) -> Value {
        json!({"glass": false, "glassEpoch": 0, "glassLook": null, "islandGlass": false, "islandGlassEpoch": 0, "menuBarHeight": 0,
               "agentsExpanded": false, "awake": false, "notchWidth": 188, "notchHeight": 0})
    }
    /// The island's minimised marker as its page draws it, for noticing the pointer resting on it.
    fn set_island_marker(&self, _width: f64, _height: f64, _top: f64) {}


    /// The signed-in person's display name, for the profile ("Ege Süren").
    fn full_user_name(&self) -> String;
    /// Safe default until the shell supplies lock, sleep, recording and idle state.
    fn assistant_may_interrupt(&self) -> bool { false }
    /// Whether the system starts Sayzen at sign-in now, or `None` where Sayzen doesn't manage it (the Mac's
    /// `systemLoginItem`): Open at login shows what the system has, so switching it off there turns the switch off.
    /// Whether Whisper has a GPU to run on here, once the speech backends know; `None` leaves onboarding's own pick.
    #[allow(dead_code, reason = "platform capability implemented by the Windows shell")]
    fn whisper_gpu_available(&self) -> Option<bool> { None }
    /// Whether the system's apps are dark, for the "auto" appearance.
    fn system_dark(&self) -> bool { true }
    fn login_item(&self) -> Option<bool> { None }
    /// Has the system start Sayzen at sign-in, or stop doing so.
    fn set_login_item(&self, _on: bool) -> Result<(), CommandError> { Ok(()) }
    /// `check_permissions`, in the Mac's shape.
    fn permissions(&self) -> Value;
    fn microphones(&self, include_virtual: bool) -> Vec<Value>;
    fn open_url(&self, url: &str) -> Result<(), CommandError>;
    fn copy_text(&self, text: &str) -> Result<(), CommandError>;
    /// The 32-byte key that seals `credentials.sealed`, made on first use and kept for this user only.
    fn master_key(&self) -> Result<credentials::MasterKey, CommandError>;
    /// Sends an event to one page, or to every page with `None`.
    fn emit(&self, surface: Option<Surface>, event: &str, payload: Value);
    /// Hands the island or the pill its state (`window.SayzenOverlayAdapter.apply`), as the Mac's overlays get it.
    fn overlay_snapshot(&self, surface: Surface, snapshot: Value);
    /// What speech-to-text has downloaded, loaded or is preparing, for Settings' models.
    fn whisper_state(&self) -> providers::WhisperState;
    /// The clipboard's text, for snippets' `{sz.clipboard}`.
    fn clipboard_text(&self) -> Option<String>;
    /// Asks where to save a file, suggesting `suggested_name`; `None` when the person cancels. It blocks: call it off
    /// the async threads.
    fn save_file_dialog(&self, suggested_name: &str, filter_name: &str, extension: &str) -> Option<PathBuf>;
    /// Test metrics only; never pass field text or transcripts to this observer.
    #[cfg(feature = "test-hooks")]
    fn test_speech_event(&self, _event: &str, _value: u64) {}
    /// CPU encoders cannot cheaply preempt a live pass for the final recording.
    fn whisper_cpu_only(&self) -> bool { false }
    /// Speech-to-text of 16 kHz mono samples in "en" or "auto". It blocks: call it off the async threads.
    fn transcribe_cancellable(&self, samples: Vec<f32>, language: &str, cancel: Cancellation) -> Result<library::Transcript, CommandError> {
        if cancel.is_cancelled() { return Err(CommandError::invalid("Transcription cancelled.")); }
        self.transcribe(samples, language)
    }
    fn transcribe(&self, samples: Vec<f32>, language: &str) -> Result<library::Transcript, CommandError>;
    /// The apps installed for this user, by executable.
    fn installed_apps(&self) -> Vec<library::InstalledApp>;
    /// Whether a lowercase word is an ordinary English word, for learning from corrections.
    fn is_ordinary_word(&self, word: &str) -> bool;
    /// Wispr Flow's dictionary and snippet rows, read-only; `None` when it has no profile on this PC.
    fn read_wispr_flow(&self) -> Result<Option<library::WisprFlowRows>, CommandError>;
    /// Where every program Sayzen starts is looked up, and the PATH it runs with: the one a new terminal gets. On
    /// Windows the machine's and then the user's `Path` from the registry, expanded, then Sayzen's own and the usual
    /// install folders, absolute folders only; with `PATHEXT`. Agents, git, MCP servers and commands find the same
    /// node, npx, uvx and git the person's terminal does.
    fn search_path(&self) -> process::SearchPath;
    /// Starts a program with piped standard input, output and error and only the environment it is given, owned so
    /// that ending it ends everything it started: on Windows suspended, in a kill-on-close job object, then resumed,
    /// with no console window, and a batch file through `cmd.exe` with Rust's batch escaping.
    fn spawn(&self, launch: &process::Launch) -> std::io::Result<process::OwnedChild>;
    /// The shell `run_command` uses: PowerShell on Windows (`pwsh` when installed).
    fn command_shell(&self) -> process::Shell;
    /// Opens a file or folder with its default app.
    fn open_path(&self, path: &Path) -> Result<(), CommandError>;
    /// Starts an installed app.
    fn open_app(&self, app: &library::InstalledApp) -> Result<(), CommandError>;
    /// Asks for a folder, starting in `start`; `None` when the person cancels. It blocks: call it off the async threads.
    fn pick_folder(&self, start: Option<&Path>) -> Option<PathBuf>;
    /// Words from i18n/en/menu.json for what Sayzen shows outside its pages (the sign-in page).
    fn menu_text(&self, key: &str) -> String;
    /// Keeps the PC from sleeping when idle while `on`, as `caffeinate -i` does; the display may still sleep.
    fn keep_awake(&self, on: bool);
    /// Where speech models are downloaded, when the shell has them.
    fn models_directory(&self) -> Option<PathBuf> { None }
    /// Opens File Explorer on the folder holding `path`, with it selected (Finder's `activateFileViewerSelecting`).
    /// The caller has validated the path. It blocks.
    fn reveal_in_explorer(&self, _path: &Path) -> Result<(), CommandError> { Err(CommandError::not_ported("reveal_in_explorer")) }
    /// Shows a folder in Explorer.
    fn open_folder(&self, path: &std::path::Path) -> Result<(), CommandError>;
    /// Runs a PowerShell script in a console window the person sees and types in: an agent's install or sign-in.
    fn run_in_terminal(&self, script: &std::path::Path) -> Result<(), CommandError>;
}

pub struct Engine {
    pub annotate: annotate::Annotate,
    pub account: account::Account,
    pub meetings: meetings::Meetings,
    pub platform: Arc<dyn Platform>,
    pub storage: PathBuf,
    pub credentials: Arc<CredentialStore>,
    pub library: library::Library,
    pub notes: notes::Store,
    pub notes_access: Mutex<notes_access::Access>,
    pub notes_access_gate: tokio::sync::Mutex<()>,
    pub note_chats: notes::chat::Chats,
    pub tools: tools::Tools,
    pub connections: connections::Connections,
    pub agents: agents::Agents,
    pub updates: Arc<updates::Updater>,
    pub assistant: assistant::Assistant,
    pub recording: recording::Recorder,
    pub voice: conversation::Voice,
    pub monitor: monitor::Monitor,
    settings: Mutex<SettingsStore>,
    providers: providers::State,
    pending_open_screen: Mutex<Option<String>>,
}

const MAIN_ONLY_COMMANDS: &[&str] = &[
    "update_settings_intent",
    "complete_onboarding",
    "reset_onboarding",
    "mark_onboarding_reached_tryit",
    "sayzen_save_provider_settings",
    "sayzen_save_key",
    "sayzen_remove_key",
    "sayzen_refresh_models",
    "sayzen_load_whisper",
    "sayzen_cancel_whisper_download",
    "sayzen_delete_whisper_model",
    "delete_history_session",
    "delete_all_history",
    "retranscribe_session",
    "download_audio",
    "save_dictionary_term",
    "update_dictionary_term",
    "delete_dictionary_term",
    "delete_all_dictionary_terms",
    "scan_project_terms",
    "accept_correction_suggestion",
    "dismiss_correction_suggestion",
    "add_snippet",
    "edit_snippet",
    "delete_snippet",
    "save_command_preset",
    "delete_command_preset",
    "set_active_command_preset",
    "add_formatting_rule",
    "edit_formatting_rule",
    "delete_formatting_rule",
    "import_wisprflow",
    "connect_agent",
    "disconnect_agent",
    "update_agent_config",
    "set_agent_task_run",
    "install_agent",
    "sign_in_agent",
    "pick_agent_project_folder",
    "delete_agent_task",
    "app_restart",
];

impl Engine {
    pub fn new(platform: Arc<dyn Platform>, storage: PathBuf) -> Arc<Self> {
        Self::with_account(platform, storage, account::Configuration::current())
    }
    pub fn with_account(platform: Arc<dyn Platform>, storage: PathBuf, configuration: Option<account::Configuration>) -> Arc<Self> {
        let settings = Mutex::new(SettingsStore::open(&storage));
        let source = platform.clone();
        let credentials = Arc::new(CredentialStore::new(Some(storage.join(credentials::FILE_NAME)), Arc::new(move || source.master_key())));
        let providers = providers::State::new(&storage);
        let tools = tools::Tools::new(&storage);
        let connections = connections::Connections::new(connections::vault::Vault::new(credentials.clone(), platform.clone()));
        let agents = agents::Agents::new(storage.join("Agents"));
        updates::sweep(&storage.join("Updates"));
        let updates = updates::Updater::new(platform.clone(), storage.join("Updates"));
        let notes = notes::Store::live(storage.join("notes.sealed"), credentials.clone());
        let assistant = assistant::Assistant::open(&storage);
        let mut account = account::Account::new(credentials.clone(), platform.clone());
        account.configuration = configuration;
        let engine = Arc::new(Self { annotate: Default::default(), account, meetings: Default::default(), notes_access_gate: Default::default(), notes_access: Default::default(), notes, note_chats: Default::default(), assistant, recording: recording::Recorder::new(), voice: conversation::Voice::new(), monitor: Default::default(), updates, platform, storage, credentials, library: library::Library::new(), agents, tools, connections, settings, providers, pending_open_screen: Mutex::new(None) });
        notes::chat::install(&engine);
        if let Ok(rt)=tokio::runtime::Handle::try_current() {let weak=Arc::downgrade(&engine);rt.spawn(async move {if let Some(e)=weak.upgrade(){e.platform.apply_notes_access(&e).await;}}); }
        agents::host::install(&engine);
        conversation::install(&engine);
        if tokio::runtime::Handle::try_current().is_ok() { annotate::start(&engine); meetings::start(&engine); assistant::start(&engine); recording::start(&engine); conversation::start(&engine); }
        engine
    }

    pub fn settings(&self) -> Value { self.settings.lock().unwrap().settings_value() }

    /// "light" or "dark": the appearance setting, or the system's when it is "auto" (the Mac's `resolvedTheme`). The
    /// overlays and toasts take this, never the raw setting.
    pub fn resolved_theme(&self) -> &'static str {
        match self.settings().get("appearance").and_then(Value::as_str) {
            Some("light") => "light",
            Some("dark") => "dark",
            _ => if self.platform.system_dark() { "dark" } else { "light" },
        }
    }

    /// Open at login shows what the system has (the Mac's `followLoginItem`): turned off in Task Manager › Startup
    /// apps, or its entry gone, and the switch turns off too.
    fn follow_login_item(&self) {
        let Some(system) = self.platform.login_item() else { return };
        let mut store = self.settings.lock().unwrap();
        if store.settings.get("launch_at_login").and_then(Value::as_bool) == Some(system) { return; }
        let _ = store.apply_intent(&json!({"type": "set_boolean_preference", "key": "launch_at_login", "enabled": system}), &[]);
    }

    /// The island's whole snapshot (`WebCoordinator.snapshot()`): the Commands turn's fields, the Assistant's task
    /// rail and the agents' working tasks and waiting request, together, since each snapshot replaces the last.
    pub(crate) fn island_snapshot(&self, mut turn: Value) -> Value {
        let (working, permission) = agents::host::island(self);
        turn["annotate"] = annotate::snapshot(self);
        turn["meeting"] = self.meetings.snapshot();
        turn["assistantTasks"] = assistant::island_tasks(self);
        turn["agentsWorking"] = working;
        turn["agentPermission"] = permission;
        turn
    }

    /// Shows the island its state again after the Assistant's tasks or the agents changed.
    pub(crate) fn publish_island(&self) { recording::publish(self); }

    /// Opens a screen of the main window the next time its page asks (`take_open_screen`).
    pub fn request_open_screen(&self, screen: &str) {
        *self.pending_open_screen.lock().unwrap() = Some(screen.to_owned());
        self.platform.emit(Some(Surface::Main), "open-screen-requested", Value::Null);
    }

    pub async fn invoke(self: &Arc<Self>, command: &str, args: Value, surface: Surface) -> CommandResult {
        if surface != Surface::Main && MAIN_ONLY_COMMANDS.contains(&command) {
            return Err(CommandError::forbidden("This is changed in the main window."));
        }
        if let Some(result) = annotate::invoke(self, command, &args, surface).await { return result; }
        if let Some(result) = meetings::invoke(self, command, &args, surface).await { return result; }
        if let Some(result) = artwork::invoke(self, command, &args).await { return result; }
        if let Some(result) = notes_access::invoke(self, command, &args, surface).await { return result; }
        if let Some(result) = account::invoke(self, command, &args, surface).await { return result; }
        if let Some(result) = notes::invoke(self, command, &args, surface).await { return result; }
        if let Some(result) = assistant::invoke(self, command, &args, surface).await { return result; }
        if let Some(result) = recording::invoke(self, command, &args, surface).await { return result; }
        if let Some(result) = providers::invoke(self, command, &args, surface).await { return result; }
        if let Some(result) = tools::invoke(self, command, &args, surface).await { return result; }
        if let Some(result) = connections::invoke(self, command, &args, surface).await { return result; }
        if let Some(result) = agents::invoke(self, command, &args, surface).await { return result; }
        if let Some(result) = locations::invoke(self, command, &args, surface).await { return result; }
        let text = |key: &str| args.get(key).and_then(Value::as_str).unwrap_or("").to_owned();
        match command {
            "get_profile" => {
                let name = self.platform.full_user_name();
                let mut parts = name.split_whitespace();
                let first = parts.next().unwrap_or("").to_owned();
                let last = parts.collect::<Vec<_>>().join(" ");
                let done = self.settings.lock().unwrap().completed_onboarding();
                Ok(json!({ "first_name": first, "last_name": last, "has_completed_onboarding": done }))
            }
            "get_settings" => { self.follow_login_item(); Ok(self.settings()) }
            "complete_onboarding" | "reset_onboarding" | "mark_onboarding_reached_tryit" => {
                {
                    let mut store = self.settings.lock().unwrap();
                    match command {
                        "complete_onboarding" => store.set_saved_value("completedOnboarding", true.into())?,
                        "reset_onboarding" => {
                            store.set_saved_value("completedOnboarding", false.into())?;
                            store.set_saved_value("onboardingReachedTryIt", false.into())?;
                        }
                        _ => store.set_saved_value("onboardingReachedTryIt", true.into())?,
                    }
                }
                self.platform.emit(None, "profile-changed", Value::Null);
                if command == "complete_onboarding" { library::onboarding_completed(self); }
                // Try it: the shortcut listener is made sure of, and the page learns whether it runs (WebCoordinator).
                if command == "mark_onboarding_reached_tryit" {
                    let platform = self.platform.clone();
                    let settings = self.settings();
                    let ready = tokio::task::spawn_blocking(move || platform.refresh_hotkey_listener(&settings)).await.unwrap_or(false);
                    return Ok(json!({ "hotkey_listener_ready": ready }));
                }
                Ok(Value::Null)
            }
            "update_settings_intent" => {
                // Settings (Approve everything among them) change only from the main window; no overlay page needs to.
                if surface != Surface::Main { return Err(CommandError::forbidden("Settings are changed in the main window.")); }
                let intent = args.get("intent").filter(|v| v.is_object()).ok_or_else(|| CommandError::invalid("Missing settings change"))?;
                let include_virtual = self.settings().get("show_virtual_microphones").and_then(Value::as_bool).unwrap_or(false);
                let microphones = self.platform.microphones(include_virtual);
                // Open at login changes the system first: the switch only says on once Windows will really start Sayzen.
                let login = (intent.get("type").and_then(Value::as_str) == Some("set_boolean_preference")
                    && intent.get("key").and_then(Value::as_str) == Some("launch_at_login"))
                    .then(|| intent.get("enabled").and_then(Value::as_bool)).flatten();
                if let Some(on) = login { self.platform.set_login_item(on)?; }
                let (effects, settings) = {
                    let mut store = self.settings.lock().unwrap();
                    let effects = match store.apply_intent(intent, &microphones) {
                        Ok(effects) => effects,
                        Err(error) => {
                            if let Some(on) = login { let _ = self.platform.set_login_item(!on); }
                            return Err(error);
                        }
                    };
                    (effects, store.settings_value())
                };
                self.platform.emit(None, "settings-changed", settings.clone());
                meetings::settings_changed(self);
                // `applySettings`: a running microphone test stops; the page starts it again on the new settings.
                monitor::stop(self);
                self.platform.configure_hotkeys(&settings);
                if effects.retention_changed { self.platform.emit(None, "history-updated", Value::Null); }
                if effects.project_names_toggled { self.platform.emit(None, "dictionary-updated", Value::Null); }
                library::settings_changed(self, effects);
                agents::settings_changed(self);
                self.platform.apply_notes_access(self).await;
                Ok(settings)
            }
            "check_permissions" => Ok(self.platform.permissions()),
            // Windows never prompts a desktop app for the microphone: when it is blocked, its privacy page opens
            // (`ms-settings:privacy-microphone`, https://learn.microsoft.com/windows/apps/develop/launch/launch-settings-app)
            // and the answer is whether it is allowed now, as AppBackend's is. The pages check again on focus.
            "request_microphone_permission" => {
                let allowed = self.platform.permissions().get("microphone").and_then(Value::as_bool).unwrap_or(false);
                if !allowed { self.platform.open_url("ms-settings:privacy-microphone")?; }
                Ok(allowed.into())
            }
            "app_version" => Ok(env!("CARGO_PKG_VERSION").into()),
            "get_binding_display" => Ok(hotkeys::display(args.get("binding").unwrap_or(&Value::Null))),
            "get_binding_advisory" => Ok(hotkeys::advisory(args.get("binding").unwrap_or(&Value::Null))),
            "get_update_status" => Ok(self.updates.status()),
            "check_for_updates_now" => { self.updates.check(true); Ok(Value::Null) }
            "install_update" => {
                if surface != Surface::Main { return Err(CommandError::forbidden("Install updates from the main window.")); }
                self.updates.install(); Ok(Value::Null)
            }
            "get_microphone_list" => {
                let include_virtual = self.settings().get("show_virtual_microphones").and_then(Value::as_bool).unwrap_or(false);
                Ok(Value::Array(self.platform.microphones(include_virtual)))
            }
            "open_home" => {
                // The island's Open Home, under one of Sayzen's own notes. The shell shows the main window when it
                // hears `open-screen-requested`.
                if !matches!(surface, Surface::Command | Surface::Main) { return Ok(Value::Null); }
                self.request_open_screen("home");
                assistant::mark_feed_read(self);
                Ok(Value::Null)
            }
            "take_open_screen" => {
                if surface != Surface::Main { return Ok(Value::Null); }
                Ok(self.pending_open_screen.lock().unwrap().take().map(Value::String).unwrap_or(Value::Null))
            }
            "open_external" => {
                let url = text("url");
                let allowed = ["http://", "https://", "mailto:", "ms-settings:"].iter().any(|prefix| url.starts_with(prefix));
                if !allowed { return Err(CommandError::invalid("Invalid link")); }
                self.platform.open_url(&url)?;
                Ok(Value::Null)
            }
            "clipboard_write_text" => {
                let value = text("text");
                let clipped: String = value.chars().take(1_000_000).collect();
                self.platform.copy_text(&clipped)?;
                Ok(Value::Null)
            }
            // The shortcut recorder is driven by native events, as on the Mac.
            "start_hotkey_capture" | "stop_hotkey_capture" => {
                if surface != Surface::Main { return Err(CommandError::forbidden("Shortcut capture belongs to Settings.")); }
                self.platform.capture_hotkey(command == "start_hotkey_capture"); Ok(Value::Null)
            }
            "start_mic_monitor" => { monitor::start(self)?; Ok(Value::Null) }
            "stop_mic_monitor" => { monitor::stop(self); Ok(Value::Null) }
            "set_tray_icon_theme" => Ok(Value::Null),
            "get_hotkey_focused_input_native" => Ok(self.platform.focused_input().into()),
            _ => {
                if let Some(result) = library::invoke(self, command, &args, surface).await { return result; }
                Err(CommandError::not_ported(command))
            }
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::sync::Mutex as StdMutex;

    #[derive(Default)]
    pub(crate) struct FakePlatform {
        pub annotate_starts:std::sync::atomic::AtomicUsize,
        pub clipboard: StdMutex<clipboard::History>,
        pub login: StdMutex<Option<bool>>,
        pub login_fails: std::sync::atomic::AtomicBool,
        pub events: StdMutex<Vec<(Option<Surface>, String, Value)>>,
        pub snapshots: StdMutex<Vec<(Surface, Value)>>,
        pub save_to: StdMutex<Option<PathBuf>>,
        pub heard: StdMutex<String>,
        pub transcribed: StdMutex<Vec<(usize, String)>>,
        pub wispr: StdMutex<Option<library::WisprFlowRows>>,
        pub opened: StdMutex<Vec<String>>,
        pub programs: StdMutex<Vec<PathBuf>>,
        pub awake: StdMutex<Vec<bool>>,
        pub picked: StdMutex<Option<PathBuf>>,
        pub terminals: StdMutex<Vec<PathBuf>>,
        /// What the fake microphone records; `None` refuses to open.
        pub microphone: StdMutex<Option<Vec<f32>>>,
        pub captures: StdMutex<usize>,
        /// Whisper's state; `None` is nothing downloaded.
        pub whisper: StdMutex<Option<providers::WhisperState>>,
        pub prepared: StdMutex<Vec<String>>,
        /// The language Whisper says it heard when told to detect it ("auto").
        pub detected: StdMutex<Option<String>>,
        pub context: StdMutex<Option<Value>>,
        pub editable: StdMutex<bool>,
        /// The text inserted (text, copy, enter), and whether insertion succeeds.
        pub inserted: StdMutex<Vec<(String, bool, bool)>>,
        pub insert_works: StdMutex<bool>,
        pub copied: StdMutex<Vec<String>>,
        pub sounds: StdMutex<Vec<String>>,
        pub fields: StdMutex<std::collections::VecDeque<recording::FocusedField>>,
        pub screen: StdMutex<Option<recording::ScreenPicture>>,
        pub sessions: StdMutex<Vec<bool>>,
        pub annotate_source: StdMutex<Option<fn(Cancellation,[u8;3],std::time::Instant)->Result<Box<dyn annotate::Screen>,CommandError>>>,
        /// Each `start_listening` hears the next script, then quiet; with none left, quiet.
        pub streams: StdMutex<std::collections::VecDeque<Vec<f32>>>,
        pub listens: StdMutex<usize>,
        pub default_input: StdMutex<Option<String>>,
        pub listened_devices: StdMutex<Vec<Option<String>>>,
        pub listen_fails: std::sync::atomic::AtomicBool,
        /// What each transcription hears, in turn; then `heard`.
        pub hearing: StdMutex<std::collections::VecDeque<String>>,
        pub away: std::sync::atomic::AtomicBool,
        pub low_battery: std::sync::atomic::AtomicBool,
        pub voices: StdMutex<Vec<conversation::speech::VoiceInfo>>,
        pub spoken: StdMutex<Vec<(String, Option<String>, f64, conversation::speech::Output)>>,
        pub speaking: std::sync::atomic::AtomicBool,
        pub stops: StdMutex<usize>,
        pub interruptible: std::sync::atomic::AtomicBool,
        pub volume_changes: StdMutex<Vec<f32>>,
        pub volume_fails: std::sync::atomic::AtomicBool,
        pub volumes: StdMutex<std::collections::BTreeMap<String, f32>>,
        pub escapes: StdMutex<Vec<bool>>,
        /// Whether the shortcut listener runs, and how often it was made sure of.
        pub listener: std::sync::atomic::AtomicBool,
        pub listener_refreshes: StdMutex<usize>,
        /// Windows' microphone privacy switch is off for Sayzen.
        pub microphone_blocked: std::sync::atomic::AtomicBool,
        /// The next listening stream to look is lost (the microphone unplugged).
        pub unplug: Arc<std::sync::atomic::AtomicBool>,
        /// What File Explorer was asked to show.
        pub revealed: StdMutex<Vec<PathBuf>>,
    }

    /// A microphone that already holds its recording.
    pub(crate) struct FakeCapture(pub Vec<f32>);
    /// A fake microphone that goes on: its script in 50 ms pieces, then quiet.
    /// Its flag, when set, loses the stream once, as an unplugged microphone does.
    pub(crate) struct FakeListening(pub std::collections::VecDeque<f32>, pub Arc<std::sync::atomic::AtomicBool>);
    impl conversation::Listening for FakeListening {
        fn take(&mut self) -> Vec<f32> {
            let n = self.0.len().min(800);
            let mut piece: Vec<f32> = self.0.drain(..n).collect();
            piece.resize(800, 0.0);
            piece
        }
        fn lost(&self) -> bool { self.1.swap(false, std::sync::atomic::Ordering::SeqCst) }
    }
    impl recording::Capture for FakeCapture {
        fn level(&self) -> f32 { 0.5 }
        fn recent(&self, seconds: f64) -> (Vec<f32>, usize) {
            let count = ((seconds * 16_000.0) as usize).min(self.0.len());
            (self.0[self.0.len() - count..].to_vec(), self.0.len())
        }
        fn lost(&self) -> bool { false }
        fn stop(self: Box<Self>) -> Vec<f32> { self.0 }
    }

    impl Platform for FakePlatform {
        fn annotate_screen(&self,c:Cancellation,color:[u8;3],began:std::time::Instant)->Result<Box<dyn annotate::Screen>,CommandError>{self.annotate_starts.fetch_add(1,std::sync::atomic::Ordering::SeqCst); if let Some(source)=*self.annotate_source.lock().unwrap(){return source(c,color,began);} Err(CommandError::invalid("Test source unavailable."))}
        fn clipboard_records(&self, query: &str) -> Value { self.clipboard.lock().unwrap().records(query) }
        fn full_user_name(&self) -> String { "Ege Süren".into() }
        fn assistant_may_interrupt(&self) -> bool { false }
        fn login_item(&self) -> Option<bool> { *self.login.lock().unwrap() }
        fn set_login_item(&self, on: bool) -> Result<(), CommandError> {
            if self.login_fails.load(std::sync::atomic::Ordering::SeqCst) { return Err(CommandError::invalid("refused")); }
            *self.login.lock().unwrap() = Some(on);
            Ok(())
        }
        fn permissions(&self) -> Value { json!({"microphone": !self.microphone_blocked.load(std::sync::atomic::Ordering::SeqCst)}) }
        fn microphones(&self, _include_virtual: bool) -> Vec<Value> { vec![json!({"id": "mic-1", "name": "Realtek"})] }
        fn open_url(&self, url: &str) -> Result<(), CommandError> { self.opened.lock().unwrap().push(url.into()); Ok(()) }
        fn copy_text(&self, text: &str) -> Result<(), CommandError> { self.copied.lock().unwrap().push(text.into()); Ok(()) }
        fn master_key(&self) -> Result<credentials::MasterKey, CommandError> { Ok([9; 32]) }
        fn emit(&self, surface: Option<Surface>, event: &str, payload: Value) {
            self.events.lock().unwrap().push((surface, event.into(), payload));
        }
        fn overlay_snapshot(&self, surface: Surface, snapshot: Value) { self.snapshots.lock().unwrap().push((surface, snapshot)); }
        fn whisper_state(&self) -> providers::WhisperState { self.whisper.lock().unwrap().clone().unwrap_or_else(providers::WhisperState::none) }
        fn clipboard_text(&self) -> Option<String> { Some("copied".into()) }
        fn save_file_dialog(&self, suggested_name: &str, _filter_name: &str, _extension: &str) -> Option<PathBuf> {
            self.save_to.lock().unwrap().as_ref().map(|folder| folder.join(suggested_name))
        }
        fn transcribe(&self, samples: Vec<f32>, language: &str) -> Result<library::Transcript, CommandError> {
            self.transcribed.lock().unwrap().push((samples.len(), language.to_owned()));
            let detected = if language == "auto" { self.detected.lock().unwrap().clone() } else { Some(language.to_owned()) };
            let text = self.hearing.lock().unwrap().pop_front().unwrap_or_else(|| self.heard.lock().unwrap().clone());
            Ok(library::Transcript { text, language: detected })
        }
        fn installed_apps(&self) -> Vec<library::InstalledApp> {
            [("Slack.exe", "Slack"), ("code.exe", "Visual Studio Code"), ("figma.exe", "Figma")].iter()
                .map(|(exe, name)| library::InstalledApp { exe: (*exe).into(), name: (*name).into() }).collect()
        }
        fn is_ordinary_word(&self, word: &str) -> bool { ["wall", "plane", "the", "build", "is", "ready"].contains(&word) }
        fn read_wispr_flow(&self) -> Result<Option<library::WisprFlowRows>, CommandError> { Ok(self.wispr.lock().unwrap().clone()) }
        /// The test's own programs first, then the machine's.
        fn search_path(&self) -> process::SearchPath {
            let mut folders = self.programs.lock().unwrap().clone();
            folders.extend(std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()));
            folders.extend(["/usr/bin", "/bin"].map(PathBuf::from));
            process::SearchPath { folders, extensions: vec![] }
        }
        /// Tests only: a plain child in a process group of its own, standing in for the job object.
        fn spawn(&self, launch: &process::Launch) -> std::io::Result<process::OwnedChild> { process::local::spawn(launch) }
        fn command_shell(&self) -> process::Shell { process::Shell { program: "/bin/sh".into(), args: vec!["-c".into()], prefix: String::new() } }
        fn open_path(&self, path: &Path) -> Result<(), CommandError> { self.opened.lock().unwrap().push(path.to_string_lossy().into_owned()); Ok(()) }
        fn open_app(&self, app: &library::InstalledApp) -> Result<(), CommandError> { self.opened.lock().unwrap().push(app.exe.clone()); Ok(()) }
        fn pick_folder(&self, _start: Option<&Path>) -> Option<PathBuf> { self.picked.lock().unwrap().clone() }
        fn menu_text(&self, key: &str) -> String { key.into() }
        fn keep_awake(&self, on: bool) { self.awake.lock().unwrap().push(on); }
        fn open_folder(&self, path: &std::path::Path) -> Result<(), CommandError> { self.opened.lock().unwrap().push(path.to_string_lossy().into_owned()); Ok(()) }
        fn run_in_terminal(&self, script: &std::path::Path) -> Result<(), CommandError> { self.terminals.lock().unwrap().push(script.to_path_buf()); Ok(()) }
        fn reveal_in_explorer(&self, path: &Path) -> Result<(), CommandError> { self.revealed.lock().unwrap().push(path.to_path_buf()); Ok(()) }
        fn set_hotkey_session(&self, active: bool) { self.sessions.lock().unwrap().push(active); }
        fn set_hotkey_escape(&self, on: bool) { self.escapes.lock().unwrap().push(on); }
        fn hotkey_listener_ready(&self) -> bool { self.listener.load(std::sync::atomic::Ordering::SeqCst) }
        fn refresh_hotkey_listener(&self, _settings: &Value) -> bool {
            *self.listener_refreshes.lock().unwrap() += 1;
            self.hotkey_listener_ready()
        }
        fn default_microphone(&self) -> Option<String> { self.default_input.lock().unwrap().clone() }
        fn start_listening(&self, microphone: Option<&str>) -> Result<Box<dyn conversation::Listening>, CommandError> {
            self.listened_devices.lock().unwrap().push(microphone.map(str::to_owned));
            *self.listens.lock().unwrap() += 1;
            if self.listen_fails.load(std::sync::atomic::Ordering::SeqCst) { return Err(CommandError::coded("No microphone", "capture_start_failed")); }
            let script = self.streams.lock().unwrap().pop_front().unwrap_or_default();
            Ok(Box::new(FakeListening(script.into(), self.unplug.clone())))
        }
        fn screen_away(&self) -> bool { self.away.load(std::sync::atomic::Ordering::SeqCst) }
        fn battery_low(&self) -> bool { self.low_battery.load(std::sync::atomic::Ordering::SeqCst) }
        fn speech_voices(&self) -> Vec<conversation::speech::VoiceInfo> { self.voices.lock().unwrap().clone() }
        fn region(&self) -> Option<String> { Some("GB".into()) }
        fn speak(&self, text: &str, voice: Option<&str>, rate: f64, output: conversation::speech::Output, _finished: Arc<dyn Fn() + Send + Sync>) {
            self.spoken.lock().unwrap().push((text.into(), voice.map(str::to_owned), rate, output));
            self.speaking.store(true, std::sync::atomic::Ordering::SeqCst);
        }
        fn stop_speaking(&self) { *self.stops.lock().unwrap() += 1; self.speaking.store(false, std::sync::atomic::Ordering::SeqCst); }
        fn is_speaking(&self) -> bool { self.speaking.load(std::sync::atomic::Ordering::SeqCst) }
        fn speech_interruptible(&self, _microphone: Option<&str>) -> bool { self.interruptible.load(std::sync::atomic::Ordering::SeqCst) }
        fn background_sessions(&self) -> Vec<String> { self.volumes.lock().unwrap().keys().cloned().collect() }
        fn background_volume(&self, session: &str) -> Option<f32> { self.volumes.lock().unwrap().get(session).copied() }
        fn set_background_volume(&self, session: &str, volume: f32) -> bool {
            if self.volume_fails.load(std::sync::atomic::Ordering::SeqCst) { return false; }
            self.volume_changes.lock().unwrap().push(volume);
            self.volumes.lock().unwrap().get_mut(session).map(|v| *v = volume).is_some()
        }
        fn start_capture(&self, _microphone: Option<&str>) -> Result<Box<dyn recording::Capture>, CommandError> {
            *self.captures.lock().unwrap() += 1;
            let samples = self.microphone.lock().unwrap().clone().ok_or_else(|| CommandError::invalid("The selected microphone is unavailable."))?;
            Ok(Box::new(FakeCapture(samples)))
        }
        fn prepare_whisper(&self, model: &str, _changed: Arc<dyn Fn() + Send + Sync>) -> Result<(), CommandError> { self.prepared.lock().unwrap().push(model.into()); Ok(()) }
        fn focused_context(&self) -> Result<Value, CommandError> { self.context.lock().unwrap().clone().ok_or_else(|| CommandError::invalid("Focused app is unavailable.")) }
        fn insertion_target(&self) -> Option<InsertionTarget> {
            self.focused_input().then(|| InsertionTarget { window: 1, field: self.context.lock().unwrap().as_ref().and_then(|v| v["field"].as_str()).unwrap_or("editor").into() })
        }
        fn focused_input(&self) -> bool { *self.editable.lock().unwrap() }
        fn insert_text(&self, text: &str, copy: bool, enter: bool) -> Result<bool, CommandError> {
            self.inserted.lock().unwrap().push((text.into(), copy, enter));
            Ok(*self.insert_works.lock().unwrap())
        }
        fn play_sound(&self, cue: &str) { self.sounds.lock().unwrap().push(cue.into()); }
        fn read_field(&self, target: &InsertionTarget, deadline: std::time::Instant) -> Option<recording::FocusedField> {
            if std::time::Instant::now() >= deadline || self.insertion_target().as_ref() != Some(target) { return None; }
            if self.fields.lock().unwrap().front().is_none_or(|f| f.owner != target.field) { return None; }
            self.focused_field()
        }
        fn focused_field(&self) -> Option<recording::FocusedField> {
            let mut fields = self.fields.lock().unwrap();
            if fields.len() > 1 { fields.pop_front() } else { fields.front().cloned() }
        }
        fn screen_picture(&self) -> Option<recording::ScreenPicture> { self.screen.lock().unwrap().clone() }
    }

    pub(crate) fn engine() -> (Arc<FakePlatform>, Arc<Engine>, PathBuf) {
        let platform = Arc::new(FakePlatform::default());
        let dir = std::env::temp_dir().join(format!("sayzen-engine-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        (platform.clone(), Engine::new(platform, dir.clone()), dir)
    }

    #[tokio::test]
    async fn profile_splits_the_name_and_reports_onboarding() {
        let (_platform, engine, dir) = engine();
        let profile = engine.invoke("get_profile", json!({}), Surface::Main).await.unwrap();
        assert_eq!(profile, json!({"first_name": "Ege", "last_name": "Süren", "has_completed_onboarding": false}));
        engine.invoke("complete_onboarding", json!({}), Surface::Main).await.unwrap();
        let profile = engine.invoke("get_profile", json!({}), Surface::Main).await.unwrap();
        assert_eq!(profile["has_completed_onboarding"], true);
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// G3: Try it reads `hotkey_listener_ready` from the answer (TryIt.tsx), after the listener is made sure of.
    #[tokio::test]
    async fn try_it_makes_sure_of_the_shortcut_listener() {
        let (platform, engine, dir) = engine();
        let answer = engine.invoke("mark_onboarding_reached_tryit", json!({}), Surface::Main).await.unwrap();
        assert_eq!(answer, json!({"hotkey_listener_ready": false}));
        platform.listener.store(true, std::sync::atomic::Ordering::SeqCst);
        let answer = engine.invoke("mark_onboarding_reached_tryit", json!({}), Surface::Main).await.unwrap();
        assert_eq!(answer, json!({"hotkey_listener_ready": true}));
        assert_eq!(*platform.listener_refreshes.lock().unwrap(), 2);
        // The others still answer null, as on the Mac.
        assert_eq!(engine.invoke("complete_onboarding", json!({}), Surface::Main).await.unwrap(), Value::Null);
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// G4: allowed answers true and opens nothing; blocked opens Windows' microphone privacy page and answers false.
    #[tokio::test]
    async fn a_blocked_microphone_opens_windows_privacy_settings() {
        let (platform, engine, dir) = engine();
        assert_eq!(engine.invoke("request_microphone_permission", json!({}), Surface::Main).await.unwrap(), true);
        assert!(platform.opened.lock().unwrap().is_empty());
        platform.microphone_blocked.store(true, std::sync::atomic::Ordering::SeqCst);
        assert_eq!(engine.invoke("request_microphone_permission", json!({}), Surface::Main).await.unwrap(), false);
        assert_eq!(*platform.opened.lock().unwrap(), vec!["ms-settings:privacy-microphone".to_owned()]);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn settings_changes_reach_every_page() {
        let (platform, engine, dir) = engine();
        let intent = json!({"intent": {"type": "select_static_microphone", "reference": "mic-1"}});
        let settings = engine.invoke("update_settings_intent", intent, Surface::Main).await.unwrap();
        assert_eq!(settings["preferred_microphone_name"], "Realtek");
        let events = platform.events.lock().unwrap();
        assert!(events.iter().any(|(surface, event, _)| surface.is_none() && event == "settings-changed"));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn open_at_login_drives_and_follows_the_system() {
        let (platform, engine, dir) = engine();
        let on = json!({"intent": {"type": "set_boolean_preference", "key": "launch_at_login", "enabled": true}});
        engine.invoke("update_settings_intent", on.clone(), Surface::Main).await.unwrap();
        assert_eq!(*platform.login.lock().unwrap(), Some(true));
        assert_eq!(engine.settings()["launch_at_login"], true);
        // Switched off in Task Manager: the next read of Settings shows it off.
        *platform.login.lock().unwrap() = Some(false);
        assert_eq!(engine.invoke("get_settings", json!({}), Surface::Main).await.unwrap()["launch_at_login"], false);
        // Windows refusing leaves the switch as it was.
        platform.login_fails.store(true, std::sync::atomic::Ordering::SeqCst);
        assert!(engine.invoke("update_settings_intent", on, Surface::Main).await.is_err());
        assert_eq!(engine.settings()["launch_at_login"], false);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn settings_change_only_from_the_main_window() {
        let (_platform, engine, dir) = engine();
        let intent = json!({"intent": {"type": "set_boolean_preference", "key": "approve_everything", "enabled": true}});
        for surface in [Surface::Command, Surface::Overlay, Surface::Toast] {
            assert_eq!(engine.invoke("update_settings_intent", intent.clone(), surface).await.unwrap_err().code, "forbidden");
        }
        assert_eq!(engine.settings()["approve_everything"], false);
        engine.invoke("update_settings_intent", intent, Surface::Main).await.unwrap();
        assert_eq!(engine.settings()["approve_everything"], true);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn the_islands_open_home_opens_home_and_only_from_the_island_or_the_main_window() {
        let (platform, engine, dir) = engine();
        engine.invoke("open_home", json!({}), Surface::Overlay).await.unwrap();
        assert_eq!(engine.invoke("take_open_screen", json!({}), Surface::Main).await.unwrap(), Value::Null);
        engine.invoke("open_home", json!({}), Surface::Command).await.unwrap();
        assert!(platform.events.lock().unwrap().iter().any(|(surface, event, _)| *surface == Some(Surface::Main) && event == "open-screen-requested"));
        assert_eq!(engine.invoke("take_open_screen", json!({}), Surface::Main).await.unwrap(), "home");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn unported_commands_fail_with_a_clear_code() {
        let (_platform, engine, dir) = engine();
        let error = engine.invoke("unimplemented_example_command", json!({}), Surface::Main).await.unwrap_err();
        assert_eq!(error.code, "not_ported");
        let error = engine.invoke("open_external", json!({"url": "file:///C:/Windows"}), Surface::Main).await.unwrap_err();
        assert_eq!(error.code, "invalid");
        std::fs::remove_dir_all(dir).unwrap();
    }
}

#[cfg(test)]
mod boundary_tests {
 use super::*;
 #[tokio::test] async fn every_main_command_is_refused_before_dispatch() {
  let (_,e,dir)=tests::engine();
  for command in MAIN_ONLY_COMMANDS { for surface in [Surface::Command,Surface::Overlay] {
   let error=e.invoke(command,json!({}),surface).await.unwrap_err();
   assert_eq!(error.code,"forbidden","{command}"); assert_eq!(error.message,"This is changed in the main window.");
  }}
  std::fs::remove_dir_all(dir).unwrap();
 }
}
