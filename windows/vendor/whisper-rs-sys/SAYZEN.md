Vendored from crates.io whisper-rs-sys 0.15.0 (verified crates.io archive SHA-256:
6986c0fe081241d391f09b9a071fbcbb59720c3563628c3c829057cf69f2a56f). Upstream revision: 7558e1b72f54f2f22a53589afb77e65681834c36.
The archive declares Unlicense but omits its text; LICENSE is copied from that
revision's repository root. whisper.cpp/LICENSE retains the bundled MIT license.

Beyond trimming redundant final blank lines for git diff --check, build.rs is changed: SAYZEN_DYNAMIC_BACKENDS=1 selects BUILD_SHARED_LIBS=ON
and dylib links to whisper, ggml and ggml-base. Without it upstream behavior stays.
Do not enable the crate's vulkan feature in this mode; GGML_VULKAN=ON builds the
plugin without linking Vulkan into Sayzen. GGML_BACKEND_DL=ON builds CPU/Vulkan
as MODULE libraries (whisper.cpp/ggml/src/CMakeLists.txt:ggml_add_backend_library).

Sources:
- https://crates.io/api/v1/crates/whisper-rs-sys/0.15.0/download
- https://codeberg.org/tazz4843/whisper-rs/src/commit/7558e1b72f54f2f22a53589afb77e65681834c36/sys/build.rs
- https://codeberg.org/tazz4843/whisper-rs/src/commit/7558e1b72f54f2f22a53589afb77e65681834c36/LICENSE
- Exact bundled ggml sources in whisper.cpp/ggml are authoritative for this build.

Sayzen also patches ggml/src/ggml-cpu/arch/x86/cpu-feats.cpp on Windows: the
baseline-compiled scorer checks GetEnabledXStateFeatures before accepting AVX or
AVX512 variants. CPUID support alone does not prove Windows saves those registers.
https://learn.microsoft.com/windows/win32/api/winbase/nf-winbase-getenabledxstatefeatures

GGML_CPU_ALL_VARIANTS=ON builds nine MSVC CPU modules including x64/SSE2.
The path-scoped ggml_backend_load_all_from_path API scores variants and registers
only the highest positive score. All modules are staged and dependency-audited.
