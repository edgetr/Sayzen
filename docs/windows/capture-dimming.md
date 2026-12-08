# Windows capture dimming

2026-10-31, LEGION_5_PRO; follow-up to `island-colour-verification.md`, using its restored disposable Sayzen build. No product changes, sound, provider calls or spending. No system settings changed. Temporary helpers stayed outside the repo; the test app was closed afterwards.

**The large dimming is a capture-path artifact under active HDR, not Sayzen rendering opaque colours dim.** This supports (i) for the reported brightness loss: correct capture restores white and island text. However, the full wording of (i), that the entire island matches the simulator, is too strong: translucent fills still differ. The evidence does not support (ii) as an explanation for the approximately 0.55 attenuation.

## Display and covering windows

Read-only `QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS)` and `DisplayConfigGetDeviceInfo` returned one active path, 10 bits/channel. `GET_ADVANCED_COLOR_INFO`: flags 3, supported=1, enabled=1. `GET_ADVANCED_COLOR_INFO_2`: flags 51, advancedColorActive=1, activeColorMode=2 (HDR), highDynamicRangeUserEnabled=1. These values were unchanged after captures. See Microsoft's [device-info types](https://learn.microsoft.com/windows/win32/api/wingdi/ne-wingdi-displayconfig_device_info_type) and [Advanced Color documentation](https://learn.microsoft.com/windows/win32/direct3darticles/high-dynamic-range).

`GET_SDR_WHITE_LEVEL` returned **3150 = 252 nits**, the effective SDR content brightness, not a guessed slider percentage ([Microsoft's conversion](https://learn.microsoft.com/windows/win32/api/wingdi/ns-wingdi-displayconfig_sdr_white_level)). Night light was off: Settings' accessibility tree offered “Şimdi açın” (Turn on now); scheduling was Off. Settings was opened only to read and then closed, without screenshots.

`GetICMProfile(GetDC(NULL))` returned `sRGB Color Space Profile.icm`. Configured display associations include `TPLCD_1606_Default.icm`, sRGB/REC709/Native variants, and advanced-colour association `TPLCD_1606_Native_HDR.icm`; these associations alone do not prove which HDR transform DWM applied. Windows calibration management is enabled; `GetDeviceGammaRamp` succeeded with an identity ramp on all channels. This does not measure the panel's internal calibration.

Visible top-level enumeration, filtering topmost/layered or screen-covering rectangles (2560x1600), found:

| Process | Rectangle | Relevant state |
| --- | --- | --- |
| csrss | 1713,1173–2352,1412 | Topmost; layered-attribute read unavailable |
| Sayzen island | 837,-2–1723,215 | Topmost; no layered alpha |
| Sayzen helper | 0,0–22,22 | Topmost; no layered alpha |
| explorer taskbar | 0,1528–2560,1600 | Topmost |
| NVIDIA Share | 0,0–2560,1600 | Layered, LWA_ALPHA=0 (fully transparent) |
| explorer desktop | 0,0–2560,1600 | Neither topmost nor layered |

No partially opaque covering dimmer was found. This is a window-state observation, not proof about arbitrary GPU effects. No foreign window was captured or hidden.

## Three capture paths

A temporary C++/WinRT helper created one opaque white 640x400 topmost Win32 window. It captured that same HWND with GDI BitBlt (SRCCOPY|CAPTUREBLT), PrintWindow (PW_CLIENTONLY|PW_RENDERFULLCONTENT), and Windows.Graphics.Capture CreateForWindow. WGC used CreateFreeThreaded and **R16G16B16A16_FLOAT throughout**, copying the texture to CPU staging. Microsoft's [capture guidance](https://learn.microsoft.com/windows/apps/develop/media-authoring-processing/screen-capture) recommends FP16 for HDR.

At client (320,200), GDI gives **141,141,141**, PrintWindow **255,255,255**, and raw WGC **3.1484375,3.1484375,3.1484375**, alpha 1. Windows' SDR-white multiplier is 3.15. Divide the linear scRGB channels by 3.15, then apply the standard sRGB transfer function: **255,255,255**. PNGs use this documented SDR normalization, without fitted brightness correction. The raw/expected white difference is FP16 rounding.

Main-window client (800,600): actual UI GDI **73,73,100**, PrintWindow and normalized WGC both **133,133,183**. An injected opaque white page gives **140,140,140**, **255,255,255**, **255,255,255**, respectively; raw WGC again 3.1484375. The page was reloaded afterwards.

## Island against the simulator

Same 150% DPI, 768x165 crop and prior fixed points: fill (384,145), body (390,109), Close (647,55), esc (600,50). WGC client origin was (11,2) within its 886x217 frame; crop origin (59,2). Sayzen's debug capture switch temporarily allowed capture of its own island. Backdrops were painted only inside Sayzen's main window; simulator uses the shared compiled island and prior snapshot.

| Theme/backdrop | Source | Fill | Body | Close | esc |
| --- | --- | --- | --- | --- | --- |
| Dark/dark | WGC | 26,25,36 | 188,186,232 | 194,192,236 | 73,72,81 |
| Dark/dark | Simulator | 23,22,34 | 188,186,232 | 199,197,242 | 69,68,78 |
| Dark/light | WGC | 26,25,36 | 188,186,232 | 194,192,236 | 73,72,81 |
| Dark/light | Simulator | 40,39,51 | 188,186,232 | 199,197,242 | 83,82,92 |
| Light/dark | WGC | 235,234,239 | 53,50,82 | 58,56,84 | 207,205,214 |
| Light/dark | Simulator | 204,203,210 | 53,50,82 | 45,42,73 | 178,175,186 |
| Light/light | WGC | 235,234,239 | 53,50,82 | 58,56,84 | 207,205,214 |
| Light/light | Simulator | 244,243,249 | 53,50,82 | 45,42,73 | 212,210,220 |

Opaque body text matches exactly; the previous GDI values were 104,103,128 and 29,28,45. Translucent native material remains backdrop-invariant here, unlike the simulator. WGC window capture is not a physical display measurement. Native material/composition and glyph antialiasing prevent claiming full simulator parity. The relevant remaining inspection path is `windows/src/win/overlays.rs::backdrop` (theme brush and DWMSBT_TRANSIENTWINDOW), but these measurements do **not** establish a defective line. No fix made.

## High contrast

The prior run directly observed stale/blank native paint; this run did not toggle accessibility settings or claim a fresh reproduction. Recorded steps: show preview; disable transparency; enable high contrast through SPI_SETHIGHCONTRAST; show light/dark previews and enable debug capture; explicitly show the island HWND after it hides/resets. The bridge reports solid=true, contrast=true, fill=1, blur=0, but the native crop is stale/blank. That run restored contrast flags 126 and transparency=1 in finally and read them back. This remains a separate failed visual check; HDR normalization does not repair missing paint. Original failure images remain linked in the earlier report.

Evidence: [21 own-window PNGs](https://github.com/edgetr/Sayzen/tree/windows-screenshots/2026-10-31-capture-check/), including calibration, main UI/white and all four island/simulator pairs. No engine tests rerun for this documentation-only change.
