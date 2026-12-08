//! Where Sayzen keeps things, and showing them in File Explorer: Settings › Privacy's storage
//! (`get_storage_usage`, `get_data_locations`, `reveal_data_location` in `AppBackend`) and a file named in an answer
//! (`reveal_in_finder`, `FinderReveal` in OverlayPlacement.swift; the shared pages keep the Mac's name).

use super::error::{CommandError, CommandResult};
use super::library::history;
use super::{Engine, Surface};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;

pub(crate) async fn invoke(engine: &Arc<Engine>, command: &str, args: &Value, surface: Surface) -> Option<CommandResult> {
    let result = match command {
        // An answer's file link, from the island or the main window only; anything else, or a path that isn't one,
        // is false, as on the Mac.
        "reveal_in_finder" => {
            let Some(raw) = args.get("path").and_then(Value::as_str).filter(|_| matches!(surface, Surface::Command | Surface::Main)) else { return Some(Ok(false.into())) };
            let home = super::agents::home_directory();
            let Some(target) = reveal_target(raw, &home, Path::exists) else { return Some(Ok(false.into())) };
            let platform = engine.platform.clone();
            Ok(tokio::task::spawn_blocking(move || platform.reveal_in_explorer(&target).is_ok()).await.unwrap_or(false).into())
        }
        "get_storage_usage" => {
            let (storage, models, worktrees) = (engine.storage.clone(), models_directory(engine), engine.agents.worktrees_root());
            // Sizes are read off the async threads: a worktree can hold a lot.
            tokio::task::spawn_blocking(move || json!({
                "recordings": size(&storage.join(history::RECORDINGS)), "history": size(&storage.join(history::FILE_NAME)),
                "models": size(&models), "worktrees": size(&worktrees),
            })).await.map_err(|_| CommandError::invalid("Storage could not be measured."))
        }
        "get_data_locations" => Ok(json!({
            "data": engine.storage.to_string_lossy(), "models": models_directory(engine).to_string_lossy(),
        })),
        // Only Sayzen's own two folders: the page names one, never a path.
        "reveal_data_location" => {
            let folder = if args.get("kind").and_then(Value::as_str) == Some("models") { models_directory(engine) } else { engine.storage.clone() };
            if !folder.is_dir() { return Some(Err(CommandError::coded("This folder does not exist yet.", "missing"))); }
            let platform = engine.platform.clone();
            match tokio::task::spawn_blocking(move || platform.reveal_in_explorer(&folder)).await {
                Ok(result) => result.map(|()| Value::Null),
                Err(_) => Err(CommandError::invalid("File Explorer could not be opened.")),
            }
        }
        _ => return None,
    };
    Some(result)
}

/// `FinderReveal.target`, in Windows' terms: the item to select in File Explorer for a path an answer named, or `None`
/// when it isn't a local absolute path. Accepted: a drive path (`C:\x` or `C:/x`), the same with a leading slash as a
/// `file:///C:/x` link gives it, a `file:` URL with no host, and `~` for the home folder. `.` and `..` are resolved
/// without the disk, and a path that doesn't exist (yet) shows the nearest folder above it that does. Refused besides
/// the Mac's rules (empty, over 4096 characters, a NUL): network and device paths (`\\server\share`, `\\?\`,
/// `\\.\`), which would reach out to another machine or a device, a path rooted on no drive, and a `:` after the
/// drive (an alternate data stream).
pub(crate) fn reveal_target(raw: &str, home: &Path, exists: impl Fn(&Path) -> bool) -> Option<PathBuf> {
    let mut path = raw.trim().to_owned();
    if path.is_empty() || path.chars().count() > 4_096 || path.contains('\0') { return None; }
    if path.get(..7).is_some_and(|scheme| scheme.eq_ignore_ascii_case("file://")) {
        let url = url::Url::parse(&path).ok()?;
        if url.host_str().is_some_and(|host| !host.is_empty() && !host.eq_ignore_ascii_case("localhost")) { return None; }
        path = percent_decode(url.path())?;
    }
    if path == "~" || path.starts_with("~/") || path.starts_with("~\\") { path = format!("{}{}", home.to_string_lossy(), &path[1..]); }
    let mut path = path.replace('/', "\\");
    // "\C:\x", as a file: URL's path, is "C:\x".
    if path.len() >= 3 && path.as_bytes()[0] == b'\\' && path.as_bytes()[2] == b':' { path.remove(0); }
    let bytes = path.as_bytes();
    if bytes.len() < 2 || !bytes[0].is_ascii_alphabetic() || bytes[1] != b':' || (bytes.len() > 2 && bytes[2] != b'\\') { return None; }
    let drive = path[..2].to_ascii_uppercase();
    let mut parts: Vec<&str> = vec![];
    for part in path[2..].split('\\') {
        match part {
            "" | "." => {}
            ".." => { parts.pop(); }
            part if part.contains(':') => return None,
            part => parts.push(part),
        }
    }
    loop {
        let candidate = PathBuf::from(format!("{drive}\\{}", parts.join("\\")));
        if exists(&candidate) { return Some(candidate); }
        parts.pop()?;
    }
}

fn percent_decode(value: &str) -> Option<String> {
    let bytes = value.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' {
            let hex = std::str::from_utf8(bytes.get(index + 1..index + 3)?).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            index += 3;
        } else {
            out.push(bytes[index]);
            index += 1;
        }
    }
    String::from_utf8(out).ok()
}

/// Where speech models are downloaded: `%LOCALAPPDATA%\Sayzen\Models`, or beside Sayzen's data in a build without them.
fn models_directory(engine: &Engine) -> PathBuf {
    engine.platform.models_directory().unwrap_or_else(|| engine.storage.join("Models"))
}

/// `AppBackend.folderSize`: a file's size, or every file's under a folder, in bytes; 0 when it isn't there. Links are
/// not followed, so a junction into the rest of the disk isn't counted. Windows reports the files' own sizes here, where
/// the Mac counts the disk blocks they take.
pub(crate) fn size(path: &Path) -> u64 {
    let Ok(metadata) = std::fs::symlink_metadata(path) else { return 0 };
    if metadata.file_type().is_symlink() { return 0; }
    if metadata.is_file() { return metadata.len(); }
    if !metadata.is_dir() { return 0; }
    let mut total = 0u64;
    let mut folders = vec![path.to_path_buf()];
    while let Some(folder) = folders.pop() {
        let Ok(entries) = std::fs::read_dir(&folder) else { continue };
        for entry in entries.flatten() {
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_symlink() { continue; }
            if kind.is_dir() { folders.push(entry.path()); }
            else if kind.is_file() { total += entry.metadata().map(|m| m.len()).unwrap_or(0); }
        }
    }
    total
}

#[cfg(test)]
mod tests {
    use super::reveal_target;
    use crate::engine::tests::engine;
    use crate::engine::Surface;
    use serde_json::json;
    use std::path::Path;

    /// A PC with `C:\Users\me\Documents\notes.txt` and `D:\` on it.
    fn exists(path: &Path) -> bool {
        ["C:\\", "C:\\Users", "C:\\Users\\me", "C:\\Users\\me\\Documents", "C:\\Users\\me\\Documents\\notes.txt", "D:\\"]
            .contains(&path.to_string_lossy().as_ref())
    }

    fn target(raw: &str) -> Option<String> {
        reveal_target(raw, Path::new("C:\\Users\\me"), exists).map(|p| p.to_string_lossy().into_owned())
    }

    #[test]
    fn answer_paths_are_validated_as_finder_reveal_does() {
        let notes = Some("C:\\Users\\me\\Documents\\notes.txt".to_owned());
        assert_eq!(target("C:\\Users\\me\\Documents\\notes.txt"), notes);
        assert_eq!(target("  c:/Users/me/Documents/notes.txt \n"), notes, "forward slashes, the drive's case, around spaces");
        // What the page sends for file:///C:/… links, and the links themselves.
        assert_eq!(target("/C:/Users/me/Documents/notes.txt"), notes);
        assert_eq!(target("file:///C:/Users/me/Documents/notes.txt"), notes);
        assert_eq!(target("file://localhost/C:/Users/me/Documents/notes.txt"), notes);
        assert_eq!(target("file:///C:/Users/me/My%20Files/a.txt"), Some("C:\\Users\\me".into()));
        assert_eq!(target("~/Documents/notes.txt"), notes);
        assert_eq!(target("~\\Documents"), Some("C:\\Users\\me\\Documents".into()));
        assert_eq!(target("~"), Some("C:\\Users\\me".into()));
        // `..` and `.` are resolved, never above the drive.
        assert_eq!(target("C:\\Users\\me\\Downloads\\..\\.\\Documents\\notes.txt"), notes);
        assert_eq!(target("C:\\..\\..\\Users"), Some("C:\\Users".into()));
        // Not there yet: the nearest folder above that is.
        assert_eq!(target("C:\\Users\\me\\Documents\\new\\draft.md"), Some("C:\\Users\\me\\Documents".into()));
        assert_eq!(target("D:"), Some("D:\\".into()));
        // A drive that isn't there has nothing to show.
        assert_eq!(target("E:\\photos"), None);
        for refused in ["", "   ", "notes.txt", "Documents\\notes.txt", "\\Users\\me", "/Users/me/notes.txt", "\\\\server\\share\\x",
                        "//server/share/x", "\\\\?\\C:\\Users", "\\\\.\\PhysicalDrive0", "file://server/share/x", "C:notes.txt",
                        "C:\\Users\\me\\notes.txt:secret", "C:\\Users\\me\\a\0b", "https://example.com/a", "~me/x"] {
            assert_eq!(target(refused), None, "{refused:?}");
        }
        assert_eq!(target(&format!("C:\\{}", "a".repeat(4_094))), None, "over 4096 characters");
        assert!(target(&format!("C:\\{}", "a".repeat(4_093))).is_some());
    }

    #[tokio::test]
    async fn reveal_in_finder_answers_a_bool_for_the_island_and_main_window_only() {
        let (platform, engine, dir) = engine();
        for surface in [Surface::Overlay, Surface::Toast] {
            assert_eq!(engine.invoke("reveal_in_finder", json!({"path": "C:\\Windows"}), surface).await.unwrap(), false);
        }
        assert_eq!(engine.invoke("reveal_in_finder", json!({}), Surface::Command).await.unwrap(), false);
        assert_eq!(engine.invoke("reveal_in_finder", json!({"path": "relative.txt"}), Surface::Command).await.unwrap(), false);
        assert!(platform.revealed.lock().unwrap().is_empty());
        // On Windows a real file is shown, selected, from either surface.
        #[cfg(windows)]
        {
            std::fs::write(dir.join("answer.txt"), b"x").unwrap();
            let path = dir.join("answer.txt").to_string_lossy().into_owned();
            for surface in [Surface::Command, Surface::Main] {
                assert_eq!(engine.invoke("reveal_in_finder", json!({"path": path}), surface).await.unwrap(), true);
            }
            assert_eq!(platform.revealed.lock().unwrap().len(), 2);
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn storage_usage_and_locations_have_the_macs_shapes() {
        let (platform, engine, dir) = engine();
        // The worktrees are the person's own (`~/.sayzen/worktrees`), so only their being counted is checked.
        let usage = engine.invoke("get_storage_usage", json!({}), Surface::Main).await.unwrap();
        let keys: Vec<&str> = usage.as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!(keys, ["recordings", "history", "models", "worktrees"]);
        assert!(usage["worktrees"].is_u64());
        assert_eq!((&usage["recordings"], &usage["history"], &usage["models"]), (&json!(0), &json!(0), &json!(0)));
        std::fs::create_dir_all(dir.join("Recordings").join("inner")).unwrap();
        std::fs::write(dir.join("Recordings").join("a.enc"), vec![0u8; 100]).unwrap();
        std::fs::write(dir.join("Recordings").join("inner").join("b.enc"), vec![0u8; 23]).unwrap();
        std::fs::write(dir.join("history.enc"), vec![0u8; 7]).unwrap();
        std::fs::create_dir_all(dir.join("Models")).unwrap();
        std::fs::write(dir.join("Models").join("ggml-base.bin"), vec![0u8; 1000]).unwrap();
        // A link out of a folder is not followed.
        #[cfg(unix)]
        std::os::unix::fs::symlink(dir.join("Models"), dir.join("Recordings").join("models-link")).unwrap();
        let usage = engine.invoke("get_storage_usage", json!({}), Surface::Main).await.unwrap();
        assert_eq!((&usage["recordings"], &usage["history"], &usage["models"]), (&json!(123), &json!(7), &json!(1000)));

        let locations = engine.invoke("get_data_locations", json!({}), Surface::Main).await.unwrap();
        assert_eq!(locations, json!({"data": dir.to_string_lossy(), "models": dir.join("Models").to_string_lossy()}));

        engine.invoke("reveal_data_location", json!({"kind": "models"}), Surface::Main).await.unwrap();
        engine.invoke("reveal_data_location", json!({"kind": "data"}), Surface::Main).await.unwrap();
        // Anything but "models" is the data folder; a path from the page is never used.
        engine.invoke("reveal_data_location", json!({"kind": "C:\\Windows"}), Surface::Main).await.unwrap();
        assert_eq!(*platform.revealed.lock().unwrap(), vec![dir.join("Models"), dir.clone(), dir.clone()]);
        std::fs::remove_dir_all(dir.join("Models")).unwrap();
        let missing = engine.invoke("reveal_data_location", json!({"kind": "models"}), Surface::Main).await.unwrap_err();
        assert_eq!((missing.code, missing.message.as_str()), ("missing", "This folder does not exist yet."));
        assert_eq!(platform.revealed.lock().unwrap().len(), 3);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
