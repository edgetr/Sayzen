# CPU speech and silent laptop acceptance

2026-10-31, LEGION_5_PRO, Intel Core i7-11800H, RTX 3060 Laptop GPU.
This is laptop evidence, not a claim of release equivalence on every PC.

## Implementation and sources

The packaged build enables `GGML_CPU_ALL_VARIANTS` and `GGML_BACKEND_DL`.
The bundled [ggml CMake](https://github.com/ggml-org/whisper.cpp/blob/2eeeba56/ggml/src/CMakeLists.txt)
builds nine MSVC variants: x64, sse42, sandybridge, haswell, skylakex,
cannonlake, cascadelake, icelake, alderlake. The x64 variant retains SSE2 compatibility.
The [loader](https://github.com/ggml-org/whisper.cpp/blob/2eeeba56/ggml/src/ggml-backend-reg.cpp)
scores variant modules and registers only the highest positive score, rejecting zero.
Sayzen calls the public `ggml_backend_load_all_from_path` with the executable directory;
it no longer explicitly selects the baseline DLL or searches the working directory.

The vendored x86 scorer additionally checks
[GetEnabledXStateFeatures](https://learn.microsoft.com/windows/win32/api/winbase/nf-winbase-getenabledxstatefeatures)
for the registers Windows actually saves. This covers AVX, AVX2, FMA/F16C, AVX512
and AVX-VNNI builds, including MSVC variants that do not define `GGML_AVX` separately.
Feature scoring itself is compiled without the variant's architecture flags.

`build.ps1` requires all nine CPU DLLs, three shared cores and optional-at-runtime
Vulkan, and audits every staged PE. The installer includes the full stage.
No VC runtime DLL imports are allowed; only the Vulkan plugin may import `vulkan-1.dll`.
A small dynamic-only sys shim answers whisper-rs's four legacy CPU feature queries
through the registered backend feature list, allowing debug builds to link without
import-linking a particular CPU module. See the vendor `SAYZEN.md`.

G1 is fixed: `WorkerModel` now delegates to the shared transcriber and exposes its
actual backend. G14 is implemented: one retained WhisperState owns its context;
context or state construction failure on GPU retries CPU, and detected silent GPU
initialization fallback reconstructs CPU state before reporting it. The worker runs
24,000 silent samples with at most four tokens before reporting ready, matching
`Providers.swift:198`. Warm-up failure on GPU also retries and warms CPU.

Real cancellation exposed a defect in whisper-rs 0.16's `set_abort_callback_safe`:
its trampoline casts boxed trait-object storage to the concrete closure type.
Sayzen now uses a concrete closure pointer retained across synchronous `full()`.
Cancellation and subsequent successful reuse were tested on CPU.

## CPU timings

The same existing 5.45-second English WAV, base and Large v3 Turbo q5_0, eight threads.
Both benchmark folders lacked the Vulkan plugin. Native code was optimized, including
in the debug Rust probe. These are individual runs on a shared laptop, not a statistical benchmark.

| Model | SSE2/x64 only | Best variant |
| --- | --- | --- |
| Base | 9.36 s / 13.61 s | 3.10 s / 2.33 s |
| Large v3 Turbo | No completion before the 60-second process limit, including 1.10 s load | 29.56 s / 34.41 s |

The earlier SSE2 base result was 12.99 s. Its Turbo run had been stopped after several
minutes, so no exact earlier Turbo inference time exists. Do not calculate an exact speedup from that run.

Scores: x64 1, sse42 5, sandybridge 17, haswell 44, skylakex 137,
cannonlake 137, cascadelake 1161, icelake 1161, alderlake 0. The registry retained only
`ggml-cpu-cascadelake.dll`. The unsupported alderlake variant was not selected.
After final packaging and the expanded XState guard, the same selection and zero
alderlake score were rechecked. The final CPU probe warmed in 1.83 s, aborted an
inference in 2.04 s, then transcribed correctly in 2.10 s using the retained state.

## Warm-up and first dictation

Fresh app launches, base, same English WAV, live words disabled, raw formatting,
only owned EDIT controls. Time from Right Ctrl release to visible text:

| Backend | Before warm-up | After warm-up |
| --- | --- | --- |
| RTX 3060 | 932 ms | 935 ms |
| Best CPU variant | 5,031 ms | 5,473 ms |

The harness polls at approximately 150 ms. One observation per condition does not
establish a latency improvement; neither pair showed one. Warm-up moves an initial
inference into model preparation, and readiness remains false until it completes.

## End-to-end checks

All app launches used `SAYZEN_SILENT=1` and muted WebView2. Audio went to WAV files
only, never speakers. The fixtures used .NET `SetOutputToWaveFile` with 16 kHz,
16-bit mono. An English fixture was regenerated explicitly with Microsoft David.
No Turkish .NET voice is installed; the Turkish text synthesized by a non-Turkish
voice was an invalid pronunciation-quality fixture.

| Check | Result |
| --- | --- |
| Speech-enabled debug executable and release installer compile | Pass |
| Right Ctrl starts recording and shows pill | Pass |
| English WAV inserts into owned normal EDIT | Pass, CPU and GPU |
| History records dictation and Commands | Pass |
| Password EDIT remains empty | Pass |
| Password fallback clipboard and copied notice | Pass |
| Focus switches to second owned test window during transcription | Pass: second EDIT stays empty; transcript goes to clipboard |
| Original clipboard restored after a successful paste | Pass after fixing clipboard owner lifetime and sequence sampling |
| Spoken final enter is removed and stops recording while key remains held | Pass |
| Spoken enter sends an Enter key | Fail: current product behavior is finish-only, as AGENTS.md specifies |
| Turkish pronunciation/transcript quality | Fail/unverified: installed .NET voices cannot supply native Turkish speech |
| Right Alt WAV question through Haiku 5.5 | Pass: What is 2+2? gives 2 + 2 = 4. |
| Island Paste puts that answer into original owned EDIT | Pass |
| CPU cancellation followed by successful inference | Pass |

The clipboard fix keeps the owner HWND alive until paste/restoration ends, materializes
Windows' synthesized text formats, and records the lease sequence after closing the
write transaction. Restoration also checks the clipboard owner. Sources:
[clipboard formats](https://learn.microsoft.com/windows/win32/dataxchg/clipboard-formats),
[sequence number](https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-getclipboardsequencenumber).

One successful Anthropic request used explicit `claude-haiku-5-5`, low effort, a tiny
math question, no screen attachment and no tool execution. Dictation used raw formatting.
Exact tokens and billed dollars are unavailable: Commands discards `ChatEvent::Usage`.
No further model requests were made to repeat screenshots. Exact spend/cap accounting
was therefore not independently verified.

## External-display island and captures

Windows now exposes the external-display chrome through `WinPlatform::overlay_chrome`:
`islandGlass: true`, `notchHeight: 0`, `notchWidth: 188`, and Windows' zero menu-bar height.
The page provides the six-point gap. `IslandGlass`, `OverlayPlacement.swift` and
`WebCoordinator.swift` are the reference. Win32 outer-window/client offsets are now
accounted for both placement and clipping. This avoids shifting/cutting the native
glass relative to the page.

The real Windows page and `displays.html` external-display simulator both measured
480 x 102, radius 26, Geist 15 / 22.5. The shared component opens from 120 x 32 with
radius 16 in 480 ms and closes in 360 ms. Mac's menu-bar offset is 24 in the simulator;
Windows has no menu bar. No alternate Windows page styling was introduced.

Native uses [DWMSBT_TRANSIENTWINDOW](https://learn.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwm_systembackdrop_type),
Windows Desktop Acrylic. The theme flag is applied before the backdrop and the erase
brush follows the theme. Background repainting is limited to theme changes so audio
snapshots do not repeatedly erase over the transparent WebView. Capture masks use
the actual HWND region and retain the whole rounded shape, excluding outside pixels.

**Visual acceptance remains incomplete.** Native light captures still look gray and
text in the latest native captures appears dimmer than the simulator. Geometry and
the no-notch contract are verified, but do not claim the material/contrast problem is
fully fixed. Transparency-off and high-contrast returned the expected solid/contrast
payloads; the native captures do not establish successful readable accessibility rendering.
Both temporary Windows settings were restored. Side-by-side PNGs explicitly label the
Mac reference as a simulator, not a real AppKit Liquid Glass capture.

## Scope and remaining acceptance

After the final integration rebase onto `3cb3808`, the engine suite passed 312 tests
with no default features. The speech-enabled release installer and every staged PE
dependency audit passed on that integrated source. No release,
tag, release asset, production signing key or main branch was touched.

The owner's original data was backed up outside the repository. App tests used a
disposable copy. Final verification checked all 371 original files: none changed or went missing,
and no files were added. Backups and private logs are not published.

CPU-only onboarding still recommends small at
`web/src/screens/onboarding/engine.ts:37` (`recommendedModel`). This shared frontend
file is outside this agent's changes; the requested base recommendation is outstanding.

Follow-up: `05a6bb3` added the shared recommendation contract, and `f27a7c3`
implemented Windows backend detection. The laptop now recommends small with Vulkan
and base with its plugin removed. Real Turkish speech was also tested. See
[the follow-up report](island-gpu-turkish-verification.md); island brightness and
final colour matching remain unresolved.

Also unverified: clean physical SSE2-only/other CPU machines; forced GPU context and
state failures; full speech-enabled unit-test coverage; the extended recording checklist's
rich clipboard contention/failure, 40-second learning, six-hour retention, rapid queue
saturation, and full installer/updater acceptance. Earlier evidence remains in
`WINDOWS-PORT.md` and `recording-pipeline-verification.md`.

Screenshots are published separately on `windows-screenshots` under
`2026-10-31-<code-sha>-cpu-speech/`, with their exact source revision and limitations.
