from pathlib import Path
import gzip, hashlib, json, re
O=Path('D:/dev/Sayzen/docs/windows/performance-results/2026-10-31-speech')
manifest=O/'sha256.json'
d=json.loads(manifest.read_text())
(O/'.gitattributes').write_bytes(b'* text eol=lf\n*.gz -text\n*.png -text\n')
for name in ['run.ps1','Bench.cs','gpu.ps1']:
    p=O/'harness'/name
    target=p.with_name(p.name+'.original.gz')
    raw=gzip.decompress(target.read_bytes()) if target.exists() else p.read_bytes()
    if not target.exists():target.write_bytes(gzip.compress(raw,mtime=0))
    d[target.relative_to(O).as_posix()]={'rawSha256':hashlib.sha256(raw).hexdigest(),'rawBytes':len(raw)}
for p in O.rglob('*'):
    if not p.is_file() or p==manifest or p.suffix in ('.gz','.png'):continue
    raw=p.read_bytes()
    text=raw.decode('utf-16') if raw.startswith((b'\xff\xfe',b'\xfe\xff')) else raw.decode('utf-8-sig')
    text=re.sub(r'\r+\n','\n',text).replace('\r','\n')
    text='\n'.join(line.rstrip() for line in text.split('\n')).rstrip()+'\n'
    p.write_bytes(text.encode('utf-8'))
for p in O.rglob('*'):
    if p.is_file() and p!=manifest:
        d.setdefault(p.relative_to(O).as_posix(),{})['sha256']=hashlib.sha256(p.read_bytes()).hexdigest()
assert set(d)=={p.relative_to(O).as_posix() for p in O.rglob('*') if p.is_file() and p!=manifest}
manifest.write_bytes((json.dumps(d,indent=2)+'\n').encode('utf-8'))
print('Canonicalized readable exports; raw archives unchanged; manifest refreshed.')
