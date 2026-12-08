import json,hashlib,gzip,pathlib,statistics,math,collections
root=pathlib.Path(r'D:\dev\tools\performance-next');out=pathlib.Path(r'D:\dev\Sayzen\docs\windows\performance-results\2026-10-31-idle');out.mkdir(parents=True,exist_ok=True)
keys=['cpuPercent','workingSetBytes','privateBytes','contextSwitchesPerSecond','gpuEngineSumPercent','dedicatedGpuBytes']
def stats(v):
 v=sorted(v)
 return dict(validSamples=len(v),average=statistics.mean(v) if v else None,p95=v[math.ceil(.95*len(v))-1] if v else None,maximum=max(v) if v else None)
mapping={}
for trace in ['candidate-frame-map-trace.json','confirmation-frame-map-trace.json']:
 if (root/trace).exists():
  for e in json.loads((root/trace).read_text()):
   if e['name'].startswith('sayzen-map:'):mapping[e['pid']]=e['name'].removeprefix('sayzen-map:')
primary={'baseline-main-3','baseline-main-4','baseline-tray-2','baseline-tray-3','candidate-main-1','candidate-main-2','candidate-tray-1','candidate-tray-2'}
results=[]
for f in sorted(root.glob('*.json')):
 if not (f.name.startswith('baseline-') or f.name.startswith('candidate-')) or not '-main-' in f.name and not '-tray-' in f.name or 'progress' in f.name:continue
 raw=f.read_bytes();d=json.loads(raw.decode('utf-8-sig'));dest=out/(f.name+'.gz')
 with gzip.GzipFile(str(dest),'wb',mtime=0) as g:g.write(raw)
 valid=[s for s in d['samples'] if s['countersValid']]
 def complete(s):return s.get('contextSwitchesComplete',sum(p['rejectedThreads'] for p in s['processes'])==0)
 summary={k:stats([s[k] for s in valid if k!='contextSwitchesPerSecond' or complete(s)]) for k in keys}
 processes=[]
 for p in sorted(d['processInventory'],key=lambda p:p['pid']):
  metrics={k:stats([v[k] for s in valid if k!='contextSwitchesPerSecond' or complete(s) for v in s['processes'] if v['pid']==p['pid']]) for k in keys}
  threads=collections.defaultdict(list)
  for s in valid:
   for v in s['processes']:
    if v['pid']==p['pid']:
     for t in v['threads']:threads[t['tid']].append(t['switchesPerSecond'])
  top=sorted([dict(tid=t,averageSwitchesPerSecond=statistics.mean(v),observations=len(v)) for t,v in threads.items()],key=lambda t:t['averageSwitchesPerSecond'],reverse=True)[:8]
  processes.append(dict(pid=p['pid'],parentPid=p['parentPid'],role=p['role'],page=mapping.get(p['pid']),summary=metrics,topThreads=top))
 results.append(dict(scenario=d['scenario'],primaryComparison=d['scenario'] in primary,raw=dest.name,rawSha256=hashlib.sha256(raw).hexdigest(),executableSha256=d['sha256'],harnessSha256=d.get('harnessSha256'),elapsedSeconds=d['elapsedSeconds'],sampleCount=d['sampleCount'],validSamples=len(valid),counterErrors=len(d['counterErrors']),contextCoverage='first+second owned thread coverage' if 'processSummary' in d else 'matched second-sample identities only; disappeared-thread coverage not retained',summary=summary,processes=processes,powerStates=sorted(set((s['ac'],s['batterySaver'],s['effectivePowerMode']) for s in d['samples']))))
(out/'summary.json').write_text(json.dumps(dict(note='Context-switch summaries omit incomplete intervals. Early main runs and tray-1 lack disappeared-thread coverage and remain qualified. Working set is summed, not unique physical memory. No model was loaded; wake word off.',runs=results),indent=2)+'\n')
for d in results:
 print(d['scenario'],round(d['elapsedSeconds'],1),d['sampleCount'],d['validSamples'],*[round(d['summary'][k]['average']/(1048576 if 'Bytes' in k else 1),3) if d['summary'][k]['average'] is not None else None for k in keys], 'ctxN',d['summary']['contextSwitchesPerSecond']['validSamples'])
