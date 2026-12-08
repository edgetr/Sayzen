# Windows speech performance under use

2026-10-31, LEGION_5_PRO, PR #18. Intel Core i7-11800H (8 physical / 16 logical processors), RTX 3060 Laptop GPU. This is laptop evidence, not a guarantee for every PC.

**No performance tuning retained.** CPU and every GPU model retain the original per-PC ceiling of eight host threads. Lower-thread, preview-priority/late-pass and idle-unload candidates were rejected. Only opt-in test instrumentation remains. The owner's absolute responsiveness bar is **not established**: measured foreground input tails rise during recognition, and no trial removed that cost while preserving final latency.

Later investigation: [key-up timeline and GPU recommendation follow-up](performance-speech-follow-up.md). The decisions below describe the earlier trials; that follow-up records subsequent retained changes.

## Conditions and measurement

Optimized release `speech,test-hooks` builds, disposable `SAYZEN_DATA_DIR` and LOCALAPPDATA, `SAYZEN_SILENT=1`, native WebView2 mute plus `--mute-audio`, file-fed audio only, raw formatting, corrections enabled, no provider keys or requests. Sayzen provider spend: **$0.00**. AC connected, Battery Saver off. No screenshots or audio playback. No builds overlapped accepted measurements. Test-trace file appends are included in the measurements; their overhead was not subtracted. The final source also passed the release check without `test-hooks`.

Every latency observation follows injected Right Ctrl through the real recording/transcription/insertion path into an owned foreground EDIT. The file contains exactly 5 s; key holds include the typing stimulus and were about 5.35-5.48 s in the first English CPU run (each actual down/up is retained). A monotonic timestamp immediately before SendInput key-up ends at the EDIT insertion notification (TextChanged or WM_PASTE completion). Unicode input is timestamped before SendInput and on WM_CHAR in the same window, during recording and final recognition. Foreground ownership is checked before injection and throughout correction windows. These are message/control timings, not physical DWM presentation. Microsoft: [SendInput](https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-sendinput), [WM_CHAR](https://learn.microsoft.com/windows/win32/inputdev/wm-char).

CPU and memory are for the **native Sayzen PID**, excluding WebView2 and the fixture. Fresh Get-Process objects provide TotalProcessorTime, StartTime, PrivateMemorySize64 and WorkingSet64 about every 250 ms. CPU is process-time delta / monotonic elapsed time: **100% means one logical core; divide by 16 for this machine’s normalized percentage**. PID/start identities were stable. Per-dictation resource windows use samples within down-to-paste boundaries. Microsoft defines [TotalProcessorTime](https://learn.microsoft.com/dotnet/api/system.diagnostics.process.totalprocessortime?view=net-10.0), [private allocation](https://learn.microsoft.com/dotnet/api/system.diagnostics.process.privatememorysize64?view=net-10.0), and [working set](https://learn.microsoft.com/dotnet/api/system.diagnostics.process.workingset64?view=net-10.0). Private allocation is not resident RAM; working set includes shared pages. No VRAM or total-tree saving is claimed.

GPU Engine PDH samples retain the native PID and individual engines. Tables take the busiest valid engine at each timestamp, then its sampled mean/maximum; engines are not summed. Out-of-window samples after process exit are excluded. Only [valid/new-data status values 0/1](https://learn.microsoft.com/windows/win32/perfctrs/pdh-error-codes) are accepted. Invalid/missing in-window data is reported as missing. CPU-run counter failures remain missing, not zero. These sparse observations are not continuous GPU traces or power measurements. Microsoft explains the [GPU scheduler/engine accounting](https://devblogs.microsoft.com/directx/gpus-in-the-task-manager/). No per-thread PDH is used.

Percentiles use nearest rank. With 10 dictations, p95 is the maximum of that run; these are not confidence bounds. Input percentiles cover hundreds of keystrokes. The [per-dictation table](performance-results/2026-10-31-speech/dictations.md) reports CPU, GPU and loaded memory during every dictation; raw archives retain all samples.

The fixture timestamp precedes the release-row write and SendInput call, so that logging/call overhead is included and was not subtracted. All accepted observations use the same event definitions; early baseline CSV writes were not synchronized, but all baseline rows and insertion counts validate. Later fixture writes are serialized.

## Baselines: two runs per configuration

CPU base used a disposable executable copy with only ggml-vulkan.dll removed; both GPU configurations report the RTX backend. Model hashes match their pinned values. Live previews remain enabled.

| Run | Threads / n | Text p50 / p95 ms | Input p50 / p95 ms | Native CPU % | GPU mean / max % (n) | Private / WS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| baseline-cpu-base-en-1 | 8 / 10 | 4330.9 / 4633.8 | 2.67 / 4.88 | 609.51 | missing | 848.7 / 393.5 |
| baseline-cpu-base-en-2 | 8 / 10 | 4284.3 / 4590.9 | 2.59 / 4.59 | 613.51 | missing | 847.6 / 393.2 |
| baseline-cpu-base-tr-1 | 8 / 10 | 4375.5 / 4857.2 | 2.57 / 4.55 | 631.64 | missing | 848.3 / 393.3 |
| baseline-cpu-base-tr-2 | 8 / 10 | 4173.2 / 4746.2 | 2.55 / 4.46 | 628.66 | missing | 847.7 / 392.9 |
| baseline-gpu-large-v3-v20240930_626MB-en-1 | 8 / 10 | 481.7 / 580.3 | 3.34 / 16.17 | 38.33 | 12.94 / 25.52 (24) | 1354.3 / 168.8 |
| baseline-gpu-large-v3-v20240930_626MB-en-2 | 8 / 10 | 491.1 / 552.6 | 3.04 / 14.93 | 37.14 | 13.25 / 28.23 (24) | 1352.6 / 168.6 |
| baseline-gpu-large-v3-v20240930_626MB-tr-1 | 8 / 10 | 525.0 / 601.5 | 2.82 / 14.41 | 37.20 | 16.82 / 26.72 (25) | 1351.1 / 168.9 |
| baseline-gpu-large-v3-v20240930_626MB-tr-2 | 8 / 10 | 493.1 / 688.1 | 2.80 / 14.02 | 37.33 | 16.07 / 29.95 (24) | 1351.3 / 168.5 |
| baseline-gpu-small-en-1 | 8 / 10 | 405.8 / 464.6 | 3.26 / 15.51 | 40.21 | 7.36 / 15.60 (24) | 1243.2 / 163.8 |
| baseline-gpu-small-en-2 | 8 / 10 | 439.3 / 580.8 | 3.07 / 15.86 | 39.12 | 8.28 / 14.21 (24) | 1242.3 / 162.6 |
| baseline-gpu-small-tr-1 | 8 / 10 | 556.3 / 3644.1 | 2.77 / 13.49 | 55.81 | 11.77 / 26.05 (27) | 1243.0 / 164.2 |
| baseline-gpu-small-tr-2 | 8 / 10 | 1096.8 / 4658.2 | 2.80 / 11.16 | 55.03 | 12.36 / 28.86 (28) | 1244.1 / 164.1 |

## Foreground input without dictation

Each control types 500 characters with the model loaded. The two original controls use CPU base; two added controls per Vulkan model match the loaded backend and use the Turbo-only candidate binary (small ceiling eight, Turbo warm-up ceiling four; no recognition runs during these controls). Executable hashes distinguish this from the restored source. They distinguish recognition cost from the app/backend while already loaded. The earlier mislabeled idle run actually performed dictation because of a fixture newline bug; it is excluded from these controls.

| Run | Threads / n | Text p50 / p95 ms | Input p50 / p95 ms | Native CPU % | GPU mean / max % (n) | Private / WS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| idle-corrected-1 | idle / 0 | missing / missing | 2.51 / 3.32 | 0.24 | missing | 842.8 / 383.6 |
| idle-corrected-2 | idle / 0 | missing / missing | 2.49 / 3.43 | 0.21 | missing | 843.8 / 384.9 |
| idle-corrected-gpu-large-v3-v20240930_626MB-1 | idle / 0 | missing / missing | 2.50 / 3.43 | 0.50 | 0.00 / 0.00 (26) | 1345.5 / 158.7 |
| idle-corrected-gpu-large-v3-v20240930_626MB-2 | idle / 0 | missing / missing | 2.44 / 3.24 | 0.34 | 0.00 / 0.00 (26) | 1348.0 / 158.5 |
| idle-corrected-gpu-small-1 | idle / 0 | missing / missing | 2.48 / 3.32 | 0.21 | 0.00 / 0.00 (26) | 1233.7 / 153.4 |
| idle-corrected-gpu-small-2 | idle / 0 | missing / missing | 2.44 / 3.32 | 0.39 | 0.00 / 0.00 (26) | 1236.3 / 153.2 |

## Thread trials, A-B-A

A/A2 use eight threads. B tests 2, 4 or 7, ten English dictations per phase. Adjacent restored A runs serve as the following A where the policy and binary match. All phases record the actual inference count.

| Run | Threads / n | Text p50 / p95 ms | Input p50 / p95 ms | Native CPU % | GPU mean / max % (n) | Private / WS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| threads-cpu-A-8 | 8 / 10 | 4250.1 / 4678.6 | 2.58 / 4.60 | 619.35 | missing | 847.7 / 393.3 |
| threads-cpu-B-2 | 2 / 10 | 5521.5 / 6194.4 | 2.26 / 3.84 | 175.04 | missing | 846.5 / 392.2 |
| threads-cpu-A2-2 | 8 / 10 | 4250.8 / 4675.8 | 2.53 / 4.60 | 617.62 | missing | 848.2 / 393.7 |
| threads-cpu-B-4 | 4 / 10 | 5178.9 / 5526.4 | 2.32 / 4.03 | 324.82 | missing | 847.9 / 393.5 |
| threads-cpu-A2-4 | 8 / 10 | 4298.1 / 4562.8 | 2.55 / 4.52 | 618.49 | missing | 848.8 / 394.4 |
| threads-cpu-B-7 | 7 / 10 | 2725.0 / 4752.4 | 2.53 / 4.48 | 532.11 | missing | 847.7 / 393.5 |
| threads-cpu-A2-7 | 8 / 10 | 4286.3 / 4646.6 | 2.61 / 4.91 | 608.55 | missing | 847.4 / 393.2 |
| threads-gpu-A-8 | 8 / 10 | 504.0 / 711.4 | 3.20 / 15.39 | 38.78 | 12.57 / 25.17 (24) | 1351.6 / 169.2 |
| threads-gpu-B-2 | 2 / 10 | 488.5 / 712.7 | 3.06 / 14.80 | 36.40 | 13.46 / 22.58 (24) | 1351.4 / 167.6 |
| threads-gpu-A2-2 | 8 / 10 | 478.3 / 613.0 | 3.06 / 14.81 | 38.95 | 12.37 / 25.42 (24) | 1353.1 / 168.5 |
| threads-gpu-B-4 | 4 / 10 | 468.3 / 496.7 | 3.06 / 15.15 | 37.25 | 13.15 / 23.87 (24) | 1353.7 / 168.2 |
| threads-gpu-A2-4 | 8 / 10 | 488.7 / 540.1 | 2.94 / 15.45 | 37.52 | 13.30 / 25.16 (24) | 1350.2 / 168.4 |
| threads-gpu-B-7 | 7 / 10 | 490.3 / 534.9 | 2.98 / 14.32 | 37.47 | 13.19 / 23.31 (24) | 1352.3 / 168.8 |
| threads-gpu-A2-7 | 8 / 10 | 484.1 / 647.2 | 3.10 / 14.72 | 37.27 | 13.22 / 25.43 (24) | 1352.9 / 168.7 |

**Restored the original ceiling of eight for all backends.** The early Turbo A-B-A favored four threads: p50/p95 468.3/496.7 ms versus 478.3/613.0 and 488.7/540.1 ms in adjacent eight-thread references. CPU was 37.25% versus 38.95/37.52% of one core, and input p95 15.15 ms versus 14.81/15.45 ms, with no reliable foreground benefit. But subsequent automatic four-thread English verification had p95 633.0 ms, worse than both original baselines (580.3/552.6 ms), so that latency benefit did not hold. Two threads had a worse tail; seven did not give a compelling load benefit. CPU two/four threads slowed the tail to 6.19/5.53 s. CPU seven improved the median but its 4.75 s p95 exceeded adjacent eight-thread references (4.56/4.65 s), so it was also rejected. This is one PC and n=10 per phase, not proof of a universally optimal thread count. After restoration, eight-thread Turbo p50/p95 was 478.1/581.4 ms English and 490.1/604.0 ms Turkish, compared with the rejected four-thread verification at 480.5/633.0 and 518.9/687.6 ms. The restored observations also favor retaining the original budget.

![Thread trials: latency, native CPU and input](performance-results/2026-10-31-speech/thread-trials.png)

## Preview priority and late-pass trials

The worker used SetThreadPriority(BELOW_NORMAL) only for previews and restored its prior priority after success, cancellation or failure; final passes remained normal. This lowered the coordinating Whisper worker, not all ggml helper threads. Microsoft documents [thread priority](https://learn.microsoft.com/windows/win32/api/processthreadsapi/nf-processthreadsapi-setthreadpriority), including that newly created threads start at normal priority. These results reject this implementation, not every possible priority strategy.

The first CPU prototype delayed delivery after a late pass. The refined version publishes completed words immediately and skips the following preview slot, including after a late failed pass. It was repeated in a new A-B-A CPU comparison; the Vulkan trial uses the refined version. Both measured source patches are retained.

| Run | Threads / n | Text p50 / p95 ms | Input p50 / p95 ms | Native CPU % | GPU mean / max % (n) | Private / WS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| preview-cpu-A | 8 / 10 | 4220.4 / 4530.7 | 2.55 / 4.58 | 616.71 | missing | 848.1 / 393.8 |
| preview-cpu-B | 8 / 10 | 4520.9 / 4793.3 | 2.48 / 4.39 | 586.81 | missing | 848.6 / 394.1 |
| preview-cpu-A2 | 8 / 10 | 4323.4 / 4528.6 | 2.60 / 4.52 | 616.28 | missing | 848.4 / 394.2 |
| preview-refined-cpu-A | 8 / 10 | 4211.0 / 4609.3 | 2.56 / 4.52 | 614.91 | missing | 847.9 / 393.6 |
| preview-refined-cpu-B | 8 / 10 | 4626.4 / 4812.6 | 2.46 / 4.14 | 594.18 | missing | 848.7 / 394.2 |
| preview-refined-cpu-A2 | 8 / 10 | 4282.7 / 4629.6 | 2.55 / 4.51 | 618.41 | missing | 848.3 / 394.0 |
| preview-gpu-A | 8 / 10 | 491.3 / 552.4 | 3.10 / 15.58 | 36.50 | 13.23 / 23.11 (24) | 1354.2 / 170.0 |
| preview-gpu-B | 8 / 10 | 494.1 / 651.2 | 3.10 / 16.43 | 36.00 | 12.82 / 25.24 (24) | 1353.6 / 169.1 |
| preview-gpu-A2 | 8 / 10 | 481.0 / 593.9 | 3.07 / 15.27 | 38.25 | 13.00 / 20.87 (24) | 1352.6 / 167.9 |

**Reverted both variants.** CPU and Vulkan p95 regressed without a useful foreground improvement. The shipping source retains the original preview path and normal priority.

## Correction watch: two windows

Both windows followed a real paste into the owned EDIT, with uninterrupted foreground ownership. The resource window is paste +0.3 through +40.3 s, isolating it from recognition. Successful native read counters prove the watch ran; no field text was logged.

| Run | Observed resource span s | Successful reads / read span s | Failed reads | CPU % | GPU mean / max % (n) | Private / WS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| correction-1 | 39.66 | 180 / 39.86 | 0 | 2.56 | 0.13 / 2.52 (19) | 1241.1 / 163.3 |
| correction-2 | 39.66 | 180 / 39.86 | 0 | 1.97 | 0.17 / 3.28 (19) | 1243.3 / 162.2 |

## Idle unload, A-B-A

Wake was off and nothing was pending. B idled for 60 s, dropped only the model/state, waited 10 s, then dictated once. The file and backend DLLs remained; the filesystem cache was warm. A/A2 contain five warm dictations each. A single cold observation is not a cold-latency distribution.

| Run | Threads / n | Text p50 / p95 ms | Input p50 / p95 ms | Native CPU % | GPU mean / max % (n) | Private / WS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| unload-cpu-base-A | 8 / 5 | 4159.7 / 4366.3 | 2.55 / 4.57 | 615.50 | missing | 847.5 / 393.1 |
| unload-cpu-base-B | 8 / 1 | 3910.9 / 3910.9 | 2.51 / 4.19 | 652.04 | missing | 788.4 / 363.0 |
| unload-cpu-base-A2 | 8 / 5 | 4462.6 / 4574.4 | 2.45 / 4.39 | 616.60 | missing | 847.8 / 393.4 |
| unload-gpu-large-v3-v20240930_626MB-A | 8 / 5 | 471.1 / 493.3 | 3.10 / 15.41 | 34.61 | 13.72 / 25.47 (12) | 1352.5 / 167.5 |
| unload-gpu-large-v3-v20240930_626MB-B | 8 / 1 | 481.7 / 481.7 | 2.99 / 14.79 | 52.73 | 8.50 / 17.00 (2) | 1097.6 / 170.4 |
| unload-gpu-large-v3-v20240930_626MB-A2 | 8 / 5 | 607.4 / 715.5 | 3.10 / 14.82 | 39.56 | 13.51 / 24.27 (10) | 1352.3 / 168.1 |
| unload-gpu-small-A | 8 / 5 | 431.4 / 455.1 | 3.28 / 15.46 | 41.86 | 9.73 / 19.35 (11) | 1242.4 / 162.9 |
| unload-gpu-small-B | 8 / 1 | 476.8 / 476.8 | 3.04 / 14.40 | 44.76 | 3.15 / 9.45 (3) | 1021.7 / 173.0 |
| unload-gpu-small-A2 | 8 / 5 | 444.6 / 452.3 | 3.34 / 14.73 | 40.37 | 7.69 / 17.54 (11) | 1242.6 / 162.1 |

| B case | Private loaded / unloaded / saved MiB | WS loaded / unloaded MiB | Reload request to first ASR ms |
| --- | ---: | ---: | ---: |
| unload-cpu-base-B | 844.0 / 14.0 / 830.0 | 385.2 / 50.3 | 2312 |
| unload-gpu-large-v3-v20240930_626MB-B | 1345.4 / 72.8 / 1272.6 | 158.2 / 118.3 | 2168 |
| unload-gpu-small-B | 1234.6 / 74.0 / 1160.6 | 152.8 / 117.6 | 1724 |

**Automatic unload left out; N = none.** Memory allocation falls substantially, but reload/first-ASR availability takes 1.7-2.3 s. The 5 s recording overlaps that preparation. These cached-file observations do not establish unchanged latency for short speech or immediate live words. The model stays warm, matching the priority on dictation speed. The temporary unload command was removed from active source.

## Wake always: two silence/talk runs

Each run uses a single real-time WAV stream. Native WAV-open timestamps align five minutes of silence (after 30 s settling) and five minutes of repeated non-name speech. The fixture has two sentences with natural pauses, so 50 loops produce 100 observed utterances. The harness temporarily keeps the test display/system awake with [SetThreadExecutionState](https://learn.microsoft.com/windows/win32/api/winbase/nf-winbase-setthreadexecutionstate), and clears that request afterwards.

| Run / phase | Observed seconds | CPU % | GPU mean / max % (n) | ASR passes | Wake detections / completed checks | Private / WS MiB | OS wake-ups |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| wake-final-1 / silence | 299.70 | 0.485 | 0.00 / 0.00 (128) | 0 | 0 / 0 | 1275.0 / 180.9 | missing |
| wake-final-1 / talk | 299.80 | 2.700 | 3.65 / 20.62 (126) | 100 | 0 / 100 | 1279.7 / 150.6 | missing |
| wake-final-2 / silence | 299.70 | 0.448 | 0.00 / 0.00 (126) | 0 | 0 / 0 | 1276.3 / 194.1 | missing |
| wake-final-2 / talk | 299.76 | 3.466 | 4.15 / 21.54 (118) | 100 | 0 / 100 | 1281.2 / 177.3 | missing |

Wake memory includes the complete 660 s WAV held as float samples by the test hook (about 40.3 MiB). It is not a production microphone-memory estimate.

The existing voice-activity and utterance-length gate already prevents Whisper in this silence fixture. Talk consumes 2.70-3.47% of one logical core (about 0.17-0.22% of this machine), with no name detections in 200 completed non-name checks. No lighter model was added because the measured CPU cost did not justify a second path. This is a repeated negative fixture from one synthetic voice, not positive-name accuracy evidence. Tiny/name accuracy trials were therefore not run. Sampled GPU utilization during talk was 3.65-4.15% on average; its energy impact remains open.

**OS/hardware wake-ups remain unmeasured.** The shell was not elevated and no kernel ETW trace was collected. ASR passes/name detections above must not be read as OS wake-ups or power measurements.

## Rejected global four-thread GPU check

The first final check applied four host threads to every Vulkan model. Small Turkish p95 improved, but median latency regressed against both baseline runs. That broader rule was rejected; the subsequent Turbo-only cap also failed final verification and was reverted.

| Run | Threads / n | Text p50 / p95 ms | Input p50 / p95 ms | Native CPU % | GPU mean / max % (n) | Private / WS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| final-gpu-large-v3-v20240930_626MB-en | 4 / 10 | 476.8 / 533.6 | 2.97 / 14.42 | 36.39 | 12.99 / 25.52 (24) | 1351.1 / 168.4 |
| final-gpu-large-v3-v20240930_626MB-tr | 4 / 10 | 433.2 / 603.4 | 2.66 / 13.24 | 33.19 | 15.59 / 25.99 (25) | 1353.4 / 168.9 |
| final-gpu-small-en | 4 / 10 | 432.9 / 461.5 | 3.12 / 15.20 | 40.37 | 8.12 / 17.60 (24) | 1242.3 / 163.0 |
| final-gpu-small-tr | 4 / 10 | 1328.0 / 2965.1 | 2.75 / 13.03 | 52.63 | 11.70 / 22.26 (28) | 1242.6 / 163.5 |

## Rejected Turbo-only four-thread verification

This narrower rule preserved CPU and small. Its Turbo English p95 was 633.0 ms, exceeding both original baselines (580.3/552.6 ms), so the early A-B-A result did not justify keeping it. Turkish p95 was 687.6 ms, near the slower baseline. The rule was reverted.

| Run | Threads / n | Text p50 / p95 ms | Input p50 / p95 ms | Native CPU % | GPU mean / max % (n) | Private / WS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| final-selected-gpu-large-v3-v20240930_626MB-en | 4 / 10 | 480.5 / 633.0 | 3.17 / 15.00 | 38.10 | 12.35 / 17.82 (24) | 1352.9 / 168.2 |
| final-selected-gpu-large-v3-v20240930_626MB-tr | 4 / 10 | 518.9 / 687.6 | 2.78 / 13.90 | 35.17 | 15.65 / 27.25 (24) | 1353.2 / 168.7 |

## Final verification and settings

The four CPU/small rows below use the prior candidate binary with unchanged eight-thread behavior. The two final-restored Turbo rows were repeated after restoring the original eight-thread ceiling in the final source. Executable hashes distinguish those versions. No shipping performance policy change remains.

| Run | Threads / n | Text p50 / p95 ms | Input p50 / p95 ms | Native CPU % | GPU mean / max % (n) | Private / WS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| final-selected-cpu-base-en | 8 / 10 | 4351.2 / 4841.1 | 2.59 / 4.76 | 616.31 | missing | 848.7 / 394.3 |
| final-selected-cpu-base-tr | 8 / 10 | 3980.4 / 4285.9 | 2.49 / 4.18 | 632.12 | missing | 848.5 / 394.2 |
| final-selected-gpu-small-en | 8 / 10 | 426.8 / 473.5 | 3.10 / 14.81 | 39.99 | 8.20 / 17.38 (24) | 1245.3 / 164.3 |
| final-selected-gpu-small-tr | 8 / 10 | 1737.7 / 3828.4 | 2.87 / 13.05 | 55.13 | 10.03 / 20.45 (30) | 1243.2 / 163.9 |
| final-restored-gpu-large-v3-v20240930_626MB-en | 8 / 10 | 478.1 / 581.4 | 3.05 / 15.08 | 37.63 | 13.78 / 22.95 (24) | 1352.0 / 168.3 |
| final-restored-gpu-large-v3-v20240930_626MB-tr | 8 / 10 | 490.1 / 604.0 | 2.80 / 13.91 | 34.60 | 14.30 / 24.40 (25) | 1355.0 / 169.5 |

Final automatic rule remains min(available logical parallelism, 8), with fallback 4 if the OS query fails, for CPU, Vulkan Turbo, small and other models. It is the prior host-thread budget, not affinity or a physical-core reservation. Live previews and final passes retain normal priority and their original cadence. Wake retains its existing VAD/utterance gate. Idle unload N = none; the model stays loaded. No provider/model default changes. All new tracing/override behavior is gated behind test-hooks and absent from the normal release.

The native inference trace verifies the automatic budget with SAYZEN_TEST_THREADS=0 (an invalid override), so these rows exercise the per-PC selection. The normal release excludes the environment override and all diagnostic counters. The retained test-only instrumentation changes no bridge payloads; the Mac continues to use WhisperKit’s scheduler.

## Bar and remaining work

**Not met as an acceptance claim.** Restored Turbo input p95 was 15.08 ms English and 13.91 ms Turkish, versus matched loaded-but-idle controls at 3.24-3.43 ms. Small input p95 was 13.05-14.81 ms versus 3.32 ms idle; CPU input p95 was 4.18-4.76 ms versus 3.32-3.43 ms idle. No trial removed this foreground tail while preserving dictation speed. Restored Turbo delivery p50/p95 was 478/581 ms English and 490/604 ms Turkish; four threads had 480/633 and 519/688 ms. Small Turkish remains variable (unchanged eight-thread policy: final p50/p95 1738/3828 ms versus original baselines 556/3644 and 1097/4658 ms), calling for broader language/accuracy investigation. CPU base uses about 616-632% of one logical core (38.5-39.5% of this machine), versus about 35-55% of one core for the final GPU observations. Shipping scheduling is unchanged: this pass does not claim faster shipping dictation or stable tails for every workload. Physical screen presentation, OS wake-ups and power remain open.

Other limits: one laptop/driver, two fixed utterances for latency, one native Turkish speaker, no microphone/hardware-keyboard acceptance, no WER/CER benchmark, no positive wake-name accuracy matrix, no OS wake-up/power measurement, and native-process rather than whole-tree CPU/memory. The duplicate explicit model-load command found during setup can leave the recorder Preparing even after readiness; the harness uses startup’s single load, and that separate correctness issue is not fixed here.

## Evidence and delivery

The [evidence directory](performance-results/2026-10-31-speech/) contains raw gzip samples, per-dictation tables, source patches, executable/harness/model/audio hashes, scripts and test output. Profiles, recordings, model binaries and executables stay outside the repository at D:/dev/tools/speech-perf. No private captures, original profile data, provider keys, merge, main push, release or deployment. The earlier foreground-fixture prompt needs no user action.

English latency input is the first 5 s of the existing synthetic English en5.wav. Turkish is 36-41 s of Nazif ILBEK’s [Tanri.ogg](https://commons.wikimedia.org/wiki/File:Tanr%C4%B1.ogg), recorded 2010-04-16, under [CC BY-SA 2.5](https://creativecommons.org/licenses/by-sa/2.5/), trimmed and converted to mono 16 kHz PCM. The non-name fixture was synthesized only to WAV; its exact text/voice and all input hashes are retained. Neither fixture is an accuracy benchmark.

Initial foreground/duplicate-load diagnostics, the newline-mode mistake, and build-overlap validation smokes are excluded from the primary tables. The interleaved early diagnostic startup trace did not affect the separate validated timing CSVs; later traces are serialized. All 120 required baseline dictations have complete insertion observations and stable PID/start identities.

Validation: final speech-enabled release build; **314 unit tests passed**; speech-only release cargo check passed. Final handoff records the implementation/evidence commit SHA(s) and PR checks/reviews.

Implementation commit: [40fb8406f9ba8051e48b4b1a6f183f6386f0b443](https://github.com/edgetr/Sayzen/commit/40fb8406f9ba8051e48b4b1a6f183f6386f0b443). The evidence commit is the commit adding this report; its SHA and current PR checks/reviews are recorded in the final handoff. Both commits use Mert's authorship and the requested GPT-6.1 Sol co-author.

PR: https://github.com/edgetr/Sayzen/pull/18.
