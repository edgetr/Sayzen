import os,subprocess,json,sys

from pathlib import Path

from pycaw.pycaw import AudioUtilities

r=Path('D:/dev/tools/clean-wake');v=AudioUtilities.GetSpeakers().EndpointVolume



if not (r/'output-before.json').exists(): (r/'output-before.json').write_text(json.dumps({'mute':v.GetMute(),'volume':v.GetMasterVolumeLevelScalar()}))

v.SetMute(1,None)

env=os.environ.copy();env.update(SAYZEN_SILENT='1',SAYZEN_DATA_DIR=str(r/'profile'),LOCALAPPDATA=str(r/'local'),SAYZEN_TEST_AUDIO=os.environ.get('SAYZEN_ACCEPTANCE_WAV','D:/dev/tools/performance/silence.wav'),SAYZEN_TEST_SPEECH_TRACE=str(r/'speech.csv'),WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS='--mute-audio --remote-debugging-port=19339 --remote-debugging-address=127.0.0.1')

(r/'local').mkdir(exist_ok=True)

with (r/'app.log').open('w') as log:

 p=subprocess.Popen([str(r/'installed/Sayzen.exe')],env=env,stdout=log,stderr=log,creationflags=0x08000000)

(r/'pid').write_text(str(p.pid));print(p.pid)
