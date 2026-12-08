# Windows overlay colour investigation

2026-10-31, LEGION_5_PRO, source `fb37565` (includes `f27a7c3`).

**Unfinished. No rendering fix is accepted or shipped in this follow-up.** The proposed black-parent explanation does not account for the opaque-pixel measurements. Experimental engine edits were reverted. This report records the negative results so the next investigation does not repeat them.

## Measured finding

An opaque white calibration rectangle on the live island produces RGB **141,141,141** in the existing `CopyFromScreen` capture. Opaque `#888888` produces **75,75,75**, opaque `#f3f2fa` produces **134,134,138**, and opaque black produces **0,0,0**. An opaque white calibration covering the main window also captures at **141,141,141**. Thus the discrepancy is broader than translucent overlay CSS or the overlay parent brush. The approximately 0.55 channel attenuation also affects fully opaque pixels.

The same live island captured with `PrintWindow(PW_CLIENTONLY | PW_RENDERFULLCONTENT)` has bright white calibration and near-white light paper. WebView screenshots also retain the expected colours. **This locates a discrepancy between window/page capture and screen-copy capture; it does not distinguish a final compositor/display transform from a screen-capture conversion. The precise root cause remains unestablished.** PrintWindow is not evidence that the final on-screen appearance is correct, and was not substituted for screen evidence to claim acceptance.

All launches used `SAYZEN_SILENT=1`, WebView2 mute and `--mute-audio`, with `SAYZEN_DATA_DIR=D:/dev/tools/colour-profile`. No provider requests, API spend, playback, installer or release publication. The disposable executable had the required speech DLLs beside it. Failed launches without those DLLs produced system-error dialogs; their captures are excluded from publication.

## Hypothesis tests, before changing the product

Both engines' source and the previous report were read first. The checkout was clean, on `edgetr/windows-port`, with no cargo/rustc/Sayzen process, and `git pull --ff-only` reported up to date.

The starting implementation already uses transparent tao windows and transparent wry webviews for all four surfaces. It does not call `DwmExtendFrameIntoClientArea`. tao 0.37.2 implements transparency with `DwmEnableBlurBehindWindow` and an empty region, unless no-redirection is requested. Its no-redirection option adds `WS_EX_NOREDIRECTIONBITMAP`. Sayzen does not add `WS_EX_LAYERED` to the island. Its no-activate, topmost, tool-window, click-through and monitor/DPI paths were retained throughout the source experiments.

[Microsoft's frame documentation](https://learn.microsoft.com/windows/win32/dwm/customframe) describes zero-alpha pixels and black painting for extended frames. It does not establish that every transparent WebView pixel is blended over black. [WebView2's DefaultBackgroundColor documentation](https://learn.microsoft.com/microsoft-edge/webview2/reference/win32/icorewebview2controller2) says opaque page backgrounds obscure that colour and that only alpha 0 or 255 is supported. wry 0.57.1 uses the transparent background API. [window-vibrancy 0.6.0's source](https://docs.rs/crate/window-vibrancy/0.6.0/source/src/windows.rs) uses `DWMSBT_TRANSIENTWINDOW` for `apply_acrylic` on supported Windows 11 versions, the same backdrop call Sayzen already uses. Simply replacing the call with that wrapper is not a different composition mechanism here.

| Experiment | Opaque white, screen RGB | Result |
| --- | --- | --- |
| Starting app | 141,141,141 | Reproduced |
| Disable HDR and restart app, then restore HDR | Unresolved light gray paper | No brightness fix established |
| WebView2 `--force-color-profile=srgb` | 141,141,141 | No improvement |
| WebView2 `--disable-gpu` | 141,141,141 | No improvement |
| Remove system backdrop and disable blur-behind at runtime | 141,141,141 | No improvement |
| Keep transient backdrop, disable blur-behind | 141,141,141 | No improvement |
| Build without overlay parent background painting | 141,141,141 | No improvement; reverted |
| Additionally build with no-redirection bitmap | 141,141,141 | No improvement; reverted |
| Screen BitBlt with CAPTUREBLT | 141,141,141 | No improvement |
| Main window opaque white | 141,141,141 | Same discrepancy outside overlays |

HDR was re-read after restoration: advanced-colour flags 3. The magnification full-screen colour-effect matrix was identity. Hiding/restoring the NVIDIA overlay window for one controlled capture did not improve the result. None of these negative tests establishes a specific driver or HDR defect.

## Fixed-point island samples

Native screen, live WebView and simulator captures are 768 × 165 pixels at 150% DPI, cropping CSS `(32,0,512,110)`. The settled island is `(48,6,480,102)` CSS pixels. The simulator uses the compiled shared island, the existing `sim-native.js`, the same snapshot and Windows tinted glass parameters: fill .82 (dark .92), blur 32, saturate 1.3, rim .6. It is a browser simulator, not an AppKit capture.

Points are fixed image coordinates: fill `(384,145)`, body stroke `(390,109)`, Close stroke `(647,55)`, esc fill `(600,50)`. Stroke coordinates were selected from the simulator before sampling the corresponding images. No image brightness was adjusted. Fractional glyph rasterization affects Close samples; they are reported as measured.

The following table is the **restored original app after the investigation**, not an accepted before/after fix. There is no shipped after-build to compare: both proposed source changes failed the opaque-pixel test and were reverted. Before/after calibration values are above. `pixels.json` contains every sampled channel and coordinate.

| Theme / controlled backdrop | Capture | Glass fill | Body stroke | Close stroke | esc fill |
| --- | --- | --- | --- | --- | --- |
| Dark / dark | Screen | 15,15,21 | 104,103,128 | 107,106,130 | 40,40,45 |
| Dark / dark | WebView | 23,22,34 | 188,186,232 | 195,193,237 | 73,71,81 |
| Dark / dark | Simulator | 23,22,34 | 188,186,232 | 199,197,242 | 69,68,78 |
| Dark / light | Screen | 15,15,21 | 104,103,128 | 107,106,130 | 40,40,45 |
| Dark / light | WebView | 23,22,34 | 188,186,232 | 195,193,237 | 73,71,81 |
| Dark / light | Simulator | 40,39,51 | 188,186,232 | 199,197,242 | 83,82,92 |
| Light / dark | Screen | 136,135,138 | 29,28,45 | 33,31,47 | 118,117,122 |
| Light / dark | WebView | 244,243,249 | 53,50,82 | 57,54,83 | 206,204,215 |
| Light / dark | Simulator | 204,203,210 | 53,50,82 | 45,42,73 | 178,175,186 |
| Light / light | Screen | 136,135,138 | 29,28,45 | 33,31,47 | 118,117,122 |
| Light / light | WebView | 244,243,249 | 53,50,82 | 57,54,83 | 206,204,215 |
| Light / light | Simulator | 244,243,249 | 53,50,82 | 45,42,73 | 212,210,220 |

The controlled backdrop was painted in Sayzen's own main HWND, positioned across the monitor behind the topmost island. Screen samples remain invariant across the two backdrop colours, another unresolved observation. Simulator fill is backdrop-dependent. Body text matches the simulator in WebView capture, but fails the requested screen RGB tolerance by up to 104 channel units in dark mode.

## Other surfaces, accessibility and main window

Pill screenshots were captured in both themes. They reproduce the gray light surfaces in screen capture. Toast WebView captures were recorded in both themes; screen captures were rejected because a launch-error dialog occluded them. **Toast final-screen acceptance is incomplete.** No occluded toast images are published.

Transparency off returned native=false, solid=true, fill=1 and blur=0. High contrast additionally returned contrast=true. Both themes were exercised. After the contrast transition the normal island was hidden/reset; explicitly showing its HWND produced stale/blank native paint rather than a readable answer. **High-contrast visual acceptance fails.** These images are diagnostic failures, not successful fallbacks. Original contrast flags 126 and transparency value 1 were restored in finally and read back.

The main window source and Mica path are unchanged. Its opaque-white screen calibration reproduces the same dimming; no full main-window regression acceptance is claimed.

The speech-enabled debug app compiled for each experiment. No source change survived, so this follow-up does not claim a new runtime test-suite pass. The final checked-in change is documentation only. The remaining work is to identify the screen/compositor discrepancy with a colour-aware capture path, establish correct final pixels, then complete toast, both backdrops and accessibility acceptance.

Evidence: [2026-10-31-fb37565-island-colour](https://github.com/edgetr/Sayzen/tree/windows-screenshots/2026-10-31-fb37565-island-colour). Files include `{dark,light}-over-{dark,light}-{screen,webview,simulator}.png`, corresponding metrics, `pixels.json`, `matrix.json`, calibration experiments, pill images, toast WebView images and accessibility failure captures. Only Sayzen crops and the shared simulator are included.
