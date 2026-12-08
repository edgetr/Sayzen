$ErrorActionPreference='Stop'
$root='D:/dev/tools/clean-wake'
$app=Get-Process -Id ([int](Get-Content "$root/pid"))
function MeasureState([string]$name) {
  $name | Set-Content "$root/state.txt"
  & D:/dev/Sayzen/scripts/windows/measure.ps1 -RootProcessId $app.Id -Minutes 5 -SettleSeconds 30 -Scenario $name -Out "$root/$name.json"
  $d=Get-Content "$root/$name.json" -Raw|ConvertFrom-Json
  $tids=@($d.samples|ForEach-Object {$_.processes}|ForEach-Object {$_.threads}|ForEach-Object {$_.tid}|Sort-Object -Unique)
  & D:/dev/tools/performance-next/thread-names.ps1 -ThreadIds $tids | ConvertTo-Json | Set-Content "$root/$name-thread-names.json"
}
MeasureState 'main'
Add-Type @'
using System;using System.Runtime.InteropServices;
public static class CloseTest {
[DllImport("user32.dll",CharSet=CharSet.Unicode)]public static extern IntPtr FindWindow(string cls,string title);
[DllImport("user32.dll")]public static extern uint GetWindowThreadProcessId(IntPtr h,out uint p);
[DllImport("user32.dll")]public static extern bool PostMessage(IntPtr h,uint m,IntPtr w,IntPtr l);
}
'@
$h=[CloseTest]::FindWindow('SayzenMainWindow','Sayzen');[uint32]$owner=0
[void][CloseTest]::GetWindowThreadProcessId($h,[ref]$owner)
if($owner -ne $app.Id){throw 'Wrong HWND owner'}
[void][CloseTest]::PostMessage($h,0x10,[IntPtr]::Zero,[IntPtr]::Zero)
MeasureState 'tray'
Copy-Item "$root/ggml-base.bin" "$root/profile/Models/ggml-base.bin"

node "$root/eval.mjs" "window.sayzen.invoke('sayzen_load_whisper',{model:'base'})" | Set-Content "$root/model-load.json"
Start-Sleep -Seconds 15
node "$root/eval.mjs" "window.sayzen.invoke('sayzen_get_provider_settings',{})" | Set-Content "$root/model-state.json"
Get-Process -Id $app.Id -Module | Select-Object ModuleName,FileName | ConvertTo-Json | Set-Content "$root/modules.json"
MeasureState 'model-loaded-tray'
node "$root/eval.mjs" "window.sayzen.invoke('update_settings_intent',{intent:{type:'set_wake_word',mode:'always'}})" | Set-Content "$root/wake-setting.json"
MeasureState 'wake-silence-tray'
node "$root/eval.mjs" "window.sayzen.invoke('update_settings_intent',{intent:{type:'set_wake_word',mode:'off'}})" | Set-Content "$root/wake-off.json"
'done' | Set-Content "$root/state.txt"
