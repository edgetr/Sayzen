from pathlib import Path
import json,csv,gzip,hashlib,shutil
R=Path('D:/dev/tools/speech-perf');O=Path('D:/dev/Sayzen/docs/windows/performance-results/2026-10-31-speech')
def fmt(v,n=2):return 'missing' if v is None else f'{v:.{n}f}'

def gpu(v):return f"{v['mean']:.2f} / {v['max']:.2f} ({v['samples']})" if v.get('valid') else 'missing'
def main():
 O.mkdir(parents=True,exist_ok=True);data=json.loads((R/'summary.json').read_text());manifest={}
 for d in data['runs']:
  name=d['name']
  for suffix in ['.json','.csv','-gpu.csv','-trace.csv','-state.json','-loaded-memory.json','-unloaded-memory.json','-unload.json']:
   p=R/(name+suffix)
   if not p.exists():continue
   b=p.read_bytes();target=O/(p.name+'.gz');z=gzip.compress(b,mtime=0);target.write_bytes(z);manifest[target.name]={'sha256':hashlib.sha256(z).hexdigest(),'rawSha256':hashlib.sha256(b).hexdigest(),'rawBytes':len(b)}
 for name in ['summary.json','correction-summary.json','unload-summary.json','wake-summary.json','hardware.json','power-status.json','baseline-hashes.json','candidate1-hashes.json','candidate2-hashes.json','global4-hashes.json','turbo4-hashes.json','final-hashes.json','non-name-source.json','audio-model-hashes.json']:
  p=R/name
  if p.exists():shutil.copyfile(p,O/name)
 scripts=['Bench.cs','run.ps1','gpu.ps1','baselines.ps1','trials.ps1','matched-idle.ps1','restored-validation.ps1','summarize.py','wake-summary.py','correction-summary.py','unload-summary.py','validate-baselines.py','wake-fixture.py','save-baseline-source.py','override.py','telemetry.py','moretrace.py']
 (O/'harness').mkdir(exist_ok=True)
 for name in scripts:shutil.copyfile(R/name,O/'harness'/name)
 for name in ['baseline-measured.patch','candidate1-measured.patch','candidate2-measured.patch','global4-measured.patch','turbo4-measured.patch','final-measured.patch']:
  p=R/name
  if p.exists():(O/(name+'.gz')).write_bytes(gzip.compress(p.read_bytes(),mtime=0))
 for src,dest in [('baseline-build.txt','baseline-build.txt'),('candidate-build.txt','candidate1-build.txt'),('instrumentation2-build.txt','candidate2-build.txt'),('candidate-tests.txt','candidate-unit-tests.txt'),('final-build.txt','final-build.txt'),('final-tests.txt','final-unit-tests.txt'),('final-check.txt','final-standard-check.txt')]:
  p=R/src
  if p.exists():
   b=p.read_bytes();s=b.decode('utf-16') if b.startswith((b'\xff\xfe',b'\xfe\xff')) else b.decode('utf-8-sig',errors='replace');(O/dest).write_text(s,encoding='utf-8')
 (O/'sha256.json').write_text(json.dumps(manifest,indent=2))
 lines=['# Per-dictation observations','','CPU is native-process time / sampled elapsed time; 100% is one logical core. GPU is sampled busiest engine per native PID; missing or invalid counters are not zero. Private/working set are MiB. Boundary sampling is about 250 ms.','','| Run / dictation | Release â€º text ms | Input p50 / p95 ms | CPU % | GPU avg / max % (n) | Private / WS MiB |','| --- | ---: | ---: | ---: | ---: | ---: |']
 for d in data['dictations']:lines.append(f"| {d['run']} / {d['trial']} | {fmt(d['text'],1)} | {fmt(d['input50'])} / {fmt(d['input95'])} | {fmt(d.get('cpu'))} | {gpu(d['gpu'])} | {fmt(d.get('privateMiB'),1)} / {fmt(d.get('workingSetMiB'),1)} |")
 (O/'dictations.md').write_text('\n'.join(lines)+'\n')
 print('Exported',len(data['runs']),'runs /',len(data['dictations']),'dictations')
if __name__=='__main__':main()
