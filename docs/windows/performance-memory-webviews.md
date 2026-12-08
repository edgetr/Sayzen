# Windows AltGr and WebView2 process-memory trials

2026-10-31, LEGION_5_PRO, PR #18. Follow-up to [the timer trial](performance-timer-webviews.md). Speech scenarios were not started.

## Result

Keep **main-page controller visibility plus Low memory target while closed to the tray**, restoring Normal before showing it. Revert all overlay visibility/Low/suspension experiments and lazy toast. Overlays remain eager and ready. The main renderer's working set was **96.7 -> 37.3 -> 101.0 MiB**, private bytes **40.9 -> 37.8 -> 44.8 MiB** across the adjacent A-B-A runs. This is a renderer saving, not an aggregate private-byte saving: GPU private allocation rose about 35 MiB in the candidate launch. Total working set fell about 20 MiB against the mean of the two adjacent baselines; total private bytes increased. No general power saving is claimed.

The kept code restores the main controller and Normal target through both Sayzen's show path and the focus event used when a second instance restores the HWND. It does not change shared bridge commands or the Mac engine.

## AltGr

Commit `f2a4810` passes the formerly failing plain Right Alt double tap: `Start(command)` followed by `Promote(persistent_command)`, then Esc cancellation. Hold/release, Turkish Q AltGr+Q producing exactly `@` in our text box, hands-free promotion, Esc, and grace expiry also pass. An explicit Left Ctrl press after the held shortcut cancels as typing; the corrected fixture's low-level trace confirms **vk=A2, scan=1D**. Its AltGr companion events show **vk=A2, scan=21D**. The first explicit Ctrl fixture used scan zero; it was corrected and rerun. Both action runs and the latest trace are retained.

SendInput was admitted only with `SAYZEN_ACCEPT_INJECTED_KEYS=1`; the opt-in hotkey-action observer bypassed recording callbacks. Each injection checked our own WinForms foreground window. This is native injected-hook acceptance, not physical-keyboard acceptance. Microsoft documents the [scanCode and injected flags](https://learn.microsoft.com/en-us/windows/win32/api/winuser/ns-winuser-kbdllhookstruct); the specific companion scan code is an observation from this laptop.

## Method

Optimized release builds with `speech,test-hooks`, packaged DLLs, the same disposable profile under `D:\dev\tools\performance-next`, isolated LOCALAPPDATA, `SAYZEN_SILENT=1`, browser audio muted, wake disabled, no speech model loaded, and no provider requests. API spend **$0.00**. No screenshots were taken. No builds overlapped memory collection or latency checks.

After launch/attribution, settle for 30 seconds, then collect **37 samples over about 183 seconds**, roughly five seconds apart. Read `PrivateMemorySize64`, `WorkingSet64`, `StartTime`, and `TotalProcessorTime` from fresh Get-Process objects by PID. No PDH or per-thread counters are used. Start times are checked for PID reuse. Trace marks map each renderer to its page before settling. Working sets include shared pages and cannot be interpreted as exclusive physical RAM; private bytes are allocated non-shared process memory. See Microsoft's [private bytes](https://learn.microsoft.com/en-us/dotnet/api/system.diagnostics.process.privatememorysize64) and [working set](https://learn.microsoft.com/en-us/dotnet/api/system.diagnostics.process.workingset64) definitions. CPU is process-time delta divided by elapsed seconds, where 100% means one logical core; full per-process values are in the tables.

Candidates run one at a time. Adjacent restored A runs are reused as the next A only when the executable, policy-off state and main/tray condition match. A separate tray A precedes the main-page trials. The original (a) executable and the later multi-policy executable have different hashes, retained in every raw run and summary. The measured patch excludes the later real-approval correctness fixture.

| Candidate | A private / WS MiB | B private / WS MiB | A2 private / WS MiB | Decision |
| --- | ---: | ---: | ---: | --- |
| (a) Overlay IsVisible | 388.5 / 849.8 | 400.0 / 848.0 | 423.2 / 851.7 | Revert: no clear saving; repeat latency and toast fail |
| (b) (a) + Low target | 398.3 / 852.2 | 387.8 / 730.4 | 393.3 / 850.8 | Revert: resident saving, but repeat latency and toast fail |
| (c) Overlay TrySuspend/Resume | 393.3 / 850.8 | 391.9 / 851.6 | 394.1 / 867.7 | Revert: no clear saving; repeat latency and toast fail |
| (d) Lazy toast | 394.1 / 867.7 | 353.3 / 770.1 | 391.7 / 854.3 | Revert: first toast 715 ms |
| (e-a) Main hidden IsVisible | 389.5 / 844.5 | 419.7 / 877.2 | 380.7 / 836.4 | Revert: no saving |
| (e-b) Main hidden IsVisible + Low | 380.7 / 836.4 | 419.9 / 825.8 | 396.5 / 856.0 | Keep: main renderer saves about 60 MiB WS; overlays remain prompt |

**[Per-process A-B-A comparisons](performance-results/2026-10-31-memory/comparisons.md)** and **[each PID's samples, memory, CPU, and original latency observations](performance-results/2026-10-31-memory/tables.md)** are part of this report. The private-byte variance is mainly in the GPU process; the comparison tables retain it rather than hiding it in a renderer-only total.

Microsoft documents [controller visibility](https://learn.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2controller), [Low/Normal targets](https://learn.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2_19), and [TrySuspend/Resume](https://learn.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2_3). Low is best effort and Normal must be restored explicitly. Suspension and explicit target changes were separate candidates; Microsoft advises against mixing them. The suspension experiment resumed before evaluation/show, replayed the latest native snapshot, and guarded late completion against a newly visible page.

## Show latency

Bridge request to visible DOM plus one animation frame, **not DWM presentation**. Each cell is first / maximum repeat, milliseconds. Corrected rechecks use five shows for pill/island/toast, three for notice/approval. The memory-run fixture observations and failures remain archived separately. The (a) corrected recheck uses the later executable's readiness refinement; its original measured executable's partial show failure remains available.

| Policy | Pill | Island | Toast | Notice | Approval |
| --- | ---: | ---: | ---: | ---: | ---: |
| Off | 67.6 / 26.8 | 223.0 / 29.1 | 83.5 / 45.7 | 191.0 / 187.8 | 454.8 / 458.1 |
| (a) | 60.9 / 45.9 | 228.4 / 38.0 | >10,000 timeout | 33.9 / 25.1 | 454.8 / 430.5 |
| (b) | 70.8 / 52.1 | 231.7 / 34.4 | >10,000 timeout | 39.3 / 83.0 | 442.3 / 428.0 |
| (c) | 57.9 / 37.3 | 240.8 / 35.7 | >10,000 timeout | 40.9 / 28.9 | 459.5 / 432.2 |
| (d) | 64.8 / 28.4 | 228.2 / 27.9 | 715.2 / 48.5 | 194.5 / 188.1 | 448.8 / 446.5 |
| (e-a) | 64.0 / 29.9 | 227.0 / 28.0 | 80.0 / 47.4 | 187.3 / 189.2 | 442.7 / 434.5 |
| (e-b) | 63.8 / 31.1 | 223.4 / 27.6 | 78.8 / 45.1 | 187.9 / 188.7 | 444.7 / 429.5 |

The lazy-toast probe initially attached while its page was navigating and lost its execution context. Retrying that transient error without resetting the original request clock yielded 715.2 ms, above the 300 ms limit. The initial repeated-notice probe closed the island without dismissing the notice; corrected rechecks use its Dismiss button. All failed attempts remain archived. These are measurement corrections, not extra product changes.

## Final verification

The final release `speech,test-hooks` build passed. With main closed to the tray, final pill first / maximum repeat was **58.5 / 28.0 ms**, island **224.0 / 25.9 ms**, toast **79.4 / 48.4 ms**, notice **188.4 / 189.7 ms**, and approval **456.6 / 439.5 ms**. The native dictation snapshot pill appeared, main's attempted approval response was refused, the island's Allow click completed the real pending native approval, and the notice appeared. [Final correctness evidence](performance-results/2026-10-31-memory/final-correctness.json) and [latencies](performance-results/2026-10-31-memory/final-show.json) are retained. The native dictation snapshot fixture does not start the speech pipeline. The real approval fixture creates a pending native approval without launching an agent, refuses a response from main, and accepts Allow from the island. No speech scenarios or audio playback are part of this task.

All **314 unit tests passed**, including the 14 shortcut matcher tests, with `cargo test --locked --release --target x86_64-pc-windows-msvc --no-default-features --features speech,test-hooks --bin Sayzen`. [Test output](performance-results/2026-10-31-memory/unit-tests.txt) is retained. API spend was $0.00. The disposable app process was stopped after validation.

## Evidence

[Raw samples, process maps, scripts, hashes, latency checks and measured experiment patch](performance-results/2026-10-31-memory/sha256.json). Executables stay outside the repository. No merge, force push, main push, deployment or release publication.
