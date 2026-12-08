//! Transcribes a WAV file with Sayzen's Whisper, downloading the model first if needed. Plays nothing.
//!
//!     cargo run --release --example transcribe -- clip.wav --model base --language auto [--cpu]
//!     cargo run --release --features vulkan --example transcribe -- clip.wav --model large-v3-v20240930_626MB
//!
//! The WAV must be 16-bit PCM or 32-bit float, mono or stereo, at 16 kHz (what Sayzen's capture produces).

#[cfg(windows)]
#[path = "../src/win/speech.rs"]
mod speech;

#[cfg(windows)]
fn read_wav(path: &str) -> Result<Vec<f32>, String> {
    let bytes = std::fs::read(path).map_err(|e| e.to_string())?;
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" { return Err("not a WAV file".into()); }
    let (mut format, mut channels, mut rate, mut bits, mut data) = (0u16, 0u16, 0u32, 0u16, None);
    let mut offset = 12;
    while offset + 8 <= bytes.len() {
        let id = &bytes[offset..offset + 4];
        let size = u32::from_le_bytes(bytes[offset + 4..offset + 8].try_into().unwrap()) as usize;
        let body = &bytes[offset + 8..(offset + 8 + size).min(bytes.len())];
        if id == b"fmt " && body.len() >= 16 {
            format = u16::from_le_bytes([body[0], body[1]]);
            channels = u16::from_le_bytes([body[2], body[3]]);
            rate = u32::from_le_bytes(body[4..8].try_into().unwrap());
            bits = u16::from_le_bytes([body[14], body[15]]);
        } else if id == b"data" {
            data = Some(body);
        }
        offset += 8 + size + (size & 1);
    }
    let data = data.ok_or("no data chunk")?;
    if rate != speech::SAMPLE_RATE { return Err(format!("{rate} Hz; Sayzen records at 16 kHz")); }
    let samples: Vec<f32> = match (format, bits) {
        (1, 16) => data.chunks_exact(2).map(|s| i16::from_le_bytes([s[0], s[1]]) as f32 / 32768.0).collect(),
        (3, 32) => data.chunks_exact(4).map(|s| f32::from_le_bytes(s.try_into().unwrap())).collect(),
        _ => return Err(format!("unsupported WAV format {format} with {bits} bits")),
    };
    let channels = channels.max(1) as usize;
    Ok(samples.chunks_exact(channels).map(|frame| frame.iter().sum::<f32>() / channels as f32).collect())
}

#[cfg(windows)]
#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let value = |flag: &str| args.iter().position(|arg| arg == flag).and_then(|index| args.get(index + 1)).cloned();
    let Some(wav) = args.get(1).filter(|arg| !arg.starts_with("--")) else {
        eprintln!("usage: transcribe <file.wav> [--model base] [--language en|tr|auto] [--cpu] [--runs 2]");
        std::process::exit(2);
    };
    let name = value("--model").unwrap_or_else(|| "base".into());
    let Some(model) = speech::model(&name) else { eprintln!("unknown model {name}"); std::process::exit(2) };
    let directory = value("--model-dir").map(std::path::PathBuf::from).unwrap_or_else(|| speech::models_directory().expect("LOCALAPPDATA"));
    let samples = read_wav(wav).unwrap_or_else(|e| { eprintln!("{wav}: {e}"); std::process::exit(1) });
    println!("audio: {:.2} s", samples.len() as f64 / speech::SAMPLE_RATE as f64);

    let started = std::time::Instant::now();
    let mut shown = -1i64;
    let path = speech::download(model, &directory, |fraction| {
        let percent = (fraction * 100.0) as i64;
        if percent / 10 != shown / 10 { shown = percent; eprintln!("download {percent}%"); }
    })
    .await
    .unwrap_or_else(|e| { eprintln!("{e}"); std::process::exit(1) });
    println!("model: {} ({}) ready in {:.1} s", model.name, path.display(), started.elapsed().as_secs_f64());

    let started = std::time::Instant::now();
    let reloads = value("--reloads").and_then(|text| text.parse().ok()).unwrap_or(0);
    for _ in 0..reloads {
        drop(speech::Transcriber::load(&path, !args.iter().any(|arg| arg == "--cpu")).expect("reload"));
    }
    let transcriber = speech::Transcriber::load(&path, !args.iter().any(|arg| arg == "--cpu"))
        .unwrap_or_else(|e| { eprintln!("{e}"); std::process::exit(1) });
    if args.iter().any(|arg| arg == "--system-info") {
        println!("whisper.cpp: {}", whisper_rs::print_system_info());
        #[cfg(feature = "vulkan")]
        for device in whisper_rs::vulkan::list_devices() {
            println!("vulkan device {}: {} ({} MiB)", device.id, device.name, device.vram.total / (1 << 20));
        }
    }
    println!("backend: {}; loaded in {:.2} s", transcriber.backend(), started.elapsed().as_secs_f64());

    if args.iter().any(|arg| arg == "--warm-up") {
        let started = std::time::Instant::now();
        transcriber.warm_up().expect("silent warm-up");
        println!("warm-up: {:.2} s", started.elapsed().as_secs_f64());
    }

    let language = value("--language");
    if let Some(delay) = value("--cancel-after-ms").and_then(|v| v.parse::<u64>().ok()) {
        let cancel = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let signal = cancel.clone();
        let timer = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(delay));
            signal.store(true, std::sync::atomic::Ordering::Relaxed);
        });
        let started = std::time::Instant::now();
        let result = transcriber.transcribe_cancellable(&samples, language.as_deref(), None,
            move || cancel.load(std::sync::atomic::Ordering::Relaxed));
        timer.join().unwrap();
        assert!(result.is_err(), "cancelled inference unexpectedly completed");
        println!("cancelled after {:.2} s", started.elapsed().as_secs_f64());
        // Prove abort did not poison the retained model state.
    }

    let runs = value("--runs").and_then(|text| text.parse().ok()).unwrap_or(2);
    for run in 1..=runs {
        let started = std::time::Instant::now();
        let transcript = transcriber.transcribe(&samples, language.as_deref(), None)
            .unwrap_or_else(|e| { eprintln!("{e}"); std::process::exit(1) });
        println!("run {run}: {:.2} s, language {}: {}", started.elapsed().as_secs_f64(), transcript.language, transcript.text);
    }
}

#[cfg(not(windows))]
fn main() {}
