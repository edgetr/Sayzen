# Windows idle scheduling measurements

2026-11-01, LEGION_5_PRO, PR #18, source `a5b7511`. All four states were measured for at least five minutes after a 30-second settle. These are **sampled context switches, not hardware timer wake-ups or power**. Full Mac-equivalence acceptance remains open.

## Method

The shell was unelevated. Windows Sandbox was absent. No WPR/xperf kernel session or `powercfg /energy` was attempted; neither elevation nor a system-setting change was requested. `scripts/windows/measure.ps1` uses localized PDH Thread counters, matches both PID and TID across two counter collections, filters to Sayzen and its changing WebView2 descendant tree, and rejects aliasing/disappearance intervals. Raw compressed samples and per-process summaries are in [the evidence directory](performance-results/2026-11-01-wakeups/summary.json). Every process, including zero-rate helpers, is listed below. Renderers remain unassigned to pages; roles come from command lines.

Optimized `speech,test-hooks` build; dynamic packaged speech DLLs; the disposable Vulkan plugin has the missing-loader fault described in [clean-PC verification](clean-pc-verification.md). Same executable and profile in all four states. Main and tray have no model file, confirmed by `model_ready=false`; base is copied locally and loaded on CPU before model-loaded-tray; wake-silence-tray then arms `wake_word=always` with `SAYZEN_TEST_AUDIO` pointing to the silent WAV. The WAV stream feeds real-time silence then continues returning zeros; no room microphone recording is used. Wake-off and model-resident states keep the main window hidden. Settings disable the pulse, project scans, speech output and correction learning, with no API key. `SAYZEN_SILENT=1`, native WebView mute and `--mute-audio` remain set; the output endpoint is muted and restored after testing.

No builds, screenshots or transcription trials ran during measurement. The firewall notification was untouched, no global input was sent, no login preference was enabled, and no provider call was made. A hidden main window was closed by WM_CLOSE addressed to its PID-verified HWND. Native thread descriptions were queried after each measurement. This is one run per state; no baseline application or Mac was measured.

The PDH harness observes one-second counter intervals with query/processing gaps. Means/p95 describe accepted intervals, not a continuous or duration-weighted five-minute trace. A sample is included in CS statistics only when its counters are valid and all owned thread deltas have matching identities. The conservative validity rule can also discard intervals due to unrelated WebView2 churn. Thread means use only intervals where that TID was observed. Unnamed or exited threads are marked unavailable rather than assigned guessed names or stacks.

## Tree rates

| State | Elapsed seconds | Samples | Accepted CS intervals | CS/sec mean | p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| main | 308.4 | 27 | 10 | 10.91 | 17.49 |
| tray | 304.9 | 27 | 13 | 7.82 | 15.17 |
| model-loaded-tray | 307.5 | 27 | 14 | 7.92 | 13.38 |
| wake-silence-tray | 306.7 | 27 | 10 | 38.18 | 46.00 |

### main

| PID | Role | CS/sec mean | p95 | Accepted intervals |
| ---: | --- | ---: | ---: | ---: |
| 20604 | utility | 0.06 | 0.62 | 10 |
| 21700 | browser | 0.88 | 3.12 | 10 |
| 26320 | renderer | 0.12 | 1.25 | 10 |
| 26536 | renderer | 0.12 | 1.25 | 10 |
| 30416 | crashpad-handler | 0.00 | 0.00 | 10 |
| 32440 | renderer | 3.23 | 6.43 | 10 |
| 32636 | Sayzen | 6.30 | 10.23 | 10 |
| 35188 | gpu-process | 0.00 | 0.00 | 10 |
| 38452 | renderer | 0.12 | 1.25 | 10 |
| 38528 | utility | 0.06 | 0.65 | 10 |

| PID / TID | Thread description | CS/sec mean | Observed intervals |
| --- | --- | ---: | ---: |
| 32636 / 15364 | tokio-rt-worker | 6.30 | 10 |
| 32440 / 7512 | CrRendererMain | 1.27 | 10 |
| 32440 / 18260 | ThreadPoolForegroundWorker | 1.01 | 10 |
| 32440 / 42944 | ThreadPoolForegroundWorker | 0.70 | 10 |
| 21700 / 38244 | CrBrowserMain | 0.38 | 10 |
| 20604 / 41880 | unavailable | 0.31 | 2 |
| 32440 / 14640 | ThreadPoolServiceThread | 0.19 | 10 |
| 21700 / 25220 | ThreadPoolForegroundWorker | 0.19 | 10 |

### tray

| PID | Role | CS/sec mean | p95 | Accepted intervals |
| ---: | --- | ---: | ---: | ---: |
| 20604 | utility | 0.10 | 0.65 | 13 |
| 21700 | browser | 1.41 | 11.38 | 13 |
| 26320 | renderer | 0.00 | 0.00 | 13 |
| 26536 | renderer | 0.00 | 0.00 | 13 |
| 30416 | crashpad-handler | 0.00 | 0.00 | 13 |
| 32440 | renderer | 0.15 | 1.30 | 13 |
| 32636 | Sayzen | 6.16 | 8.53 | 13 |
| 35188 | gpu-process | 0.00 | 0.00 | 13 |
| 38452 | renderer | 0.00 | 0.00 | 13 |
| 38528 | utility | 0.00 | 0.00 | 13 |

| PID / TID | Thread description | CS/sec mean | Observed intervals |
| --- | --- | ---: | ---: |
| 32636 / 15364 | tokio-rt-worker | 6.16 | 13 |
| 21700 / 38244 | CrBrowserMain | 1.12 | 13 |
| 32440 / 7512 | CrRendererMain | 0.15 | 13 |
| 21700 / 33704 | CacheThread_BlockFile | 0.15 | 13 |
| 21700 / 12480 | ThreadPoolServiceThread | 0.10 | 13 |
| 20604 / 45436 | network.CrUtilityMain | 0.05 | 13 |
| 21700 / 25220 | ThreadPoolForegroundWorker | 0.05 | 13 |
| 20604 / 41320 | Chrome_ChildIOThread | 0.05 | 13 |

### model-loaded-tray

| PID | Role | CS/sec mean | p95 | Accepted intervals |
| ---: | --- | ---: | ---: | ---: |
| 20604 | utility | 0.00 | 0.00 | 14 |
| 21700 | browser | 0.68 | 3.14 | 14 |
| 26320 | renderer | 0.00 | 0.00 | 14 |
| 26536 | renderer | 0.00 | 0.00 | 14 |
| 30416 | crashpad-handler | 0.00 | 0.00 | 14 |
| 32440 | renderer | 0.40 | 3.68 | 14 |
| 32636 | Sayzen | 6.70 | 10.20 | 14 |
| 35188 | gpu-process | 0.09 | 0.65 | 14 |
| 38452 | renderer | 0.00 | 0.00 | 14 |
| 38528 | utility | 0.05 | 0.65 | 14 |

| PID / TID | Thread description | CS/sec mean | Observed intervals |
| --- | --- | ---: | ---: |
| 32636 / 19728 | tokio-rt-worker | 6.70 | 14 |
| 21700 / 38244 | CrBrowserMain | 0.68 | 14 |
| 32440 / 7512 | CrRendererMain | 0.23 | 14 |
| 32440 / 18260 | ThreadPoolForegroundWorker | 0.13 | 14 |
| 35188 / 30140 | GpuWatchdog | 0.09 | 14 |
| 38528 / 28580 | storage.CrUtilityMain | 0.05 | 14 |
| 32440 / 14640 | ThreadPoolServiceThread | 0.04 | 14 |
| 26536 / 17280 | ThreadPoolForegroundWorker | 0.00 | 14 |

### wake-silence-tray

| PID | Role | CS/sec mean | p95 | Accepted intervals |
| ---: | --- | ---: | ---: | ---: |
| 20604 | utility | 0.19 | 1.92 | 10 |
| 21700 | browser | 0.44 | 1.85 | 10 |
| 26320 | renderer | 0.00 | 0.00 | 10 |
| 26536 | renderer | 0.00 | 0.00 | 10 |
| 30416 | crashpad-handler | 0.00 | 0.00 | 10 |
| 32440 | renderer | 0.32 | 1.29 | 10 |
| 32636 | Sayzen | 37.10 | 42.36 | 10 |
| 35188 | gpu-process | 0.07 | 0.66 | 10 |
| 38452 | renderer | 0.00 | 0.00 | 10 |
| 38528 | utility | 0.06 | 0.63 | 10 |

| PID / TID | Thread description | CS/sec mean | Observed intervals |
| --- | --- | ---: | ---: |
| 32636 / 19728 | tokio-rt-worker | 14.36 | 10 |
| 32636 / 15364 | tokio-rt-worker | 12.75 | 10 |
| 32636 / 38068 | tokio-rt-worker | 9.99 | 10 |
| 21700 / 38244 | CrBrowserMain | 0.44 | 10 |
| 32440 / 7512 | CrRendererMain | 0.26 | 10 |
| 20604 / 45436 | network.CrUtilityMain | 0.19 | 10 |
| 35188 / 30140 | GpuWatchdog | 0.07 | 10 |
| 32440 / 18260 | ThreadPoolForegroundWorker | 0.06 | 10 |

## Decision and limits

No new timer or page change was made, so there is no new A-B-A optimization claim. The current branch already uses a conditional hotkey timer and the earlier overlay scheduling changes. Residual Tokio/conversation synchronization and file-fed wake polling have lifecycle responsibilities; this test does not establish a safe replacement or show a dominant avoidable hidden animation. Removing them without event coverage and latency tests would exceed the evidence. Shared pages and Mac behavior are unchanged.

Five-minute state coverage is complete for this run; repeated runs, continuous ETW scheduling/stacks, hardware wake-ups, power, wake non-name speech, foreground typing latency, dictation latency comparisons and Mac parity remain open. No further performance acceptance is implied by low idle CPU or these CS rates.
