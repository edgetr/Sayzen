param([string]$Name)
$ErrorActionPreference='Stop'
$root='D:\dev\tools\performance-round2'
$stage='D:\dev\tools\performance-next\app'
if(Get-Process Sayzen -ErrorAction SilentlyContinue){throw 'Sayzen already running'}
Copy-Item "$root\$Name.exe" "$stage\Sayzen.exe"
$env:SAYZEN_SILENT='1'
$env:SAYZEN_DATA_DIR='D:\dev\tools\performance-next\data'
$env:LOCALAPPDATA='D:\dev\tools\performance-next\local'
$env:SAYZEN_TEST_AUDIO='D:\dev\tools\performance\silence.wav'
$env:SAYZEN_ACCEPT_INJECTED_KEYS='1'
$env:SAYZEN_TEST_HOTKEY_ACTIONS="$root\$Name-actions.txt"
$env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS='--mute-audio --remote-debugging-port=9240'
$app=Start-Process "$stage\Sayzen.exe" -WindowStyle Hidden -PassThru
$app.Id | Set-Content "$root\pid"
& D:\dev\Sayzen\scripts\windows\measure.ps1 -RootProcessId $app.Id -Minutes 5 -SettleSeconds 30 -Scenario "$Name-main" -Out "$root\$Name-main.json"
Add-Type @"
using System;using System.Runtime.InteropServices;
public static class CloseMain {
[DllImport("user32.dll",CharSet=CharSet.Unicode)]public static extern IntPtr FindWindow(string cls,string title);
[DllImport("user32.dll")]public static extern bool PostMessage(IntPtr h,uint m,IntPtr w,IntPtr l);
}
"@
[void][CloseMain]::PostMessage([CloseMain]::FindWindow('SayzenMainWindow','Sayzen'),0x10,[IntPtr]::Zero,[IntPtr]::Zero)
& D:\dev\Sayzen\scripts\windows\measure.ps1 -RootProcessId $app.Id -Minutes 5 -SettleSeconds 30 -Scenario "$Name-tray" -Out "$root\$Name-tray.json"
node D:\dev\tools\performance-round2\all-show.mjs "$root\$Name-all-show.json"
if($LASTEXITCODE -ne 0){Stop-Process -Id $app.Id;throw 'Show fixture failed'}
node D:\dev\tools\performance-next\frame-map.mjs
Copy-Item D:\dev\tools\performance-next\frame-map-trace.json "$root\$Name-map.json"
if($Name -eq 'B'){ & D:\dev\tools\performance-round2\keys.ps1 }
if($app.Path -ne "$stage\Sayzen.exe"){throw 'Wrong app'}
& D:\dev\tools\performance-next\thread-names.ps1 -ThreadIds @((Get-Process -Id $app.Id).Threads.Id) | ConvertTo-Json | Set-Content "$root\$Name-thread-names.json"
Stop-Process -Id $app.Id
