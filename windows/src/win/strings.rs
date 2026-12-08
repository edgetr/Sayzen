//! The native menus' words, from i18n/en/menu.json like every other string (the Mac's MenuStrings). The interface
//! is in English only. Packaged: `Menus\en.json` next to Sayzen.exe. From the repository: `i18n\en\menu.json`.

use serde_json::Value;

pub struct Strings(Value);

impl Strings {
    pub fn load() -> Self {
        let language = "en";
        let exe = std::env::current_exe().ok();
        let packaged = exe.as_ref().and_then(|exe| exe.parent()).map(|dir| dir.join("Menus").join(format!("{language}.json")));
        let source = exe.as_ref().and_then(|exe| exe.ancestors().map(|dir| dir.join("i18n").join(language).join("menu.json")).find(|path| path.is_file()));
        let checkout = Some(std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("i18n").join(language).join("menu.json"));
        let table = [packaged, source, checkout].into_iter().flatten()
            .find_map(|path| std::fs::read(path).ok().and_then(|data| serde_json::from_slice(&data).ok()))
            .unwrap_or(Value::Null);
        Self(table)
    }

    /// The words for a dotted key ("tray.quit"); the key itself when missing.
    pub fn get(&self, key: &str) -> String {
        key.split('.').try_fold(&self.0, |node, part| node.get(part)).and_then(Value::as_str).unwrap_or(key).to_owned()
    }
}
