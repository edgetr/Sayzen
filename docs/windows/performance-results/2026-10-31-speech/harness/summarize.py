from pathlib import Path
import json,csv,math,statistics,collections,gzip,hashlib
ROOT=Path('D:/dev/tools/speech-perf')
def q(a,p):
 a=sorted(a);return a[max(0,math.ceil(len(a)*p)-1)] if a else None
def gpu(name,start,end):
 p=ROOT/(name+'-gpu.csv');a=[]
 if p.exists():
  for x in csv.reader(p.open()):
   if len(x)==4 and x[0].isdigit() and start<=int(x[0])<=end:a.append(x)
 if not a or any(x[1] not in ('0','1') for x in a):return {'valid':False,'samples':0}
 groups=collections.defaultdict(list)
 for x in a:groups[x[0]].append(float(x[2]))
 values=[max(v) for v in groups.values()]
 return {'valid':True,'samples':len(values),'mean':statistics.mean(values),'p95':q(values,.95),'max':max(values)}
def metrics(rows):
 if len(rows)<2:return {}
 return {'seconds':rows[-1]['seconds']-rows[0]['seconds'],'cpu':100*(rows[-1]['cpu']-rows[0]['cpu'])/(rows[-1]['seconds']-rows[0]['seconds']),'privateMiB':statistics.mean(x['private'] for x in rows)/2**20,'workingSetMiB':statistics.mean(x['ws'] for x in rows)/2**20}
def run(p):
 d=json.loads(p.read_text(encoding='utf-8-sig'));rows=d['rows'];assert len({x['start'] for x in rows})==1
 ev=list(csv.reader((ROOT/(p.stem+'.csv')).open())) if (ROOT/(p.stem+'.csv')).exists() else []
 assert all(len(x)==4 for x in ev),p
 trace=list(csv.reader((ROOT/(p.stem+'-trace.csv')).open())) if (ROOT/(p.stem+'-trace.csv')).exists() else [];observed=sorted({int(x[2]) for x in trace if len(x)==3 and x[1]=='inference-start' and x[2].isdigit()});text=[float(x[2]) for x in ev if x[0]=='paste'];char=[float(x[2]) for x in ev if x[0]=='char'];result={'name':p.stem,'model':d['model'],'backend':d['backend'],'language':d['language'],'threads':observed[0] if len(observed)==1 else d['threads'],'override':d['threads'],'observedThreads':observed,'n':len(text),'text50':q(text,.5),'text95':q(text,.95),'input50':q(char,.5),'input95':q(char,.95),'inputMax':max(char) if char else None,'inputN':len(char),**metrics(rows),'gpu':gpu(p.stem,rows[0]['utc'],rows[-1]['utc']),'exeHash':d['exeHash'],'result':d['result']}
 per=[]
 for trial in sorted({x[1] for x in ev if x[0]=='paste'},key=int):
  subset=[x for x in ev if x[1]==trial];starts=[x for x in subset if x[0]=='down'];ends=[x for x in subset if x[0]=='paste']
  if not starts:continue
  start,end=int(starts[0][3]),int(ends[0][3]);r=[x for x in rows if start<=x['utc']<=end];c=[float(x[2]) for x in subset if x[0]=='char'];per.append({'run':p.stem,'trial':int(trial)+1,'text':float(ends[0][2]),'input50':q(c,.5),'input95':q(c,.95),**metrics(r),'gpu':gpu(p.stem,start,end)})
 return result,per
if __name__=='__main__':
 summary=[];per=[]
 for p in sorted(ROOT.glob('*.json')):
  if not p.stem.startswith(('baseline-','threads-','preview-','idle-corrected-','correction-','unload-','wake-final-','final-')):continue
  d=json.loads(p.read_text(encoding='utf-8-sig'))
  if not isinstance(d,dict) or 'rows' not in d:continue
  s,t=run(p);summary.append(s);per+=t
 (ROOT/'summary.json').write_text(json.dumps({'runs':summary,'dictations':per},indent=2))
 print('runs',len(summary),'dictations',len(per))
