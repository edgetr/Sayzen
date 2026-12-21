use super::*;
use std::sync::Arc;
use windows::core::w;
#[test]
#[ignore = "Explicit local own-window capture; images never touch disk or leave the machine"]
fn silent_own_window_capture() {
    unsafe {
        assert_eq!(std::env::var("SAYZEN_SILENT").as_deref(), Ok("1"));
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop = done.clone();
        let thread = std::thread::spawn(move || {
            let class = w!("SayzenAnnotationCaptureTest");
            let wc = WNDCLASSW {
                lpfnWndProc: Some(test_proc),
                lpszClassName: class,
                hbrBackground: HBRUSH(GetStockObject(WHITE_BRUSH).0),
                ..Default::default()
            };
            RegisterClassW(&wc);
            let hwnd = CreateWindowExW(
                WS_EX_TOPMOST,
                class,
                w!("Sayzen annotation test only"),
                WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                100,
                100,
                640,
                400,
                None,
                None,
                None,
                None,
            )
            .unwrap();
            let _ = ShowWindow(hwnd, SW_SHOWDEFAULT);
            let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            assert!(
                IsWindowVisible(hwnd).as_bool(),
                "the fixture must be visible before capture"
            );
            let _ = UpdateWindow(hwnd);
            tx.send(hwnd.0 as usize).unwrap();
            while !stop.load(std::sync::atomic::Ordering::SeqCst) {
                let mut msg = MSG::default();
                while PeekMessageW(&mut msg, None, 0, 0, PM_REMOVE).as_bool() {
                    let _ = TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            let _ = DestroyWindow(hwnd);
        });
        let hwnd = HWND(rx.recv().unwrap() as *mut _);
        struct Cleanup(Arc<std::sync::atomic::AtomicBool>);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                self.0.store(true, std::sync::atomic::Ordering::SeqCst)
            }
        }
        let _cleanup = Cleanup(done.clone());
        let interop: IGraphicsCaptureItemInterop =
            windows::core::factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>().unwrap();
        // Monitor item construction itself needs no consent UI and captures no pixels.
        let monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTOPRIMARY);
        let _: GraphicsCaptureItem = interop
            .CreateForMonitor(monitor)
            .expect("unpackaged Win32 monitor item without picker or RequestAccessAsync");
        let item: GraphicsCaptureItem = interop.CreateForWindow(hwnd).unwrap();
        let mut capture = open_item(
            item,
            RECT {
                left: 100,
                top: 100,
                right: 740,
                bottom: 500,
            },
            Cancellation::default(),
            [139, 128, 249],
            std::time::Instant::now(),
        )
        .unwrap();
        let mut images = vec![];
        for _ in 0..6 {
            std::thread::sleep(std::time::Duration::from_millis(500));
            if let Some(image) = capture.take() {
                images.push(image)
            }
        }
        drop(capture);
        done.store(true, std::sync::atomic::Ordering::SeqCst);
        thread.join().unwrap();
        assert!(images.len() >= 3, "real WGC frames required");
        let count = images.len();
        let mut image = images.pop().unwrap();
        let strokes = vec![annotate::model::Stroke {
            points: vec![
                annotate::model::Point {
                    x: 0.2,
                    y: 0.3,
                    t: 0.,
                },
                annotate::model::Point {
                    x: 0.8,
                    y: 0.6,
                    t: 1.,
                },
            ],
        }];
        annotate::pictures::composite(&mut image, &strokes, [139, 128, 249], 640.);
        let frame = annotate::Frame {
            id: "test-frame".into(),
            time: 1.,
            reason: "ink".into(),
            jpeg: annotate::pictures::jpeg(&image, 1568),
            thumbnail: annotate::pictures::jpeg(&image, 360),
        };
        let mut result = annotate::Result {
            id: "test-result".into(),
            duration: 3.,
            frames: vec![frame],
            turns: vec![],
            summary: "Change this test button.".into(),
            engine: "words".into(),
            strokes: 1,
        };
        #[cfg(feature = "speech")]
        {
            let wav = std::fs::read(std::env::var("SAYZEN_ANNOTATE_WAV").unwrap()).unwrap();
            let samples = crate::engine::library::history::decode_wav(&wav).unwrap();
            let model = std::env::var("SAYZEN_ANNOTATE_MODEL").unwrap();
            let transcriber =
                crate::win::speech::Transcriber::load(std::path::Path::new(&model), true).unwrap();
            let transcript = transcriber.transcribe(&samples, Some("en"), None).unwrap();
            assert!(!transcript.text.trim().is_empty());
            result.turns.push(annotate::Turn {
                start: 0.,
                end: samples.len() as f64 / 16000.,
                text: transcript.text.clone(),
            });
            result.summary = transcript.text;
        }
        let task = result.task("codex", Some("D:/test-project"));
        println!("REAL WGC: {count} own-window frames, {}x{}; fake ink; in-memory composite {} bytes; agent never started.\nBRIEF:\n{}\nPICTURES: {}",image.width(),image.height(),result.frames[0].jpeg.len(),task["task"].as_str().unwrap(),task["_images"].as_array().unwrap().len());
        assert!(result.task("claude", None)["_images"].is_array());
        // Every image, including the uncomposited frames, is dropped here; none is written or sent.
    }
}
#[test]
fn default_shortcut_produces_no_character() {
    unsafe {
        use windows::Win32::UI::Input::KeyboardAndMouse::*;
        let count = GetKeyboardLayoutList(None);
        let mut layouts = vec![HKL::default(); count.max(1) as usize];
        let loaded = GetKeyboardLayoutList(Some(&mut layouts));
        layouts.truncate(loaded.max(0) as usize);
        if layouts.is_empty() {
            layouts.push(GetKeyboardLayout(0))
        }
        let mut state = [0u8; 256];
        state[0x11] = 0x80;
        state[0x10] = 0x80;
        let mut buffer = [0u16; 8];
        for layout in layouts {
            assert_eq!(
                ToUnicodeEx(0x77, 0, &state, &mut buffer, 4, Some(layout)),
                0
            );
            println!(
                "Ctrl+Shift+F8: no character for keyboard layout {:?}",
                layout
            );
        }
    }
}

unsafe extern "system" fn test_proc(h: HWND, m: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    DefWindowProcW(h, m, w, l)
}

#[test]
#[ignore = "local silent display ink CPU benchmark"]
fn ink_idle_cpu() {
    unsafe {
        assert_eq!(std::env::var("SAYZEN_SILENT").as_deref(), Ok("1"));
        use windows::Win32::System::Threading::{GetCurrentProcess, GetProcessTimes};
        fn cpu() -> u64 {
            unsafe {
                let (mut a, mut b, mut k, mut u) = (
                    FILETIME::default(),
                    FILETIME::default(),
                    FILETIME::default(),
                    FILETIME::default(),
                );
                GetProcessTimes(GetCurrentProcess(), &mut a, &mut b, &mut k, &mut u).unwrap();
                ((k.dwHighDateTime as u64) << 32 | k.dwLowDateTime as u64)
                    + ((u.dwHighDateTime as u64) << 32 | u.dwLowDateTime as u64)
            }
        }
        let monitor = MonitorFromPoint(POINT::default(), MONITOR_DEFAULTTOPRIMARY);
        let mut info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        assert!(GetMonitorInfoW(monitor, &mut info).as_bool());
        let _ink = ink::Ink::open(
            info.rcMonitor,
            Cancellation::default(),
            [139, 128, 249],
            std::time::Instant::now(),
        )
        .unwrap();
        std::thread::sleep(std::time::Duration::from_secs(1));
        let before = cpu();
        let start = std::time::Instant::now();
        std::thread::sleep(std::time::Duration::from_secs(5));
        println!(
            "INK IDLE {}x{} CPU {:.3} ms / {:.3} s",
            info.rcMonitor.right - info.rcMonitor.left,
            info.rcMonitor.bottom - info.rcMonitor.top,
            (cpu() - before) as f64 / 10000.,
            start.elapsed().as_secs_f64()
        );
    }
}

#[test]
#[ignore = "helper window for explicit local acceptance test"]
fn annotation_fixture() {
    if std::env::var("SAYZEN_ANNOTATE_FIXTURE").as_deref() != Ok("1") {
        return;
    }
    unsafe {
        let class = w!("SayzenAnnotationExternalFixture");
        RegisterClassW(&WNDCLASSW {
            lpfnWndProc: Some(fixture_proc),
            lpszClassName: class,
            hbrBackground: HBRUSH(GetStockObject(WHITE_BRUSH).0),
            ..Default::default()
        });
        let h = CreateWindowExW(
            WS_EX_TOPMOST,
            class,
            w!("Sayzen test: keys 0"),
            WS_OVERLAPPEDWINDOW | WS_VISIBLE,
            100,
            100,
            800,
            600,
            None,
            None,
            None,
            None,
        )
        .unwrap();
        let _ = SetForegroundWindow(h);
        while IsWindow(Some(h)).as_bool() {
            let mut m = MSG::default();
            while PeekMessageW(&mut m, None, 0, 0, PM_REMOVE).as_bool() {
                let _ = TranslateMessage(&m);
                DispatchMessageW(&m);
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
    }
}
unsafe extern "system" fn fixture_proc(h: HWND, m: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    if m == WM_KEYDOWN && (w.0 == 13 || w.0 == 27) {
        let count = GetWindowLongPtrW(h, GWLP_USERDATA) + 1;
        SetWindowLongPtrW(h, GWLP_USERDATA, count);
        let title = windows::core::HSTRING::from(format!("Sayzen test: keys {count}"));
        let _ = SetWindowTextW(h, &title);
        return LRESULT(0);
    }
    DefWindowProcW(h, m, w, l)
}
#[test]
#[ignore = "silent native hook, drawing and own-window capture acceptance"]
fn silent_native_annotation_controls() {
    use std::time::{Duration, Instant};
    use windows::Win32::UI::Input::KeyboardAndMouse::*;
    assert_eq!(std::env::var("SAYZEN_SILENT").as_deref(), Ok("1"));
    std::env::set_var("SAYZEN_ACCEPT_INJECTED_KEYS", "1");
    unsafe {
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--ignored",
                "--exact",
                "win::annotate::tests::annotation_fixture",
            ])
            .env("SAYZEN_ANNOTATE_FIXTURE", "1")
            .spawn()
            .unwrap();
        struct Kill(*mut std::process::Child);
        impl Drop for Kill {
            fn drop(&mut self) {
                unsafe {
                    let _ = (*self.0).kill();
                    let _ = (*self.0).wait();
                }
            }
        }
        let _kill = Kill(&mut child);
        let mut h = HWND::default();
        for _ in 0..100 {
            if let Ok(found) = FindWindowW(w!("SayzenAnnotationExternalFixture"), None) {
                h = found;
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(!h.is_invalid());
        let class = w!("SayzenAnnotationBehindFixture");
        RegisterClassW(&WNDCLASSW {
            lpfnWndProc: Some(test_proc),
            lpszClassName: class,
            ..Default::default()
        });
        let behind = CreateWindowExW(
            WS_EX_NOACTIVATE,
            class,
            w!("Sayzen behind test"),
            WS_POPUP | WS_VISIBLE,
            100,
            100,
            800,
            600,
            None,
            None,
            None,
            None,
        )
        .unwrap();
        struct WindowGuard(HWND);
        impl Drop for WindowGuard {
            fn drop(&mut self) {
                unsafe {
                    let _ = DestroyWindow(self.0);
                }
            }
        }
        let _behind = WindowGuard(behind);
        let foreground_thread = GetWindowThreadProcessId(GetForegroundWindow(), None);
        let target_thread = GetWindowThreadProcessId(h, None);
        let this_thread = windows::Win32::System::Threading::GetCurrentThreadId();
        use windows::Win32::System::Threading::AttachThreadInput;
        let attached = AttachThreadInput(this_thread, foreground_thread, true).as_bool();
        let attached_target = AttachThreadInput(this_thread, target_thread, true).as_bool();
        let _ = ShowWindow(h, SW_RESTORE);
        let _ = BringWindowToTop(h);
        let _ = SetForegroundWindow(h);
        let _ = SetFocus(Some(h));
        std::thread::sleep(Duration::from_millis(200));
        if attached_target {
            let _ = AttachThreadInput(this_thread, target_thread, false);
        }
        if attached {
            let _ = AttachThreadInput(this_thread, foreground_thread, false);
        }
        SetCursorPos(300, 300).unwrap();
        let monitor = MonitorFromWindow(h, MONITOR_DEFAULTTOPRIMARY);
        let mut info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        assert!(GetMonitorInfoW(monitor, &mut info).as_bool());
        let (platform, e, dir) = crate::engine::tests::engine();
        fn source(
            cancel: Cancellation,
            color: [u8; 3],
            began: Instant,
        ) -> std::result::Result<Box<dyn Screen>, CommandError> {
            unsafe {
                let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
                let h = FindWindowW(w!("SayzenAnnotationExternalFixture"), None).map_err(error)?;
                let interop: IGraphicsCaptureItemInterop =
                    windows::core::factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>()
                        .map_err(error)?;
                let item: GraphicsCaptureItem = interop.CreateForWindow(h).map_err(error)?;
                let mut info = MONITORINFO {
                    cbSize: std::mem::size_of::<MONITORINFO>() as u32,
                    ..Default::default()
                };
                assert!(
                    GetMonitorInfoW(MonitorFromWindow(h, MONITOR_DEFAULTTOPRIMARY), &mut info)
                        .as_bool()
                );
                open_item(item, info.rcMonitor, cancel, color, began)
                    .map(|s| Box::new(s) as Box<dyn Screen>)
                    .map_err(error)
            }
        }
        *platform.annotate_source.lock().unwrap() = Some(source);
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let _entered = runtime.enter();
        annotate::begin(&e).unwrap();
        let engine = e.clone();
        let matcher: Arc<
            std::sync::Mutex<Option<Arc<std::sync::Mutex<crate::engine::shortcuts::Matcher>>>>,
        > = Default::default();
        let target = matcher.clone();
        let listener = crate::win::hotkeys::Listener::start(&e.settings(), move |action| {
            annotate::key(&engine, &action);
            if !engine.annotate.recording() {
                if let Some(m) = target.lock().unwrap().as_ref() {
                    m.lock().unwrap().set_session(false);
                    m.lock().unwrap().set_escape(false);
                }
            }
        })
        .unwrap();
        *matcher.lock().unwrap() = Some(listener.matcher.clone());
        for _ in 0..100 {
            if FindWindowW(w!("SayzenAnnotationInk"), None).is_ok() {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        unsafe fn key(v: u16, down: bool) {
            let input = INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VIRTUAL_KEY(v),
                        dwFlags: if down {
                            KEYBD_EVENT_FLAGS(0)
                        } else {
                            KEYEVENTF_KEYUP
                        },
                        ..Default::default()
                    },
                },
            };
            assert_eq!(SendInput(&[input], std::mem::size_of::<INPUT>() as i32), 1);
            std::thread::sleep(Duration::from_millis(50));
        }
        unsafe fn toggle() {
            key(0xA3, true);
            key(0x20, true);
            key(0x20, false);
            key(0xA3, false);
        }
        assert_eq!(
            GetForegroundWindow(),
            h,
            "only send input to the test window"
        );
        toggle();
        assert!(e.annotate.state.lock().unwrap().pen);

        std::thread::sleep(Duration::from_millis(80));
        // A test app above our windows must accept ink even though their rectangles overlap.
        assert!(!ink::own_ui(
            POINT { x: 300, y: 300 },
            FindWindowW(w!("SayzenAnnotationInk"), None).unwrap()
        ));
        let mouse = |flags| INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: INPUT_0 {
                mi: MOUSEINPUT {
                    dwFlags: flags,
                    ..Default::default()
                },
            },
        };
        SendInput(
            &[mouse(MOUSEEVENTF_LEFTDOWN)],
            std::mem::size_of::<INPUT>() as i32,
        );
        for x in (300..500).step_by(10) {
            SetCursorPos(x, 300).unwrap();
            std::thread::sleep(Duration::from_millis(15));
        }
        SendInput(
            &[mouse(MOUSEEVENTF_LEFTUP)],
            std::mem::size_of::<INPUT>() as i32,
        );
        std::thread::sleep(Duration::from_millis(80));
        for _ in 0..100 {
            if e.annotate.state.lock().unwrap().strokes > 0 {
                break;
            }
            std::thread::sleep(Duration::from_millis(30));
        }
        let strokes = e.annotate.state.lock().unwrap().strokes;
        assert!(strokes > 0);
        toggle();
        assert!(!e.annotate.state.lock().unwrap().pen);

        toggle();
        assert!(e.annotate.state.lock().unwrap().pen);
        key(27, true);
        key(27, false);
        assert!(!e.annotate.active());
        assert_eq!(platform.sessions.lock().unwrap().last(), Some(&false));

        let _ = SetForegroundWindow(h);
        key(13, true);
        key(13, false);
        key(27, true);
        key(27, false);
        let mut title = [0u16; 100];
        let len = GetWindowTextW(h, &mut title);
        let title = String::from_utf16_lossy(&title[..len as usize]);
        assert!(title.ends_with("keys 2"), "{title}");
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        let interop: IGraphicsCaptureItemInterop =
            windows::core::factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>().unwrap();
        let item: GraphicsCaptureItem = interop.CreateForWindow(h).unwrap();
        let mut capture = open_item(
            item,
            info.rcMonitor,
            Cancellation::default(),
            [139, 128, 249],
            Instant::now(),
        )
        .unwrap();
        let mut count = 0;
        for _ in 0..4 {
            std::thread::sleep(Duration::from_millis(500));
            if let Some(image) = capture.take() {
                assert!(image
                    .pixels()
                    .any(|p| p[0] > 240 && p[1] > 240 && p[2] > 240));
                count += 1;
            }
        }
        assert!(count >= 2);
        drop(capture);
        drop(listener);
        println!("REAL controls: pen on/off/on, {} recorded strokes, Enter+Esc delivered after ending, {} own-window WGC frames, display {}x{}; captures memory-only",strokes,count,info.rcMonitor.right-info.rcMonitor.left,info.rcMonitor.bottom-info.rcMonitor.top);
        drop(e);
        let _ = std::fs::remove_dir_all(dir);
    }
}
