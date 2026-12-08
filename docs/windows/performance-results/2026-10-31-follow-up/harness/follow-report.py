from pathlib import Path
import json,statistics,math
R=Path('D:/dev/tools/speech-perf');P=Path('D:/dev/Sayzen/docs/windows/performance-speech-follow-up.md')
d=json.loads((R/'follow-summary.json').read_text());rows=d['runs'];records=d['dictations']
def q(a,p):
 a=sorted(a);return a[max(0,math.ceil(len(a)*p)-1)] if a else None
def f(v):return 'missing' if v is None else f'{v:.1f}'
s=['## Measured runs','','Every row has ten successful insertions. `True` / `False` in CPU names is the Live words setting; `cancel-only` preserves the old continuous CPU preview schedule. `retries-small-tr` restores decoder temperature retries with the candidate scheduler, isolating the decoder change. `verified` uses the pause-reset correction but still forces the discarded global no-retry policy. `narrowed` uses final source, automatic threads (invalid override 0) and no decoder override.','','| Run | Text p50 / p95 ms | Native CPU % | Input p95 ms | Private / WS MiB |','| --- | ---: | ---: | ---: | ---: |']
for x in rows:s.append(f"| {x['name']} | {f(x['text50'])} / {f(x['text95'])} | {f(x['cpu'])} | {f(x['input95'])} | {f(x['privateMiB'])} / {f(x['workingSetMiB'])} |")
s+=['','## Timeline breakdown','','Each cell is stage p50 / p95 in ms; stage quantiles do not add up to total quantiles. Queue includes final dispatch to the worker. Insertion ends at the fixture notification, rather than the later native return after clipboard restoration. Prepare includes local snippets/vocabulary and publication of the prepared text. Raw cleanup makes no provider request. Capture includes stop/copy and dispatch to the final task.','','| Run | Capture | Queue | Final inference | Prepare / publish | Raw cleanup | Insertion |','| --- | ---: | ---: | ---: | ---: | ---: | ---: |']
for x in rows:
 a=[r for r in records if r['run']==x['name']]
 cells=[f"{f(q([r['stages'][k] for r in a],.5))} / {f(q([r['stages'][k] for r in a],.95))}" for k in ['capture','queue','inference','prepare','cleanup','insertion']]
 s.append('| '+x['name']+' | '+' | '.join(cells)+' |')
known=[r['stages']['rules'] for r in records if r['stages'].get('rules') is not None]
if known: s+=['',f'Final-source prepare-end traces isolate the snippets/vocabulary computation: p50/p95 {f(q(known,.5))}/{f(q(known,.95))} ms. The prepare/publish column includes those rules plus publication to the pages; this trace does not separately attribute time inside the regex-based spelling and snippet passes.']
s+=['','## Per-dictation decoder evidence','','The full resource and timeline records are in [summary.json](performance-results/2026-10-31-follow-up/summary.json). Short final output can conceal substantial discarded decoding work. Counts below concern final passes only; previews are retained in the raw trace.','','| Run / dictation | Total ms | Queue ms | Final ms | Tokens / words / characters | Decoder steps / resets | Abort after key-up ms |','| --- | ---: | ---: | ---: | --- | --- | --- |']
for r in records:
 if 'small-tr' not in r['run'] and 'small-tr' not in r['run'].replace('small-tr','small-tr'):continue
 s.append(f"| {r['run']} / {r['trial']} | {f(r['text'])} | {r['stages']['queue']} | {r['stages']['inference']} | {r['tokens']} / {r['words']} / {r['chars']} | {r['steps']} / {r['resets']} | {r['abort_after_up']} |")
s+=['','Language fallback count across all retained dictations: '+str(sum(r['fallback'] for r in records))+'. Empty decoder counts in the first instrumented baseline mean unmeasured, not zero.','','Foreground input tails, physical presentation, power, total process-tree memory, other PCs, microphones and spontaneous multilingual speech remain outside this claim.']
base=P.read_text(encoding='utf-8').split('## Measured runs')[0];P.write_text(base+'\n'.join(s)+'\n',encoding='utf-8')
