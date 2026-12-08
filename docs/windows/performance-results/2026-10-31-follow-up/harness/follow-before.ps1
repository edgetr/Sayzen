$ErrorActionPreference='Stop'
$r='D:/dev/tools/speech-perf'
Copy-Item D:/szg/x86_64-pc-windows-msvc/release/Sayzen.exe "$r/cpu/Sayzen.exe"
Copy-Item D:/szg/x86_64-pc-windows-msvc/release/Sayzen.exe "$r/gpu/Sayzen.exe"
Copy-Item D:/dev/tools/performance-next/candidate-build.log "$r/follow-before-build.txt"
Copy-Item "$r/cpu/Sayzen.exe" "$r/follow-before.exe"
foreach($lang in @('en','tr')) { foreach($live in @($true,$false)) {
 & "$r/run.ps1" -Name "follow-before-cpu-$lang-$live" -Backend cpu -Model base -Lang $lang -Count 10 -Live $live
 Write-Output "finished CPU $lang $live"
}}
& "$r/run.ps1" -Name 'follow-before-small-tr' -Backend gpu -Model small -Lang tr -Count 10
Write-Output 'finished small tr'
