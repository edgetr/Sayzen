from pathlib import Path
import json,csv,sys
sys.path.insert(0,'D:/dev/tools/speech-perf');from summarize import metrics,gpu
r=Path('D:/dev/tools/speech-perf');epoch=621355968000000000;out=[]
for p in sorted(r.glob('wake-final-?.json')):
 d=json.loads(p.read_text(encoding='utf-8-sig'));name=p.stem;trace=[]
 for x in csv.reader((r/(name+'-trace.csv')).open()):
  if len(x)==3 and x[0].isdigit():trace.append((int(x[0]),x[1],int(x[2])))
 opens=[x for x in trace if x[1]=='wav-open'];assert len(opens)==1,(name,opens)
 anchor=opens[0][0];episodes=[]
 for i,x in enumerate(trace):
  if x[1]=='wake-eligible':
   later=trace[i+1:];match=next((v for v in later if v[1] in ['wake-hit','wake-miss','wake-eligible']),None)
   episodes.append((x,match if match and match[1]!='wake-eligible' else None))
 for phase,lo,hi in [('silence',30,330),('talk',330,630)]:
  low=anchor+lo*1000;high=anchor+hi*1000;start=epoch+low*10000;end=epoch+high*10000;rows=[x for x in d['rows'] if start<=x['utc']<=end];assert len(rows)>100
  checks=[e for e in episodes if low<=e[0][0]<high];result={'run':name,'phase':phase,**metrics(rows),'gpu':gpu(name,start,end),'eligible':len(checks),'hits':sum(e[1] is not None and e[1][1]=='wake-hit' for e in checks),'misses':sum(e[1] is not None and e[1][1]=='wake-miss' for e in checks),'incomplete':sum(e[1] is None for e in checks),'inferences':sum(low<=x[0]<high and x[1]=='inference-start' for x in trace),'osWakeups':None};out.append(result);print(json.dumps(result))
(r/'wake-summary.json').write_text(json.dumps(out,indent=2))
