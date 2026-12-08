# Windows updater runtime verification

2026-11-01, LEGION_5_PRO, PR #18, `edgetr/windows-port`. Started with `git pull --ff-only` at `134d26454692a2bafc202105235717b8f1ca60e5`.

## Isolation and method

The installed acceptance app uses `D:\dev\tools\updater\installed`, with `SAYZEN_DATA_DIR=D:\dev\tools\updater\profile`. The acceptance installer is compiled from the production Inno script with a distinct `AppId=SayzenUpdaterAcceptance` and Start-menu shortcut name. This prevents its uninstall registration and shortcut from replacing a real installation. No production profile or release signing key is used.

The updater embeds the shared `Resources/Info.plist` using `include_str!`; `SUFeedURL` and `SUPublicEDKey` are read from it. The new `test-hooks` feature gate permits `SAYZEN_TEST_UPDATE_FEED` and `SAYZEN_TEST_UPDATE_KEY` overrides. The shipping build script enables only `speech`, so neither override nor the HTTP loopback exception exists there. The exception requires literal `127.0.0.1`, HTTP, matching feed/enclosure ports and no URL credentials. Redirects pass the same check.

The fixture server binds `127.0.0.1:19338`. Node generates two Ed25519 keypairs in memory: the app trusts the public half of the first, and the second supplies the wrong-signature case. No private key is written to disk. The XML follows the shared Sparkle namespace and enclosure shape in `scripts/release.mjs`, including `sparkle:os="windows"`, `sparkle:edSignature` and `length`. The server logs requests so pre-download rejection can be distinguished from downloaded-byte rejection.

Every check is initiated by CDP mouse events on the actual Settings > About > Check now button in the packaged WebView2 page. Backend `get_update_status` calls observe results only. Sidebar Update is clicked only for a verified update; refusal cases have no offered Update button. These are real Rust-engine operations, not frontend mock states. CDP does not establish physical-keyboard acceptance.

Launches set `SAYZEN_SILENT=1` and `WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--remote-debugging-port=19337 --remote-debugging-address=127.0.0.1 --mute-audio --disable-features=msWebOOUI,msPdfOOUI,msSmartScreenProtection"`. Listener inspection establishes loopback-only binding. Output mute and scalar volume are saved before launch; output is muted throughout. No global mouse or keyboard input is sent. The foreground Windows Security notification is left alone.

Process snapshots run throughout the checks, recording installer/uninstaller names and the disposable Sayzen processes. This is sampled process-list evidence, not lossless process-creation tracing; a process shorter than the sampling interval could escape observation. Rejected downloads are held in memory and never written as executables. The profile is also searched for executable files after each refusal.

Captures use WGC `CreateForWindow` on the disposable app's HWND only, with R16G16B16A16Float throughout. The display query reports active HDR, 10 bits per channel and SDR white level 3150 (252 nits). RGB is divided by 3.15 before the sRGB transfer and PNG encoding. No desktop or Security-dialog capture is taken.

## Defects fixed

- Windows installer launch now passes `/DIR=<running executable's folder>`. Previously Inno could choose a default/previous installation folder instead of updating a custom installation. The same real installer switches and relaunch entry are used.
- If cached bytes fail the final pre-launch verification, the updater removes the cached executable and clears its path. Previously it refused launch but retained the altered file. A regression test verifies deletion and cleared state.
- The shared React failure tooltip uses localized English/Turkish wording instead of displaying raw engine errors. This applies to both Mac and Windows. Swift delegates installation and verification to Sparkle; the custom Inno path and Rust cache cleanup have no corresponding Swift implementation. No Swift build was possible on this Windows laptop.

## Runtime results

All eight required cases passed. The negative variants were each run in EN and TR (18 checks); a valid update reached Ready in both languages, then installed and relaunched in EN. [Machine-readable evidence](updater-results/2026-11-01.json) records UTC times, status payloads, localized tooltips, request paths, empty-cache checks, process samples and artifact hashes.

| Case | Runtime evidence in both languages | Result |
| --- | --- | --- |
| Valid signature, Windows, newer | Exact signed installer downloaded and reached Ready. Sidebar Update/Güncelle appeared. EN install changed About and native `app_version` from 2.1.0 to 2.1.1. New PID 44608 replaced PID 15156; installer PID 29592 was observed. Registry DisplayVersion became 2.1.1 in the original throwaway folder. Installed executable SHA-256 matched the staged newer executable. | Pass |
| Another key's signature | Downloaded bytes rejected with verification failure; no executable written. | Pass |
| One byte changed after signing | Original-byte signature refused for the changed installer; no executable written. | Pass |
| Missing signature | Feed rejected; server saw only `/feed.xml`, with no asset request. | Pass |
| Wrong enclosure length | Declared actual length + 1. Download finished; exact-length verification refused it before writing a file. | Pass |
| Mac-only enclosure | Both absent OS and `sparkle:os="macos"` variants used a correctly signed `.dmg` enclosure. Neither was offered or downloaded. The fixture reuses installer bytes behind the `.dmg` name; it tests platform filtering, not DMG mounting. | Pass |
| Same or lower version | Signed 2.1.0 and 2.0.0 entries showed Up to date/Güncel. No asset request. | Pass |
| Host outside allowlist | `https://example.invalid/setup.exe` refused by policy before requesting that URL; local server saw only the feed. | Pass |

For every negative row, process samples during the check contained no installer and the entire disposable profile contained no `.exe`. Each completed negative check has 3–4 process snapshots, with a maximum observed inter-sample gap of 0.303 seconds. The observer also saw the randomly named installer in the valid case, providing a positive control. Normal WebView2 and installed-agent discovery (`codex.exe`) processes appear separately; no coding task was dispatched. This does not claim that the app starts no ordinary helper processes.

Signature/length/host refusals showed **Update failed / Try again** and **Güncelleme başarısız / Yeniden dene**, with no Update control. Their tooltip was **The update could not be verified or downloaded. Please try again later.** / **Güncelleme doğrulanamadı veya indirilemedi. Lütfen daha sonra yeniden deneyin.** Mac-only and non-newer entries showed **Up to date / Güncel**. Raw diagnostic strings were observable in the native status payload, but neither page text nor tooltip displayed them.

The second verification against cached bytes is covered by the added regression test, rather than a separate cache-tampering runtime case. The required tampered-download case above was exercised in the actual app.

## Validation and cleanup

- `cargo test --target x86_64-pc-windows-msvc`: **318 passed**.
- `cargo test --release --target x86_64-pc-windows-msvc --no-default-features loopback_acceptance`: **passed**, proving the release build without test-hooks refuses HTTP loopback and the invalid-host/port/credential variants.
- `cargo build --release --features speech,test-hooks --target x86_64-pc-windows-msvc`: **passed**, for both actual 2.1.0 and 2.1.1 payloads, with the existing five application warnings. The normal static-CRT/dynamic-speech build environment was used. Temporary Cargo version/lock changes were reverted; no release version bump is committed.
- `cd web && npx tsc --noEmit -p . && npm run build`: **passed**.
- Per-user Inno install and silent uninstall: **exit 0**. After uninstall, the installed executable, `SayzenUpdaterAcceptance_is1` Uninstall registry entry and Start-menu shortcut were absent. Both Sayzen and acceptance Run values were absent. No login toggle was changed. No production uninstall entry or shortcut was replaced.
- App/WebView2 processes and the fixture server were stopped. Ports **19337 and 19338 had no listeners**. Server termination destroyed both in-memory private test keys; no signing key file ever existed.
- Output mute restored to **0**, scalar volume restored to **0.7009534239768982**. No sound played, no global input was sent and no Security-dialog interaction occurred.
- The cached valid installer was removed individually. Automatic approval review rejected recursive deletion of `D:\dev\tools\updater\profile`, with no more specific reason supplied; its settings/WebView2 cache remain locally. The app is uninstalled and no cached executable remains in that profile.

No publishing, production feed changes, production signing, merge or force-push occurred. API spend: **$0.00**. These results establish this laptop's updater acceptance, not clean-PC installation or Authenticode/SmartScreen acceptance.

## Screenshots

Six app-window-only PNGs are on `windows-screenshots`, commit `5a0a1f679aa1990c7a2e138c4f8bea903091e40e`, under [2026-11-01-updater](https://github.com/edgetr/Sayzen/tree/windows-screenshots/2026-11-01-updater):

- [Before: 2.1.0](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-updater/en-before.png)
- [English signature refusal](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-updater/en-wrong-signature.png)
- [Turkish signature refusal](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-updater/tr-wrong-signature.png)
- [English valid update ready](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-updater/en-valid.png)
- [Turkish valid update ready](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-updater/tr-valid.png)
- [After relaunch: 2.1.1](https://github.com/edgetr/Sayzen/blob/windows-screenshots/2026-11-01-updater/en-after.png)
