# Speech experiment evidence

See [the report](../../performance-speech.md) for decisions, limits and Microsoft references. CPU percentages use one logical processor as 100%, and describe the native PID. `summary.json` includes every accepted phase and every dictation, with actual inference thread counts, sample counts and executable hashes. `dictations.md` is its readable appendix.

`sha256.json` hashes the archived artifacts. Raw archives additionally retain their uncompressed hash and byte length. Gzip timestamps are zero. Original files, WAVs, executables, profiles and model binaries remain at `D:/dev/tools/speech-perf`; they are not repository artifacts. The raw provider state contains readiness and key-presence booleans, never keys. The trace contains timestamps, event names and numerical counts/durations, never field text, audio or transcripts.

Readable text exports use UTF-8, LF endings and trimmed trailing whitespace. The archive's `.gitattributes` preserves those bytes across checkouts; gzip and PNG files are binary. Critical fixture/collector/runner source bytes are additionally preserved in `harness/*.original.gz`. Raw measurement archives are unchanged. Hash verification checks staged Git blobs, including decompressed raw hashes, rather than relying only on the worktree copies.

## Versions

Measured source patches are against commit `656be30f37ecc5992721903df0b13ef422dc19e8`, and apply independently, rather than on top of one another:

- `baseline-measured.patch.gz`: original scheduling with timing/thread instrumentation, reconstructed during baseline collection by replaying `override.py`, `telemetry.py` and `moretrace.py` against the committed source. Those edit scripts and the reconstruction script are retained.
- `candidate1-measured.patch.gz`: first preview-priority/late-pass prototype and measurement overrides.
- `candidate2-measured.patch.gz`: refined preview trial, serialized trace, unload and wake observers.
- `global4-measured.patch.gz`: rejected four-thread cap for all Vulkan models.
- `turbo4-measured.patch.gz`: rejected Turbo-only four-thread cap and test-only observers, used by the `final-selected-*` runs.
- `final-measured.patch.gz`: original eight-thread ceiling restored, with only test-only measurement behavior added, used by the `final-restored-*` runs.

The named hash files identify source patches, executables and the fixture. Raw run objects retain executable and runner hashes; later runs also retain the fixture hash. The baseline fixture hash was recovered from the retained `Bench-fixed.exe`, not recorded individually in each baseline. Tests and build logs are UTF-8 exports; raw PowerShell data may be UTF-8 with a BOM. Historical runner edits were not all saved as separate byte-identical versions; their hashes identify differences, while the retained runner and ordering scripts describe the final measurement procedure.

Hash metadata retains historical build paths. `candidate-measured.patch` in the candidate1 hash file is archived as `candidate1-measured.patch.gz`; global4 and turbo4 metadata also include an explicit archived-patch alias.

## Reproduction

Use an otherwise quiet Windows machine on AC, with a disposable data directory and LOCALAPPDATA, no API keys, an unlocked desktop and an owned foreground EDIT. Keep the laptop silent. All runs set `SAYZEN_SILENT=1`, use WebView2's native mute plus `--mute-audio`, and feed only 16 kHz mono 16-bit PCM WAVs through `SAYZEN_TEST_AUDIO`. Never play the fixtures.

Build the appropriate patch in a separate checkout with the repository's Windows speech toolchain (MSVC, CMake, LLVM and Vulkan SDK), optimized release, static CRT and dynamic ggml backends:

```powershell
$env:GGML_CPU_ALL_VARIANTS='ON'
cargo build --manifest-path windows/Cargo.toml --locked --release --target x86_64-pc-windows-msvc --no-default-features --features speech,test-hooks --bin Sayzen
```

Use the Windows build scripts' runtime assets beside the executable. Create separate `cpu` and `gpu` copies; remove only `ggml-vulkan.dll` from `cpu`. Pin and verify the three models using `audio-model-hashes.json`, and place their canonical filenames in `data/Models/`. The final source's standard release was also checked without `test-hooks`. `build-env.ps1` records the local toolchain and ggml flags; update paths to your own installation before using it.

Compile `harness/Bench.cs` as an x64 Windows Forms executable with the .NET Framework C# compiler, referencing System.Windows.Forms and System.Drawing. Name it `Bench-v4.exe`. This is an owned fullscreen test window, not an injection target selected from another application. It verifies foreground ownership before every injected event. `Get-Process` samples native process CPU time and memory; `gpu.ps1` collects per-PID GPU Engine PDH. No per-thread PDH counters are used. SetThreadExecutionState keeps the fixture awake and its request is cleared afterwards.

The archived `run.ps1` is the final historical runner, including an adaptive experiment build block. **Use `run-repro.ps1` for new runs**; it removes that block, so no compilation overlaps sampling. Update its root, settings-file and `eval.mjs` paths to your disposable directories. `test-settings.json` and `eval.mjs` are included. Create `data` and `local` directories and place `en.wav`, `tr.wav` and the verified model cache there as appropriate for the app's path layout. The runner writes the disposable frontend settings, enables live words and corrections, and verifies the requested model/backend is actually ready. Do not explicitly load the already auto-loaded model: the separate duplicate-load bug is described in the report.

`baselines.ps1`, `trials.ps1`, `selected-validation.ps1`, `matched-idle.ps1` and `restored-validation.ps1` show the experiment order. Historical trial scripts require their corresponding source patch; the final source intentionally no longer supports the rejected preview/unload experiments. `SAYZEN_TEST_THREADS=0` is invalid as an override and exercises automatic selection. `SAYZEN_ACCEPT_INJECTED_KEYS=1` and the trace/override hooks exist only in test builds. No test hooks ship in the standard release.

Raw timing CSV columns are event, zero-based trial, elapsed milliseconds and UTC ticks. `char` is SendInput to WM_CHAR; `paste` is the key-up timestamp to an EDIT insertion notification. Down/release rows anchor each real recording. Trace timestamps are UTC epoch milliseconds. GPU columns are UTC ticks, PDH status, cooked value and counter path. Status 0/1 is accepted; missing or invalid data stays missing. GPU utilization is the busiest engine at each sampled timestamp, not the sum of engines.

To analyze the archives, first decompress the raw gzip files into a separate directory, preserving their original basenames. Run `summarize.py`, `correction-summary.py`, `unload-summary.py`, `wake-summary.py` and `validate-baselines.py` after collection. Update their root paths first. `plot.py` additionally needs Matplotlib and creates the standalone `thread-trials.png`; it pools restored eight-thread reference phases and labels the unequal sample counts. Do not generate plots or build while collecting performance measurements.

## Audio provenance

English latency uses the first five seconds of the pre-existing synthetic `en5.wav` test input. Its voice identity was not recorded in this pass. Turkish uses seconds 36-41 of Nazif ILBEK's [Tanrı.ogg](https://commons.wikimedia.org/wiki/File:Tanr%C4%B1.ogg), recorded 2010-04-16, [CC BY-SA 2.5](https://creativecommons.org/licenses/by-sa/2.5/), trimmed and linearly downsampled to mono 16 kHz PCM. WAV hashes are in `audio-model-hashes.json`.

`non-name-source.json` records the Microsoft Hazel Desktop text synthesized only to a WAV. `wake-fixture.py` takes its first five seconds, then constructs 330 seconds of silence followed by 55 repetitions of five seconds of talk and one second of silence. Two observed utterances per repetition produce 100 completed negative checks per five-minute talk window. These are repeated synthetic negatives, not 100 independent speakers or positive-name accuracy samples. No sound is played.

Excluded setup attempts included foreground activation failures, a mislabeled idle mode, duplicate model loads and build-overlap smokes. Their observations are not mixed into these tables. The obsolete clipboard smoke used a sentinel; the session did not preserve the pre-session system clipboard. Profiles and user content were not collected.
