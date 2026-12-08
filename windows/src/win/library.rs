//! What the Library needs from Windows: the clipboard's text, the Save dialog, the installed apps, the spelling
//! dictionaries and a read-only look at Wispr Flow's profile.

use crate::engine::error::CommandError;
use crate::engine::library::import::{migration_error, DICTIONARY_QUERY, SCHEMA_QUERY, SNIPPETS_QUERY};
use crate::engine::library::{InstalledApp, WisprFlowRows};
use std::collections::HashMap;
use std::ffi::{c_char, c_int, c_void, CString};
use std::path::{Path, PathBuf};
use windows::core::{w, Interface, HSTRING, PCWSTR, PWSTR};
use windows::Win32::Foundation::{HANDLE, HGLOBAL, S_FALSE};
use windows::Win32::Globalization::{ISpellChecker, ISpellCheckerFactory, ISpellingError, SpellCheckerFactory};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, IPersistFile, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED,
    STGM_READ,
};
use windows::Win32::System::DataExchange::{CloseClipboard, GetClipboardData, IsClipboardFormatAvailable, OpenClipboard};
use windows::Win32::System::Memory::{GlobalSize, GlobalLock, GlobalUnlock};
use windows::Win32::System::Registry::{
    RegCloseKey, RegEnumKeyExW, RegGetValueW, RegOpenKeyExW, HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_READ, KEY_WOW64_32KEY,
    KEY_WOW64_64KEY, REG_SAM_FLAGS, RRF_RT_REG_DWORD, RRF_RT_REG_EXPAND_SZ, RRF_RT_REG_SZ,
};
use windows::Win32::UI::Shell::Common::COMDLG_FILTERSPEC;
use windows::Win32::UI::Shell::{
    FileOpenDialog, FileSaveDialog, IFileOpenDialog, IFileSaveDialog, IShellItem, IShellLinkW, SHCreateItemFromParsingName, SHLoadIndirectString,
    ShellLink, FOS_FORCEFILESYSTEM, FOS_OVERWRITEPROMPT, FOS_PICKFOLDERS, SIGDN_FILESYSPATH,
};
use windows::Win32::UI::WindowsAndMessaging::FindWindowW;

const CF_UNICODETEXT: u32 = 13;

/// COM for this thread while the guard lives; calls on a thread that already has COM keep it.
struct Com(bool);
impl Com {
    fn apartment() -> Self { Com(unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) }.is_ok()) }
}
impl Drop for Com {
    fn drop(&mut self) { if self.0 { unsafe { CoUninitialize() } } }
}

fn from_wide(buffer: &[u16]) -> String { String::from_utf16_lossy(&buffer[..buffer.iter().position(|c| *c == 0).unwrap_or(buffer.len())]) }

pub fn clipboard_text() -> Option<String> {
    unsafe {
        IsClipboardFormatAvailable(CF_UNICODETEXT).ok()?;
        OpenClipboard(None).ok()?;
        let text = (|| {
            let handle: HANDLE = GetClipboardData(CF_UNICODETEXT).ok()?;
            let memory = HGLOBAL(handle.0);
            let pointer = GlobalLock(memory) as *const u16;
            if pointer.is_null() { return None; }
            let mut length = 0;
            while length < (GlobalSize(memory) / 2).min(128_000) && *pointer.add(length) != 0 { length += 1; }
            let text = String::from_utf16_lossy(std::slice::from_raw_parts(pointer, length));
            let _ = GlobalUnlock(memory);
            Some(text)
        })();
        let _ = CloseClipboard();
        text
    }
}

/// The Save dialog over Sayzen's main window.
pub fn save_file_dialog(suggested_name: &str, filter_name: &str, extension: &str) -> Option<PathBuf> {
    let _com = Com::apartment();
    unsafe {
        let dialog: IFileSaveDialog = CoCreateInstance(&FileSaveDialog, None, CLSCTX_INPROC_SERVER).ok()?;
        let (name, pattern) = (HSTRING::from(filter_name), HSTRING::from(format!("*.{extension}")));
        dialog.SetFileTypes(&[COMDLG_FILTERSPEC { pszName: PCWSTR(name.as_ptr()), pszSpec: PCWSTR(pattern.as_ptr()) }]).ok()?;
        dialog.SetDefaultExtension(&HSTRING::from(extension)).ok()?;
        dialog.SetFileName(&HSTRING::from(suggested_name)).ok()?;
        let options = dialog.GetOptions().ok()?;
        let _ = dialog.SetOptions(options | FOS_OVERWRITEPROMPT);
        let owner = FindWindowW(None, w!("Sayzen")).ok();
        dialog.Show(owner).ok()?;
        let item = dialog.GetResult().ok()?;
        let path: PWSTR = item.GetDisplayName(SIGDN_FILESYSPATH).ok()?;
        let result = path.to_string().ok().map(PathBuf::from);
        CoTaskMemFree(Some(path.0 as *const c_void));
        result
    }
}

fn open_key(root: HKEY, path: &str, flags: REG_SAM_FLAGS) -> Option<HKEY> {
    let mut key = HKEY::default();
    unsafe { RegOpenKeyExW(root, &HSTRING::from(path), None, KEY_READ | flags, &mut key) }.ok().ok()?;
    Some(key)
}

fn subkeys(key: HKEY) -> Vec<String> {
    let mut names = Vec::new();
    for index in 0.. {
        let mut buffer = [0u16; 512];
        let mut length = buffer.len() as u32;
        let status = unsafe { RegEnumKeyExW(key, index, Some(PWSTR(buffer.as_mut_ptr())), &mut length, None, None, None, None) };
        if status.is_err() { break; }
        names.push(String::from_utf16_lossy(&buffer[..length as usize]));
    }
    names
}

fn registry_string(key: HKEY, value: &str) -> Option<String> {
    let mut buffer = vec![0u16; 2048];
    let mut size = (buffer.len() * 2) as u32;
    let status = unsafe {
        RegGetValueW(key, None, &HSTRING::from(value), RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ, None, Some(buffer.as_mut_ptr().cast()), Some(&mut size))
    };
    status.is_ok().then(|| from_wide(&buffer)).filter(|s| !s.is_empty())
}

fn registry_dword(key: HKEY, value: &str) -> Option<u32> {
    let (mut data, mut size) = (0u32, 4u32);
    let status = unsafe { RegGetValueW(key, None, &HSTRING::from(value), RRF_RT_REG_DWORD, None, Some((&mut data as *mut u32).cast()), Some(&mut size)) };
    status.is_ok().then_some(data)
}

fn exe_name(path: &Path) -> Option<String> {
    let name = path.file_name()?.to_string_lossy().to_lowercase();
    name.ends_with(".exe").then_some(name)
}

/// Executables that aren't the app itself.
fn is_helper(exe: &str) -> bool {
    exe.starts_with("unins") || exe.starts_with("uninstall") || ["update.exe", "setup.exe", "installer.exe", "msiexec.exe", "explorer.exe", "rundll32.exe"].contains(&exe)
}

/// A shortcut's app: its target, or for a Squirrel-installed app (Slack, Discord) the one `Update.exe` starts.
fn shortcut_target(path: &Path) -> Option<String> {
    unsafe {
        let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER).ok()?;
        link.cast::<IPersistFile>().ok()?.Load(&HSTRING::from(path.as_os_str()), STGM_READ).ok()?;
        let mut target = [0u16; 1024];
        link.GetPath(&mut target, std::ptr::null_mut(), 0).ok()?;
        let target = PathBuf::from(from_wide(&target));
        if exe_name(&target).as_deref() == Some("update.exe") {
            let mut arguments = [0u16; 1024];
            link.GetArguments(&mut arguments).ok()?;
            let arguments = from_wide(&arguments);
            let started = arguments.split("--processStart").nth(1)?.trim().trim_matches('"');
            let started = started.split('"').next()?.split_whitespace().next()?;
            return exe_name(Path::new(started));
        }
        exe_name(&target)
    }
}

fn start_menu_apps(apps: &mut HashMap<String, String>) {
    let roots = [std::env::var_os("APPDATA"), std::env::var_os("ProgramData")];
    for root in roots.into_iter().flatten() {
        let mut pending = vec![PathBuf::from(root).join(r"Microsoft\Windows\Start Menu\Programs")];
        let mut visited = 0;
        while let Some(folder) = pending.pop() {
            visited += 1;
            if visited > 500 { break; }
            for entry in std::fs::read_dir(&folder).into_iter().flatten().flatten() {
                let path = entry.path();
                if entry.file_type().is_ok_and(|t| t.is_dir()) { pending.push(path); continue; }
                if !path.extension().is_some_and(|e| e.eq_ignore_ascii_case("lnk")) { continue; }
                let Some(exe) = shortcut_target(&path).filter(|e| !is_helper(e)) else { continue };
                let name = path.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| exe.clone());
                apps.entry(exe).or_insert(name);
            }
        }
    }
}

/// Programs in Settings › Apps, by the executable their icon names.
fn uninstall_apps(apps: &mut HashMap<String, String>) {
    const UNINSTALL: &str = r"Software\Microsoft\Windows\CurrentVersion\Uninstall";
    for (root, flags) in [(HKEY_CURRENT_USER, KEY_WOW64_64KEY), (HKEY_LOCAL_MACHINE, KEY_WOW64_64KEY), (HKEY_LOCAL_MACHINE, KEY_WOW64_32KEY)] {
        let Some(key) = open_key(root, UNINSTALL, flags) else { continue };
        for name in subkeys(key) {
            let Some(app) = open_key(key, &name, flags) else { continue };
            let display = registry_string(app, "DisplayName");
            let icon = registry_string(app, "DisplayIcon");
            let system = registry_dword(app, "SystemComponent") == Some(1);
            unsafe { let _ = RegCloseKey(app); }
            let (Some(display), Some(icon), false) = (display, icon, system) else { continue };
            let file = icon.trim().trim_matches('"').split(',').next().unwrap_or("").trim().trim_matches('"').to_owned();
            if let Some(exe) = exe_name(Path::new(&file)).filter(|e| !is_helper(e)) { apps.entry(exe).or_insert(display); }
        }
        unsafe { let _ = RegCloseKey(key); }
    }
}

/// Store and MSIX apps (Teams, WhatsApp, the new Outlook, Windows Terminal), from each package's manifest.
fn packaged_apps(apps: &mut HashMap<String, String>) {
    const PACKAGES: &str = r"Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\Repository\Packages";
    let Some(key) = open_key(HKEY_CURRENT_USER, PACKAGES, REG_SAM_FLAGS(0)) else { return };
    let system = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into()).to_lowercase();
    let attribute = regex::Regex::new(r#"<Application\b[^>]*\bExecutable="([^"]+)""#).expect("valid manifest pattern");
    for full_name in subkeys(key) {
        let Some(package) = open_key(key, &full_name, REG_SAM_FLAGS(0)) else { continue };
        let root = registry_string(package, "PackageRootFolder");
        let display = registry_string(package, "DisplayName");
        unsafe { let _ = RegCloseKey(package); }
        let Some(root) = root.filter(|r| !r.to_lowercase().starts_with(&system)) else { continue };
        let Ok(manifest) = std::fs::read_to_string(Path::new(&root).join("AppxManifest.xml")) else { continue };
        let package_name = full_name.split('_').next().unwrap_or(&full_name).to_owned();
        let name = display.and_then(|d| resolve_display_name(&d, &full_name, &package_name))
            .unwrap_or_else(|| package_name.rsplit('.').next().unwrap_or(&package_name).to_owned());
        for captures in attribute.captures_iter(&manifest) {
            if let Some(exe) = exe_name(Path::new(&captures[1].replace('/', "\\"))).filter(|e| !is_helper(e)) {
                apps.entry(exe).or_insert_with(|| name.clone());
            }
        }
    }
    unsafe { let _ = RegCloseKey(key); }
}

/// A package's name as Windows shows it; packages often name a resource rather than the text.
fn resolve_display_name(display: &str, full_name: &str, package_name: &str) -> Option<String> {
    let source = if display.starts_with("@{") {
        display.to_owned()
    } else if let Some(key) = display.strip_prefix("ms-resource:") {
        let uri = if key.starts_with("//") { format!("ms-resource:{key}") }
            else if key.contains('/') { format!("ms-resource://{package_name}/{key}") }
            else { format!("ms-resource://{package_name}/resources/{key}") };
        format!("@{{{full_name}?{uri}}}")
    } else {
        return Some(display.to_owned());
    };
    let mut buffer = [0u16; 512];
    unsafe { SHLoadIndirectString(&HSTRING::from(source), &mut buffer, None) }.ok()?;
    Some(from_wide(&buffer)).filter(|s| !s.is_empty())
}

/// Starts an app: through its Start menu shortcut when it has one (which also starts Store apps), else by its
/// executable's registered name.
pub fn open_installed_app(app: &InstalledApp) -> Result<(), CommandError> {
    let _com = Com::apartment();
    let roots = [std::env::var_os("APPDATA"), std::env::var_os("ProgramData")];
    let mut pending: Vec<PathBuf> = roots.into_iter().flatten().map(|root| PathBuf::from(root).join(r"Microsoft\Windows\Start Menu\Programs")).collect();
    let mut visited = 0;
    let mut by_target = None;
    while let Some(folder) = pending.pop() {
        visited += 1;
        if visited > 500 { break; }
        for entry in std::fs::read_dir(&folder).into_iter().flatten().flatten() {
            let path = entry.path();
            if entry.file_type().is_ok_and(|t| t.is_dir()) { pending.push(path); continue; }
            if !path.extension().is_some_and(|e| e.eq_ignore_ascii_case("lnk")) { continue; }
            if path.file_stem().is_some_and(|stem| stem.to_string_lossy().eq_ignore_ascii_case(&app.name)) {
                return super::platform::open_url(&path.to_string_lossy());
            }
            if by_target.is_none() && shortcut_target(&path).as_deref() == Some(app.exe.as_str()) { by_target = Some(path); }
        }
    }
    match by_target {
        Some(path) => super::platform::open_url(&path.to_string_lossy()),
        None => super::platform::open_url(&app.exe).map_err(|_| CommandError::invalid("The application could not be opened.")),
    }
}

/// Asks for a folder, starting in `start`.
pub fn pick_folder(start: Option<&Path>) -> Option<PathBuf> {
    let _com = Com::apartment();
    unsafe {
        let dialog: IFileOpenDialog = CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER).ok()?;
        let options = dialog.GetOptions().ok()?;
        dialog.SetOptions(options | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM).ok()?;
        if let Some(start) = start {
            if let Ok(folder) = SHCreateItemFromParsingName::<_, _, IShellItem>(&HSTRING::from(start.as_os_str()), None) { let _ = dialog.SetFolder(&folder); }
        }
        let owner = FindWindowW(None, w!("Sayzen")).ok();
        dialog.Show(owner).ok()?;
        let item = dialog.GetResult().ok()?;
        let path: PWSTR = item.GetDisplayName(SIGDN_FILESYSPATH).ok()?;
        let result = path.to_string().ok().map(PathBuf::from);
        CoTaskMemFree(Some(path.0 as *const c_void));
        result
    }
}

pub fn installed_apps() -> Vec<InstalledApp> {
    let _com = Com::apartment();
    let mut apps = HashMap::new();
    start_menu_apps(&mut apps);
    packaged_apps(&mut apps);
    uninstall_apps(&mut apps);
    apps.into_iter().map(|(exe, name)| InstalledApp { exe, name }).collect()
}

/// Windows' own English spelling dictionary.
pub fn is_ordinary_word(word: &str) -> bool {
    let _com = Com::apartment();
    unsafe {
        let Ok(factory) = CoCreateInstance::<_, ISpellCheckerFactory>(&SpellCheckerFactory, None, CLSCTX_INPROC_SERVER) else { return false };
        let language = HSTRING::from("en-US");
        if !factory.IsSupported(&language).is_ok_and(|b| b.as_bool()) { return false; }
        let Ok(checker): windows::core::Result<ISpellChecker> = factory.CreateSpellChecker(&language) else { return false };
        let Ok(errors) = checker.Check(&HSTRING::from(word)) else { return false };
        let mut error: Option<ISpellingError> = None;
        errors.Next(&mut error) == S_FALSE
    }
}

#[repr(C)]
struct Sqlite { _private: [u8; 0] }
#[repr(C)]
struct Statement { _private: [u8; 0] }

const SQLITE_OK: c_int = 0;
const SQLITE_BUSY: c_int = 5;
const SQLITE_LOCKED: c_int = 6;
const SQLITE_ROW: c_int = 100;
const SQLITE_DONE: c_int = 101;
const SQLITE_TEXT: c_int = 3;
const SQLITE_NULL: c_int = 5;
const SQLITE_OPEN_READONLY: c_int = 0x1;
const SQLITE_OPEN_NOMUTEX: c_int = 0x8000;

// Windows' own SQLite, in every Windows 10 and 11.
#[link(name = "winsqlite3", kind = "raw-dylib")]
unsafe extern "system" {
    fn sqlite3_open_v2(filename: *const c_char, db: *mut *mut Sqlite, flags: c_int, vfs: *const c_char) -> c_int;
    fn sqlite3_close(db: *mut Sqlite) -> c_int;
    fn sqlite3_busy_timeout(db: *mut Sqlite, ms: c_int) -> c_int;
    fn sqlite3_exec(db: *mut Sqlite, sql: *const c_char, callback: *const c_void, argument: *mut c_void, error: *mut *mut c_char) -> c_int;
    fn sqlite3_prepare_v2(db: *mut Sqlite, sql: *const c_char, bytes: c_int, statement: *mut *mut Statement, tail: *mut *const c_char) -> c_int;
    fn sqlite3_step(statement: *mut Statement) -> c_int;
    fn sqlite3_finalize(statement: *mut Statement) -> c_int;
    fn sqlite3_column_type(statement: *mut Statement, column: c_int) -> c_int;
    fn sqlite3_column_text(statement: *mut Statement, column: c_int) -> *const u8;
    fn sqlite3_column_bytes(statement: *mut Statement, column: c_int) -> c_int;
}

fn unreadable() -> CommandError { migration_error("Wispr Flow's local profile could not be read. The source was not changed.", "source_unreadable", false) }
fn schema_error() -> CommandError {
    migration_error("This Wispr Flow profile does not have the supported Dictionary schema. The source was not changed.", "unsupported_schema", false)
}
fn query_error(code: c_int) -> CommandError {
    if code == SQLITE_BUSY || code == SQLITE_LOCKED {
        return migration_error("Wispr Flow's local profile is busy. Try again after closing Wispr Flow.", "source_busy", true);
    }
    unreadable()
}

struct Database(*mut Sqlite);
impl Drop for Database {
    fn drop(&mut self) {
        unsafe {
            sqlite3_exec(self.0, c"ROLLBACK".as_ptr(), std::ptr::null(), std::ptr::null_mut(), std::ptr::null_mut());
            sqlite3_close(self.0);
        }
    }
}

struct Prepared(*mut Statement);
impl Drop for Prepared { fn drop(&mut self) { unsafe { sqlite3_finalize(self.0); } } }

fn prepare(database: &Database, query: &str) -> Result<Prepared, CommandError> {
    let sql = CString::new(query).map_err(|_| schema_error())?;
    let mut statement = std::ptr::null_mut();
    let status = unsafe { sqlite3_prepare_v2(database.0, sql.as_ptr(), -1, &mut statement, std::ptr::null_mut()) };
    if status != SQLITE_OK || statement.is_null() { return Err(schema_error()); }
    Ok(Prepared(statement))
}

fn column_text(statement: &Prepared, column: c_int) -> Option<String> {
    unsafe {
        if sqlite3_column_type(statement.0, column) != SQLITE_TEXT { return None; }
        let pointer = sqlite3_column_text(statement.0, column);
        if pointer.is_null() { return None; }
        let bytes = std::slice::from_raw_parts(pointer, sqlite3_column_bytes(statement.0, column).max(0) as usize);
        String::from_utf8(bytes.to_vec()).ok().filter(|t| !t.contains('\0'))
    }
}

fn rows(database: &Database, query: &str) -> Result<Vec<(Option<String>, Option<String>)>, CommandError> {
    let statement = prepare(database, query)?;
    let mut rows = Vec::new();
    loop {
        match unsafe { sqlite3_step(statement.0) } {
            SQLITE_DONE => return Ok(rows),
            SQLITE_ROW => {
                let replacement_type = unsafe { sqlite3_column_type(statement.0, 1) };
                if replacement_type != SQLITE_TEXT && replacement_type != SQLITE_NULL { rows.push((None, None)); }
                else { rows.push((column_text(&statement, 0), column_text(&statement, 1))); }
            }
            code => return Err(query_error(code)),
        }
    }
}

/// `%APPDATA%\Wispr Flow\flow.sqlite`, opened read-only inside a transaction that is rolled back.
pub fn read_wispr_flow() -> Result<Option<WisprFlowRows>, CommandError> {
    let Some(appdata) = std::env::var_os("APPDATA") else { return Ok(None) };
    let file = PathBuf::from(appdata).join("Wispr Flow").join("flow.sqlite");
    if !file.exists() { return Ok(None); }
    if !std::fs::metadata(&file).is_ok_and(|m| m.is_file()) {
        return Err(migration_error("Wispr Flow's local flow.sqlite profile was not found.", "source_missing", false));
    }
    let path = CString::new(file.to_string_lossy().as_bytes()).map_err(|_| unreadable())?;
    let mut handle = std::ptr::null_mut();
    let opened = unsafe { sqlite3_open_v2(path.as_ptr(), &mut handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, std::ptr::null()) };
    if handle.is_null() { return Err(migration_error("Wispr Flow's local profile could not be opened read-only.", "source_unreadable", false)); }
    let database = Database(handle);
    if opened != SQLITE_OK { return Err(migration_error("Wispr Flow's local profile could not be opened read-only.", "source_unreadable", false)); }
    unsafe { sqlite3_busy_timeout(database.0, 1_000) };
    let begin = unsafe { sqlite3_exec(database.0, c"BEGIN".as_ptr(), std::ptr::null(), std::ptr::null_mut(), std::ptr::null_mut()) };
    if begin != SQLITE_OK { return Err(query_error(begin)); }
    let schema = prepare(&database, SCHEMA_QUERY)?;
    if unsafe { sqlite3_step(schema.0) } != SQLITE_DONE { return Err(schema_error()); }
    drop(schema);
    let dictionary = rows(&database, DICTIONARY_QUERY)?;
    let snippets = rows(&database, SNIPPETS_QUERY)?;
    Ok(Some(WisprFlowRows { dictionary, snippets }))
}

/// Bounded icons from installed Start menu entries or registered executable paths. No caller path is opened.
/// https://learn.microsoft.com/en-us/windows/win32/api/shobjidl_core/nf-shobjidl_core-ishellitemimagefactory-getimage
pub fn app_icon(exe: &str) -> Option<String> {
    use std::sync::{LazyLock,Mutex};
    static CACHE: LazyLock<Mutex<std::collections::VecDeque<(String,Option<String>)>>> = LazyLock::new(Default::default);
    let key=exe.to_lowercase();
    {let mut cache=CACHE.lock().unwrap(); if let Some(i)=cache.iter().position(|(k,_)|k==&key) {let entry=cache.remove(i)?;let result=entry.1.clone();cache.push_back(entry);return result;}}
    let _com=Com::apartment();
    let result=(|| {
        let mut pending=vec![];
        for root in [std::env::var_os("APPDATA"),std::env::var_os("ProgramData")].into_iter().flatten() {pending.push(PathBuf::from(root).join(r"Microsoft\Windows\Start Menu\Programs"));}
        let mut visited=0;
        while let Some(folder)=pending.pop() {
            visited+=1; if visited>500 {break;}
            for entry in std::fs::read_dir(folder).into_iter().flatten().flatten() {
                let path=entry.path(); if entry.file_type().is_ok_and(|t|t.is_dir()) {pending.push(path);continue;}
                if path.extension().is_some_and(|e|e.eq_ignore_ascii_case("lnk")) && shortcut_target(&path).as_deref()==Some(key.as_str()) {
                    if let Some(icon)=icon_for_path(&path) {return Some(icon);}
                }
            }
        }
        for root in [HKEY_CURRENT_USER,HKEY_LOCAL_MACHINE] {
            if let Some(reg)=open_key(root,&format!(r"Software\Microsoft\Windows\CurrentVersion\App Paths\{key}"),REG_SAM_FLAGS(0)) {
                let path=registry_string(reg,"");unsafe{let _=RegCloseKey(reg);}
                if let Some(path)=path {if let Some(icon)=icon_for_path(Path::new(path.trim_matches('"'))) {return Some(icon);}}
            }
        }
        None
    })();
    let mut cache=CACHE.lock().unwrap();cache.push_back((key,result.clone()));while cache.len()>64 {cache.pop_front();}result
}
fn icon_for_path(path:&Path)->Option<String> {
    use windows::Win32::{Foundation::SIZE,Graphics::Gdi::*,UI::Shell::{IShellItemImageFactory,SIIGBF_ICONONLY,SIIGBF_RESIZETOFIT}};
    unsafe {
        let factory:IShellItemImageFactory=SHCreateItemFromParsingName(&HSTRING::from(path.as_os_str()),None).ok()?;
        let bitmap=factory.GetImage(SIZE{cx:32,cy:32},SIIGBF_ICONONLY|SIIGBF_RESIZETOFIT).ok()?;
        struct Bitmap(HBITMAP);impl Drop for Bitmap {fn drop(&mut self){let _=unsafe{DeleteObject(self.0.into())};}}let _bitmap=Bitmap(bitmap);
        let dc=GetDC(None); if dc.is_invalid(){return None;}
        struct Dc(HDC);impl Drop for Dc{fn drop(&mut self){unsafe{ReleaseDC(None,self.0);}}}let _dc=Dc(dc);
        let mut info=BITMAPINFO::default();info.bmiHeader.biSize=std::mem::size_of::<BITMAPINFOHEADER>() as u32;info.bmiHeader.biWidth=32;info.bmiHeader.biHeight=-32;info.bmiHeader.biPlanes=1;info.bmiHeader.biBitCount=32;info.bmiHeader.biCompression=BI_RGB.0;
        let mut pixels=vec![0u8;32*32*4];
        if GetDIBits(dc,bitmap,0,32,Some(pixels.as_mut_ptr().cast()),&mut info,DIB_RGB_COLORS)!=32 {return None;}
        for pixel in pixels.chunks_exact_mut(4) {pixel.swap(0,2);}
        let mut encoded=vec![];{let mut encoder=png::Encoder::new(&mut encoded,32,32);encoder.set_color(png::ColorType::Rgba);encoder.set_depth(png::BitDepth::Eight);encoder.write_header().ok()?.write_image_data(&pixels).ok()?;}
        crate::engine::artwork::image_uri(&encoded)
    }
}
