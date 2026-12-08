//! Sayzen's Windows shell: the windows, WebView2, the bridge, the tray, and the commands that act on a window.
//! Everything else goes to the engine (`crate::engine`).

pub mod notes_access;
pub mod meetings;
pub mod annotate;
mod clipboard;
mod overlays;
mod appearance;
mod conditions;
pub mod screen;
mod agents;
pub mod audio;
pub mod focus;
pub mod insert;
pub mod hotkeys;
mod library;
mod platform;
mod process;
mod sounds;
mod speaking;
#[cfg(feature = "speech")]
pub mod speech;
mod startup;
mod strings;
mod web;
#[cfg(feature = "speech")]
mod whisper;

use crate::engine::{Engine, Surface};
use anyhow::{anyhow, Context};
use platform::WinPlatform;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tao::dpi::LogicalSize;
use tao::event::{Event, WindowEvent};
use tao::event_loop::{ControlFlow, EventLoop, EventLoopBuilder, EventLoopProxy, EventLoopWindowTarget};
use tao::platform::windows::WindowBuilderExtWindows;
use tao::window::{Icon, Theme, Window, WindowBuilder, WindowId};
use tray_icon::menu::{Submenu, Menu, MenuEvent, MenuId, MenuItem, PredefinedMenuItem};
use tray_icon::{MouseButton, MouseButtonState, TrayIcon, TrayIconBuilder, TrayIconEvent};
use windows::core::w;
use windows::Win32::Foundation::{GetLastError, ERROR_ALREADY_EXISTS};
use windows::Win32::System::Threading::CreateMutexW;
use windows::Win32::UI::WindowsAndMessaging::{FindWindowW, SetForegroundWindow, ShowWindow, SW_RESTORE};
use wry::http::Request;
use wry::{NewWindowResponse, WebContext, WebView, WebViewBuilder, WebViewBuilderExtWindows};

/// Messages to the UI thread, which owns every window and web view.
pub enum AppEvent {
    Quit,
    Snapshot { surface: Surface, snapshot: Value },
    /// A page asked the engine for something.
    Invoke { surface: Surface, id: i64, command: String, args: Value },
    Eval { surface: Surface, script: String },
    Emit { surface: Option<Surface>, event: String, payload: Value },
    Tray(TrayIconEvent),
    Menu(MenuEvent),
    /// Windows' light or dark, transparency or contrast may have changed (`appearance`).
    Appearance,
}

const WINDOW_TITLE: &str = "Sayzen";
/// The main window's class, so a second launch finds this window and no other.
const MAIN_WINDOW_CLASS: &str = "SayzenMainWindow";
const APP_ICON: &[u8] = include_bytes!("../../../Resources/Sayzen.iconset/icon_32x32@2x.png");

/// A plain Windows message, for before any page can open. With `question`, Yes and No, and whether Yes was chosen.
/// Its icon plays Windows' alert sound, so a silent test run (`SAYZEN_SILENT=1`) shows nothing and answers No.
fn message(text: &str, question: bool) -> bool {
    use windows::core::HSTRING;
    use windows::Win32::UI::WindowsAndMessaging::{MessageBoxW, IDYES, MB_ICONERROR, MB_ICONINFORMATION, MB_OK, MB_SETFOREGROUND, MB_YESNO};
    if sounds::silent() { return false; }
    let style = if question { MB_YESNO | MB_ICONINFORMATION } else { MB_OK | MB_ICONERROR };
    unsafe { MessageBoxW(None, &HSTRING::from(text), w!("Sayzen"), style | MB_SETFOREGROUND) == IDYES }
}

/// Sayzen couldn't start: a release build has no console, so the reason is shown instead.
pub fn startup_failed(detail: &str) {
    let words = strings::Strings::load();
    message(&format!("{}\n\n{detail}", words.get("startup.failed")), false);
}

/// Where Sayzen keeps its data: `%LOCALAPPDATA%\Sayzen`.
fn storage_directory() -> anyhow::Result<PathBuf> {
    // Acceptance builds can run on a data folder of their own, leaving
    // the person's settings, History and keys alone.
    #[cfg(any(debug_assertions, feature = "test-hooks"))]
    if let Some(directory) = std::env::var_os("SAYZEN_DATA_DIR").map(PathBuf::from) {
        std::fs::create_dir_all(&directory)?;
        return Ok(directory);
    }
    let base = std::env::var_os("LOCALAPPDATA").map(PathBuf::from).context("LOCALAPPDATA is not set")?;
    let directory = base.join("Sayzen");
    std::fs::create_dir_all(&directory)?;
    Ok(directory)
}

/// One Sayzen at a time: a second launch brings the first one's window forward and leaves.
fn claim_single_instance() -> bool {
    unsafe {
        let _ = CreateMutexW(None, true, w!("Local\\SayzenSingleInstance"));
        if GetLastError() == ERROR_ALREADY_EXISTS {
            // By class and title: an Explorer window on a folder named Sayzen has the same title.
            if let Ok(window) = FindWindowW(w!("SayzenMainWindow"), w!("Sayzen")) {
                let _ = ShowWindow(window, SW_RESTORE);
                let _ = SetForegroundWindow(window);
            }
            return false;
        }
    }
    true
}

fn rgba_icon(png_bytes: &[u8]) -> Option<(Vec<u8>, u32, u32)> {
    let decoder = png::Decoder::new(std::io::Cursor::new(png_bytes));
    let mut reader = decoder.read_info().ok()?;
    let mut buffer = vec![0; reader.output_buffer_size()];
    let info = reader.next_frame(&mut buffer).ok()?;
    if info.color_type != png::ColorType::Rgba || info.bit_depth != png::BitDepth::Eight { return None; }
    buffer.truncate(info.buffer_size());
    Some((buffer, info.width, info.height))
}

fn json_literal(value: &Value) -> String { serde_json::to_string(value).unwrap_or_else(|_| "null".into()) }

struct Page {
    window: Window,
    view: WebView,
    surface: Surface,
}

impl Page {
    fn set_visible(&self, visible: bool) {
        // Only the main page relinquishes resident memory when closed to the
        // tray. Overlays stay ready for immediate dictation and approvals.
        if self.surface == Surface::Main {
            use windows::core::Interface;
            use wry::WebViewExtWindows;
            use webview2_com::Microsoft::Web::WebView2::Win32::*;
            unsafe {
                if let Ok(core) = self.view.controller().CoreWebView2() {
                    if let Ok(core) = core.cast::<ICoreWebView2_19>() {
                        let _ = core.SetMemoryUsageTargetLevel(if visible {
                            COREWEBVIEW2_MEMORY_USAGE_TARGET_LEVEL_NORMAL
                        } else {
                            COREWEBVIEW2_MEMORY_USAGE_TARGET_LEVEL_LOW
                        });
                    }
                }
            }
            let _ = self.view.set_visible(visible);
        }
        self.window.set_visible(visible);
    }
}

struct Shell {
    engine: Arc<Engine>,
    platform: Arc<WinPlatform>,
    runtime: tokio::runtime::Runtime,
    pages: HashMap<Surface, Page>,
    _tray: Option<TrayIcon>,
    overlays: overlays::State,
    menu_actions: HashMap<MenuId, (String, Value)>,
    menu_show: MenuId,
    menu_quit: MenuId,
    /// The look last applied: `get_system_glass`'s payload and whether Windows' apps are dark.
    look: (Value, bool),
}

/// Debug builds only, for testing on a PC without typing a key: `Sayzen.exe --save-key anthropic` reads an API key
/// from standard input and seals it exactly as Settings › AI does. Never from the command line itself, where other
/// programs and logs could see it. Sayzen must not be running, or its own copy of the keys would overwrite this one.
#[cfg(debug_assertions)]
fn save_key_from_input(provider: &str) -> anyhow::Result<()> {
    use crate::engine::credentials::{api_key_account, CredentialStore, FILE_NAME};
    use std::io::Read;
    anyhow::ensure!(["anthropic", "openai", "openrouter"].contains(&provider), "Choose anthropic, openai or openrouter.");
    unsafe {
        let _ = CreateMutexW(None, true, w!("Local\\SayzenSingleInstance"));
        anyhow::ensure!(GetLastError() != ERROR_ALREADY_EXISTS, "Quit Sayzen first.");
    }
    let mut input = String::new();
    std::io::stdin().read_to_string(&mut input)?;
    let key = input.trim();
    anyhow::ensure!(!key.is_empty() && key.len() <= 8192 && !key.contains(['\r', '\n']), "Give one API key on standard input.");
    let storage = storage_directory()?;
    let source = storage.clone();
    let store = CredentialStore::new(Some(storage.join(FILE_NAME)), Arc::new(move || platform::master_key(&source)));
    store.write(&api_key_account(provider), key.as_bytes()).map_err(|error| anyhow!("{error}"))?;
    eprintln!("Saved the {provider} key.");
    Ok(())
}

pub fn run() -> anyhow::Result<()> {
    #[cfg(feature = "test-hooks")]
    if std::env::args().nth(1).as_deref()==Some("--notes-fixture") {
        anyhow::ensure!(std::env::var("SAYZEN_SILENT").as_deref()==Ok("1"), "Fixture must be silent");
        anyhow::ensure!(std::env::var_os("SAYZEN_DATA_DIR").is_some(), "Fixture requires private data");
        anyhow::ensure!(claim_single_instance(), "Quit Sayzen before the fixture");
        let storage=storage_directory()?;
        let runtime=tokio::runtime::Builder::new_multi_thread().enable_all().build()?;
        let events:EventLoop<AppEvent>=EventLoopBuilder::with_user_event().build();
        let platform=Arc::new(WinPlatform::new(events.create_proxy(),storage.clone()));
        return runtime.block_on(async move {
            let e=Engine::new(platform,storage);
            let n=e.notes.create(Some("MCP acceptance plan"),Some("Ship Notes safely."),None)?;
            e.invoke("update_settings_intent",json!({"intent":{"type":"set_boolean_preference","key":"notes_agent_access","enabled":true}}),Surface::Main).await?;
            println!("{}",json!({"id":n.id,"status":crate::engine::notes_access::status(&e)}));
            // EOF stops the fixture. A line 'off' tests revocation while it remains running.
            loop {
                let line=tokio::task::spawn_blocking(||{let mut s=String::new();std::io::stdin().read_line(&mut s).map(|n|(n,s))}).await??;
                if line.0==0 {break}
                if let Some(agent)=line.1.trim().strip_prefix("add ") {
                    let result=e.invoke("notes_access_add",json!({"agent":agent}),Surface::Main).await;
                    println!("{}",match result {Ok(v)=>v,Err(e)=>json!({"error":e.message})});
                    continue;
                }
                e.invoke("update_settings_intent",json!({"intent":{"type":"set_boolean_preference","key":"notes_agent_access","enabled":line.1.trim()=="on"}}),Surface::Main).await?;
                println!("{}",crate::engine::notes_access::status(&e));
            }
            Ok(())
        });
    }

    #[cfg(debug_assertions)]
    {
        let arguments: Vec<String> = std::env::args().collect();
        if let Some(index) = arguments.iter().position(|argument| argument == "--save-key") {
            return save_key_from_input(arguments.get(index + 1).map(String::as_str).unwrap_or(""));
        }
    }
    if !claim_single_instance() { return Ok(()); }
    // Windows 11 includes the WebView2 Runtime and most Windows 10 PCs have it, but a few don't. Without it no page can
    // open, so say so and offer Microsoft's download page instead of exiting without a word.
    if wry::webview_version().is_err() {
        let words = strings::Strings::load();
        if message(&words.get("startup.webview_missing"), true) {
            let _ = platform::open_url("https://developer.microsoft.com/microsoft-edge/webview2/consumer/");
        }
        return Ok(());
    }
    let storage = storage_directory()?;
    let root = web::web_root().ok_or_else(|| anyhow!("Sayzen's pages are missing. Build them first: cd web && npm run build"))?;
    let runtime = tokio::runtime::Builder::new_multi_thread().enable_all().build()?;
    let event_loop: EventLoop<AppEvent> = EventLoopBuilder::with_user_event().build();
    let proxy = event_loop.create_proxy();
    let platform = Arc::new(WinPlatform::new(proxy.clone(), storage.clone()));
    let engine = { let _context = runtime.enter(); Engine::new(platform.clone(), storage.clone()) };
    platform.start_hotkeys(&engine.settings())?;
    // Microphones coming and going, and Windows' input changing, reach the pages and what listens.
    {
        let (engine, runtime) = (Arc::downgrade(&engine), runtime.handle().clone());
        audio::watch_devices(move || {
            let Some(engine) = engine.upgrade() else { return };
            runtime.spawn(async move { crate::engine::conversation::microphones_changed(&engine) });
        });
    }
    // Project names for the Dictionary: once after onboarding or an update, then at most daily.
    {
        let _context = runtime.enter();
        crate::engine::assistant::start(&engine);
        crate::engine::library::start_project_schedule(&engine);
        // T3 Code threads that went on while Sayzen was closed, and worktrees tasks left behind.
        crate::engine::agents::start(&engine);
    }

    // WebView2 keeps its profile with Sayzen's data, not next to the executable.
    let mut context = WebContext::new(Some(storage.join("WebView2")));
    let dark = engine.resolved_theme() == "dark";
    let main = create_page(&event_loop, &mut context, &root, Surface::Main, proxy.clone(), dark)?;
    conditions::register(overlays::hwnd(&main.window));
    appearance::watch(overlays::hwnd(&main.window), proxy.clone());
    main.set_visible(true);
    let mut pages = HashMap::from([(Surface::Main, main)]);
    for surface in [Surface::Overlay, Surface::Command, Surface::Toast] {
        pages.insert(surface, create_page(&event_loop, &mut context, &root, surface, proxy.clone(), dark)?);
    }

    let menu_strings = strings::Strings::load();
    let show = MenuItem::new(menu_strings.get("tray.show"), true, None);
    let quit = MenuItem::new(menu_strings.get("tray.quit"), true, None);
    let menu = Menu::new();
    menu.append_items(&[&show, &PredefinedMenuItem::separator(), &quit])?;
    let tray = rgba_icon(APP_ICON)
        .and_then(|(rgba, width, height)| tray_icon::Icon::from_rgba(rgba, width, height).ok())
        .and_then(|icon| TrayIconBuilder::new().with_icon(icon).with_tooltip(WINDOW_TITLE).with_menu(Box::new(menu)).build().ok());
    {
        let proxy = proxy.clone();
        TrayIconEvent::set_event_handler(Some(move |event| { let _ = proxy.send_event(AppEvent::Tray(event)); }));
    }
    {
        let proxy = proxy.clone();
        MenuEvent::set_event_handler(Some(move |event| { let _ = proxy.send_event(AppEvent::Menu(event)); }));
    }

    let mut shell = Shell {
        engine, platform, runtime, pages, _tray: tray, overlays: overlays::State::default(),
        menu_actions: HashMap::new(), menu_show: show.id().clone(), menu_quit: quit.id().clone(),
        look: (system_glass(), appearance::apps_dark()),
    };
    shell.refresh_tray();
    // The web context must outlive every web view.
    let _context = context;
    let mut next_overlay_tick = None;
    event_loop.run(move |event, _target: &EventLoopWindowTarget<AppEvent>, control_flow| {
        *control_flow = ControlFlow::Wait;
        match event {
            Event::UserEvent(event) => shell.handle(event, control_flow),
            Event::WindowEvent { window_id, event: WindowEvent::Focused(true), .. } => {
                // A second instance restores the HWND directly via ShowWindow.
                if let Some(page) = shell.page_for_window(window_id) { page.set_visible(true); }
            }
            Event::WindowEvent { window_id, event: WindowEvent::CloseRequested, .. } => {
                // Closing the main window leaves Sayzen running in the tray, as on the Mac.
                if let Some(page) = shell.page_for_window(window_id) { page.set_visible(false); }
                // `applicationHidden`: the microphone test stops with the window that showed it.
                if shell.pages.get(&Surface::Main).is_some_and(|page| page.window.id() == window_id) { crate::engine::monitor::stop(&shell.engine); }
            }
            _ => {}
        }
        // Only the passive marker needs pointer polling. No periodic wakeup while
        // the island is hidden, answering, listening or waiting for approval.
        if !matches!(*control_flow, ControlFlow::Exit) && shell.needs_overlay_tick() {
            let now = std::time::Instant::now();
            let interval = std::time::Duration::from_millis(100);
            // Preserve the deadline across incoming events, including pointer moves.
            let next = next_overlay_tick.get_or_insert(now + interval);
            if now >= *next {
                shell.overlay_tick();
                *next = now + interval;
            }
            *control_flow = ControlFlow::WaitUntil(*next);
        } else {
            next_overlay_tick = None;
        }
    });
}

fn create_page(
    target: &EventLoopWindowTarget<AppEvent>,
    context: &mut WebContext,
    root: &Path,
    surface: Surface,
    proxy: EventLoopProxy<AppEvent>,
    dark: bool,
) -> anyhow::Result<Page> {
    let icon = rgba_icon(APP_ICON).and_then(|(rgba, width, height)| Icon::from_rgba(rgba, width, height).ok());
    let mut builder = WindowBuilder::new();
    if surface == Surface::Main { builder = builder.with_window_classname(MAIN_WINDOW_CLASS); }
    if surface != Surface::Main { builder = builder.with_decorations(false).with_resizable(false).with_always_on_top(true).with_skip_taskbar(true).with_focused(false).with_focusable(false); }
    let window = builder
        .with_title(WINDOW_TITLE)
        .with_inner_size(LogicalSize::new(1180.0, 780.0))
        .with_min_inner_size(if surface == Surface::Main { LogicalSize::new(900.0, 600.0) } else { LogicalSize::new(1.0, 1.0) })
        .with_window_icon(icon)
        .with_theme(Some(if dark { Theme::Dark } else { Theme::Light }))
        .with_transparent(true)
        // Painted black, the client area lets Mica through; unpainted, it shows white behind the page's glass.
        .with_background_color((0, 0, 0, 0))
        .with_visible(false)
        .build(target)?;
    // Windows' own glass behind the page: Mica, which follows the desktop and the system's transparency setting.
    if surface == Surface::Main {
        let _ = window_vibrancy::apply_mica(&window, Some(dark)); }
    else { overlays::configure(&window, surface); }

    let files = root.to_path_buf();
    let view = WebViewBuilder::new_with_web_context(context)
        .with_https_scheme(true)
        .with_custom_protocol(web::SCHEME.into(), move |_id, request| web::respond(&files, &request))
        .with_initialization_script_for_main_only(web::bridge_script(root, surface.label()), true)
        .with_ipc_handler(move |request: Request<String>| {
            // Only Sayzen's own pages reach the engine.
            if !web::is_own(&request.uri().to_string()) { return; }
            let Ok(message) = serde_json::from_str::<Value>(request.body()) else { return };
            let (Some(id), Some(command)) = (message.get("id").and_then(Value::as_i64), message.get("command").and_then(Value::as_str)) else { return };
            let args = message.get("args").cloned().filter(Value::is_object).unwrap_or_else(|| json!({}));
            let _ = proxy.send_event(AppEvent::Invoke { surface, id, command: command.to_owned(), args });
        })
        .with_navigation_handler(|url| {
            if web::is_own(&url) || url == "about:blank" { return true; }
            if url.starts_with("https://") || url.starts_with("http://") || url.starts_with("mailto:") { open_in_browser(&url); }
            false
        })
        .with_new_window_req_handler(|url, _features| {
            if url.starts_with("https://") || url.starts_with("http://") { open_in_browser(&url); }
            NewWindowResponse::Deny
        })
        .with_transparent(true)
        .with_hotkeys_zoom(false)
        .with_devtools(cfg!(debug_assertions))
        .with_url(web::page_url(surface.page()))
        .build(&window)?;
    if std::env::var("SAYZEN_SILENT").as_deref() == Ok("1") {
        use windows::core::Interface;
        use wry::WebViewExtWindows;
        // Mute the browser itself as well as native cues and speech output.
        unsafe {
            view.controller().CoreWebView2()?
                .cast::<webview2_com::Microsoft::Web::WebView2::Win32::ICoreWebView2_8>()?
                .SetIsMuted(true)?;
        }
    }
    Ok(Page { window, view, surface })
}

fn open_in_browser(url: &str) { let _ = platform::open_url(url); }

impl Shell {
    fn refresh_tray(&mut self) {
        let settings=self.engine.settings();
        let words=strings::Strings::load();
        let menu=Menu::new(); let talk=MenuItem::new(words.get("tray.talk"),true,None); let look=MenuItem::new(words.get("tray.pulse_now"),true,None); let annotate=MenuItem::new(words.get(if self.engine.annotate.recording(){"tray.annotate_stop"}else{"tray.annotate"}),true,None);
        let microphones=Submenu::new(words.get("tray.microphone"),true);
        let devices=audio::input_devices(settings["show_virtual_microphones"]==true);
        let default_name=devices.iter().find(|d|d["is_default"]==true).and_then(|d|d["name"].as_str());
        let label=default_name.map(|name|words.get("tray.system_default_named").replace("{name}",name)).unwrap_or_else(||words.get("tray.system_default"));
        let default=MenuItem::new(label,true,None);
        self.menu_actions.clear();
        self.menu_actions.insert(annotate.id().clone(),(if self.engine.annotate.recording(){"annotate_stop"}else{"annotate_start"}.into(),json!({})));
        self.menu_actions.insert(talk.id().clone(),("assistant_voice_toggle".into(),json!({})));
        self.menu_actions.insert(look.id().clone(),("assistant_pulse_now".into(),json!({})));
        self.menu_actions.insert(default.id().clone(),("update_settings_intent".into(),json!({"intent":{"type":"select_system_microphone"}})));
        let _=microphones.append(&default);
        for device in devices { let item=MenuItem::new(device["name"].as_str().unwrap_or(""),true,None); self.menu_actions.insert(item.id().clone(),("update_settings_intent".into(),json!({"intent":{"type":"select_static_microphone","reference":device["id"],"name":device["name"]}}))); let _=microphones.append(&item); }
        let show=MenuItem::new(words.get("tray.show"),true,None); let quit=MenuItem::new(words.get("tray.quit"),true,None);
        self.menu_show=show.id().clone(); self.menu_quit=quit.id().clone();
        let _=menu.append_items(&[&talk,&look,&annotate,&microphones,&PredefinedMenuItem::separator(),&show,&quit]);
        if let Some(tray)=self._tray.as_ref(){tray.set_menu(Some(Box::new(menu)));}
    }

    fn page_for_window(&self, id: WindowId) -> Option<&Page> { self.pages.values().find(|page| page.window.id() == id) }

    fn evaluate(&self, surface: Surface, script: &str) {
        if let Some(page) = self.pages.get(&surface) { let _ = page.view.evaluate_script(script); }
    }

    fn resolve(&self, surface: Surface, id: i64, result: Result<Value, Value>) {
        let script = match result {
            Ok(value) => format!("window.__sayzenResolve?.({id},{})", json_literal(&value)),
            Err(error) => format!("window.__sayzenReject?.({id},{})", json_literal(&error)),
        };
        self.evaluate(surface, &script);
    }

    fn show_main(&self) {
        if let Some(page) = self.pages.get(&Surface::Main) {
            page.set_visible(true);
            page.window.set_minimized(false);
            page.window.set_focus();
        }
    }

    fn handle(&mut self, event: AppEvent, control_flow: &mut ControlFlow) {
        match event {
            AppEvent::Invoke { surface, id, command, args } => {
                if let Some(result) = self.overlay_command(surface, &command, &args) {
                    // The window moves here, and the recording pipeline keeps its own state for these, so an accepted
                    // one goes on to the engine, whose answer the page gets.
                    const SHARED: [&str; 4] = ["mark_overlay_webview_ready", "mark_command_modal_webview_ready", "set_island_confirmation", "island_marker"];
                    if !(result.is_ok() && SHARED.contains(&command.as_str())) { self.resolve(surface, id, result); return; }
                }
                if let Some(result) = self.window_command(surface, &command, &args) {
                    self.resolve(surface, id, result);
                    return;
                }
                let (engine, platform) = (self.engine.clone(), self.platform.clone());
                self.runtime.spawn(async move {
                    let result = engine.invoke(&command, args, surface).await;
                    // A debug build's console lists every command the engine refused, to show what is left to port.
                    if cfg!(debug_assertions) {
                        if let Err(error) = &result { eprintln!("[{}] {command}: {}", surface.label(), error.code); }
                    }
                    let script = match result {
                        Ok(value) => format!("window.__sayzenResolve?.({id},{})", json_literal(&value)),
                        Err(error) => format!("window.__sayzenReject?.({id},{})", json_literal(&error.payload())),
                    };
                    platform.send(AppEvent::Eval { surface, script });
                });
            }
            AppEvent::Snapshot { surface, snapshot } => self.apply_snapshot(surface, snapshot),
            AppEvent::Quit => {
                // Other apps get their volume back, and Sayzen stops talking, before it goes.
                self.engine.annotate.state.lock().unwrap().clear();
                crate::engine::conversation::shutdown(&self.engine);
                *control_flow = ControlFlow::Exit;
            }
            AppEvent::Eval { surface, script } => self.evaluate(surface, &script),
            AppEvent::Emit { surface, event, payload } => {
                // The tray's microphone list follows Settings and the devices.
                // Its Annotate item says Stop while a recording runs.
                if event == "settings-changed" || event == "microphones-changed" || event == "annotate-changed" { self.refresh_tray(); }
                // Opening a completed meeting's note must restore the main window from the tray.
                if event == "open-screen-requested" && surface == Some(Surface::Main) { self.show_main(); }
                self.overlay_event(surface, &event, &payload);
                let script = format!("window.__sayzenEmit?.({},{})", json_literal(&Value::String(event)), json_literal(&payload));
                match surface {
                    Some(surface) => self.evaluate(surface, &script),
                    None => for surface in self.pages.keys() { self.evaluate(*surface, &script) },
                }
            }
            AppEvent::Tray(TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, .. }) => self.show_main(),
            AppEvent::Tray(_) => {}
            AppEvent::Appearance => self.appearance_changed(),
            AppEvent::Menu(event) => {
                if let Some((command,args))=self.menu_actions.get(&event.id).cloned() {
                    let engine=self.engine.clone(); self.runtime.spawn(async move { let command=if command=="annotate_start"&&engine.annotate.recording(){"annotate_stop"}else{&command};let _=engine.invoke(command,args,Surface::Main).await; });
                }
                if event.id == self.menu_show { self.show_main(); }
                if event.id == self.menu_quit {
                    // Running tasks are marked stopped; their job objects end them as Sayzen exits.
                    crate::engine::agents::shutdown(&self.engine);
                    self.engine.annotate.state.lock().unwrap().clear();
                    crate::engine::conversation::shutdown(&self.engine);
                    *control_flow = ControlFlow::Exit;
                }
            }
        }
    }

    /// `systemGlass.onChange`: the main window gets `system-glass-changed` with `get_system_glass`'s payload, Mica and
    /// the overlays' backdrops are applied again, the toasts get their glass, and the overlays their snapshot (whose
    /// glass and look are read as it is applied). Only when the look really changed.
    fn appearance_changed(&mut self) {
        use crate::engine::Platform;
        let look = (system_glass(), appearance::apps_dark());
        if look == self.look { return; }
        let glass_changed = look.0 != self.look.0;
        self.look = look;
        if let Some(main) = self.pages.get(&Surface::Main) {
            let dark = main.window.theme() == Theme::Dark;
            let _ = window_vibrancy::apply_mica(&main.window, Some(dark));
        }
        if glass_changed { self.platform.emit(Some(Surface::Main), "system-glass-changed", self.look.0.clone()); }
        let settings = self.engine.settings();
        self.platform.emit(Some(Surface::Toast), "toast-theme", json!({"theme": self.engine.resolved_theme(), "accent": settings["accent"], "glass": self.look.0["look"]}));
        if self.refresh_overlay_appearance() { return; }
        let engine = self.engine.clone();
        self.runtime.spawn(async move { engine.publish_island() });
    }

    /// Commands that act on the page's own window. `None` sends the command on to the engine.
    fn window_command(&self, surface: Surface, command: &str, args: &Value) -> Option<Result<Value, Value>> {
        let page = self.pages.get(&surface)?;
        let result = match command {
            "window_start_drag" => { let _ = page.window.drag_window(); Ok(Value::Null) }
            "window_set_theme" => {
                let dark = args.get("theme").and_then(Value::as_str).map(|theme| theme != "light");
                page.window.set_theme(dark.map(|dark| if dark { Theme::Dark } else { Theme::Light }));
                if surface == Surface::Main { let _ = window_vibrancy::apply_mica(&page.window, dark); } else { overlays::backdrop(&page.window, dark.unwrap_or(true)); }
                Ok(Value::Null)
            }
            // The Mac keeps the page's paper colour to paint before the page loads; Mica stands in for it here.
            "window_set_background" => Ok(Value::Null),
            "get_system_glass" => Ok(system_glass()),
            // Mica covers the whole window, so the page's sidebar needs no glass placed behind it.
            "window_glass" if surface == Surface::Main => Ok(Value::Null),
            "window_glass" => Err(crate::engine::error::CommandError::forbidden("The window's glass belongs to the main window.").payload()),
            "app_restart" => {
                crate::engine::agents::shutdown(&self.engine);
                self.engine.annotate.state.lock().unwrap().clear();
                crate::engine::conversation::shutdown(&self.engine);
                if let Ok(exe) = std::env::current_exe() { let _ = std::process::Command::new(exe).spawn(); }
                std::process::exit(0);
            }
            _ => return None,
        };
        Some(result)
    }
}

/// `get_system_glass` in the Mac's shape (`SystemGlass.payload`). Mica sits behind the whole window, so the
/// page's sidebar is see-through ("native"); with Windows' transparency effects off it is solid.
fn system_glass() -> Value {
    let contrast = overlays::high_contrast();
    let solid = !platform::transparency_enabled() || contrast;
    let look = if solid {
        json!({ "solid": true, "contrast": contrast, "tint": 1, "fill": 1, "panel": 1, "wash": 1, "blur": 0, "saturate": 1, "rim": 0.6 })
    } else {
        json!({ "solid": false, "contrast": contrast, "tint": 1, "fill": 0.82, "panel": 1, "wash": 0.55, "blur": 32, "saturate": 1.3, "rim": 0.6 })
    };
    json!({ "native": !solid, "look": look })
}
