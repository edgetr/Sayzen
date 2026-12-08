import json,psutil
from pathlib import Path
r=Path('D:/dev/tools/clean-wake');p=psutil.Process(int((r/'pid').read_text()))
assert Path(p.exe()).resolve()==(r/'installed/Sayzen.exe').resolve()
for c in p.children(recursive=True):
 try:c.terminate()
 except psutil.NoSuchProcess:pass
p.terminate();p.wait(10)
f=r/'profile/frontend-state.json';s=json.loads(f.read_text());s.setdefault('preferences',{})['autoPaste']=False;s['settings']['mute_background']=False;s['settings']['wake_word']='off';f.write_text(json.dumps(s))
assert json.loads(f.read_text())['preferences']['autoPaste'] is False
print('Disabled autoPaste and background volume changes in disposable profile')
