#![recursion_limit = "256"]
//! Silent integration check. Sends input only after verifying that our own EDIT has focus.
#[cfg(windows)]
#[path = "../src/engine/mod.rs"]
mod engine;
#[cfg(windows)]
#[path = "../src/win/focus.rs"]
mod focus;
#[cfg(windows)]
#[path = "../src/win/insert.rs"]
mod insert;
#[cfg(windows)]
fn main() -> anyhow::Result<()> {
    use std::{
        sync::mpsc,
        time::{Duration, Instant},
    };
    use windows::{
        core::w,
        Win32::UI::{Input::KeyboardAndMouse::SetFocus, WindowsAndMessaging::*},
    };
    unsafe {
        let parent = CreateWindowExW(
            WS_EX_TOOLWINDOW,
            w!("STATIC"),
            w!("Sayzen isolated input test"),
            WS_OVERLAPPEDWINDOW | WS_VISIBLE,
            100,
            100,
            500,
            240,
            None,
            None,
            None,
            None,
        )?;
        let edit = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("EDIT"),
            w!(""),
            WS_CHILD | WS_VISIBLE | WS_TABSTOP,
            10,
            10,
            450,
            80,
            Some(parent),
            None,
            None,
            None,
        )?;
        let password = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("EDIT"),
            w!(""),
            WS_CHILD | WS_VISIBLE | WS_TABSTOP | WINDOW_STYLE(ES_PASSWORD as u32),
            10,
            110,
            450,
            40,
            Some(parent),
            None,
            None,
            None,
        )?;
        let _ = SetForegroundWindow(parent);
        let _ = SetFocus(Some(edit));
        let (send, receive) = mpsc::channel();
        let (advance, next) = mpsc::channel();
        let worker = std::thread::spawn(move || -> anyhow::Result<()> {
            for secret in [false, true] {
                std::thread::sleep(Duration::from_millis(500));
                let a = focus::Automation::new()?;
                let e = a.focused()?;
                // Abort without any injected input if another app has taken focus.
                anyhow::ensure!(
                    e.CurrentProcessId()? == std::process::id() as i32,
                    "Our test process lost focus"
                );
                anyhow::ensure!(
                    e.CurrentIsPassword()?.as_bool() == secret,
                    "Wrong test control focused"
                );
                let context = focus::context()?;
                anyhow::ensure!(
                    context.executable == "input_probe.exe",
                    "Unexpected foreground: {}",
                    context.executable
                );
                let result = insert::insert("Sayzen Türkçe test", false, false)?;
                anyhow::ensure!(
                    result
                        == if secret {
                            insert::InsertOutcome::Clipboard
                        } else {
                            insert::InsertOutcome::Inserted
                        },
                    "Unexpected insertion result"
                );
                send.send(secret)?;
                if !secret {
                    next.recv()?;
                }
            }
            Ok(())
        });
        let deadline = Instant::now() + Duration::from_secs(20);
        let mut done = false;
        let mut failure = None;
        while Instant::now() < deadline {
            let mut msg = MSG::default();
            while PeekMessageW(&mut msg, None, 0, 0, PM_REMOVE).as_bool() {
                let _ = TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
            if let Ok(secret) = receive.try_recv() {
                let mut b = [0u16; 128];
                let n = GetWindowTextW(if secret { password } else { edit }, &mut b);
                let got = String::from_utf16_lossy(&b[..n as usize]);
                if secret {
                    if !got.is_empty() {
                        failure = Some("Password received text");
                    }
                    done = true;
                    break;
                } else {
                    if got != "Sayzen Türkçe test" {
                        failure = Some("EDIT did not receive expected text");
                        break;
                    }
                    let _ = SetFocus(Some(password));
                    advance.send(())?;
                }
            }
            if worker.is_finished() {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let _ = DestroyWindow(parent);
        drop(advance);
        worker
            .join()
            .map_err(|_| anyhow::anyhow!("Worker panicked"))??;
        anyhow::ensure!(
            done && failure.is_none(),
            "Integration failed: {:?}",
            failure
        );
        println!("PASS: Ctrl+V into owned EDIT, password refusal, foreground executable; no sound or global hooks.");
    }
    Ok(())
}
#[cfg(not(windows))]
fn main() {}
