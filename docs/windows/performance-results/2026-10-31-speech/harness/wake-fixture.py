from pathlib import Path
import wave
r=Path('D:/dev/tools/speech-perf')
with wave.open(str(r/'non-name.wav'),'rb') as w:talk=w.readframes(80000)
talk=(talk+bytes(160000))[:160000]
with wave.open(str(r/'wake-baseline.wav'),'wb') as w:
 w.setparams((1,2,16000,0,'NONE','not compressed'));w.writeframes(bytes(32000*330)+(talk+bytes(32000))*55)
print('Wake fixture: 330s quiet, then 55 repetitions of 5s non-name speech + 1s quiet')
