//! Speech to text on this PC: whisper.cpp through `whisper-rs`, the Windows stand-in for WhisperKit.
//!
//! The models are whisper.cpp's GGML files, downloaded on first use into `%LOCALAPPDATA%\Sayzen\Models` from a pinned
//! revision of `ggerganov/whisper.cpp` on Hugging Face and checked against their size and SHA-256 before use. Each
//! carries the Mac's name for it (`WhisperService.offeredModels`), so settings and pages are the same on both.
//! Packaged speech loads CPU and optional Vulkan backends separately; a missing GPU driver leaves CPU inference available.
//! The API is plain Rust (paths, sample buffers, strings) so the engine can reach it through `Platform`.

use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, Once, OnceLock};
use whisper_rs::{FullParams, SamplingStrategy, WhisperContext, WhisperContextParameters};

/// The rate Whisper reads: 16 kHz mono f32, what `audio::Capture` records.
pub const SAMPLE_RATE: u32 = 16_000;

/// The revision of `ggerganov/whisper.cpp` the files come from, so a hash can never meet a changed file.
const REVISION: &str = "5359861c739e955e79d9a303bcbc70fb988958b1";

/// One model Sayzen offers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Model {
    /// The Mac's name for it (WhisperKit's variant), which settings store.
    pub name: &'static str,
    pub file: &'static str,
    pub bytes: u64,
    pub sha256: &'static str,
}

/// The models Sayzen offers, smallest first, matched to the Mac's. WhisperKit's 626 MB Large v3 Turbo is a compressed
/// turbo; its nearest GGML file is the 5-bit quantized turbo (547 MiB).
pub const PARAKEET: &str = "parakeet-tdt-0.6b-v2";
const PARAKEET_FOLDER: &str = "sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8";
const PARAKEET_FILES: &[(&str, u64)] = &[("encoder.int8.onnx", 652184296), ("decoder.int8.onnx", 7257753), ("joiner.int8.onnx", 1739080), ("tokens.txt", 9384)];
pub const MODELS: &[Model] = &[
    Model { name: PARAKEET, file: "sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8.tar.bz2", bytes: 482468385, sha256: "157c157bc51155e03e37d2466522a3a737dd9c72bb25f36eb18912964161e1ad" },
    Model { name: "tiny", file: "ggml-tiny.bin", bytes: 77_691_713, sha256: "be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21" },
    Model { name: "base", file: "ggml-base.bin", bytes: 147_951_465, sha256: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe" },
    Model { name: "small", file: "ggml-small.bin", bytes: 487_601_967, sha256: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b" },
    Model {
        name: "large-v3-v20240930_626MB",
        file: "ggml-large-v3-turbo-q5_0.bin",
        bytes: 574_041_195,
        sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
    },
];

pub fn model(name: &str) -> Option<&'static Model> { MODELS.iter().find(|model| model.name == name.trim()) }

/// `%LOCALAPPDATA%\Sayzen\Models`.
pub fn models_directory() -> Option<PathBuf> {
    #[cfg(any(debug_assertions, feature = "test-hooks"))]
    if let Some(root) = std::env::var_os("SAYZEN_DATA_DIR") {
        return Some(PathBuf::from(root).join("Models"));
    }
    std::env::var_os("LOCALAPPDATA").map(|base| PathBuf::from(base).join("Sayzen").join("Models"))
}

impl Model {
    pub fn url(&self) -> String { if self.name == PARAKEET { return format!("https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/{}", self.file); } format!("https://huggingface.co/ggerganov/whisper.cpp/resolve/{REVISION}/{}", self.file) }
    pub fn path(&self, directory: &Path) -> PathBuf { directory.join(if self.name == PARAKEET { PARAKEET_FOLDER } else { self.file }) }
    /// Whether the file is here at its full size. Its hash was checked when it was downloaded.
    pub fn is_downloaded(&self, directory: &Path) -> bool {
        if self.name == PARAKEET {
            return PARAKEET_FILES.iter().all(|(file, size)| std::fs::metadata(self.path(directory).join(file)).is_ok_and(|m| m.is_file() && m.len() == *size));
        }
        std::fs::metadata(self.path(directory)).is_ok_and(|meta| meta.is_file() && meta.len() == self.bytes)
    }
}

#[derive(Debug)]
pub enum SpeechError {
    UnknownModel(String),
    Download(String),
    /// The file arrived but is not the one expected; it was deleted.
    Corrupt,
    Load(String),
    Transcribe(String),
}

impl std::fmt::Display for SpeechError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::UnknownModel(name) => write!(f, "Sayzen has no speech model called {name}."),
            Self::Download(message) => write!(f, "The speech model could not be downloaded: {message}"),
            Self::Corrupt => f.write_str("The downloaded speech model was damaged. Try again."),
            Self::Load(message) => write!(f, "The speech model could not be loaded: {message}"),
            Self::Transcribe(message) => write!(f, "Transcription failed: {message}"),
        }
    }
}

impl std::error::Error for SpeechError {}

/// Downloads `model` into `directory` unless it is already there, reporting progress 0…1. The file is written beside
/// its final name and moved into place only once its size and SHA-256 match, so a stopped download never looks whole.
pub async fn download(model: &Model, directory: &Path, mut progress: impl FnMut(f64)) -> Result<PathBuf, SpeechError> {
    let target = model.path(directory);
    if model.is_downloaded(directory) { progress(1.0); return Ok(target); }
    let failed = |error: &dyn std::fmt::Display| SpeechError::Download(error.to_string());
    tokio::fs::create_dir_all(directory).await.map_err(|e| failed(&e))?;
    let partial = directory.join(format!("{}.part", model.file));
    let client = reqwest::Client::builder().https_only(true).build().map_err(|e| failed(&e))?;
    let mut received = tokio::fs::metadata(&partial).await.map_or(0, |m| m.len());
    if received >= model.bytes { received = 0; }
    let mut request = client.get(model.url());
    if received > 0 { request = request.header(reqwest::header::RANGE, format!("bytes={received}-")); }
    let mut response = request.send().await.and_then(|r| r.error_for_status()).map_err(|e| failed(&e))?;
    if response.status() != reqwest::StatusCode::PARTIAL_CONTENT { received = 0; }
    let mut hasher = Sha256::new();
    if received > 0 {
        use tokio::io::AsyncReadExt;
        let mut prior = tokio::fs::File::open(&partial).await.map_err(|e| failed(&e))?;
        let mut buffer = vec![0; 1024 * 1024];
        loop { let n = prior.read(&mut buffer).await.map_err(|e| failed(&e))?; if n == 0 { break; } hasher.update(&buffer[..n]); }
    }
    let mut file = tokio::fs::OpenOptions::new().create(true).write(true).append(received > 0).truncate(received == 0).open(&partial).await.map_err(|e| failed(&e))?;
    use tokio::io::AsyncWriteExt;
    while let Some(chunk) = response.chunk().await.map_err(|e| failed(&e))? {
        received += chunk.len() as u64;
        if received > model.bytes { break; }
        hasher.update(&chunk);
        file.write_all(&chunk).await.map_err(|e| failed(&e))?;
        progress(received as f64 / model.bytes as f64);
    }
    file.flush().await.map_err(|e| failed(&e))?;
    drop(file);
    let digest: String = hasher.finalize().iter().map(|byte| format!("{byte:02x}")).collect();
    if received != model.bytes || digest != model.sha256 {
        let _ = tokio::fs::remove_file(&partial).await;
        return Err(SpeechError::Corrupt);
    }
    if model.name == PARAKEET {
        // Extraction is CPU work. Cancellation drops the guard, and the worker checks it
        // between bounded chunks. Only a fully extracted, verified model becomes ready.
        let stopped = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        struct StopExtraction(std::sync::Arc<std::sync::atomic::AtomicBool>);
        impl Drop for StopExtraction { fn drop(&mut self) { self.0.store(true, std::sync::atomic::Ordering::Relaxed); } }
        let _stop = StopExtraction(stopped.clone());
        let archive_path = partial.clone();
        struct Extracted(PathBuf);
        impl Drop for Extracted { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); } }
        let output = target.with_extension(format!("extract-{}", uuid::Uuid::new_v4()));
        let extracted = tokio::task::spawn_blocking(move || -> Result<Extracted, SpeechError> {
            let cleanup = Extracted(output.clone());
            let failed = |error: &dyn std::fmt::Display| SpeechError::Download(error.to_string());
            std::fs::create_dir_all(&output).map_err(|e| failed(&e))?;
            let input = std::fs::File::open(&archive_path).map_err(|e| failed(&e))?;
            let mut archive = tar::Archive::new(bzip2::read::BzDecoder::new(input));
            for entry in archive.entries().map_err(|e| failed(&e))? {
                let mut entry = entry.map_err(|e| failed(&e))?;
                let path = entry.path().map_err(|e| failed(&e))?.into_owned();
                for (name, bytes) in PARAKEET_FILES {
                    if path == Path::new(PARAKEET_FOLDER).join(name) {
                        if !entry.header().entry_type().is_file() || entry.size() != *bytes { return Err(SpeechError::Corrupt); }
                        let mut file = std::fs::File::create(output.join(name)).map_err(|e| failed(&e))?;
                        let mut buffer = vec![0; 1024 * 1024];
                        loop {
                            use std::io::{Read, Write};
                            if stopped.load(std::sync::atomic::Ordering::Relaxed) { return Err(SpeechError::Download("cancelled".into())); }
                            let count = entry.read(&mut buffer).map_err(|e| failed(&e))?;
                            if count == 0 { break; }
                            file.write_all(&buffer[..count]).map_err(|e| failed(&e))?;
                        }
                    }
                }
            }
            if !PARAKEET_FILES.iter().all(|(name, size)| std::fs::metadata(output.join(name)).is_ok_and(|m| m.len() == *size)) { return Err(SpeechError::Corrupt); }
            Ok(cleanup)
        }).await.map_err(|e| failed(&e))??;
        if target.exists() { std::fs::remove_dir_all(&target).map_err(|e| failed(&e))?; }
        std::fs::rename(&extracted.0, &target).map_err(|e| failed(&e))?;
        if !model.is_downloaded(directory) { return Err(SpeechError::Corrupt); }
        tokio::fs::remove_file(&partial).await.map_err(|e| failed(&e))?;
    } else {
        tokio::fs::rename(&partial, &target).await.map_err(|e| failed(&e))?;
    }
    Ok(target)
}

/// What one pass heard.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Transcript {
    pub text: String,
    /// The language Whisper wrote in: the one asked for, or the one it detected (`en`, `de`, …).
    pub language: String,
}

/// A loaded model, ready to transcribe. Loading takes a while (hundreds of milliseconds to seconds); keep it.
pub struct WhisperTranscriber {
    state: Mutex<whisper_rs::WhisperState>,
    backend: String,
    single_temperature: bool,
}

fn quiet_whisper() {
    // Suppress progress while detecting whisper.cpp's silent GPU initialization fallback.
    static QUIET: Once = Once::new();
    QUIET.call_once(|| unsafe {
        whisper_rs::whisper_rs_sys::whisper_log_set(Some(speech_log), std::ptr::null_mut());
    });
}

thread_local! { static GPU_FAILED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) }; }

unsafe extern "C" fn speech_log(_: whisper_rs::whisper_rs_sys::ggml_log_level, text: *const std::ffi::c_char, _: *mut std::ffi::c_void) {
    if !text.is_null() {
        let message = std::ffi::CStr::from_ptr(text).to_string_lossy();
        if message.contains("failed to initialize") && message.contains("backend") {
            GPU_FAILED.with(|flag| flag.set(true));
        }
    }
}

pub(super) fn load_backends() -> Result<(), SpeechError> {
    // Static development builds register their backends themselves.
    if option_env!("SAYZEN_DYNAMIC_BACKENDS") != Some("1") { return Ok(()); }
    static LOADED: OnceLock<Result<(), String>> = OnceLock::new();
    LOADED.get_or_init(|| {
        let executable = std::env::current_exe().map_err(|e| e.to_string())?;
        let folder = executable.parent().ok_or("no executable directory")?;
        let path = std::ffi::CString::new(folder.to_str().ok_or("backend path is not Unicode")?)
            .map_err(|e| e.to_string())?;
        // The public path-scoped loader calls load_best: score each CPU variant,
        // reject score zero, register only the highest. Never search the working directory.
        unsafe { whisper_rs::whisper_rs_sys::ggml_backend_load_all_from_path(path.as_ptr()); }
        let cpu = std::ffi::CString::new("CPU").unwrap();
        if unsafe { whisper_rs::whisper_rs_sys::ggml_backend_reg_by_name(cpu.as_ptr()) }.is_null() {
            return Err("could not load a compatible CPU backend".into());
        }
        Ok(())
    }).clone().map_err(SpeechError::Load)
}

/// Backend registry probe only; never loads a model or allocates inference state.
pub(super) fn gpu_available() -> Option<bool> {
    static AVAILABLE: OnceLock<Option<bool>> = OnceLock::new();
    *AVAILABLE.get_or_init(|| {
        quiet_whisper();
        load_backends().ok()?;
        Some(pick_gpu().is_some())
    })
}

/// Opt-in acceptance trace: timings/counts only, never audio, prompts or transcripts.
#[cfg(feature = "test-hooks")]
pub(super) fn test_trace(event: &str, value: u64) {
    use std::io::Write;
    static TRACE_LOCK: Mutex<()> = Mutex::new(());
    let _guard = TRACE_LOCK.lock().unwrap();
    if let Some(path) = std::env::var_os("SAYZEN_TEST_SPEECH_TRACE") {
        if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis();
            let _ = writeln!(file, "{now},{event},{value}");
        }
    }
}

// Preserve the prior per-PC budget; lower caps failed the speed-first acceptance trials.
// Measurement override is absent from packaged builds.
fn inference_threads() -> usize {
    #[cfg(feature = "test-hooks")]
    if let Some(n) = std::env::var("SAYZEN_TEST_THREADS").ok().and_then(|s| s.parse::<usize>().ok()).filter(|n| (1..=8).contains(n)) { return n; }
    std::thread::available_parallelism().map_or(4, |n| n.get()).min(8)
}

impl WhisperTranscriber {
    /// Loads the model file. With `gpu` and a build that has Vulkan, whisper.cpp runs on the GPU [`pick_gpu`] chooses,
    /// and otherwise on the CPU.
    pub fn load(path: &Path, gpu: bool) -> Result<Self, SpeechError> {
        #[cfg(feature = "test-hooks")]
        test_trace("model-load",0);
        quiet_whisper();
        load_backends()?;
        let chosen = if gpu { pick_gpu() } else { None };
        let path_text = path.to_str().ok_or_else(|| SpeechError::Load("the model's path is not Unicode".into()))?;
        let attempt = |chosen: Option<&(i32, String)>| {
            GPU_FAILED.with(|flag| flag.set(false));
            let mut parameters = WhisperContextParameters::new();
            parameters.use_gpu = chosen.is_some();
            parameters.flash_attn = chosen.is_some();
            parameters.gpu_device = chosen.map_or(0, |gpu| gpu.0);
            let context = WhisperContext::new_with_params(path_text, parameters)?;
            context.create_state()
        };
        let first = attempt(chosen.as_ref());
        // whisper.cpp can silently continue on CPU after backend initialization fails.
        let failed_gpu = GPU_FAILED.with(|flag| flag.get());
        let (state, backend) = if chosen.is_some() && (first.is_err() || failed_gpu) {
            drop(first);
            (attempt(None), "cpu".to_owned())
        } else {
            (first, chosen.map_or_else(|| "cpu".into(), |gpu| format!("gpu: {}", gpu.1)))
        };
        // Only Vulkan small has demonstrated a benefit. Preserve the original
        // decoding policy on other models and on CPU fallback.
        let single_temperature = backend.starts_with("gpu:") && path.file_name().is_some_and(|name| name == "ggml-small.bin");
        Ok(Self { state: Mutex::new(state.map_err(|e| SpeechError::Load(e.to_string()))?), backend, single_temperature })
    }

    /// Where inference runs: `gpu: <name>` or `cpu`.
    pub fn backend(&self) -> &str { &self.backend }

    /// Providers.swift warms 24,000 silent samples and discards at most four tokens.
    /// Keep this state: warming another temporary state would not warm the real worker.
    pub(super) fn warm_up(&self) -> Result<(), SpeechError> {
        let mut state = self.state.lock().map_err(|e| SpeechError::Load(e.to_string()))?;
        let mut parameters = FullParams::new(SamplingStrategy::Greedy { best_of: 1 });
        parameters.set_n_threads(inference_threads() as i32);
        parameters.set_language(Some("en"));
        parameters.set_no_context(true);
        parameters.set_no_timestamps(true);
        parameters.set_single_segment(true);
        parameters.set_max_tokens(4);
        parameters.set_temperature_inc(0.0);
        parameters.set_print_progress(false);
        parameters.set_print_realtime(false);
        parameters.set_print_special(false);
        parameters.set_print_timestamps(false);
        state.full(parameters, &[0.0; 24_000]).map_err(|e| SpeechError::Load(e.to_string()))
    }

    /// Transcribes 16 kHz mono samples. `language` is a Whisper code (`en`, `de`) or `None`/`"auto"` to detect it.
    /// `prompt` carries vocabulary (the Dictionary), as on the Mac.
    pub fn transcribe(&self, samples: &[f32], language: Option<&str>, prompt: Option<&str>) -> Result<Transcript, SpeechError> {
        self.transcribe_cancellable(samples, language, prompt, || false)
    }

    pub(super) fn transcribe_cancellable<F: FnMut() -> bool>(&self, samples: &[f32], language: Option<&str>, prompt: Option<&str>, mut abort: F) -> Result<Transcript, SpeechError> {
        let failed = |e: whisper_rs::WhisperError| SpeechError::Transcribe(e.to_string());
        let language = language.map(str::trim).filter(|code| !code.is_empty() && *code != "auto");
        let mut state = self.state.lock().map_err(|e| SpeechError::Transcribe(e.to_string()))?;
        let mut parameters = FullParams::new(SamplingStrategy::Greedy { best_of: 1 });
        let threads = inference_threads();
        parameters.set_n_threads(threads as i32);
        parameters.set_language(Some(language.unwrap_or("auto")));
        // whisper-rs 0.16's safe wrapper passes Box<Box<dyn FnMut>> but casts
        // it to F in its trampoline. Keep our concrete closure alive on this
        // stack for the synchronous full() call instead.
        unsafe extern "C" fn should_abort<F: FnMut() -> bool>(data: *mut std::ffi::c_void) -> bool {
            (&mut *data.cast::<F>())()
        }
        unsafe {
            parameters.set_abort_callback(Some(should_abort::<F>));
            parameters.set_abort_callback_user_data((&mut abort as *mut F).cast());
        }
        parameters.set_translate(false);
        // Match the Mac preview decoder only for the measured Vulkan small case.
        let temperature_retries = !self.single_temperature;
        #[cfg(feature = "test-hooks")]
        let temperature_retries = std::env::var("SAYZEN_TEST_TEMPERATURE_RETRIES").ok().map_or(temperature_retries, |s| s == "1");
        if !temperature_retries { parameters.set_temperature_inc(0.0); }
        parameters.set_no_context(true);
        parameters.set_print_progress(false);
        parameters.set_print_realtime(false);
        parameters.set_print_special(false);
        parameters.set_print_timestamps(false);
        if let Some(prompt) = prompt.filter(|text| !text.trim().is_empty()) { parameters.set_initial_prompt(prompt); }
        // Whisper reads 30 s windows; shorter clips are padded with silence by whisper.cpp itself.
        #[cfg(feature = "test-hooks")]
        let began = { test_trace("inference-start", threads as u64); std::time::Instant::now() };
        #[cfg(feature = "test-hooks")]
        let mut decode_counts = (0u64, 0u64, -1i32);
        #[cfg(feature = "test-hooks")]
        unsafe {
            unsafe extern "C" fn count_steps(_: *mut whisper_rs::whisper_rs_sys::whisper_context, _: *mut whisper_rs::whisper_rs_sys::whisper_state, _: *const whisper_rs::whisper_rs_sys::whisper_token_data, n: i32, _: *mut f32, data: *mut std::ffi::c_void) {
                let counts = &mut *data.cast::<(u64, u64, i32)>();
                counts.0 += 1;
                if n <= counts.2 { counts.1 += 1; }
                counts.2 = n;
            }
            parameters.set_filter_logits_callback(Some(count_steps));
            parameters.set_filter_logits_callback_user_data((&mut decode_counts as *mut (u64, u64, i32)).cast());
        }
        let result = state.full(parameters, samples);
        #[cfg(feature = "test-hooks")]
        { test_trace("decode-steps", decode_counts.0); test_trace("decode-resets", decode_counts.1); }
        #[cfg(feature = "test-hooks")]
        test_trace(if result.is_ok() { "inference-end" } else { "inference-failed" }, began.elapsed().as_millis() as u64);
        result.map_err(failed)?;
        let text = state
            .as_iter()
            .filter_map(|segment| segment.to_str_lossy().ok().map(|text| text.into_owned()))
            .collect::<String>()
            .trim()
            .to_owned();
        #[cfg(feature = "test-hooks")]
        {
            test_trace("output-chars", text.chars().count() as u64);
            test_trace("output-words", text.split_whitespace().count() as u64);
            test_trace("output-tokens", state.as_iter().map(|s| s.n_tokens() as u64).sum());
        }
        let detected = match language {
            Some(code) => code.to_owned(),
            None => whisper_rs::get_lang_str(state.full_lang_id_from_state()).unwrap_or("en").to_owned(),
        };
        Ok(Transcript { text, language: detected })
    }
}

/// The GPU to run on, as whisper.cpp counts them (`gpu_device`, its place among GPUs in ggml's registry), and its
/// name: the first discrete GPU, else the first integrated one, else none. Laptops list their integrated GPU first,
/// and on this one (UHD beside an RTX 3060) it was slower than the CPU.
fn pick_gpu() -> Option<(i32, String)> {
    use whisper_rs::whisper_rs_sys as sys;
    let mut gpus: Vec<(i32, bool, String)> = Vec::new();
    unsafe {
        for index in 0..sys::ggml_backend_dev_count() {
            let device = sys::ggml_backend_dev_get(index);
            let kind = sys::ggml_backend_dev_type(device);
            let discrete = kind == sys::ggml_backend_dev_type_GGML_BACKEND_DEVICE_TYPE_GPU;
            if !discrete && kind != sys::ggml_backend_dev_type_GGML_BACKEND_DEVICE_TYPE_IGPU { continue; }
            let description = sys::ggml_backend_dev_description(device);
            let name = if description.is_null() { String::new() } else { std::ffi::CStr::from_ptr(description).to_string_lossy().into_owned() };
            gpus.push((gpus.len() as i32, discrete, name));
        }
    }
    let chosen = gpus.iter().find(|gpu| gpu.1).or_else(|| gpus.first())?;
    Some((chosen.0, chosen.2.clone()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parakeet_files_must_all_be_complete() {
        let root = std::env::temp_dir().join(format!("sayzen-model-{}", uuid::Uuid::new_v4()));
        let model = model(PARAKEET).unwrap();
        let directory = model.path(&root);
        assert!(!model.is_downloaded(&root));
        std::fs::create_dir_all(&directory).unwrap();
        for (name, bytes) in PARAKEET_FILES {
            let f = std::fs::File::create(directory.join(name)).unwrap();
            f.set_len(*bytes).unwrap();
        }
        assert!(model.is_downloaded(&root));
        std::fs::remove_file(directory.join("tokens.txt")).unwrap();
        assert!(!model.is_downloaded(&root));
        std::fs::write(directory.join("tokens.txt"), b"partial").unwrap();
        assert!(!model.is_downloaded(&root));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn every_mac_model_has_a_file() {
        for name in ["tiny", "base", "small", "large-v3-v20240930_626MB"] {
            let found = model(name).unwrap_or_else(|| panic!("{name} has no GGML file"));
            assert_eq!(found.sha256.len(), 64);
            assert!(found.url().starts_with("https://huggingface.co/ggerganov/whisper.cpp/resolve/"));
        }
        assert!(model("medium").is_none());
    }
}

/// Every Windows transcription surface uses this selected-model dispatcher. Dictionary
/// substitutions remain in the engine after recognition; Parakeet receives no prompt.
pub enum Transcriber {
    Whisper(WhisperTranscriber),
    Parakeet(sherpa_onnx::OfflineRecognizer),
}
impl Transcriber {
    pub fn load(path: &Path, gpu: bool) -> Result<Self, SpeechError> {
        if !path.is_dir() { return WhisperTranscriber::load(path, gpu).map(Self::Whisper); }
        let text = |file: &str| path.join(file).to_string_lossy().into_owned();
        let mut config = sherpa_onnx::OfflineRecognizerConfig::default();
        config.model_config.transducer = sherpa_onnx::OfflineTransducerModelConfig {
            encoder: Some(text("encoder.int8.onnx")), decoder: Some(text("decoder.int8.onnx")), joiner: Some(text("joiner.int8.onnx")),
        };
        config.model_config.tokens = Some(text("tokens.txt"));
        config.model_config.provider = Some("cpu".into());
        config.model_config.num_threads = inference_threads() as i32;
        sherpa_onnx::OfflineRecognizer::create(&config).map(Self::Parakeet).ok_or_else(|| SpeechError::Load("Parakeet initialization failed".into()))
    }
    pub fn backend(&self) -> &str { match self { Self::Whisper(w) => w.backend(), Self::Parakeet(_) => "cpu" } }
    pub(super) fn warm_up(&self) -> Result<(), SpeechError> { match self { Self::Whisper(w) => w.warm_up(), Self::Parakeet(_) => Ok(()) } }
    pub fn transcribe(&self, samples: &[f32], language: Option<&str>, prompt: Option<&str>) -> Result<Transcript, SpeechError> {
        self.transcribe_cancellable(samples, language, prompt, || false)
    }
    pub(super) fn transcribe_cancellable<F: FnMut() -> bool>(&self, samples: &[f32], language: Option<&str>, prompt: Option<&str>, mut abort: F) -> Result<Transcript, SpeechError> {
        match self {
            Self::Whisper(w) => w.transcribe_cancellable(samples, language, prompt, abort),
            Self::Parakeet(recognizer) => {
                if abort() { return Err(SpeechError::Transcribe("cancelled".into())); }
                let stream = recognizer.create_stream();
                stream.accept_waveform(SAMPLE_RATE as i32, samples);
                recognizer.decode(&stream);
                if abort() { return Err(SpeechError::Transcribe("cancelled".into())); }
                let result = stream.get_result().ok_or_else(|| SpeechError::Transcribe("Parakeet returned no result".into()))?;
                Ok(Transcript { text: result.text.trim().to_owned(), language: "en".into() })
            }
        }
    }
}
