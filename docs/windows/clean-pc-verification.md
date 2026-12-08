# Windows clean-PC verification

2026-11-01, LEGION_5_PRO, PR #18, source `a5b7511`. **Host simulation passed; a clean Windows installation remains unverified.**

## Installer and dependencies

`scripts/windows/build.ps1 -TargetDir D:\szg` built the per-user 2.1.0 installer with Inno Setup 6, static Rust/C++ CRT, dynamic speech backends and all nine CPU variants. The shipping build enables `speech`, without `test-hooks`. The build's `dumpbin /DEPENDENTS` audit covered every staged EXE/DLL recursively and the installer, including delay imports. [Machine-readable inventory](clean-pc-results/2026-11-01/imports.json) contains classifications, linkage and SHA-256 hashes; adjacent `.imports.txt` files retain the dumpbin output.

| Binary | Imported DLLs |
| --- | --- |
| ggml-base.dll | kernel32.dll |
| ggml-cpu-alderlake.dll | ggml-base.dll, kernel32.dll, advapi32.dll |
| ggml-cpu-cannonlake.dll | ggml-base.dll, kernel32.dll, advapi32.dll |
| ggml-cpu-cascadelake.dll | ggml-base.dll, kernel32.dll, advapi32.dll |
| ggml-cpu-haswell.dll | ggml-base.dll, kernel32.dll, advapi32.dll |
| ggml-cpu-icelake.dll | ggml-base.dll, kernel32.dll, advapi32.dll |
| ggml-cpu-sandybridge.dll | ggml-base.dll, kernel32.dll, advapi32.dll |
| ggml-cpu-skylakex.dll | ggml-base.dll, kernel32.dll, advapi32.dll |
| ggml-cpu-sse42.dll | ggml-base.dll, kernel32.dll, advapi32.dll |
| ggml-cpu-x64.dll | ggml-base.dll, kernel32.dll, advapi32.dll |
| ggml-vulkan.dll | ggml-base.dll, vulkan-1.dll, kernel32.dll |
| ggml.dll | ggml-base.dll, kernel32.dll |
| Sayzen-2.1.0-setup.exe | kernel32.dll, comctl32.dll, user32.dll, oleaut32.dll, advapi32.dll, kernel32.dll, user32.dll, kernel32.dll |
| Sayzen.exe | bcryptprimitives.dll, ntdll.dll, kernel32.dll, oleaut32.dll, api-ms-win-core-winrt-l1-1-0.dll, combase.dll, user32.dll, api-ms-win-core-synch-l1-2-0.dll, crypt32.dll, ole32.dll, shell32.dll, gdi32.dll, dwmapi.dll, imm32.dll, shlwapi.dll, api-ms-win-shcore-scaling-l1-1-1.dll, comctl32.dll, wtsapi32.dll, propsys.dll, advapi32.dll, winmm.dll, secur32.dll, api-ms-win-core-winrt-error-l1-1-0.dll, ws2_32.dll, whisper.dll, ggml.dll, ggml-base.dll, winsqlite3.dll |
| whisper.dll | ggml.dll, ggml-base.dll, kernel32.dll |

`whisper.dll`, `ggml.dll`, `ggml-base.dll` and every `ggml-cpu-*` DLL are shipped. All other listed imports are Windows 10/11 system DLLs or Windows API-set contracts, except `vulkan-1.dll`. There are no `VCRUNTIME*`, `MSVCP*`, `MSVCR*`, OpenMP, CUDA, `api-ms-win-crt-*`, or `ucrtbase.dll` imports. UCRT itself is included with Windows 10 and later; it would not imply a separate VC redistributable prerequisite here. This audits the shipped native graph, not every transitive dependency of Windows or the separately installed WebView2 runtime.

`vulkan-1.dll` is a normal PE import of `ggml-vulkan.dll`. The app dynamically loads that optional backend through ggml; neither the EXE nor the required speech cores statically import Vulkan. The installer additionally delay-imports Kernel32/User32. No GPU driver or Vulkan loader is bundled.

## Unattended runtime method

`WindowsSandbox.exe` is absent, the shell is unelevated, and no Sandbox/Hyper-V enablement was attempted. No system installation, UAC, reboot, global input, firewall interaction or system settings change was used. Output mute/scalar volume were saved, output was muted, and every app launch used `SAYZEN_SILENT=1` plus WebView2 `--mute-audio`.

The production installer was built unchanged. A second installer compiled from the same Inno source changes only AppId and shortcut name to `SayzenCleanAcceptance`, avoiding the real app's registration. Silent installation used `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /DIR=...` into `D:\dev\tools\clean-wake\installed`. Its shipping executable started and loaded the real Windows onboarding page ([page evidence](clean-pc-results/2026-11-01/shipping-page.json)). LOCALAPPDATA was isolated; no Run preference was enabled.

Two complementary missing-loader checks were used:

1. An isolated probe calls `SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_USER_DIRS)`, adds only the packaged app directory, suppresses loader error dialogs and calls `LoadLibraryExW` with that same restriction. The unmodified packaged CPU backend loads; the unmodified Vulkan backend fails with Win32 error 126. System32 and PATH are absent from this dependency search, so the host's installed Vulkan cannot satisfy it. [Probe and result](clean-pc-results/2026-11-01/search-probe.py), [JSON](clean-pc-results/2026-11-01/search-probe.json).
2. For a full app run, only the disposable copy of `ggml-vulkan.dll` has its import name changed from `vulkan-1.dll` to the equally sized nonexistent `absent-1.dll`. System32 and production artifacts are untouched. The installed EXE is replaced with the same-source optimized `speech,test-hooks` build for file-fed audio. This checks the app's failure path but does **not** claim that the full application ran under the probe's restricted DLL search policy.

A pre-existing, locally copied, hash-checked GGML base model is used; no model download or AI request is needed. The engine reports `Whisper base (cpu)` and `model_ready=true`. Its loaded-module list contains the packaged `ggml-cpu-cascadelake.dll`, with no loaded Vulkan plugin, Vulkan loader or CUDA driver. The all-variant scorer selected this compatible variant on the Ryzen host; other CPUs and the x64/SSE2 fallback require their own hardware acceptance. The app remained alive without a loader dialog. A WGC CreateForWindow capture of this app only is saved locally as `D:\dev\tools\clean-wake\main.png` (FP16, divided by the previously measured SDR-white factor 3.15 before sRGB encoding). No desktop or Security notification was captured.

## Limits

This laptop already has VC runtimes, WebView2 and GPU drivers. Static imports plus controlled Vulkan failure support CPU fallback; they do not prove installation on a fresh PC lacking all developer software. Clean-PC acceptance stays open.

WebView2 is required separately. The installer neither detects nor provisions it. With no runtime, Wry webview creation returns an error and the current release entry point writes a diagnostic to stderr and exits; a GUI release has no console. This absence path was source-inspected, not runtime-tested: removing or disabling the host runtime was outside scope. A first-launch prerequisite experience remains open; no silent browser-runtime installation was attempted.

No runtime code or shared pages changed in this verification. No new regression was established. The existing build warnings are an unnecessary mutable binding in the vendored build script and five application warnings (unused Platform import, `began`, SAMPLE_RATE, UnknownModel and `transcribe`).

## File-fed CPU transcription and cleanup

The app's dictation start/stop commands were invoked through its own main-page bridge over loopback CDP. Commands mode refuses capture without a provider key, so the speech trial used dictation with disposable `preferences.autoPaste=false`, wake word off, live preview off and background volume changes off. The engine therefore copied its result without synthesizing keyboard input; the foreground notification was not touched. This tests the app pipeline without claiming physical-hotkey or focused-field insertion acceptance.

The base model SHA-256 matched `60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe`. `en5.wav` is 5.445 seconds, 16 kHz mono PCM. Each of three runs completed one eight-thread CPU inference, producing 78 characters / 13 words. The fixtures and all raw text stay local; [quantitative traces](clean-pc-results/2026-11-01/transcription.json) retain counts/timings only.

| Trial | Sayzen CPU seconds | Stop request through observed final completion, seconds |
| --- | ---: | ---: |
| 1 | 32.000 | 4.244 |
| 2 | 31.547 | 4.221 |
| 3 | 32.547 | 4.325 |

CPU time is the process user+kernel delta from immediately before the stop request through observing `final-end`; it includes bridge/control overhead and other app threads, and is not normalized by core count. Wall timing includes bridge process startup and 20 ms completion polling. Inference-only wall time is recorded by the native trace (about 4.1 seconds). These are three trials on this host, not a CPU performance guarantee or a release-to-paste latency test.

After testing, the modified acceptance app was silently uninstalled. A second installation targeted a directory that did not exist; every extracted payload file matched the unchanged shipping stage's SHA-256 ([manifest](clean-pc-results/2026-11-01/fresh-install.json)). It was then silently uninstalled too, removing the acceptance executable, uninstall registration and shortcut. The distinct acceptance AppId prevents replacement of a real app registration. Disposable profiles/model/cache remain locally; no recursive cleanup was attempted.

Both acceptance app trees are stopped, port 19339 has no listener, and the Sayzen and acceptance Run values are absent. Output mute restored to 0 and scalar volume to 0.7009534239768982. [Cleanup evidence](clean-pc-results/2026-11-01/cleanup.json). API spend: **$0.00**. No publication, production feed/key change, system software installation, merge or force push occurred.

Validation: `cd windows && cargo test` **318 passed**; `cargo build --release --features speech,test-hooks --target x86_64-pc-windows-msvc` passed; `cd web && npm run build` passed (includes `tsc --noEmit`). The production installer build passed separately before these measurements. Swift/macOS validation is unavailable on this Windows laptop.
