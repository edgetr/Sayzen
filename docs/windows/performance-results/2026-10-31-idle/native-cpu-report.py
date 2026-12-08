import json,datetime
r='D:/dev/tools/performance-next/'
a=json.load(open(r+'native-cpu-before.json',encoding='utf-8-sig'));b=json.load(open(r+'native-cpu-after.json',encoding='utf-8-sig'))
for x,y in zip(a,b):
 seconds=(datetime.datetime.fromisoformat(y['utc'])-datetime.datetime.fromisoformat(x['utc'])).total_seconds();delta=y['cpuMs']-x['cpuMs'];print(x['pid'],x['role'],'seconds',round(seconds,3),'cpuMs',delta,'percent',round(delta/(seconds*1000*16)*100,5));ts={t['tid']:t['cpuMs'] for t in x['threads']};print([(t['tid'],t['cpuMs']-ts[t['tid']]) for t in y['threads'] if t['tid'] in ts and t['cpuMs'] is not None and ts[t['tid']] is not None and t['cpuMs']>ts[t['tid']]])
