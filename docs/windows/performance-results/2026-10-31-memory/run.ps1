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
# Attribution trace is collected before settling; no CDP activity during collection.
node D:\dev\tools\performance-next\frame-map.mjs | Out-Null
Copy-Item D:\dev\tools\performance-next\frame-map-trace.json "$root\$Name-map.json"
$tree=Get-CimInstance Win32_Process
$ids=@($app.Id)
do{$added=@($tree | Where-Object {$_.ParentProcessId -in $ids -and $_.ProcessId -notin $ids} | ForEach-Object {$_.ProcessId});$ids+=$added}while($added.Count)
$tree | Where-Object {$_.ProcessId -in $ids} | Select-Object ProcessId,ParentProcessId,Name,CommandLine | ConvertTo-Json -Depth 5 | Set-Content "$root\$Name-processes.json"
Start-Sleep -Seconds 30
$timer=[Diagnostics.Stopwatch]::StartNew();$rows=@()
do{
$t=$timer.Elapsed.TotalSeconds
foreach($procId in $ids){$p=Get-Process -Id $procId -ErrorAction SilentlyContinue;if($p){$rows+= [pscustomobject]@{seconds=$t;pid=$procId;start=$p.StartTime.ToUniversalTime().ToString('o');private=$p.PrivateMemorySize64;workingSet=$p.WorkingSet64;cpuSeconds=$p.TotalProcessorTime.TotalSeconds}}}
if($timer.Elapsed.TotalSeconds -ge 180){break}
Start-Sleep -Seconds 5
}while($true)
@{name=$Name;policy=$Policy;tray=[bool]$Tray;duration=$timer.Elapsed.TotalSeconds;rootPid=$app.Id;exeHash=(Get-FileHash "$stage\Sayzen.exe").Hash;rows=$rows} | ConvertTo-Json -Depth 6 | Set-Content "$root\$Name-memory.json"
node D:\dev\tools\memory-trials\show.mjs "$root\$Name-show.json" *> "$root\$Name-show.log"
if($LASTEXITCODE -ne 0){Write-Output 'Show fixture failed; evidence retained'}
}finally{if($app.Path -ne "$stage\Sayzen.exe"){throw 'Wrong app'};Stop-Process -Id $app.Id;Start-Sleep -Seconds 3}
