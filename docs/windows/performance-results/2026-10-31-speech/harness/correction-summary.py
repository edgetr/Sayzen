from pathlib import Path
import json,csv,sys
sys.path.insert(0,'D:/dev/tools/speech-perf');from summarize import metrics,gpu
r=Path('D:/dev/tools/speech-perf');out=[]
for p in sorted(r.glob('correction-?.json')):
 d=json.loads(p.read_text(encoding='utf-8-sig'));events=list(csv.reader((r/(p.stem+'.csv')).open()));paste=int(next(x for x in events if x[0]=='paste')[3]);start=paste+3_000_000;end=paste+403_000_000
 rows=[x for x in d['rows'] if start<=x['utc']<=end];trace=list(csv.reader((r/(p.stem+'-trace.csv')).open()));ok=[x for x in trace if len(x)==3 and x[1]=='field-read-ok'];miss=[x for x in trace if len(x)==3 and x[1]=='field-read-miss']
 result={'name':p.stem,**metrics(rows),'gpu':gpu(p.stem,start,end),'successfulReads':len(ok),'misses':len(miss),'readSpanSeconds':(int(ok[-1][0])-int(ok[0][0]))/1000 if ok else None};out.append(result);print(json.dumps(result))
(r/'correction-summary.json').write_text(json.dumps(out,indent=2))
