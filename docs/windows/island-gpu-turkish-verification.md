# Windows island, GPU recommendation and Turkish speech follow-up

2026-10-31, LEGION_5_PRO. Implementation: `f27a7c3`, following `05a6bb3`.
**Partial acceptance: the island's native brightness and final colour match remain unresolved.**

Follow-up: [measured overlay colour investigation](island-colour-verification.md). The black-parent hypothesis was tested; no rendering fix was accepted.

## Changes and evidence

- `win/overlays.rs::apply_snapshot` previously marked Acrylic as native glass. That selected `data-glass="native"` and skipped the accent fill/rim in `web/src/overlay/overlay.css:133`. Windows now retains Acrylic underneath but selects the shared page fill for Commands. `islandGlass` continues to drive shape reporting and native clipping. Swift and Mac page behaviour are unchanged.
- `win/platform.rs::whisper_gpu_available` uses `speech::gpu_available`: a cached probe of the same `load_backends` and `pick_gpu` registry used by `Transcriber::load`. No model/context/state is loaded by the probe. Missing speech support or backend initialization failure returns None; a successfully loaded CPU-only registry returns Some(false).
- `SAYZEN_DATA_DIR` now also controls speech model storage. Previously the speech module independently used LOCALAPPDATA. Tests used disposable data and model copies throughout.
- Silent launches additionally call WebView2 `ICoreWebView2_8::SetIsMuted(true)`. All launches also had `SAYZEN_SILENT=1` and `--mute-audio`. No speakers, playback, provider request or API expenditure was used.

Sources: the repository functions above, [WebView2 mute](https://learn.microsoft.com/microsoft-edge/webview2/reference/win32/icorewebview2_8), [DWM system backdrop](https://learn.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwm_systembackdrop_type), and the vendored `ggml/src/ggml-backend-reg.cpp` and its public device enumeration API.

## Island acceptance

The settled island and shared-page simulator both measure 480 × 102 CSS pixels, radius 26, with the same padding and font rules. Captures are at 150% DPI. Each theme was tested over a dark (`#17161f`) and light (`#f4f3f9`) controlled backdrop painted in Sayzen's own main window. Native captures contain only the clipped island. No desktop or other application's pixels are published.

The comparison's **before** panels reconstruct the prior native-glass flag on the same running page; **after** selects the new page-glass flag. The simulator is the compiled shared island component in a headless browser with the same external-display snapshot and glass settings. It is not a real AppKit capture. The comparison uses Windows' current tinted look (fill .82, .92 in dark), rather than the previous report's clear-glass .42 setting. No captured image's brightness was adjusted.

The missing page fill is established and fixed. **Matching the simulator regardless of backdrop is not accepted:** the captures still differ substantially, particularly in light mode. Acrylic still runs; the page adds a translucent accent fill, so this does not mathematically eliminate desktop influence.

**Dimming root cause is not established.** CSS opacity is 1 on the settled island, body, content, answer and button. Their computed ink colours match the shared styles. The HWND has no WS_EX_LAYERED flag and GetLayeredWindowAttributes reports no layered alpha. glassEpoch stays zero; the entry animation settles to opacity 1. A WebView capture is bright, whereas a native GDI capture is dim. A white calibration patch in Sayzen's main window also captures at RGB 141,141,141 rather than 255,255,255, so the evidence is broader than island CSS. Adding a Windows text-colour override would conceal this discrepancy without identifying its cause.

An HDR hypothesis was tested with DisplayConfigGetDeviceInfo / DisplayConfigSetDeviceInfo: initial flags 3 and SDR white level 3150; disabled flags 1 and level 1000. It did not establish a brightness fix. Original HDR state was restored and re-read as flags 3 / 3150. See Microsoft's [Advanced Color capture guidance](https://learn.microsoft.com/windows/win32/direct3darticles/high-dynamic-range) and [SDR white level](https://learn.microsoft.com/windows/win32/api/wingdi/ns-wingdi-displayconfig_sdr_white_level). Attribution to HDR alone would be speculation.

Transparency off returned native=false, solid=true, fill=1, blur=0. High contrast returned those values plus contrast=true. The high-contrast capture failed after the display transition hid/reset the island. Both settings were restored in finally. These payload checks do not establish readable final high-contrast rendering; live visual acceptance remains open.

Screenshots: [evidence folder](https://github.com/edgetr/Sayzen/tree/windows-screenshots/2026-10-31-f27a7c3-island-gpu-turkish).

| Theme | Dark backdrop | Light backdrop |
| --- | --- | --- |
| Dark | [Before / after / simulator](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-10-31-f27a7c3-island-gpu-turkish/comparison-dark-over-dark.png) | [Before / after / simulator](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-10-31-f27a7c3-island-gpu-turkish/comparison-dark-over-light.png) |
| Light | [Before / after / simulator](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-10-31-f27a7c3-island-gpu-turkish/comparison-light-over-dark.png) | [Before / after / simulator](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-10-31-f27a7c3-island-gpu-turkish/comparison-light-over-light.png) |

## GPU recommendation

Fresh processes and disposable executable copies; no model was prepared for either onboarding screenshot.

| Backend modules beside executable | Provider-settings recommendation | Onboarding |
| --- | --- | --- |
| CPU variants and ggml-vulkan.dll; RTX 3060 Laptop GPU enumerated | small | [Small recommended and selected](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-10-31-f27a7c3-island-gpu-turkish/onboarding-gpu.png) |
| Same copy with only ggml-vulkan.dll removed | base | [Base recommended and selected](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-10-31-f27a7c3-island-gpu-turkish/onboarding-cpu.png) |

This is backend-device availability, not a promise that every subsequent GPU allocation succeeds. The transcriber retains its existing CPU fallback on context/state/warm-up failure.

## Real Turkish speech

All three eight-second excerpts come from **Nazif İLBEK**, [Tanrı.ogg](https://commons.wikimedia.org/wiki/File:Tanr%C4%B1.ogg), recorded 2010-04-16, under [CC BY-SA 2.5](https://creativecommons.org/licenses/by-sa/2.5/). The description links the [exact article revision 7495220](https://tr.wikipedia.org/w/index.php?title=Tanr%C4%B1&oldid=7495220), which supplies the known text. Each excerpt was trimmed and converted with ffmpeg to 16 kHz mono signed 16-bit PCM WAV; no synthesis or playback. These are three excerpts from one speaker/recording, not three independent speakers.

| Clip | Original interval | Known article span / boundary |
| --- | --- | --- |
| 1 | 18–26 s | Introductory notice about monotheistic and henotheistic conceptions and the word's history; starts with “Bu maddede”. |
| 2 | 27–35 s | Notice directing readers to the deity/goddess articles. Its first word is cut; do not score the missing beginning of politeistik as a model deletion. |
| 3 | 36–44 s | Opening definition beginning “Tanrı ya da ilâh”; the excerpt ends partway through that sentence. |

The table below records actual outputs, including errors, in the accompanying results section. Language was explicitly tr; no vocabulary prompt. Base, small and Large v3 Turbo q5_0 all ran on the RTX backend. These short boundary cuts are useful regression evidence, not a Turkish accuracy benchmark or proof of quality in spontaneous dictation.

The app used SAYZEN_TEST_AUDIO with the same three files, live words off, Turkish selected, isolated settings and no provider key. Each model's three `transcription-final` strings exactly matched the corresponding example output. The normal test EDIT was not recognized as a target on these runs, so the app used its clipboard fallback. This verifies the recording/transcription path and fallback, not successful insertion into that EDIT. The prior test clipboard text was restored afterwards. Early harness attempts that sent injected keys produced no recordings; they are not counted as successful hotkey acceptance. Successful runs invoked the app's queued recording start/stop commands.

## Checks and remaining work

- Speech-enabled debug app and transcribe example build: passed.
- Shared frontend TypeScript and Vite build: passed.
- `cargo test --locked --no-default-features --bin Sayzen`: 312 passed, zero failed.
- Unqualified no-default-features cargo test: failed compiling the pre-existing microphones example (`crate::engine` unresolved). It was not treated as a passing full-suite run.
- No installer/release/update publication, main-branch change, source visibility change or API spend.
- Original application data was not moved, edited or restored from a speculative copy. Test processes used SAYZEN_DATA_DIR plus disposable LOCALAPPDATA. Models were copied read-only from the existing model cache into the test area; small was downloaded only there.

Outstanding: identify and resolve the native brightness discrepancy; finish colour matching and high-contrast visual acceptance. The island requirement is **unfinished**.

## Recorded transcripts

Each row is both the example output and the app transcription-final output (exact string equality, nine of nine). Audio attribution and CC BY-SA 2.5 apply as stated above.

| Model | Clip | Transcript | Assessment against article |
| --- | --- | --- | --- |
| base | 1 | Bu madde de monotistik ve henotistik tanrı anlayışı ve sözcüğün tarihi sürece açıklanmakta da | Several word and segmentation errors. |
| base | 2 | Tihistik Tanrı ve Tanrı Çanlaştırı için Tanrı Eril ve Tanrı Ça Matelerine bakınız. | Substantial substitutions; clipped start. |
| base | 3 | Yada ila. Özellikle tek tanrıcılar tarafından evrenin tek yaratıcı ve yönetimlerinden | Drops initial deity word and changes the ending. |
| small | 1 | Bu maddede monotistik ve henote istiktanları anlayışı ve sözcüğün tarihi sürece açıklanmakta da. | Technical terms and ending misrecognized. |
| small | 2 | ve Tanrıça anlayışları için Tanrı, Eril ve Tanrıça maddelerine bakınız. | Mostly preserves the remaining span; clipped start. |
| small | 3 | ve yöneşi. | Severe omission: only two words. |
| Large v3 Turbo q5_0 | 1 | Bu maddede monoteistlik ve henoteistlik tanrı anlayışı ve sözcüğün tarihi süreci açıklanmaktadır. | Best of these runs; adds suffixes to the two technical terms. |
| Large v3 Turbo q5_0 | 2 | Teistik Tanrı ve Tanrıçağ anlayışları için Tanrı, Eril ve Tanrıçağ maddelerine bakınız. | Adds sounds/suffixes to goddess; clipped start. |
| Large v3 Turbo q5_0 | 3 | Tanrı ya da ilah. Özellikle tek tanrıcılar tarafından evrenin tek yaratıcı ve yöneticilerin | Preserves most of span; ending differs at the cut. |
