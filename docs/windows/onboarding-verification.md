# Windows onboarding verification

2026-11-01, LEGION_5_PRO, PR #18, `edgetr/windows-port`. Resumed after `git pull --ff-only`, head `e2c3ff7`. This supersedes the partial native results in that commit.

**Native page navigation works through DevTools. Physical keyboard/focus acceptance remains blocked by the foreground Windows Security window.** No global input was injected during this continuation. The dialog was neither captured nor acted on.

## Foreground window and previous input audit

Read-only inspection at 2026-10-31 23:33:08 UTC (November 1, 00:33 local) found HWND 2166046, title **Windows Güvenliği**, PID 4112, `PickerHost.exe`. UI Automation returned the title and no descendants or other text. TokenIntegrityLevel RID 8192 means **Medium**; a higher-integrity UIPI explanation is not established. Its process started October 31 at 12:25:40 local. Parent PID 1680 is `svchost.exe`, hosting DcomLaunch and other system services; the parent's command line was unavailable. PickerHost's command line is:

```text
C:\Windows\System32\PickerHost.Exe FirewallNotificationDialogServer -Embedding
```

This identifies a firewall notification host, rather than a Windows Hello/passkey picker. Firewall event 2097 at exactly 12:25:40 records TCP and UDP inbound block rules for `C:\Program Files\nodejs\node.exe`, named Node.js JavaScript Runtime. That timing makes Node.js the likely requesting app; UI Automation did not independently expose the requesting app. No firewall rules were changed by this continuation. The dialog's currently observed rectangle is (644,302)-(1063,717).

The previous report's categorical statement that no security-dialog interaction occurred was too strong. Audit of the previous Codex session's tool calls and outputs establishes:

| Previous call time (UTC, October 31; add one hour for local) | Injected or attempted input |
| --- | --- |
| 23:20:47.236 | Global left down/up, requested Sayzen client point (965,720), using a window lookup that did not successfully navigate. Recipient unrecorded. |
| 23:20:58.517 | Global left down/up at client (965,725). Recipient unrecorded; Sayzen still reported focus=false. |
| 23:21:05.343 | Shell parse error: this command did not execute its proposed click. |
| 23:21:11.329 | Global left down/up at client (965,725), after correcting the window lookup. Sayzen remained on Welcome. |
| 23:21:28.474 | Global left down/up at screen (1648,1322). Output explicitly records foreground HWND 2166046 and Sayzen focus=false. |
| 23:21:49.702 | Global Alt down/up, then attempted foreground activation and global left down/up at (1648,1322). Foreground remained HWND 2166046. |
| 23:25:31.002 | Attached thread input, then attempted Alt/activation/click sequence. The Python process hung and was stopped at 23:26:12.028. Its stopping point is unrecorded, so delivery of the later events cannot be excluded. |

The helper also moved the cursor during diagnostics, including to (1600,1300). No call typing a text string, Enter, Tab, Escape, Right Ctrl or dictation was found in that previous run. Alt could have reached the security dialog. The known click coordinates are outside its *current* rectangle, but neither historical dialog bounds nor an input-recipient trace exists. Therefore no specific dialog button press is established, and absence of a dialog effect cannot be proved. No API key was typed. This continuation uses page-scoped CDP input only and does not repeat those global attempts.

## Native results by step

Both languages were navigated in their actual order, with the native Rust engine and packaged WebView2 pages, not the development mock. “Native through DevTools” means mouse/key CDP events reached the app's own UI; it does not mean physical-input acceptance.

| Step | English | Turkish | Evidence and limits |
| --- | --- | --- | --- |
| Welcome | Native through DevTools | Native through DevTools | Dark/light WGC; language and PC wording; Turkish heading fits. |
| Permissions | Native through DevTools | Native through DevTools | Microphone already Allowed; Windows Settings route not clicked. |
| Model | Native through DevTools | Native through DevTools | Turbo recommendation, four sizes; Base ready. |
| Microphone | Native through DevTools | Native through DevTools | Native device list and level monitor; Continue became enabled without playing audio. |
| Try it | Native through DevTools; native hotkey blocked | Native through DevTools; native hotkey blocked | Field accepted CDP typing; CDP Right Ctrl did not start native recording. No dictation success claimed. |
| Assistant | Native through DevTools | Native through DevTools | Empty-key capture, then saved-key continuation from sealed-file copy. |
| Finish | Native through DevTools | Native through DevTools | Dark/light; Home and same-profile relaunch captures. |

No step is labeled “native with real input.” The previous browser mock's 56 layout/font combinations remain separate historical evidence, not a substitute for these native runs.

## Model, credentials and persistence

The real engine's recommendation settled on **Large Turbo**, in English and Turkish. It briefly displayed the frontend's Small fallback while provider settings arrived; that was not the settled recommendation. `ggml-vulkan.dll`, `vulkan-1.dll` and `whisper.dll` were present in the app process after Base loaded. The offered Windows sizes were **78 / 148 / 488 / 574 MB**.

English started without models or credentials. A real 148 MB Base transfer displayed progress (first capture at 24%); cancellation was clicked while it was still downloading (the subsequent UI transition showed 64%). The cancellation settled back to Selected and retry started another transfer. Retry reached Ready, with Continue enabled. Turkish used a fresh settings/WebView2 profile with only that downloaded Base file preseeded, avoiding a redundant network transfer; it also reached Ready. No mock recommendation or fabricated download state was used.

For each language, Assistant was first captured with an empty password field. With the test process stopped, only `master.key` and `credentials.sealed` were copied from `%LOCALAPPDATA%\Sayzen` into the disposable profile. A fresh launch resumed Assistant and displayed Key saved. The files were copied as opaque files; no plaintext credential was opened, typed, logged, printed or captured. No provider question or validation request was sent. **API spend: $0.00**, within $0.20.

On Try it, the page's textarea was focused internally. CDP ControlRight down/up left it empty and did not produce a capsule. CDP character events inserted `DevTools keyboard check` in English and `DevTools klavye denemesi` in Turkish; this checks page keyboard handling only. CDP events do not constitute Windows low-level keyboard-hook input. `SAYZEN_ACCEPT_INJECTED_KEYS=1` and the respective `en5.wav`/`tr5.wav` test audio were set on these launches, but the global hook/insertion path was deliberately not forced while Security held foreground focus. No audio played and no island capture is claimed.

Finish opened Home, and a same-profile process restart stayed on Home with the saved onboarding step removed. Test restarts used termination of the explicitly identified disposable Sayzen process, not the tray's normal Quit action. Normal Quit and physical focus remain morning checks.

## Measurement method

Each accepted idle row below averages 30 one-second intervals (about 30.4 seconds elapsed), with no builds, captures or navigation during that sample. The sum includes only this Sayzen process and its recursively discovered WebView2 descendants, normally ten processes. CPU uses process CPU-time deltas divided by 16 logical processors, as Task Manager does. WS and private bytes are summed process values in MiB; shared pages can be counted more than once. These shorter onboarding observations are not the earlier five-minute PDH/ETW protocol or a power measurement. One English Try it sample overlapped navigation and is explicitly excluded in the raw JSON; its replacement was quiet for the full interval.

| Step | EN CPU % | EN WS MiB | EN private MiB | TR CPU % | TR WS MiB | TR private MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Welcome | 0.077 | 844.6 | 1208.5 | 0.067 | 903.5 | 1277.5 |
| Permissions | 0.122 | 724.2 | 360.7 | 0.119 | 835.0 | 1192.9 |
| Model | 0.029 | 762.2 | 379.3 | 0.051 | 840.1 | 1194.4 |
| Microphone | 0.651 | 836.5 | 1193.3 | 0.304 | 847.0 | 1195.5 |
| Try it | 0.202 | 862.0 | 1206.0 | 0.157 | 845.6 | 1191.3 |
| Assistant (empty) | 0.125 | 864.1 | 1203.0 | 0.080 | 866.0 | 1211.7 |
| Finish | 0.208 | 868.0 | 1216.8 | 0.122 | 847.5 | 1231.1 |

[Measurement summaries, including the excluded sample](performance-results/2026-11-01-onboarding.json).

The retry-download observation averaged 4.112% CPU, 823.4 MiB WS and 872.8 MiB private over 30.5 s. It includes the transition through loading to Ready, so it is **transfer plus model preparation**, not a pure sustained-network-download benchmark.

For comparison, `performance-idle-follow-up.md`'s model-free baseline-main-3/4 averaged 0.073/0.058% CPU, 747.5/694.5 MiB WS and 363.5/363.5 MiB private. The initial English Model page before download is close in memory (762.2 WS / 379.3 private); Permissions is 724.2 / 360.7. Once Base is loaded, retained native model/GPU allocation raises private bytes to roughly 1.2 GiB. English Welcome was revisited after loading Base; Turkish was preseeded with Base and loaded it on launch. These are not matched cold-Welcome baselines. Microphone keeps a live level monitor active; “idle” there means no user input, not an inactive audio pipeline. The earlier memory/webview and speech reports used different model/backend and window states, so these values alone do not establish a regression or an improvement.

## Capture and safety

The native executable is the previous run's optimized `speech,test-hooks` build, SHA-256 `500C41C29352E48F96D42D14E6CC8D79F170A56F5E006047E661729A016E8D36`, with that run's packaged DLLs and frontend. This continuation changes documentation/evidence only; no Mac, strings or production code changed and no new defect patch was made. Prior validation remains: release build passed; TypeScript/build passed; cargo test passed 316 tests after `954c705` repaired the standalone microphone example. `b01a33f` fixed the Turkish Windows heading. Tests/builds were not rerun for this documentation-only continuation.

Profiles are `D:\dev\tools\onboarding\cdp-en` and `cdp-tr`. All launches set `SAYZEN_SILENT=1`. Output mute and scalar volume were saved before launch (mute=0, volume=0.7009534239768982), and restored after the test processes closed. No login control was toggled; the Sayzen Run value remained absent.

Launches used `WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS` with `--remote-debugging-port=9337 --remote-debugging-address=127.0.0.1 --mute-audio --disable-features=msWebOOUI,msPdfOOUI,msSmartScreenProtection`. Source inspection found Wry's default disabled-feature list and default autoplay flag. The actual browser command line preserved `--autoplay-policy=no-user-gesture-required` alongside these environment arguments, confirming they were added/merged. `Get-NetTCPConnection` checks after launches showed **127.0.0.1 only**, never 0.0.0.0 or a LAN address. The listener was closed with the test app at the end; a final Get-NetTCPConnection check returned no listener. The copied master.key and credentials.sealed files were deleted from both disposable profiles after closing the app.

Every PNG captures only Sayzen's chosen HWND using WGC `CreateForWindow`, R16G16B16A16Float throughout. The display was freshly queried: HDR active, 10-bit, SDR white level 3150 = 252 nits. RGB was divided by 3.15 before standard sRGB transfer and PNG encoding. No desktop, Security dialog, GDI capture or DevTools screenshot was captured. WGC is not a physical display measurement.

## Morning run

1. The person answers the existing Windows Security notification themselves.
2. Verify physical Tab/Shift+Tab/Enter/Escape, focus rings, language controls and normal keyboard focus through all onboarding steps.
3. With a fresh disposable profile and file-fed audio, exercise the Windows low-level Right Ctrl path, actual transcription insertion into Try it, and capsule appearance. Capture the capsule with the same WGC/SDR-white method. Do not mark CDP character insertion as dictation.
4. Check Right Alt and native foreground/window activation, plus permission-denied-to-Allowed recovery if desired.
5. Quit through Sayzen's normal tray menu and relaunch the completed profile to verify the normal shutdown route.

## Screenshot files

Pushed to `windows-screenshots`, commit `f63e5eca972e29437e4644ce1780597f0cd6fee4`, directory [2026-11-01-onboarding](https://github.com/edgetr/Sayzen/tree/windows-screenshots/2026-11-01-onboarding). All 30 files are native WGC captures.

- [en-01-welcome-light.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-01-welcome-light.png)
- [en-01-welcome.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-01-welcome.png)
- [en-02-permissions.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-02-permissions.png)
- [en-03-model-cancelled.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-03-model-cancelled.png)
- [en-03-model-download.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-03-model-download.png)
- [en-03-model-light.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-03-model-light.png)
- [en-03-model-ready.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-03-model-ready.png)
- [en-03-model-retry.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-03-model-retry.png)
- [en-03-model.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-03-model.png)
- [en-04-microphone.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-04-microphone.png)
- [en-05-tryit.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-05-tryit.png)
- [en-06-assistant-empty.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-06-assistant-empty.png)
- [en-06-assistant-saved.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-06-assistant-saved.png)
- [en-07-finish-light.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-07-finish-light.png)
- [en-07-finish.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-07-finish.png)
- [en-08-home.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-08-home.png)
- [en-09-home-relaunch.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/en-09-home-relaunch.png)
- [tr-01-welcome-light.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-01-welcome-light.png)
- [tr-01-welcome.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-01-welcome.png)
- [tr-02-permissions.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-02-permissions.png)
- [tr-03-model-light.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-03-model-light.png)
- [tr-03-model.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-03-model.png)
- [tr-04-microphone.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-04-microphone.png)
- [tr-05-tryit.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-05-tryit.png)
- [tr-06-assistant-empty.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-06-assistant-empty.png)
- [tr-06-assistant-saved.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-06-assistant-saved.png)
- [tr-07-finish-light.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-07-finish-light.png)
- [tr-07-finish.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-07-finish.png)
- [tr-08-home.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-08-home.png)
- [tr-09-home-relaunch.png](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-onboarding/tr-09-home-relaunch.png)
