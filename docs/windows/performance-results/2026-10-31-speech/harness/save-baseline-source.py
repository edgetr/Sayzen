import subprocess,pathlib,difflib,hashlib,json
root=pathlib.Path('D:/dev/tools/speech-perf/baseline-source');root.mkdir(exist_ok=True)
files=['windows/src/win/speech.rs','windows/src/win/platform.rs']
for f in files:
 p=root/f;p.parent.mkdir(parents=True,exist_ok=True);p.write_bytes(subprocess.check_output(['git','show','HEAD:'+f]))
for script in ['override.py','telemetry.py','moretrace.py']:
 s=(root.parent/script).read_text().replace('D:/dev/Sayzen',str(root).replace('\\','/'));exec(compile(s,script,'exec'))
patch=''
for f in files:
 old=subprocess.check_output(['git','show','HEAD:'+f]).decode();new=(root/f).read_text();patch+=''.join(difflib.unified_diff(old.splitlines(True),new.splitlines(True),fromfile='a/'+f,tofile='b/'+f))
(root.parent/'baseline-measured.patch').write_text(patch)
print('Measured baseline patch retained:',len(patch))
