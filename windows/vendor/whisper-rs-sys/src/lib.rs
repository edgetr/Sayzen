#![allow(non_upper_case_globals)]
#![allow(non_camel_case_types)]
#![allow(non_snake_case)]

include!(concat!(env!("OUT_DIR"), "/bindings.rs"));

// whisper-rs retains these legacy feature queries in debug codegen units. Dynamic
// CPU modules cannot be import-linked: answer through the registered backend API.
#[cfg(sayzen_dynamic)]
mod dynamic_features {
    use super::*;
    unsafe fn has(name: &[u8]) -> i32 {
        let reg = ggml_backend_reg_by_name(b"CPU\0".as_ptr().cast());
        if reg.is_null() { return 0; }
        let proc = ggml_backend_reg_get_proc_address(reg, b"ggml_backend_get_features\0".as_ptr().cast());
        if proc.is_null() { return 0; }
        let features: unsafe extern "C" fn(ggml_backend_reg_t) -> *mut ggml_backend_feature = std::mem::transmute(proc);
        let mut feature = features(reg);
        while !feature.is_null() && !(*feature).name.is_null() {
            if std::ffi::CStr::from_ptr((*feature).name).to_bytes() == name { return 1; }
            feature = feature.add(1);
        }
        0
    }
    #[export_name = "ggml_cpu_has_avx"] pub unsafe extern "C" fn avx() -> i32 { has(b"AVX") }
    #[export_name = "ggml_cpu_has_avx2"] pub unsafe extern "C" fn avx2() -> i32 { has(b"AVX2") }
    #[export_name = "ggml_cpu_has_fma"] pub unsafe extern "C" fn fma() -> i32 { has(b"FMA") }
    #[export_name = "ggml_cpu_has_f16c"] pub unsafe extern "C" fn f16c() -> i32 { has(b"F16C") }
}
