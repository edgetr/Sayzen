from pathlib import Path
import json,csv
r=Path('D:/dev/tools/speech-perf');out=[]
for p in sorted(r.glob('unload-*-B-loaded-memory.json')):
 name=p.name[:-len('-loaded-memory.json')];a=json.loads(p.read_text(encoding='utf-8-sig'));b=json.loads((r/(name+'-unloaded-memory.json')).read_text(encoding='utf-8-sig'));tr=list(csv.reader((r/(name+'-trace.csv')).open()));loads=[int(x[0]) for x in tr if len(x)==3 and x[1]=='model-load'];first=next((int(x[0]) for x in tr if len(x)==3 and x[1]=='inference-start' and int(x[0])>=loads[-1]),None)
 item={'name':name,'loadedPrivateMiB':a['private']/2**20,'unloadedPrivateMiB':b['private']/2**20,'savedPrivateMiB':(a['private']-b['private'])/2**20,'loadedWorkingSetMiB':a['ws']/2**20,'unloadedWorkingSetMiB':b['ws']/2**20,'reloadToFirstASRMs':first-loads[-1] if first else None};out.append(item);print(json.dumps(item))
(r/'unload-summary.json').write_text(json.dumps(out,indent=2))
