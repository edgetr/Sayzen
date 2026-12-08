#![recursion_limit = "256"]
// A release build has no console window; a debug build keeps one for its logs.
#![cfg_attr(all(windows, not(debug_assertions)), windows_subsystem = "windows")]
#![cfg_attr(not(windows), allow(dead_code))]

mod engine;
#[cfg(windows)]
mod win;

#[cfg(windows)]
fn main() {
    if std::env::args().nth(1).as_deref() == Some("mcp") {
        win::notes_access::stdio();
        return;
    }
    if let Err(error) = win::run() {
        eprintln!("Sayzen could not start: {error:#}");
        // A release build has no console, so the person sees why in a message instead.
        win::startup_failed(&format!("{error:#}"));
        std::process::exit(1);
    }
}

/// The engine is plain Rust and its tests run anywhere (`cargo test`); the app itself runs only on Windows.
#[cfg(not(windows))]
fn main() {
    eprintln!("Sayzen for Windows runs on Windows. On other systems, run its tests with `cargo test`.");
    std::process::exit(1);
}
