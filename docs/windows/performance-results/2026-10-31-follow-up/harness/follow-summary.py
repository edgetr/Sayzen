from pathlib import Path
import json,csv,math,statistics,sys,runpy
R=Path('D:/dev/tools/speech-perf');sys.path.insert(0,str(R))
from summarize import run,q
runs=[];records=[]
for p in sorted(R.glob('follow-*.json')):
 if '-state' in p.stem:continue
 try:d=json.loads(p.read_text(encoding='utf-8-sig'))
 except:continue
 if 'rows' not in d:continue
 s,per=run(p);runs.append(s)
 ev=list(csv.reader(p.with_suffix('.csv').open()));tr=[(int(a),b,int(c)) for a,b,c in csv.reader((R/(p.stem+'-trace.csv')).open())]
 for x in per:
  trial=str(x['trial']-1);events=[a for a in ev if a[1]==trial]
  release=next((int(a[3])-621355968000000000)/10000 for a in events if a[0]=='release')
  paste=next((int(a[3])-621355968000000000)/10000 for a in events if a[0]=='paste')
  ts=[a for a in tr if release-2<=a[0]<=paste+20]
  def first(n,after=release-2):return next((a for a,b,c in ts if b==n and a>=after),None)
  key=first('key-up');final=first('final-start');end=first('final-end');infer=first('inference-start',final)
  stages={'capture':final-key,'queue':infer-final,'inference':end-infer,'prepare':first('cleanup-start')-first('prepare-start'),'cleanup':first('cleanup-end')-first('cleanup-start'),'insertion':paste-first('insertion-start')}
  stages['rules'] = first('prepare-end')-first('prepare-start') if first('prepare-end') is not None else None
  count=lambda n:[c for a,b,c in ts if b==n and infer<=a<=end]
  x.update(stages=stages,abort_after_up=[a-key for a,b,c in ts if b=='abort-fired'],fallback=sum(b=='language-fallback' for a,b,c in ts),tokens=count('output-tokens'),chars=count('output-chars'),words=count('output-words'),steps=count('decode-steps'),resets=count('decode-resets'))
  records.append(x)
(R/'follow-summary.json').write_text(json.dumps(dict(runs=runs,dictations=records),indent=2))
for s in runs:
 a=[x for x in records if x['run']==s['name']]
 print(s['name'],s['n'],round(s['text50']),round(s['text95']), 'queue',q([x['stages']['queue'] for x in a],.5),q([x['stages']['queue'] for x in a],.95),'infer',q([x['stages']['inference'] for x in a],.5),q([x['stages']['inference'] for x in a],.95))
