from pathlib import Path
import subprocess,hashlib,json,winreg
r=Path('D:/dev/tools/clean-wake');stage=Path('D:/dev/Sayzen/dist/windows/app');fresh=r/'fresh-installed'
assert not fresh.exists(),'Fresh target must be absent'
subprocess.run([str(r/'installed/unins000.exe'),'/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/LOG='+str(r/'uninstall-first.log')],check=True)
subprocess.run([str(r/'Sayzen-2.1.0-setup.exe'),'/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/DIR='+str(fresh),'/LOG='+str(r/'install-fresh.log')],check=True)
manifest=[]
for f in sorted(stage.rglob('*')):
 if not f.is_file():continue
 rel=f.relative_to(stage);target=fresh/rel
 expected=hashlib.sha256(f.read_bytes()).hexdigest();actual=hashlib.sha256(target.read_bytes()).hexdigest()
 assert expected==actual,str(rel)
 manifest.append({'file':str(rel),'sha256':actual})
(r/'fresh-install.json').write_text(json.dumps({'emptyTarget':True,'filesMatch':manifest},indent=2))
subprocess.run([str(fresh/'unins000.exe'),'/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/LOG='+str(r/'uninstall-fresh.log')],check=True)
assert not (fresh/'Sayzen.exe').exists()
try:
 key=winreg.OpenKey(winreg.HKEY_CURRENT_USER,r'Software\Microsoft\Windows\CurrentVersion\Uninstall\SayzenCleanAcceptance_is1')
except FileNotFoundError:pass
else:raise RuntimeError('Acceptance uninstall registration remains')
assert not (Path.home()/'AppData/Roaming/Microsoft/Windows/Start Menu/Programs/SayzenCleanAcceptance.lnk').exists()
print('Empty-directory install matches every staged payload file; silent uninstall passed')
