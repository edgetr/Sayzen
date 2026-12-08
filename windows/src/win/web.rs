//! Serves Sayzen's bundled pages to WebView2 and carries the bridge (web/public/sayzen-bridge.js).
//!
//! wry maps the custom protocol `sayzen` to `https://sayzen.localhost/` on Windows, so a page lives at
//! `https://sayzen.localhost/app/index.html` (on the Mac, `sayzen://localhost/app/index.html`).

use std::borrow::Cow;
use std::path::{Path, PathBuf};
use wry::http::{header, Request, Response, StatusCode};

pub const ORIGIN: &str = "https://sayzen.localhost";
pub const SCHEME: &str = "sayzen";

/// The same policy as the Mac (`BundledWebScheme.contentSecurityPolicy`): pages load only bundled files.
pub const CONTENT_SECURITY_POLICY: &str = "default-src 'self' data: blob:; script-src 'self'; style-src 'self' 'unsafe-inline'; \
img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self'; media-src 'self' data: blob:; \
object-src 'none'; frame-src 'none'; base-uri 'self'; form-action 'none'";

pub fn page_url(page: &str) -> String { format!("{ORIGIN}/{page}") }

/// Whether a URL is one of Sayzen's own pages.
pub fn is_own(url: &str) -> bool {
    url == ORIGIN || url.starts_with(&format!("{ORIGIN}/"))
}

/// The folder holding `app/` (Vite's output). Packaged: next to Sayzen.exe in `Web\`. From the repository:
/// `Resources/Web`, found by walking up from the executable, or `SAYZEN_WEB_ROOT`.
pub fn web_root() -> Option<PathBuf> {
    #[cfg(any(debug_assertions, feature = "test-hooks"))]
    if let Some(root) = std::env::var_os("SAYZEN_WEB_ROOT").map(PathBuf::from).filter(|p| p.join("app").is_dir()) {
        return Some(root);
    }
    let exe = std::env::current_exe().ok()?;
    let packaged = exe.parent()?.join("Web");
    if packaged.join("app").is_dir() { return Some(packaged); }
    if let Some(found) = exe.ancestors().map(|dir| dir.join("Resources").join("Web")).find(|dir| dir.join("app").is_dir()) {
        return Some(found);
    }
    // A debug build whose target folder is outside the repository (CARGO_TARGET_DIR=D:\sz) still finds the pages
    // of the checkout it was built from.
    #[cfg(debug_assertions)]
    {
        let checkout = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("Resources").join("Web");
        if checkout.join("app").is_dir() { return Some(checkout); }
    }
    None
}

/// The bridge script, prefixed with the window's surface name, injected before each page runs.
pub fn bridge_script(root: &Path, surface: &str) -> String {
    let source = std::fs::read_to_string(root.join("app").join("sayzen-bridge.js")).unwrap_or_default();
    format!("window.__SAYZEN_SURFACE__={};\n{}", serde_json::to_string(surface).unwrap_or_default(), source)
}

fn mime(path: &Path) -> &'static str {
    match path.extension().and_then(|e| e.to_str()).map(str::to_ascii_lowercase).as_deref() {
        Some("js" | "mjs") => "application/javascript",
        Some("css") => "text/css",
        Some("html") => "text/html",
        Some("svg") => "image/svg+xml",
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("woff2") => "font/woff2",
        Some("json") => "application/json",
        Some("wav") => "audio/wav",
        Some("m4a") => "audio/mp4",
        _ => "application/octet-stream",
    }
}

/// Answers one request for a bundled file. Paths that leave the root, and anything missing, are 404.
pub fn respond(root: &Path, request: &Request<Vec<u8>>) -> Response<Cow<'static, [u8]>> {
    let not_found = || Response::builder().status(StatusCode::NOT_FOUND).body(Cow::Borrowed(&[][..])).unwrap();
    let raw = request.uri().path();
    let path = percent_decode(raw.trim_start_matches('/'));
    let path = if path.is_empty() { "index.html".to_owned() } else { path };
    if path.split(['/', '\\']).any(|part| part == ".." || part.contains(':')) { return not_found(); }
    let Ok(base) = root.canonicalize() else { return not_found() };
    let Ok(file) = base.join(&path).canonicalize() else { return not_found() };
    if !file.starts_with(&base) || !file.is_file() { return not_found(); }
    let Ok(data) = std::fs::read(&file) else { return not_found() };
    let kind = mime(&file);
    let mut response = Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, kind)
        .header(header::CACHE_CONTROL, "no-store")
        .header("X-Content-Type-Options", "nosniff")
        .header(header::ACCESS_CONTROL_ALLOW_ORIGIN, "*");
    if kind == "text/html" { response = response.header("Content-Security-Policy", CONTENT_SECURITY_POLICY); }
    response.body(Cow::Owned(data)).unwrap()
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(byte) = u8::from_str_radix(&input[i + 1..i + 3], 16) { out.push(byte); i += 3; continue; }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}
