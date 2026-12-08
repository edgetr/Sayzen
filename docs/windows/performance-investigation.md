# Windows performance and contrast investigation

**Current follow-up:** [Idle attribution and overlay timer trial](performance-idle-follow-up.md) records the per-process measurements, page mapping and retained timer change. Full performance acceptance remains incomplete. The report below describes the initial run.

2026-10-31, LEGION_5_PRO, starting source `6592e3b`. **Part B is incomplete: no performance policy is accepted.** This records the contrast repair, measurement foundation and remaining acceptance.

## Delivered foundation

`scripts/windows/measure.ps1` records the Sayzen/WebView2 tree, CPU average/p95, working set, private bytes, thread context switches, individual GPU engines and their sum, dedicated GPU bytes, and AC/battery/effective power mode. See [counter references and usage](performance-measurement.md). Turkish counter localization and duplicate instance suffixes were exercised on this laptop. A short validation collected ten owned PIDs with zero collection errors, zero invalid counters and an effective power-mode notification. This is harness validation, not a five-minute baseline.

Repeated short runs exposed invalid thread instances in a persistent wildcard query. The final harness refreshes the query each interval, excludes invalid collections from summaries and returns null rather than a false zero if none survive. `final-harness-3.json` demonstrates that rejection; `final-harness-4.json` exercises the refreshed query with ten owned PIDs and a valid collection with zero errors. Neither is a performance baseline.

An opt-in `test-hooks` Cargo feature enables the existing WAV input, disposable storage and own-overlay capture controls in optimized builds. It leaves debug assertions and the dev bridge disabled. `scripts/windows/build.ps1` does not enable it. Shipping builds currently ignore `SAYZEN_DATA_DIR` for settings, so both that variable and an isolated `LOCALAPPDATA` were used for every launch. WebView2 was muted, `--mute-audio` and `SAYZEN_SILENT=1` were set, and no audio was played. No provider calls; Anthropic spend **$0.00**.

## Contrast reproduction and repair

Built with the packaging environment, dynamic speech backends, all shipped CPU variant DLLs and Vulkan DLL, using `--release --target x86_64-pc-windows-msvc --no-default-features --features speech,test-hooks --bin Sayzen`. Tests ran the real application, not an example. The initial shipping-feature release build also compiled successfully.

The sequence was light/dark previews, transparency off, high contrast through `SPI_SETHIGHCONTRAST`, then light/dark previews again. Captures used only the Sayzen island HWND, Windows.Graphics.Capture FP16 throughout, and the current `GET_SDR_WHITE_LEVEL` normalization (3150, multiplier 3.15). No GDI captures were taken. Contrast flags **126** and transparency **1** were restored and read back in every finally block. Test Sayzen was closed afterwards.

The baseline light island became blank/stale after the contrast switch; the following dark preview was readable. Two repairs were tested in optimized builds. The retained repair caches the backdrop by theme, contrast and transparency, uses the system's window colour in contrast mode, invalidates the parent and WebView children when appearance changes, and reapplies cached snapshots. A preview remains visible instead of being replaced by an unrelated idle engine snapshot.

| Experiment | High-contrast light | High-contrast dark | Decision |
| --- | --- | --- | --- |
| Original | Stale/blank | Readable | Reproduced failure |
| Cache backdrop by theme/contrast/transparency; repaint parent and children; preserve preview snapshot | Readable | Readable | Retained |
| Above, with no overlay parent erase brush and without explicit erase in redraw | Readable | Readable | Not retained; unnecessary additional change |

The initial visual reading of the candidate images was wrong. Pixel verification corrected it before committing: in native frame coordinates, the answer region `(110,100)-(780,150)` contains **0** bright pixels in the original failed light capture, and **2,254** in both themes for both candidates. Every candidate answer region is byte-identical to the readable original dark reference. The first candidate's entire dark PNG also matches that reference's SHA-256. `contrast-pixels.json` records the comparisons; bright means all RGB channels greater than 180. This establishes the fixed preview sequence, not full approval/toast/pill or alternate contrast-palette acceptance.

A fresh final optimized build repeated the complete sequence after restoring the retained source. Its light and dark high-contrast PNG hashes exactly match the first candidate's corresponding captures. The `final-*` images and restoration readback record this repeat.

Microsoft documents [RedrawWindow and child invalidation](https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-redrawwindow). [SetWindowDisplayAffinity](https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-setwindowdisplayaffinity) must be called by the owning process: initial external-helper attempts returned no WGC frame and are excluded. Successful captures used the explicit acceptance feature's existing main-surface capture command.

Evidence: [own-window captures, pixel comparisons and raw measurements](https://github.com/edgetr/Sayzen/tree/windows-screenshots/2026-10-31-performance-contrast). `before` is original rendering; `after` is the retained repair; `after2` is the unused alternative.

## Measurement status

One model-free main-window collection ran for **7 minutes 41 seconds**, 301 samples, with wake word off. It included the actual release application and nine WebView2 descendants. Its initial broad process query reported invalid counter samples on all 301 collections. The narrowed final harness passed a short validation afterwards, but the long run was not repeated with it. Therefore the figures below are **provisional and excluded from acceptance**. No after-policy comparison exists.

| Scenario | Before | After |
| --- | --- | --- |
| Main open, wake off, model-free | Provisional CPU avg/p95 0.632% / 1.140%; WS avg 814.7 MiB; private avg 406.9 MiB; context switches avg/p95 14,960 / 115,703 per second; GPU engine sum 0%; dedicated GPU memory 24 KiB | Not measured |
| Closed to tray | Not measured | Not measured |
| Wake always, silent WAV | Not measured | Not measured |
| Wake always, non-wake talking WAV | Not measured | Not measured |
| 10 × 5 s dictation, base CPU | Not measured | Not measured |
| 10 × 5 s dictation, Large v3 Turbo Vulkan | Not measured | Not measured |
| 40 s correction watch | Not measured | Not measured |

Every scenario still needs two accepted runs of at least five minutes. The dictation cases additionally need release-to-text p50/p95 and foreground typing latency. CPU, zero idle GPU, memory attribution and responsiveness goals are **not established** by this run.

## Policy decisions still open

| Candidate | Status |
| --- | --- |
| Conditional 100 ms overlay timer | Not changed; no before/after evidence |
| Event-driven conversation synchronization | Not changed; no before/after evidence |
| Hidden controller visibility and TrySuspend | Not changed; first-show latency unmeasured |
| Whisper threads 2/4/7/8 | Not changed; app-path benchmark pending |
| Below-normal preview priority / late-preview skip | Not changed; final-pass latency unmeasured |
| EcoQoS background workers | Not changed; measurements pending |
| Idle model unload | Not changed; resident saving and cold-start cost unmeasured |

No performance candidate was kept or reverted: none reached its trial. The retained change addresses the appearance transition only. No claim that Windows now meets the owner's performance bar is made.
