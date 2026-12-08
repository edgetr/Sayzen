from pathlib import Path
import shutil,json,subprocess,os,ctypes
r=Path('D:/dev/tools/clean-wake')
shutil.copytree('D:/dev/Sayzen/dist/windows/app',r/'installed',dirs_exist_ok=True)
s=Path('D:/dev/Sayzen/windows/installer/sayzen.iss').read_text().replace('AppId=Sayzen','AppId=SayzenCleanAcceptance').replace('Name: "{userprograms}\\Sayzen"','Name: "{userprograms}\\SayzenCleanAcceptance"')
(r/'test.iss').write_text(s)
iscc=Path(os.environ['LOCALAPPDATA'])/'Programs/Inno Setup 6/ISCC.exe'
with (r/'inno.log').open('w') as log:
 subprocess.run([str(iscc),'/DAppVersion=2.1.0','/DStageDir=D:/dev/Sayzen/dist/windows/app','/DOutputDir='+str(r),'/DMessagesFile=D:/dev/Sayzen/dist/windows/messages.iss',str(r/'test.iss')],stdout=log,stderr=log,check=True)
subprocess.run([str(r/'Sayzen-2.1.0-setup.exe'),'/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/DIR='+str(r/'installed'),'/LOG='+str(r/'install.log')],check=True)
# Local fault fixture only: make the plugin depend on a nonexistent loader.
p=r/'installed/ggml-vulkan.dll'; b=p.read_bytes(); assert b.count(b'vulkan-1.dll')==1
p.write_bytes(b.replace(b'vulkan-1.dll',b'absent-1.dll'))
profile=r/'profile';(profile/'Models').mkdir(parents=True,exist_ok=True)
shutil.copyfile('D:/dev/tools/speech-perf/data/Models/ggml-base.bin',profile/'Models/ggml-base.bin')
settings={'completedOnboarding':True,'schemaVersion':2,'settings':{'ui_language':'en','interaction_sounds':False,'launch_at_login':False,'pulse_minutes':0,'dictionary_from_projects':False,'commands_see_screen':False,'learn_corrections':False,'wake_word':'off','speak_replies':False,'live_words':False}}
(profile/'frontend-state.json').write_text(json.dumps(settings))
print('isolated installer completed, local missing-loader fixture prepared')
