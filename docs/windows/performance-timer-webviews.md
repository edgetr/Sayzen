# Windows hotkey and hidden-page trials

2026-10-31, LEGION_5_PRO. Work continues from [idle attribution](performance-idle-follow-up.md). **The follow-up is complete: [AltGr verification and process-memory trials](performance-memory-webviews.md).** This page records the earlier timer trial and its rejected PDH baseline. The controller-visibility candidate was reverted after its policy-off baseline produced no valid intervals. Memory targets, suspension, lazy toast and main-page tray policy remain untested. Speech scenarios remain outside this task.

## Conditions and interpretation

Same disposable profile (`D:\dev\tools\performance-next\data`, isolated `LOCALAPPDATA`), packaged DLLs and optimized `speech,test-hooks` builds. `SAYZEN_SILENT=1`, native speech/cues suppressed, WebView2 muted with `SetIsMuted` and `--mute-audio`, file-fed silence configured, wake off and no model loaded. No screenshots, provider requests or audio output; API spend $0.00. AC connected, battery saver off, effective power mode 1, 16 logical processors. No builds overlapped measurements. Each main and tray observation lasts at least five minutes after 30 s settling. The unchanged harness hash is in each archive and summary.

Counters are sparse one-second observations with query overhead. Complete context-switch intervals also require matched process/thread identity and coverage; rejected intervals are excluded. These are context-switch rates, not direct hardware wakeup or power measurements. Working sets sum shared pages; private bytes measure committed private memory. Per-process metrics and raw samples are in [the evidence directory](performance-results/2026-10-31-hotkey/summary.json).

## Trial 1: continuous hotkey timer — kept

The candidate disables the timer while idle, identifying the timer's contribution experimentally. It also names the native hook thread `Sayzen-hotkeys`: TID 9284 measured **0 context switches/s in all eight complete main intervals**. Baseline's dominant unnamed TID 22328 measured 60.3/s main and 63.5/s tray. Restoring the original executable restores the high scheduling rate. No other scheduling or WebView policy changed.

| Surface / phase | Seconds | Samples | Complete CS intervals | CS/s mean / p95 | Private MiB | Summed WS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| A-main | 310.7 | 23 | 9 | 71.3 / 95.3 | 385.5 | 765.3 |
| B-main | 306.1 | 26 | 8 | 17.1 / 57.5 | 360.8 | 742.6 |
| A2-main | 305.1 | 26 | 8 | 62.0 / 77.5 | 383.0 | 764.9 |
| A-tray | 305.7 | 21 | 10 | 74.2 / 89.3 | 386.4 | 735.6 |
| B-tray | 301.2 | 26 | 10 | 10.3 / 14.0 | 360.0 | 689.1 |
| A2-tray | 311.3 | 27 | 8 | 63.4 / 97.6 | 383.4 | 703.8 |

The main rate fell 74.3% relative to the mean of the two A runs; tray fell 85.1%. Memory varied by launch, so no timer RAM saving is claimed. CPU averages were low and noisy; sampled GPU activity was zero, with 24 KiB dedicated GPU bytes attributed to Sayzen. No power saving is claimed.

The matcher exposes whether a held-key, double-tap or early-typing decision still has a live deadline. Only then does the native thread arm its 20 ms timer; it disarms once decisions expire, including during long holds and hands-free sessions. Existing start/release semantics remain. The grace cancellation still uses the original strict >450 ms comparison. [Microsoft SetTimer](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-settimer) documents the thread's WM_TIMER messages and returned timer ID. [KillTimer](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-killtimer) does not remove already posted messages; a late message can safely tick the current matcher and re-evaluate arming.

### Behavior and show checks

All 14 shortcut tests passed, including the added timer-arming test. All **314 application unit tests passed** with `cargo test --locked --release --target x86_64-pc-windows-msvc --no-default-features --features speech,test-hooks --bin Sayzen`. Unqualified cargo test fails to compile the pre-existing microphones example because its included audio module refers to crate::engine, absent from that example; this was not changed.

The release acceptance build honors `SAYZEN_ACCEPT_INJECTED_KEYS=1`. Its opt-in `SAYZEN_TEST_HOTKEY_ACTIONS` observer records action names and bypasses speech callbacks, so no speech pipeline or model is started. Both hooks are absent from packaged builds. SendInput targeted only our own foreground-checked WinForms text window. Hold/release, AltGr typing cancellation without swallowing Q, hands-free promotion, Esc, and grace expiry produced the expected native actions. The isolated double tap with Left Control held across both Right Alt taps produced Start(command), Promote(persistent_command), Cancel(Esc).

**Caveat:** the first plain Right Alt double-tap injection did not promote. Both that trace and the isolated passing trace are retained. A subsequent native low-level trace identified the cause: each plain Right Alt tap also synthesizes an injected Left Control (scan code 0x21d), including one immediately before the second Alt down. The acceptance flag admits that Control key-down, which clears pending taps. Production ignores it because LLKHF_INJECTED is set ([Microsoft hook flags](https://learn.microsoft.com/en-us/windows/win32/api/winuser/ns-winuser-kbdllhookstruct)); Microsoft also documents [AltGr as Left Control plus Right Alt](https://learn.microsoft.com/en-us/windows/powertoys/keyboard-manager). Holding the explicit Control across the taps avoids the intervening synthetic key-down. The plain injection path remains a failed fixture, not a passed hardware test. The deterministic unmodified double-tap matcher test passed. This is not a real hardware keyboard acceptance claim.

Island DOM first show: A 237.0 ms, B 222.3 ms, restored A 227.9 ms; repeats remain about 20–30 ms. These are bridge request to visible answer DOM plus another animation frame, not DWM presentation. No pill/toast/approval/notice latency claim is established by this timer trial.

## Visibility baseline failure

The next candidate routed native visibility through WebView2 IsVisible and restored the controller when another instance focused the main window. A test-only switch allowed off/on/off comparisons in one optimized speech,test-hooks executable (SHA-256 C9CD721210CFC365B0B32B2CFB5BE8985C8BD03B49F45F3D437A31EC496D8119). Fixed native toast, approval and notice fixtures were restricted to test-hooks and the main surface.

The policy-off baseline ran 332.6 seconds after settling but produced **12 samples and zero counter-valid intervals**. Every aggregate and per-process accepted metric is null. PDH returned no-instance status 2147485649 for disappearing thread instances, including Sayzen and other WebView2 instances. No policy-on idle run took place. The matrix was stopped during its subsequent tray baseline, and the verified disposable app process was stopped. No builds overlapped collection.

Under the requested unchanged-harness condition, there is no usable baseline for the required comparison. The unmeasured candidate and its native fixtures were removed from active source; its patch, rejected raw baseline, configuration and runner are [retained for review](performance-results/2026-10-31-visibility-rejected/). This is neither a measured memory result nor evidence against controller visibility. No memory policy is accepted.

A separate policy-off fixture smoke check succeeded before collection: pill first visible DOM 69.1 ms; island 221.3 ms; toast 87.3 ms; notice 191.7 ms; approval 475.5 ms. Repeat arrays and verified notice/approval text are retained in C-smoke-show.json. These smoke observations do not establish an A–B–A latency comparison or physical presentation latency, and do not validate lazy toast. Subsequent trials were not started because their unchanged-harness baseline could not be established.

## Original remaining trials (superseded by the follow-up)

| Trial | Before / after | Decision |
| --- | --- | --- |
| 2(a) hidden controller IsVisible | Policy-off baseline: 12 samples, zero valid intervals; policy-on not measured | Candidate reverted; inconclusive |
| 2(b) hidden Low / shown Normal target | Not measured | Pending |
| 2(c) hidden overlay TrySuspend / Resume | Not measured | Pending |
| 3 lazy toast | Not measured | Pending |
| 4 main page hidden to tray | Not measured | Pending |

Microsoft documents [controller visibility](https://learn.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2controller), [memory targets](https://learn.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2_19) and [suspension](https://learn.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2_3). The memory-target and suspension policies should be trialed separately: Microsoft advises against mixing their controls because suspension changes the target itself.

## Evidence

Implementation commit: `15fc7b0100fd236fe2ac44380f4a33dcd38de5bd` (Arm Windows hotkey timer only for pending decisions).

[Raw archives, per-process summaries, maps, show samples and fixtures](performance-results/2026-10-31-hotkey/) retain all six A–B–A runs. Each raw JSON hash and executable/harness hash is retained. A is the prior retained implementation (611139e, executable SHA-256 94BDF47604868EE13D1872775CEE6A72198C11538ACB10EDEA2556DEB93F89C9); B's executable hash is in its raw metadata. B adds only the timer policy, thread name and explicit acceptance hooks. Local executables remain outside the repository.

PR: https://github.com/edgetr/Sayzen/pull/18. No merge, force push, main push or publication.
