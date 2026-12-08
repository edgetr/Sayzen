# Windows key-up latency and GPU model follow-up

2026-10-31 UTC (local sessions continued into 2026-11-01), LEGION_5_PRO, PR #18. Follow-up to [speech performance](performance-speech.md). Measurements and decisions below are local to this i7-11800H / RTX 3060 Laptop GPU.

## Conditions

Same file-fed 5 s English and Turkish fixtures, raw formatting, corrections enabled, disposable SAYZEN_DATA_DIR and LOCALAPPDATA, AC power, eight host threads, release speech,test-hooks build, native PID resource sampling and owned foreground EDIT harness as the earlier report. Every launch uses SAYZEN_SILENT=1, native WebView2 mute and --mute-audio. No playback, provider keys, provider requests or API spending ($0.00). Builds do not overlap accepted timing runs. Percentiles are nearest rank; n=10 means p95 is the maximum, not a confidence bound. CPU 100% is one logical core. Native private allocation and working set exclude WebView2 and do not measure VRAM.

The test-only trace retains timing/counts, never speech text, prompts or audio. Trace event timestamps are epoch milliseconds (1 ms granularity); inference duration uses Instant. Fixture release-to-insertion uses Stopwatch and the real SendInput / EDIT notification. These are message timings, not physical screen latency. Tracing overhead is included. Output counts refer to the final accepted decoder result; decoder-step/reset counts additionally include discarded decoding work.

## What causes the CPU delay

One worker serializes preview and final inference. Dropping a Tokio JoinHandle detaches its child; it does not cancel it ([Tokio source](https://docs.rs/tokio/latest/src/tokio/runtime/task/join.rs.html)). The old listener could leave its spawned preview running. Even cancellation that reaches the native worker cannot promptly preempt the measured CPU encoder: callback observations arrive roughly two seconds after key-up in affected records. Final inference itself remains near the earlier standalone example timing.

The old live_words setting only hid the words; it did not gate recognition work. Turning it off is therefore a useful negative control, rather than a way to remove preview cost in the old implementation.

| CPU English phase | Dictations with true abort acknowledgment | Acknowledgment p50 / p95 after key-up ms |
| --- | ---: | ---: |
| Original continuous previews | 5/10 | 2064 / 2401 (five acknowledgments) |
| Abort-owned preview, old cadence | 10/10 | 1766 / 2088 |
| Final CPU policy, English / Turkish | 0/10 in each | No in-flight preview to acknowledge in these fixtures |

The trace records callbacks that return true, not every false callback poll. The original five missing acknowledgments are not zero-time aborts. Queue time and final inference remain separately recorded for every dictation.

## Shipping behavior and parity

The candidate owns and aborts its preview child with the listener. On CPU it skips continuous live-word passes, and checks spoken Enter after at least 0.8 s of quiet instead of the GPU path's 0.25 s. **CPU live words do not appear while recording**, regardless of the Live words setting. The complete transcript appears after key-up. Spoken Enter remains available, with the longer pause plus CPU inference latency. A key-up during one of those pause checks can still wait for its encoder; these fixed five-second fixtures do not establish the same gain for every pause pattern. GPU Live words on keeps the existing cadence (450 ms after a completed pass); off now skips continuous previews but retains pause-based spoken Enter checks. The setting does not disable spoken Enter.

Mac behavior is unchanged: WhisperKit schedules cheap Neural Engine previews itself. This is a deliberate Windows CPU policy difference, recorded in the port checklist, with no bridge contract change. Model stays loaded and the host-thread ceiling stays eight.

## Decoder investigation

English/Turkish selected explicitly means language fallback cannot fire; all measured records confirm zero fallback events. Auto-language fallback remains unchanged. no_context was already true. whisper.cpp's default temperature_inc is 0.2, permitting up to six decode temperatures after low confidence or repetition; the tested alternative sets it to zero, as Providers.swift already does for preview decoding. The retained rule does this only on Vulkan small; base, Turbo and CPU fallback retain the original retry policy. max_len is a segment character limit, not a total decoding-work budget; no arbitrary truncation cap is added.

Sources: [vendored decoder defaults and fallback loop](../../windows/vendor/whisper-rs-sys/whisper.cpp/src/whisper.cpp), [whisper.cpp parameter definitions](https://github.com/ggml-org/whisper.cpp/blob/master/include/whisper.h), [Mac settings](../../Sources/Sayzen/Providers.swift), [Windows worker](../../windows/src/win/whisper.rs), [recorder](../../windows/src/engine/recording/mod.rs). The test-only logits callback counts steps and non-increasing token positions; a reset may also mark a new audio window, so it is interpreted with the fixed short fixture and A/B intervention, not as a universal retry counter.

## GPU recommendation

The previous [Turkish verification](island-gpu-turkish-verification.md#recorded-transcripts) contains three eight-second excerpts from one native speaker. Small severely omitted clip 3 (two words); Turbo retained most of the span, and also best preserved clip 1. This is qualitative reference matching on three clips, not a WER/CER benchmark. It does not establish accuracy for all Turkish speech.

The picker labels are small 485 MB and Large v3 Turbo 626 MB, inherited from the Mac. The actual pinned Windows files are 487,601,967 and 574,041,195 bytes (487.6 and 574.0 decimal MB): the incremental Windows download is 86.4 MB, not 141 MB. On the earlier loaded-process samples Turbo used about 1352 / 169 MiB private / working set, small 1243 / 164 MiB, a roughly 109 / 5 MiB difference. This is native process memory, not total GPU allocation. This tradeoff and the latency/accuracy results determine the recommendation independently of any decoder fix.

## Accuracy fixtures and attribution

Latency Turkish is the unchanged 36-41 s WAV from the earlier report. Additional eight-second checks reconstruct 18-26, 27-35 and 36-44 s from Nazif ILBEK's [Tanri.ogg](https://commons.wikimedia.org/wiki/File:Tanr%C4%B1.ogg), recorded 2010-04-16 under [CC BY-SA 2.5](https://creativecommons.org/licenses/by-sa/2.5/). These additional files use soundfile plus linear resampling to mono 16 kHz PCM16; they are not asserted byte-identical to the prior report's ffmpeg cuts. Clip 2 has a clipped first word; clip 3 ends mid-sentence. The [article revision](https://tr.wikipedia.org/w/index.php?title=Tanr%C4%B1&oldid=7495220) supplies the reference. No recordings are committed.

## Retained changes and rejected alternatives

| Change | Before | After / decision |
| --- | --- | --- |
| Abort the spawned preview with its listener | Detached child can keep the worker busy | Kept for lifecycle correctness. Alone, CPU English p50/p95 4226/4580 ms still has queue p95 2085 ms; not sufficient as the performance remedy. |
| Skip continuous CPU previews; preserve pause-based spoken Enter | CPU English on 4499/4961 ms; Turkish on 4048/4550 ms | Kept: candidate English 2252/2453 ms, Turkish 2364/2592 ms. Queue p95 falls to 2 ms. Longer CPU pause detection is a documented platform difference. Final source also resets the detector after resumed speech. |
| Honor Live words off for continuous GPU previews | Off hides words but runs the passes | Kept. Spoken Enter checks remain. GPU on retains its prior cadence. |
| Disable retries for Vulkan small | Small Turkish 464/2972 ms with the candidate scheduler | Kept: 367/396 ms. Final decoder work falls from up to 540 steps / 5 resets to 12 steps / 0 resets. All six model/clip outputs match across both settings and both repeats (24 runs). |
| Disable retries for every model | Matched Turbo Turkish retries on: 464/586 ms | Reverted: retries off was 509/619 ms. Restore the original policy for base, Turbo and CPU fallback. Matched Turbo English retries on/off was 498/550 versus 474/578 ms; the median/tail tradeoff also fails a uniform improvement claim. |
| Arbitrary max_len / token caps, extra repetition suppression | no_context already true | Not introduced. The observed retry cause is addressed without truncating long dictation. |
| CPU preview priority / thread caps | Earlier trials rejected | Not reintroduced. Eight host threads and loaded model retention remain. |

The final-source narrowed CPU/GPU verification below uses the default model/backend retry policy, includes the pause-reset correction and separate prepare-end timestamp. Earlier verified rows use the discarded global no-retry rule. Comparison-build results remain separately labeled rather than being presented as final-source measurements.

## Accuracy recheck and recommendation decision

Both temperature settings produced the exact same transcript on each of the three reconstructed clips, in both runs per setting, for both models: **24/24 outputs match their counterpart**. Clip 3 remains two words with small and 13 with Turbo. Against the article span, small omits nearly the entire definition; Turbo retains its substance, though its ending differs at the cut. Turbo is also better on clip 1's technical terms; small is better on the remaining span of clip 2. Word counts describe omission, not a general accuracy score. The source is one speaker and these are boundary-cut excerpts, not an independent Turkish benchmark. Full outputs and timings are in the evidence accuracy.json.

| GPU choice | Picker download label | Actual Windows download | Retained-policy English p50/p95 ms | Retained-policy Turkish p50/p95 ms | Native private / WS MiB | Clip 3 retained words |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| small | 485 MB | 487.6 MB | 428/465 | 354/419 | 1244.4/169.5 | 2 |
| large-v3-v20240930_626MB | 626 MB | 574.0 MB | 498/550 | 518/585 | 1352.2/169.2 | 13 |

**Recommend Large v3 Turbo on an available GPU; retain base on CPU.** Small is faster after the fix and saves download/memory, but the severe omission on one of three Turkish clips remains. Turbo's roughly half-second delivery and better preservation of the source justify its larger footprint for default onboarding. Small remains selectable. The choice is implemented in recommended_whisper_model, not by changing the person's existing model selection. The same provider-settings snapshots verify base for CPU and Turbo for GPU even when small is currently loaded.

The global no-retry candidate did not pass the matched Turbo control, so its all-model decode policy is rejected. Retained-policy matched Turbo is 498/550 ms English and 464/586 ms Turkish, versus the earlier report's 482-491/553-580 and 493-525/602-688 ms. The CPU scheduling change does not apply on GPU; Turbo keeps its original decoder parameters. The final narrowed-source default-policy checks below verify backend/model selection without an override.

## Final retained-policy results

All rows use automatic eight-thread selection. Final-source default-policy rows have no decoder override. English GPU small and Turbo rows use their identical retained decoder settings from the earlier controlled phases; Turkish GPU and both CPU rows below use the final narrowed binary. Full phase names and executable hashes remain in the tables and evidence.

| Model / language | Before p50/p95 ms | Final retained p50/p95 ms |
| --- | ---: | ---: |
| CPU base English | 4499/4961 | 2280/2546 |
| CPU base Turkish | 4048/4550 | 2352/2657 |
| Vulkan small Turkish | 464/2972 | 354/419 |

Vulkan small English remains 428/465 ms with the retained decoder settings; Turbo English is 498/550 ms in the matched original-retry control. Final-source default Turbo Turkish is 518/585 ms, within the earlier report's 493-525 ms median range and below its 602-688 ms tails. The rejected all-model no-retry change is not shipped. The CPU live-word policy is restricted to the CPU backend.

![Release-to-insertion p50 and p95](performance-results/2026-10-31-follow-up/latency.png)

## Validation and delivery

Final source: release speech/test-hooks build, 316 unit tests passed, and speech-only release cargo check without test-hooks passed. Earlier unit/check logs are retained separately. 25 accepted phases / 250 insertions have stable native PID/start identities and eight observed inference threads. The 24 standalone accuracy outputs are separate from insertion measurements. Sayzen provider spending: $0.00. No playback, private captures, original profile writes, installer, update publication, merge or main push.

Implementation commits: [144eb400dd814ad2555fb6cb6c5a2c2df5e91a2f](https://github.com/edgetr/Sayzen/commit/144eb400dd814ad2555fb6cb6c5a2c2df5e91a2f) and [e207308a688c1e8e628e162072fc016651a9bd97](https://github.com/edgetr/Sayzen/commit/e207308a688c1e8e628e162072fc016651a9bd97). The evidence commit follows those; its SHA is recorded in the handoff. All commits retain Mert's authorship and the requested GPT-6.1 Sol co-author.

[Evidence and rerun instructions](performance-results/2026-10-31-follow-up/README.md), [per-run and per-dictation data](performance-results/2026-10-31-follow-up/summary.json), [accuracy outputs](performance-results/2026-10-31-follow-up/accuracy.json).

## Measured runs

Every row has ten successful insertions. `True` / `False` in CPU names is the Live words setting; `cancel-only` preserves the old continuous CPU preview schedule. `retries-small-tr` restores decoder temperature retries with the candidate scheduler, isolating the decoder change. `verified` uses the pause-reset correction but still forces the discarded global no-retry policy. `narrowed` uses final source, automatic threads (invalid override 0) and no decoder override.

| Run | Text p50 / p95 ms | Native CPU % | Input p95 ms | Private / WS MiB |
| --- | ---: | ---: | ---: | ---: |
| follow-after-cpu-en-False | 2415.0 / 2493.5 | 198.7 | 4.9 | 848.9 / 393.8 |
| follow-after-cpu-en-True | 2252.0 / 2453.0 | 196.1 | 4.7 | 848.7 / 394.1 |
| follow-after-cpu-tr-False | 2321.3 / 2559.4 | 199.1 | 4.8 | 848.3 / 393.7 |
| follow-after-cpu-tr-True | 2364.1 / 2591.9 | 198.2 | 4.8 | 848.9 / 394.4 |
| follow-after-large-v3-v20240930_626MB-en | 495.9 / 573.8 | 36.9 | 15.2 | 1353.6 / 169.5 |
| follow-after-large-v3-v20240930_626MB-tr | 534.9 / 563.2 | 33.0 | 13.9 | 1352.5 / 169.3 |
| follow-after-small-en | 427.6 / 465.4 | 40.3 | 15.6 | 1241.6 / 163.2 |
| follow-after-small-tr | 367.0 / 395.6 | 38.0 | 13.7 | 1245.9 / 163.9 |
| follow-before-cpu-en-False | 4534.4 / 4999.3 | 615.5 | 4.9 | 849.2 / 394.2 |
| follow-before-cpu-en-True | 4498.6 / 4961.1 | 607.7 | 4.5 | 849.0 / 394.4 |
| follow-before-cpu-tr-False | 4360.2 / 4715.3 | 624.5 | 4.5 | 848.8 / 394.3 |
| follow-before-cpu-tr-True | 4048.4 / 4549.7 | 622.4 | 4.4 | 849.0 / 394.5 |
| follow-before-small-tr | 453.3 / 2828.7 | 51.0 | 13.8 | 1241.4 / 164.0 |
| follow-cancel-only-cpu-en | 4225.8 / 4579.8 | 605.6 | 4.5 | 848.6 / 394.0 |
| follow-control-turbo-en-0 | 474.2 / 578.0 | 37.5 | 14.6 | 1353.0 / 170.4 |
| follow-control-turbo-en-1 | 497.7 / 550.2 | 39.4 | 16.1 | 1353.6 / 169.3 |
| follow-control-turbo-tr-0 | 508.6 / 618.9 | 34.9 | 13.7 | 1350.8 / 169.5 |
| follow-control-turbo-tr-1 | 463.8 / 585.8 | 36.0 | 13.0 | 1353.6 / 169.8 |
| follow-narrowed-cpu-en | 2280.2 / 2545.8 | 197.6 | 4.4 | 849.9 / 399.3 |
| follow-narrowed-cpu-tr | 2351.6 / 2656.7 | 200.0 | 4.8 | 850.2 / 400.9 |
| follow-narrowed-large-v3-v20240930_626MB-tr | 517.8 / 585.2 | 33.7 | 13.5 | 1352.2 / 169.2 |
| follow-narrowed-small-tr | 354.3 / 418.8 | 39.7 | 13.0 | 1244.4 / 169.5 |
| follow-retries-small-tr | 464.3 / 2972.4 | 56.7 | 12.1 | 1243.5 / 164.5 |
| follow-verified-cpu-en | 2312.5 / 2616.2 | 197.4 | 4.6 | 849.6 / 394.1 |
| follow-verified-cpu-tr | 2358.6 / 2460.9 | 200.0 | 4.6 | 849.1 / 394.5 |

## Timeline breakdown

Each cell is stage p50 / p95 in ms; stage quantiles do not add up to total quantiles. Queue includes final dispatch to the worker. Insertion ends at the fixture notification, rather than the later native return after clipboard restoration. Prepare includes local snippets/vocabulary and publication of the prepared text. Raw cleanup makes no provider request. Capture includes stop/copy and dispatch to the final task.

| Run | Capture | Queue | Final inference | Prepare / publish | Raw cleanup | Insertion |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| follow-after-cpu-en-False | 3.0 / 5.0 | 1.0 / 2.0 | 2286.0 / 2361.0 | 71.0 / 82.0 | 0.0 / 8.0 | 42.6 / 57.0 |
| follow-after-cpu-en-True | 3.0 / 6.0 | 1.0 / 2.0 | 2142.0 / 2327.0 | 64.0 / 75.0 | 0.0 / 1.0 | 40.0 / 58.7 |
| follow-after-cpu-tr-False | 3.0 / 5.0 | 1.0 / 1.0 | 2203.0 / 2436.0 | 68.0 / 79.0 | 0.0 / 1.0 | 44.1 / 55.2 |
| follow-after-cpu-tr-True | 4.0 / 6.0 | 1.0 / 2.0 | 2240.0 / 2437.0 | 66.0 / 95.0 | 0.0 / 1.0 | 43.3 / 53.4 |
| follow-after-large-v3-v20240930_626MB-en | 4.0 / 5.0 | 1.0 / 64.0 | 230.0 / 237.0 | 63.0 / 73.0 | 0.0 / 1.0 | 189.9 / 245.7 |
| follow-after-large-v3-v20240930_626MB-tr | 4.0 / 6.0 | 1.0 / 1.0 | 253.0 / 263.0 | 65.0 / 69.0 | 0.0 / 1.0 | 197.7 / 241.6 |
| follow-after-small-en | 4.0 / 5.0 | 1.0 / 2.0 | 140.0 / 154.0 | 58.0 / 79.0 | 0.0 / 1.0 | 216.2 / 237.6 |
| follow-after-small-tr | 3.0 / 4.0 | 1.0 / 30.0 | 105.0 / 117.0 | 59.0 / 65.0 | 0.0 / 1.0 | 185.5 / 213.5 |
| follow-before-cpu-en-False | 4.0 / 7.0 | 2073.0 / 2309.0 | 2360.0 / 2561.0 | 65.0 / 78.0 | 0.0 / 1.0 | 43.8 / 55.2 |
| follow-before-cpu-en-True | 4.0 / 6.0 | 2005.0 / 2397.0 | 2355.0 / 2485.0 | 65.0 / 80.0 | 0.0 / 1.0 | 44.0 / 61.9 |
| follow-before-cpu-tr-False | 4.0 / 18.0 | 1839.0 / 2164.0 | 2410.0 / 2640.0 | 66.0 / 83.0 | 0.0 / 1.0 | 39.6 / 42.7 |
| follow-before-cpu-tr-True | 4.0 / 8.0 | 1533.0 / 2165.0 | 2382.0 / 2444.0 | 65.0 / 74.0 | 0.0 / 1.0 | 42.6 / 52.5 |
| follow-before-small-tr | 3.0 / 19.0 | 1.0 / 2068.0 | 180.0 / 2703.0 | 55.0 / 89.0 | 0.0 / 1.0 | 180.4 / 271.7 |
| follow-cancel-only-cpu-en | 4.0 / 15.0 | 1763.0 / 2085.0 | 2421.0 / 2530.0 | 65.0 / 85.0 | 0.0 / 1.0 | 41.8 / 55.0 |
| follow-control-turbo-en-0 | 4.0 / 6.0 | 1.0 / 1.0 | 231.0 / 236.0 | 63.0 / 79.0 | 0.0 / 1.0 | 178.0 / 259.1 |
| follow-control-turbo-en-1 | 3.0 / 8.0 | 1.0 / 94.0 | 228.0 / 234.0 | 61.0 / 71.0 | 0.0 / 1.0 | 192.1 / 241.1 |
| follow-control-turbo-tr-0 | 4.0 / 8.0 | 1.0 / 78.0 | 252.0 / 265.0 | 57.0 / 71.0 | 0.0 / 1.0 | 192.3 / 246.0 |
| follow-control-turbo-tr-1 | 4.0 / 8.0 | 1.0 / 69.0 | 248.0 / 262.0 | 59.0 / 71.0 | 0.0 / 1.0 | 140.1 / 241.9 |
| follow-narrowed-cpu-en | 3.0 / 5.0 | 1.0 / 2.0 | 2162.0 / 2441.0 | 69.0 / 82.0 | 0.0 / 1.0 | 41.8 / 62.3 |
| follow-narrowed-cpu-tr | 3.0 / 5.0 | 1.0 / 2.0 | 2239.0 / 2528.0 | 64.0 / 76.0 | 0.0 / 1.0 | 49.6 / 57.3 |
| follow-narrowed-large-v3-v20240930_626MB-tr | 5.0 / 8.0 | 1.0 / 1.0 | 251.0 / 258.0 | 62.0 / 72.0 | 0.0 / 1.0 | 204.2 / 250.7 |
| follow-narrowed-small-tr | 5.0 / 7.0 | 1.0 / 4.0 | 107.0 / 129.0 | 61.0 / 73.0 | 0.0 / 1.0 | 191.6 / 226.7 |
| follow-retries-small-tr | 3.0 / 6.0 | 1.0 / 2.0 | 260.0 / 2867.0 | 59.0 / 66.0 | 0.0 / 1.0 | 43.8 / 220.5 |
| follow-verified-cpu-en | 4.0 / 5.0 | 1.0 / 2.0 | 2183.0 / 2473.0 | 78.0 / 89.0 | 0.0 / 1.0 | 44.2 / 56.5 |
| follow-verified-cpu-tr | 3.0 / 7.0 | 1.0 / 2.0 | 2230.0 / 2346.0 | 65.0 / 85.0 | 0.0 / 1.0 | 45.9 / 65.3 |

Final-source prepare-end traces isolate the snippets/vocabulary computation: p50/p95 62.0/79.0 ms. The prepare/publish column includes those rules plus publication to the pages; this trace does not separately attribute time inside the regex-based spelling and snippet passes.

## Per-dictation decoder evidence

The full resource and timeline records are in [summary.json](performance-results/2026-10-31-follow-up/summary.json). Short final output can conceal substantial discarded decoding work. Counts below concern final passes only; previews are retained in the raw trace.

| Run / dictation | Total ms | Queue ms | Final ms | Tokens / words / characters | Decoder steps / resets | Abort after key-up ms |
| --- | ---: | ---: | ---: | --- | --- | --- |
| follow-after-small-tr / 1 | 394.6 | 30 | 116 | [12] / [5] / [25] | [12] / [0] | [33] |
| follow-after-small-tr / 2 | 372.1 | 1 | 106 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-after-small-tr / 3 | 395.6 | 1 | 110 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-after-small-tr / 4 | 363.9 | 1 | 111 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-after-small-tr / 5 | 312.0 | 2 | 103 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-after-small-tr / 6 | 370.4 | 8 | 105 | [12] / [5] / [25] | [12] / [0, 0] | [10] |
| follow-after-small-tr / 7 | 367.0 | 1 | 105 | [12] / [5] / [25] | [12] / [0] | [1] |
| follow-after-small-tr / 8 | 374.6 | 1 | 100 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-after-small-tr / 9 | 355.3 | 1 | 102 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-after-small-tr / 10 | 359.1 | 1 | 117 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-before-small-tr / 1 | 610.8 | 1 | 227 | [23] / [8] / [56] | [] / [] | [] |
| follow-before-small-tr / 2 | 2828.7 | 21 | 2703 | [5] / [3] / [11] | [] / [] | [] |
| follow-before-small-tr / 3 | 424.4 | 1 | 181 | [13] / [5] / [29] | [] / [] | [] |
| follow-before-small-tr / 4 | 453.3 | 1 | 180 | [13] / [3] / [28] | [] / [] | [] |
| follow-before-small-tr / 5 | 1117.6 | 814 | 184 | [13, 12] / [5] / [25] | [] / [] | [] |
| follow-before-small-tr / 6 | 439.6 | 1 | 162 | [9] / [4] / [19] | [] / [] | [] |
| follow-before-small-tr / 7 | 1783.2 | 132 | 1556 | [13, 35] / [5, 25] / [29, 114] | [] / [] | [] |
| follow-before-small-tr / 8 | 438.5 | 1 | 180 | [13] / [5] / [29] | [] / [] | [] |
| follow-before-small-tr / 9 | 2321.4 | 2068 | 152 | [9] / [2] / [14] | [] / [] | [] |
| follow-before-small-tr / 10 | 441.3 | 1 | 165 | [12] / [5] / [25] | [] / [] | [] |
| follow-narrowed-small-tr / 1 | 313.3 | 1 | 101 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-narrowed-small-tr / 2 | 418.8 | 1 | 129 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-narrowed-small-tr / 3 | 305.8 | 1 | 107 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-narrowed-small-tr / 4 | 389.2 | 1 | 112 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-narrowed-small-tr / 5 | 409.4 | 2 | 108 | [12] / [5] / [25] | [12] / [0] | [4] |
| follow-narrowed-small-tr / 6 | 332.4 | 1 | 104 | [12] / [5] / [25] | [12] / [0] | [5] |
| follow-narrowed-small-tr / 7 | 353.3 | 4 | 97 | [12] / [5] / [25] | [12] / [0] | [6] |
| follow-narrowed-small-tr / 8 | 371.2 | 1 | 107 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-narrowed-small-tr / 9 | 398.8 | 1 | 125 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-narrowed-small-tr / 10 | 354.3 | 1 | 97 | [12] / [5] / [25] | [12] / [0] | [] |
| follow-retries-small-tr / 1 | 455.9 | 2 | 173 | [13] / [5] / [29] | [26] / [1] | [3] |
| follow-retries-small-tr / 2 | 457.8 | 2 | 175 | [13] / [5] / [29] | [493, 25] / [2, 1] | [5] |
| follow-retries-small-tr / 3 | 1684.5 | 2 | 1588 | [26] / [11] / [71] | [258] / [2, 2] | [4] |
| follow-retries-small-tr / 4 | 451.6 | 1 | 189 | [14] / [5] / [27] | [26] / [1] | [] |
| follow-retries-small-tr / 5 | 2720.7 | 1 | 2632 | [21] / [8] / [56] | [473] / [3] | [] |
| follow-retries-small-tr / 6 | 258.5 | 2 | 153 | [10] / [5] / [22] | [22] / [1] | [4] |
| follow-retries-small-tr / 7 | 2687.2 | 1 | 2581 | [23] / [8] / [59] | [475] / [3] | [2] |
| follow-retries-small-tr / 8 | 2972.4 | 1 | 2867 | [15] / [4] / [31] | [540] / [5] | [1] |
| follow-retries-small-tr / 9 | 464.3 | 1 | 275 | [30] / [12] / [81] | [42] / [1] | [] |
| follow-retries-small-tr / 10 | 543.8 | 1 | 260 | [29] / [12] / [78] | [41] / [1] | [3] |

Language fallback count across all retained dictations: 0. Empty decoder counts in the first instrumented baseline mean unmeasured, not zero.

Foreground input tails, physical presentation, power, total process-tree memory, other PCs, microphones and spontaneous multilingual speech remain outside this claim.
