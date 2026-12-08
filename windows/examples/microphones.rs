//! Lists the microphones Settings would show and, with `--capture <seconds>`, records from the system input (or
//! `--device <id>`) and reports what came back. Records only; plays nothing.
//!
//!     cargo run --example microphones -- --capture 3

// audio.rs uses the engine's capture-exit guard. Keep this standalone probe on the
// same implementation without compiling the rest of the application engine.
#[cfg(windows)]
#[path = "../src/engine/conversation/capture_health.rs"]
pub mod capture_health;
#[cfg(windows)]
mod engine {
    pub mod conversation {
        pub use crate::capture_health;
    }
}

#[cfg(windows)]
#[path = "../src/win/audio.rs"]
mod audio;

#[cfg(windows)]
fn main() {
    let args: Vec<String> = std::env::args().collect();
    let value = |flag: &str| args.iter().position(|arg| arg == flag).and_then(|index| args.get(index + 1)).cloned();
    let devices = audio::input_devices(args.iter().any(|arg| arg == "--virtual"));
    println!("{}", serde_json::to_string_pretty(&devices).unwrap());

    let Some(seconds) = value("--capture").and_then(|text| text.parse::<f64>().ok()) else { return };
    let started = std::time::Instant::now();
    let capture = match audio::Capture::start(value("--device").as_deref()) {
        Ok(capture) => capture,
        Err(error) => { eprintln!("{error}"); std::process::exit(1); }
    };
    println!("opened in {} ms", started.elapsed().as_millis());
    let mut peak_level = 0f32;
    while started.elapsed().as_secs_f64() < seconds {
        std::thread::sleep(std::time::Duration::from_millis(50));
        peak_level = peak_level.max(capture.level());
    }
    let lost = capture.lost();
    let samples = capture.stop();
    let peak = samples.iter().fold(0f32, |top, s| top.max(s.abs()));
    println!("peak sample {peak:.6}");
    println!("{} samples ({:.2} s at 16 kHz), highest meter level {peak_level:.2}, overall level {:.2}, lost {lost}",
             samples.len(), samples.len() as f64 / 16_000.0, audio::level(&samples));
}

#[cfg(not(windows))]
fn main() {}
