# Windows key-up follow-up evidence

See [the report](../../performance-speech-follow-up.md) for conditions, decisions, fixture attribution and limitations. Run names, native PID/start identities, timestamps, CPU/GPU/memory samples, thread selection, insertion counts and executable hashes are retained. Each accepted latency phase has ten insertions; percentiles are nearest rank.

- `summary.json`: every run and every dictation, resource samples summarized with the same definitions as the prior report, plus stage timings, abort acknowledgments, fallback and decoder counts.
- `*-trace.csv.gz`: native epoch-ms trace; `inference-end` duration uses Instant. `abort-fired` means the callback returned true, not a count of every false poll. A missing acknowledgment is not a zero-millisecond abort. `decode-resets` counts non-increasing token positions; on long audio a new window can also reset it.
- `*.csv.gz`: original Stopwatch/UTC fixture events and GPU Engine PDH samples. Missing/invalid GPU data is not zero.
- `*.json.gz`: original resource samples and provider-settings snapshots. Profiles remain disposable and contain no provider keys.
- `accuracy.json` and `follow-accuracy-*.txt`: exact transcripts and standalone timing for three reconstructed public Turkish clips, both retry settings, two passes each. Clip provenance and resampling are documented in the report. Word count is not a general accuracy metric.
- `hashes.json`: fixture, original audio, backend DLL, model and executable hashes; binaries and recordings remain outside git.
- `before-measured.patch.gz`: instrumentation applied to 83ce32a for the baseline.
- `candidate-measured.patch.gz`: initial policy candidate, including the later-rejected global no-retry setting and the initial CPU pause gate.
- `final-source.patch.gz`: complete source change from 83ce32a through the final policy. It includes the pause-reset correction, explicit prepare-end timestamp and narrowing of the decoder change to Vulkan small.
- `follow-*-build.txt`, `follow-tests.txt`, `follow-check.txt`: build, final unit-test and normal-release check output. Before-narrowing logs are separately named.
- `harness/`: exact scripts and C# fixture source; toolchain and scratch paths describe this laptop. The prior report's harness contains the original preflight and settings setup. The build environment and CDP state reader are included here too.

Sequence: baseline instrumentation and five phases; initial candidate build; cancellation-only CPU trial; four CPU preview-policy phases; Vulkan small retries on, small/Turbo English/Turkish retries off; silent three-clip accuracy comparison; pause-reset source verification; matched Turbo decoder controls; reject global decoder change and narrow it to Vulkan small; final-source default-policy CPU/GPU verification, final unit tests and normal release check. All builds and compiler checks finish outside accepted measurement windows. No playback, provider request, installed-profile change, release or main-branch push.

The CPU setting names True/False indicate Live words. Baseline off is a negative control because the old implementation still inferred previews. `verified` retains the rejected global no-retry behavior. `narrowed` uses final source and **no retry override**, with automatic threads (invalid thread override 0, observed eight on this PC). Matched Turbo controls use `-1` for retries on (the retained Turbo decoder) and `-0` for retries off. Preserve the exact executable hashes when comparing phases.

Rerun entry points use D:/dev/tools/speech-perf, disposable data/LOCALAPPDATA, the same owned EDIT and the source patches above. `follow-before.ps1`, `follow-after.ps1`, `follow-accuracy.ps1`, `follow-gpu-control.ps1`, `follow-tests.ps1` and `follow-default-gpu.ps1` define the phases. CPU copies omit only ggml-vulkan.dll. Model files are pinned and hash-checked; they are not included. The fixture can be compiled with the system .NET Framework C# compiler and System.Windows.Forms/System.Drawing references to Bench-v4.exe. The accepted executable hash is in each run's metadata.

Sayzen provider spend: $0.00. No speech was played through the laptop speakers.

Plain-text logs and harness files have LF line endings and stripped trailing whitespace. Raw gzip measurement files and compressed source patches preserve their exported bytes. Decompress the patches before applying them.
