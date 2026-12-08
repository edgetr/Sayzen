import ctypes,json,os
from pathlib import Path
k=ctypes.WinDLL('kernel32',use_last_error=True)
k.LoadLibraryExW.argtypes=[ctypes.c_wchar_p,ctypes.c_void_p,ctypes.c_uint];k.LoadLibraryExW.restype=ctypes.c_void_p
k.SetDefaultDllDirectories.argtypes=[ctypes.c_uint];k.AddDllDirectory.argtypes=[ctypes.c_wchar_p];k.AddDllDirectory.restype=ctypes.c_void_p
k.SetErrorMode(0x8003)
folder=Path('D:/dev/Sayzen/dist/windows/app')
assert k.SetDefaultDllDirectories(0x400)
assert k.AddDllDirectory(str(folder))
results={}
for name in ['ggml-base.dll','ggml-cpu-haswell.dll','ggml-vulkan.dll']:
 h=k.LoadLibraryExW(str(folder/name),None,0x400)
 results[name]={'loaded':bool(h),'error':ctypes.get_last_error() if not h else 0}
assert results['ggml-cpu-haswell.dll']['loaded']
assert not results['ggml-vulkan.dll']['loaded']
Path('D:/dev/tools/clean-wake/search-probe.json').write_text(json.dumps(results,indent=2))
print(results)
