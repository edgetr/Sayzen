import json,statistics,math
from pathlib import Path
r=Path(r'D:/dev/tools/memory-trials');out={}
for f in sorted(r.glob('*-memory.json')):
 d=json.loads(f.read_text(encoding='utf-8-sig'));name=d['name'];trace=json.loads((r/(name+'-map.json')).read_text(encoding='utf-8-sig'));roles={e['pid']:e['name'].split('/')[-1] for e in trace if e['name'].startswith('sayzen-map:')}
 procs=json.loads((r/(name+'-processes.json')).read_text(encoding='utf-8-sig'));rows=[]
 for p in procs:
  pid=p['ProcessId'];xs=[x for x in d['rows'] if x['pid']==pid]
  if not xs:continue
  assert len({x['start'] for x in xs})==1
  cmd=p['CommandLine'];role=roles.get(pid,'Sayzen' if pid==d['rootPid'] else 'GPU' if '--type=gpu-process' in cmd else 'network' if 'NetworkService' in cmd else 'crashpad' if 'crashpad-handler' in cmd else 'browser' if '--type=' not in cmd else 'utility')
  rows.append(dict(pid=pid,role=role,samples=len(xs),duration=xs[-1]['seconds']-xs[0]['seconds'],privateMiB=statistics.mean(x['private'] for x in xs)/2**20,workingSetMiB=statistics.mean(x['workingSet'] for x in xs)/2**20,cpuPercent=100*(xs[-1]['cpuSeconds']-xs[0]['cpuSeconds'])/(xs[-1]['seconds']-xs[0]['seconds'])))
 v=dict(duration=d['duration'],exeHash=d['exeHash'],processes=rows,privateMiB=sum(x['privateMiB'] for x in rows),workingSetMiB=sum(x['workingSetMiB'] for x in rows),cpuPercent=sum(x['cpuPercent'] for x in rows))
 sf=r/(name+'-show.json')
 if not sf.exists(): sf=r/(name+'-show.json.failure.json')
 if sf.exists():
  show=json.loads(sf.read_text());lat={}
  for k in ['pill','island','toast','noticeRepeats','approvalRepeats']:
   xs=show['rows'].get(k,[])
   lat[k]=dict(first=xs[0],medianRepeat=statistics.median(xs[1:]),p95Repeat=sorted(xs[1:])[math.ceil(.95*(len(xs)-1))-1],maxRepeat=max(xs[1:])) if len(xs)>1 else None
  v['latency']=lat
 out[name]=v
(r/'summary.json').write_text(json.dumps(out,indent=2))
lines=['# Process memory and show latency evidence','','Each cell is mean private MiB / working-set MiB / CPU percent (one logical core = 100%). Samples are Get-Process properties by PID; CPU uses TotalProcessorTime deltas.','']
for name,v in out.items():
 lines += ['## '+name,'',f"Duration {v['duration']:.1f} seconds. Executable SHA-256 `{v['exeHash']}`.",'','| Process | PID | Samples | Private MiB | WS MiB | CPU % |','| --- | ---: | ---: | ---: | ---: | ---: |']
 for p in v['processes']:lines.append(f"| {p['role']} | {p['pid']} | {p['samples']} | {p['privateMiB']:.2f} | {p['workingSetMiB']:.2f} | {p['cpuPercent']:.3f} |")
 lines += [f"| Total | | | {v['privateMiB']:.2f} | {v['workingSetMiB']:.2f} | {v['cpuPercent']:.3f} |",'','| Show | First ms | Repeat median ms | Repeat p95 ms | Repeat max ms |','| --- | ---: | ---: | ---: | ---: |']
 for k,p in v.get('latency',{}).items():
  if p:lines.append(f"| {k} | {p['first']:.1f} | {p['medianRepeat']:.1f} | {p['p95Repeat']:.1f} | {p['maxRepeat']:.1f} |")
  else:lines.append(f'| {k} | Failed / unavailable | | | |')
 lines+=['']
(r/'tables.md').write_text('\n'.join(lines))
print([(k,round(v['privateMiB'],1),round(v['workingSetMiB'],1)) for k,v in out.items()])
