from pathlib import Path
import subprocess,json,time,psutil,hashlib
r=Path('D:/dev/tools/clean-wake');p=psutil.Process(int((r/'pid').read_text()))
def invoke(expr):
 return json.loads(subprocess.check_output(['node',str(r/'eval.mjs'),expr],text=True))
results=[]
for i in range(3):
 invoke("window.sayzen.invoke('queued_hotkey_start',{})")
 time.sleep(5.2)
 before=sum(p.cpu_times()[:2]);started=time.perf_counter();offset=(r/'speech.csv').stat().st_size
 invoke("window.sayzen.invoke('queued_hotkey_stop',{})")
 deadline=time.monotonic()+90
 while time.monotonic()<deadline:
  trace=(r/'speech.csv').read_text()[offset:]
  if ',final-end,' in trace:break
  time.sleep(.02)
 else:raise RuntimeError('No final-end')
 after=sum(p.cpu_times()[:2]);elapsed=time.perf_counter()-started
 results.append({'run':i+1,'processCpuSeconds':after-before,'releaseThroughFinalObservedWallSeconds':elapsed,'trace':trace})
 invoke("window.sayzen.invoke('cancel_recording',{})")
 time.sleep(2)
(r/'transcription.json').write_text(json.dumps({'fixture':'en5.wav','fixtureSha256':hashlib.sha256(Path('D:/dev/tools/audio/en5.wav').read_bytes()).hexdigest(),'modelSha256':hashlib.sha256((r/'profile/Models/ggml-base.bin').read_bytes()).hexdigest(),'runs':results},indent=2))
print(json.dumps(results,indent=2))
