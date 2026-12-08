$ErrorActionPreference='Stop'
$root='D:\dev\tools\performance-round2'
$stage='D:\dev\tools\performance-next\app'
if(Get-Process Sayzen -ErrorAction SilentlyContinue){throw 'App running'}
Copy-Item "$root\B.exe" "$stage\Sayzen.exe"
$env:SAYZEN_SILENT='1';$env:SAYZEN_DATA_DIR='D:\dev\tools\performance-next\data';$env:LOCALAPPDATA='D:\dev\tools\performance-next\local';$env:SAYZEN_TEST_AUDIO='D:\dev\tools\performance\silence.wav';$env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS='--mute-audio --remote-debugging-port=9240';$env:SAYZEN_ACCEPT_INJECTED_KEYS='1';$env:SAYZEN_TEST_HOTKEY_ACTIONS="$root\events-actions.txt"
$app=Start-Process "$stage\Sayzen.exe" -WindowStyle Hidden -PassThru
Start-Sleep -Seconds 10
& "$root\events.ps1"
Stop-Process -Id $app.Id
Get-Content "$root\events-actions.txt"
