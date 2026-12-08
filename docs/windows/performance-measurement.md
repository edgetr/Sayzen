# Windows performance measurements

Use an optimized speech build and its matching packaged DLLs. Do not compare an example transcriber with the application. `scripts/windows/measure.ps1` samples the application and its WebView2 descendants together, using PID/parent-PID counters on every sample so renderer replacements are included. It excludes unrelated WebView2 hosts. Close other builds before measuring.

```powershell
$env:SAYZEN_SILENT = '1'
$env:SAYZEN_DATA_DIR = 'D:\disposable\Sayzen'
# Shipping release builds currently ignore SAYZEN_DATA_DIR for settings, but use it for models.
# Isolate LOCALAPPDATA too, before starting Sayzen.
$env:LOCALAPPDATA = 'D:\disposable'
$env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS = '--mute-audio'
$app = Start-Process 'D:\release\Sayzen.exe' -WindowStyle Hidden -PassThru
./scripts/windows/measure.ps1 -RootProcessId $app.Id -Minutes 5 -SettleSeconds 30 `
  -Scenario idle-main-1 -Out D:\measurements\idle-main-1.json
```

The script records all samples, executable hash, sample count, CPU average/p95, working set/private bytes, summed thread context switches/sec, every matching GPU engine, dedicated GPU bytes, AC/battery/battery-saver status and the effective power mode enum. CPU is normalized by logical processor count, like Task Manager. GPU engine sums may exceed 100%; they are work across engines, not a single whole-device percentage. Shared working-set and GPU allocations can be counted in multiple processes. These are process sums, not unique physical memory. Context switches are scheduling activity, not a count of hardware wakeups or a power measurement.

Performance counter names are localized. The script resolves English counter titles through Perflib's shared numeric indexes, preserves full instance paths (including `#n` suffixes), and associates counters with PIDs within each collection. It rejects missing root-process counters. JSON retains collection errors and each invalid counter's path/status; inspect them before treating any result as accepted. Collections with any invalid counter are excluded from every summary; summaries report valid sample counts and null values if none survive. This conservative rule also excludes unrelated WebView2 thread churn. Run each scenario twice, after settling, with the same foreground workload and power settings; no concurrent builds or screenshots during measurement.

Each interval creates a fresh two-sample query and keeps its second sample, with a one-second counter interval. This refreshes wildcard instances after processes or threads exit or restart. Collection/processing overhead leaves gaps between observed intervals; timestamps and sample counts make that cadence explicit. Duration uses a stopwatch after settling, rather than assuming a fixed number of queries takes exactly N minutes. Average and p95 describe the valid observed intervals. Use ETW for continuous scheduling/foreground latency analysis.

The attribution harness also retains the first collection's raw thread counters. A context-switch delta is counted only when both PID and thread ID match across the two collections and the cumulative counter has not decreased. `contextSwitchesComplete` is false when an owned thread's delta was rejected; those intervals are excluded from the context-switch summary. An incomplete interval's raw sum is a lower bound, not the tree's total. The original formatted rate is retained as `unverifiedContextSwitchesPerSecond`, alongside rejected identity pairs, to expose instance reassignment. Microsoft documents how [PDH can mix samples when counter instances move](https://learn.microsoft.com/windows/win32/perfctrs/collecting-performance-data). Refreshing the query alone does not prove identity within the two-sample interval.

`processInventory` records each owned PID, parent, creation time, command line and Chromium role. `samples[].processes` retains all six metrics separately for every process and the verified per-thread rates/CPU. `processSummary` gives each process's average, p95, maximum and valid sample count with the same filters as the tree summary. Renderer command lines alone do not establish the page: use frame metadata or WebView2's [GetProcessExtendedInfos](https://learn.microsoft.com/microsoft-edge/webview2/reference/win32/icorewebview2environment13) to map frame URLs to renderer PIDs. An unassigned renderer must remain unassigned in the report.

References:

- Microsoft [Get-Counter](https://learn.microsoft.com/powershell/module/microsoft.powershell.diagnostics/get-counter) documents sampling, counter paths and localization.
- Microsoft [Perflib registry consumption](https://learn.microsoft.com/windows/win32/perfctrs/using-the-registry-functions-to-consume-counter-data) documents counter metadata.
- Microsoft [thread performance data](https://learn.microsoft.com/previous-versions/aa394279(v=vs.85)) identifies `ContextSwitchesPerSec` and `IDProcess`.
- Microsoft's [GPU counters explanation](https://devblogs.microsoft.com/directx/gpus-in-the-task-manager/) describes engine accounting and shared GPU memory attribution, including Vulkan work.
- Microsoft [GetSystemPowerStatus](https://learn.microsoft.com/windows/win32/api/winbase/nf-winbase-getsystempowerstatus) documents AC, battery and saver status.
- Microsoft [effective power notifications](https://learn.microsoft.com/windows/win32/api/powersetting/nf-powersetting-powerregisterforeffectivepowermodenotifications) documents the initial callback and subsequent power-mode changes. Values follow [EFFECTIVE_POWER_MODE](https://learn.microsoft.com/windows/win32/api/powersetting/ne-powersetting-effective_power_mode); negative one means no callback was received.

`test-hooks` is an opt-in Cargo feature for release acceptance. It enables the existing file-fed WAV input, isolated data path and main-surface own-overlay capture switch without enabling debug assertions or the dev bridge. The packaging script does not enable it. Record this feature in measurements; use the same feature for both sides of a comparison. WGC screenshots still require FP16 and current SDR-white normalization, as described in [capture-dimming.md](capture-dimming.md).
