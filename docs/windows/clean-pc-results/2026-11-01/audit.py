import re,json,hashlib
from pathlib import Path
r=Path('D:/dev/tools/clean-wake');dist=Path('D:/dev/Sayzen/dist/windows');stage=dist/'app'
out=[]
for report in sorted(dist.glob('*.imports.txt')):
 name=report.name.removesuffix('.imports.txt');binary=stage/name
 if name=='installer':binary=dist/'Sayzen-2.1.0-setup.exe'
 if not binary.exists():continue
 imports=[]
 delay=False
 for line in report.read_text().splitlines():
  if 'delay load dependencies' in line:delay=True
  match=re.fullmatch(r'\s+([\w.\-]+\.dll)\s*',line,re.I)
  if not match:continue
  n=match[1]
  n=n.lower();shipped=any(p.name.lower()==n for p in stage.glob('*.dll'))
  category='shipped' if shipped else 'optional Vulkan driver loader' if n=='vulkan-1.dll' else 'Windows API set' if n.startswith(('api-ms-win-','ext-ms-win-')) else 'Windows system' if (Path('C:/Windows/System32')/n).exists() else 'UNRESOLVED'
  imports.append({'name':n,'linkage':'delay import' if delay else 'PE import','category':category,'flagged':bool(re.match(r'(vcruntime|msvcp|msvcr|api-ms-win-crt-|ucrtbase|vulkan|nvcuda)',n))})
 out.append({'binary':binary.name,'sha256':hashlib.sha256(binary.read_bytes()).hexdigest(),'imports':imports})
(r/'imports.json').write_text(json.dumps(out,indent=2));print(json.dumps(out,indent=2))
