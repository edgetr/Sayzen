//! Sayzen's interaction cues (`Resources/Sounds`), played without waiting. The engine decides when a cue plays
//! (`engine::recording::sounds`); this only plays it, and plays nothing while `SAYZEN_SILENT=1` is set, so the test
//! laptop can run the whole pipeline in silence.

use std::path::PathBuf;
use windows::core::HSTRING;
use windows::Win32::Media::Audio::{PlaySoundW, SND_ASYNC, SND_FILENAME, SND_NODEFAULT};

/// Whether every sound is off for this run.
pub fn silent() -> bool { std::env::var_os("SAYZEN_SILENT").is_some_and(|value| value == "1") }

/// The folder holding the cues. Packaged: `Sounds\` next to Sayzen.exe. From the repository: `Resources/Sounds`, found
/// by walking up from the executable, or the checkout a debug build came from.
fn root() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let packaged = exe.parent()?.join("Sounds");
    if packaged.is_dir() { return Some(packaged); }
    if let Some(found) = exe.ancestors().map(|dir| dir.join("Resources").join("Sounds")).find(|dir| dir.is_dir()) { return Some(found); }
    #[cfg(debug_assertions)]
    {
        let checkout = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("Resources").join("Sounds");
        if checkout.is_dir() { return Some(checkout); }
    }
    None
}

/// Plays `<cue>.wav`. Windows plays one such sound at a time, so a later cue replaces one still playing.
pub fn play(cue: &str) {
    if silent() || !cue.bytes().all(|b| b.is_ascii_lowercase() || b == b'-') { return; }
    let Some(file) = root().map(|root| root.join(format!("{cue}.wav"))).filter(|file| file.is_file()) else { return };
    unsafe { let _ = PlaySoundW(&HSTRING::from(file.as_os_str()), None, SND_FILENAME | SND_ASYNC | SND_NODEFAULT); }
}
