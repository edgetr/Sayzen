param([string]$Name,[string]$Policy='0',[switch]$Tray)
$ErrorActionPreference='Stop'
$root='D:\dev\tools\memory-trials'
$stage='D:\dev\tools\performance-next\app'
if(Get-Process Sayzen -ErrorAction SilentlyContinue){throw 'Sayzen already running'}
Copy-Item "$root\trial.exe" "$stage\Sayzen.exe"
$env:SAYZEN_SILENT='1';$env:SAYZEN_DATA_DIR='D:\dev\tools\performance-next\data';$env:LOCALAPPDATA='D:\dev\tools\performance-next\local';$env:SAYZEN_TEST_AUDIO='D:\dev\tools\performance\silence.wav';$env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS='--mute-audio --remote-debugging-port=9240';$env:SAYZEN_TEST_CONTROLLER_VISIBILITY=$Policy;$env:SAYZEN_TEST_MEMORY_POLICY=$Policy
$app=Start-Process "$stage\Sayzen.exe" -WindowStyle Hidden -PassThru
$app.Id | Set-Content "$root\pid"
try {
Start-Sleep -Seconds 15
if($Tray){
Add-Type @"
using System;using System.Runtime.InteropServices;public static class CloseMain{[DllImport("user32.dll",CharSet=CharSet.Unicode)]public static extern IntPtr FindWindow(string c,string t);[DllImport("user32.dll")]public static extern bool PostMessage(IntPtr h,uint m,IntPtr w,IntPtr l);}
"@
[void][CloseMain]::PostMessage([CloseMain]::FindWindow('SayzenMainWindow','Sayzen'),0x10,[IntPtr]::Zero,[IntPtr]::Zero)
}
node D:\dev\tools\memory-trials\correctness.mjs "$root\$Name-correctness.json" *> "$root\$Name-correctness.log"
if($LASTEXITCODE -ne 0){Write-Output 'Show fixture failed; evidence retained'}
}finally{if($app.Path -ne "$stage\Sayzen.exe"){throw 'Wrong app'};Stop-Process -Id $app.Id;Start-Sleep -Seconds 3}
