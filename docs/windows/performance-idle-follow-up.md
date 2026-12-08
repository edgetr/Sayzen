# Windows idle attribution and timer trial

2026-10-31, LEGION_5_PRO. **Full performance acceptance remains incomplete.** The main/tray idle comparisons and one timer candidate were measured. Wake-word, dictation, correction-watch and the other candidates remain open. This does not establish the owner’s Mac-equivalence bar.

## Conditions

Original executable: source `8d11924`, SHA-256 `835C480C8520FC2E9914D3BB4C98B460BCF1B3CD64821992C26922C0988262AD`. Candidate: implementation commit `611139ebfc2a033c76b515458385a4f2742f1d36`, executable SHA-256 `94BDF47604868EE13D1872775CEE6A72198C11538ACB10EDEA2556DEB93F89C9`. Both are optimized `speech,test-hooks` builds with the same packaged dynamic DLLs. Candidate rebuilt with `cargo build -j 2 --locked --release --target x86_64-pc-windows-msvc --no-default-features --features speech,test-hooks --bin Sayzen` in the packaging environment.

`SAYZEN_SILENT=1`, WebView2 `SetIsMuted(true)`, `--mute-audio`, WAV input configured, wake word off, no model loaded. `SAYZEN_DATA_DIR=D:\dev\tools\performance-next\data` and isolated `LOCALAPPDATA=...\local`. No provider calls; Anthropic **$0.00**. No screenshots were taken. AC remained connected, battery saver off, effective power mode enum 1; 8 physical / 16 logical cores. No builds ran during measurements.

The final harness SHA-256 is `2A47E8EF286699CFCC770C7F1B9C357DE574D0856A816D0C77B5FD8CA078D533`. Main-3/4 restore the original executable after the candidate (A–B–A). Initial main-1/2 and tray-1 are supplemental only: their thread-disappearance coverage was not yet retained. Tray-2 uses the final counter/coverage logic but predates the added harness-hash metadata.

## Context-switch attribution

The provisional 15,000/s average and 115,000/s p95 are not usable evidence of real scheduling. The fixed queries reproduce **counter aliasing**: one instance `msedgewebview2/7#20` changes from GPU PID 12044 / TID 26620 / raw count 5 to network utility PID 44488 / TID 28060 / raw count 633, while returning a formatted rate of 405.54/s. The identity guard rejects it. This demonstrates artifacts in the new data; it cannot prove that every historical spike was an artifact. Microsoft documents [PDH instance reassignment](https://learn.microsoft.com/windows/win32/perfctrs/collecting-performance-data).

Real stable scheduling is mostly Sayzen, rather than a renderer. Original main-1’s top threads averaged 52.8/s (unnamed TID 43796), 35.4/s (`main`, TID 36168), then 13.0/s (`tokio-rt-worker`, TID 33108), including qualified intervals. Candidate main-2’s unnamed TID 24668 averages 59.4/s and Tokio worker 4604 averages 6.3/s. The native hotkey loop installs `SetTimer(None, 0, 20, None)` continuously; its association with the unnamed thread is an inference, pending a stack trace. [SetTimer](https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-settimer) posts `WM_TIMER`. The retained change removes the independent 100 ms overlay wakeups while no passive marker is visible. Across the two primary run means, main context switches fall from 118.1 to 67.1/s (43.2%), and tray switches from 124.8 to 72.2/s (42.1%).

The pill’s geometry `requestAnimationFrame` loop stops after 20 unchanged frames; its wave pulses only in processing state. No busy audio/Whisper thread or dominant hidden-renderer loop was established in these wake-off, model-free runs. Wake-on audio polling remains untested. Thread names were read with [GetThreadDescription](https://learn.microsoft.com/windows/win32/api/processthreadsapi/nf-processthreadsapi-getthreaddescription).

A separate native `Get-Process` CPU-time check over 93.5 seconds, spanning the main-to-tray transition, measured approximately **0.019% tree CPU**, normalized over 16 logical CPUs: Sayzen 109.375 ms, main renderer 125 ms, browser 31.25 ms, crashpad 15.625 ms, other processes zero. Per-thread deltas are retained. Sampled zero CPU is therefore not a claim of literally zero CPU.

## Idle comparisons

Each row ran at least five minutes after settling. CPU, WS and private bytes use counter-valid intervals; context switches additionally require complete matched thread coverage. Samples are one-second observations separated by roughly 10–15 seconds of query/processing overhead; some intervals are rejected. They are not continuous traces or duration-weighted averages. With small valid counts, p95 may equal the observed maximum. ETW/continuous foreground latency remains open.

| Run | Seconds | Samples / valid / complete CS | CPU avg / p95 % | WS MiB | Private MiB | CS/s avg / p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| baseline-main-3 | 311.9 | 27 / 11 / 8 | 0.073 / 0.423 | 747.5 | 363.5 | 122.0 / 140.5 |
| baseline-main-4 | 301.5 | 26 / 13 / 10 | 0.058 / 0.257 | 694.5 | 363.5 | 114.1 / 145.8 |
| candidate-main-1 | 309.0 | 26 / 13 / 11 | 0.000 / 0.000 | 768.7 | 389.1 | 65.9 / 87.9 |
| candidate-main-2 | 313.0 | 22 / 12 / 9 | 0.028 / 0.058 | 740.2 | 389.9 | 68.3 / 82.8 |
| baseline-tray-2 | 309.2 | 28 / 23 / 16 | 0.056 / 0.253 | 730.1 | 403.9 | 129.6 / 204.9 |
| baseline-tray-3 | 301.0 | 27 / 17 / 15 | 0.105 / 0.580 | 694.2 | 365.1 | 120.0 / 151.6 |
| candidate-tray-1 | 302.5 | 21 / 15 / 13 | 0.023 / 0.113 | 688.4 | 390.7 | 78.9 / 101.2 |
| candidate-tray-2 | 310.1 | 24 / 11 / 8 | 0.021 / 0.106 | 688.6 | 391.4 | 65.6 / 75.5 |

All valid intervals in these runs reported GPU engine utilization **0%**, with 24 KiB dedicated GPU bytes attributed to Sayzen and zero to the WebView processes. This is sampled GPU activity, not a power measurement. No reference tray application or Mac was measured.

## Memory and per-process attribution

The tables give representative-run averages. [summary.json](performance-results/2026-10-31-idle/summary.json) has all six metrics’ average, p95, maximum and valid count **for every PID in every run**, and the raw archives retain individual GPU engines and threads. Working set sums count shared pages repeatedly; private bytes are committed private memory, not resident private RAM ([Microsoft memory definitions](https://learn.microsoft.com/windows/win32/api/psapi/ns-psapi-process_memory_counters_ex)).

Page mapping places a named `performance.mark` in each Sayzen page after measurement, then matches its trace PID to the process inventory. These marks identify each renderer directly; the initial trace without marks lacked frame URLs and was not used to guess assignments. Microsoft documents [CDP profiling in WebView2](https://learn.microsoft.com/microsoft-edge/webview2/how-to/chromium-devtools-protocol).

### baseline-main-4

| PID | Role / page | CPU % | WS MiB | Private MiB | CS/s | GPU % | Dedicated KiB |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 936 | utility | 0.000 | 23.4 | 7.9 | 0.0 | 0.0 | 0 |
| 12264 | utility | 0.000 | 41.4 | 11.9 | 0.0 | 0.0 | 0 |
| 17872 | renderer /app/index.html | 0.024 | 95.3 | 44.4 | 2.6 | 0.0 | 0 |
| 19176 | renderer /app/voice.html | 0.000 | 71.1 | 32.2 | 0.0 | 0.0 | 0 |
| 19692 | renderer /app/island.html | 0.000 | 71.4 | 31.3 | 0.0 | 0.0 | 0 |
| 24536 | browser | 0.000 | 136.3 | 42.4 | 0.7 | 0.0 | 0 |
| 28060 | crashpad-handler | 0.000 | 15.6 | 2.9 | 0.0 | 0.0 | 0 |
| 29388 | Sayzen | 0.034 | 78.6 | 30.3 | 110.9 | 0.0 | 24 |
| 35624 | renderer /app/toast.html | 0.000 | 63.6 | 26.7 | 0.0 | 0.0 | 0 |
| 37624 | gpu-process | 0.000 | 97.8 | 133.5 | 0.0 | 0.0 | 0 |

### candidate-main-2

| PID | Role / page | CPU % | WS MiB | Private MiB | CS/s | GPU % | Dedicated KiB |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 2944 | Sayzen | 0.005 | 80.2 | 30.2 | 65.5 | 0.0 | 24 |
| 16392 | renderer /app/voice.html | 0.000 | 69.3 | 29.3 | 0.1 | 0.0 | 0 |
| 22176 | gpu-process | 0.000 | 138.5 | 160.5 | 0.0 | 0.0 | 0 |
| 23124 | crashpad-handler | 0.000 | 15.7 | 2.9 | 0.0 | 0.0 | 0 |
| 24196 | renderer /app/index.html | 0.024 | 99.3 | 47.7 | 2.3 | 0.0 | 0 |
| 25220 | renderer /app/island.html | 0.000 | 69.9 | 29.4 | 0.1 | 0.0 | 0 |
| 38736 | utility | 0.000 | 23.6 | 8.9 | 0.1 | 0.0 | 0 |
| 39208 | renderer /app/toast.html | 0.000 | 64.7 | 26.9 | 0.1 | 0.0 | 0 |
| 42108 | browser | 0.000 | 137.4 | 42.1 | 0.2 | 0.0 | 0 |
| 43408 | utility | 0.000 | 41.5 | 12.0 | 0.0 | 0.0 | 0 |

Candidate main-2 maps main 24196, command/island 25220, overlay/pill 16392, toast 39208. Each is a separate renderer here. Utility 38736 is storage; 43408 is network. Browser and GPU are shared across the pages, so their memory cannot be assigned to one page. [WebView2’s process model](https://learn.microsoft.com/microsoft-edge/webview2/concepts/process-model) allows renderers to serve multiple instances; same origin does not guarantee one renderer.

No memory-saving policy is accepted. Private memory in the original executable fell from about 400 MiB in the initial main runs to 363 MiB in the restored main runs without a memory-policy change. The candidate sits between those launches at about 390 MiB. This launch/cache variation prevents attributing a RAM saving to the timer.

## First show

Candidate: first show 245.3 ms; subsequent 19 shows p50 23.7 ms / p95 29.2 ms.
Restored original: first show 222.7 ms; subsequent 19 shows p50 25.2 ms / p95 31.2 ms.

Timing starts at the main-page bridge request and ends when the answer DOM has nonzero geometry, visible ancestor styles/opacity, and another animation frame. This includes the first answer animation but is **not physical DWM presentation latency**. The earlier two-animation-frame-only probe is excluded from this comparison. Only one first show per executable was measured; that does not establish a cold-show distribution. Passive-marker hover under load and native presentation/approval/toast latency remain open.

## Candidate decisions

| Candidate | Decision / evidence |
| --- | --- |
| 100 ms overlay tick | **Kept for the idle scheduling reduction.** Replaced unconditional Tokio/UI ticks with a UI-loop deadline only while the visible passive marker needs hover tracking. Incoming events preserve that deadline. A–B–A restores the higher rate. No ASR latency claim. |
| Hidden controller visibility | Not trialed; unchanged. [IsVisible](https://learn.microsoft.com/microsoft-edge/webview2/reference/win32/icorewebview2controller) is the supported visibility API. |
| Hidden-page suspension | Not trialed; unchanged. [TrySuspend / Resume](https://learn.microsoft.com/microsoft-edge/webview2/reference/win32/icorewebview2_3) requires hidden controller visibility; future trials must resume before snapshots, notices and approvals. |
| Low hidden-page memory target | Not trialed; unchanged. [ICoreWebView2_19](https://learn.microsoft.com/microsoft-edge/webview2/reference/win32/icorewebview2_19) documents Low; suspension already selects Low and Resume restores Normal. |
| Fewer renderers | Not trialed. Existing pages already share one context/origin. No guaranteed production process-count control was established. Microsoft says [browser flags are for development](https://learn.microsoft.com/microsoft-edge/webview2/concepts/webview-features-flags), so no renderer-limiting/site-isolation flag was shipped and no saving estimated. |
| Lazy toast / pill | Not trialed; eager creation unchanged. Per-page memory is now attributed, but first-creation latency still needs measurement. |
| Event-driven conversation sync | Not trialed; 1 s loop unchanged. Conditions, device/session changes and listening lifecycle need complete event coverage before removing it. |
| Whisper 2 / 4 / 7 / 8 threads | Not benchmarked. Eight physical cores were observed; seven is the proposed cores-minus-one candidate. Current inference configuration unchanged. |
| Below-normal preview priority / late-preview skip | Not trialed; unchanged. [SetThreadPriority](https://learn.microsoft.com/windows/win32/api/processthreadsapi/nf-processthreadsapi-setthreadpriority) documents the priority control; final-pass latency still needs app-path measurements. |
| Background-worker EcoQoS | Not trialed; unchanged. [Microsoft QoS](https://learn.microsoft.com/windows/win32/procthread/quality-of-service) describes core/frequency effects; inference deadline cost remains unmeasured. |
| Idle model unload | Not trialed; no model was loaded in this matrix. Resident memory versus reload/cold dictation cost remains unmeasured. |

No tested candidate was reverted. One was tested and kept; the others were not implemented.

## Remaining acceptance

| Required scenario | Status |
| --- | --- |
| Main open, idle | Two original and two candidate five-minute comparisons above; sparse sampling limits apply. |
| Closed to tray | Two original and two candidate five-minute comparisons above. |
| Wake always, silence | Two five-minute runs still required. |
| Wake always, non-name talk | Two five-minute runs still required. |
| 10 × 5 s dictations, base CPU | Both five-minute runs, release-to-text p50/p95 and foreground typing latency still required. |
| 10 × 5 s dictations, Turbo Vulkan | Both five-minute runs, release-to-text p50/p95 and foreground typing latency still required. |
| Correction watch | Both five-minute runs with a real focused target still required. |

Also open: the continuous 20 ms hotkey timer; ETW stacks for residual scheduling; continuous GPU/power and foreground response; native first presentation; marker hover/approval/toast acceptance; the untried memory and speech candidates. Dictation latency has **not** been shown to match baseline. The laptop’s test app was stopped after measurement; real profile and system appearance/power settings were not changed.

## Evidence and commits

Implementation: `611139ebfc2a033c76b515458385a4f2742f1d36` (Reduce idle Windows overlay scheduling). This report and raw evidence are delivered in a separate follow-up commit on the same PR.

[Evidence directory](performance-results/2026-10-31-idle/) contains raw `.json.gz` collections, per-process summary, executable/DLL hashes, native CPU snapshots, thread names, page-mapping trace marks, and the latency/mapping fixtures. Raw JSON SHA-256 values are in the summary; decompress with Python gzip or .NET GZipStream. Local binaries and full disposable profiles remain at `D:\dev\tools\performance-next` and are not committed.

PR: https://github.com/edgetr/Sayzen/pull/18. No merge, force push, main-branch push or release publication.
