// Only these public values enter the executable. No credentials file is read by Cargo.
fn main() {
    for name in [
        "SAYZEN_CLERK_FRONTEND_API",
        "SAYZEN_CLERK_CLIENT_ID",
        "SAYZEN_CONVEX_URL",
        "SAYZEN_GOOGLE_CLIENT_ID",
        "SAYZEN_GOOGLE_CLIENT_SECRET",
    ] {
        println!("cargo:rerun-if-env-changed={name}");
        if let Ok(value) = std::env::var(name) {
            println!("cargo:rustc-env={name}={}", value.trim());
        }
    }
}
