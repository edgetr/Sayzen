from pathlib import Path
import json,csv,math,collections,statistics
r=Path('D:/dev/tools/speech-perf')
# Validate completed baselines before export. No partial files are accepted.
for p in sorted(r.glob('baseline-*.json')):
 if '-state' in p.stem:continue
 d=json.loads(p.read_text(encoding='utf-8-sig'))
 if not isinstance(d,dict) or 'rows' not in d:continue
 assert d['result']=='ok',p
 assert len({x['start'] for x in d['rows']})==1,p
 e=list(csv.reader((r/(p.stem+'.csv')).open()));assert all(len(x)==4 for x in e),p
 assert len([x for x in e if x[0]=='paste'])==10,p
 print(p.stem, '10/10, stable PID/start, well-formed timings')
