$ErrorActionPreference='Stop'
$r='D:/dev/tools/speech-perf'
& C:/Windows/System32/WindowsPowerShell/v1.0/powershell.exe -NoProfile -ExecutionPolicy Bypass -File D:/dev/tools/performance-next/build.ps1
if($LASTEXITCODE -ne 0){throw 'build failed'}
Copy-Item D:/szg/x86_64-pc-windows-msvc/release/Sayzen.exe "$r/cpu/Sayzen.exe"
Copy-Item D:/szg/x86_64-pc-windows-msvc/release/Sayzen.exe "$r/gpu/Sayzen.exe"
Copy-Item D:/dev/tools/performance-next/candidate-build.log "$r/follow-after-build.txt"
$env:SAYZEN_TEST_TEMPERATURE_RETRIES='1'
$env:SAYZEN_TEST_CPU_PREVIEWS='1'
& "$r/run.ps1" -Name 'follow-cancel-only-cpu-en' -Backend cpu -Model base -Lang en -Count 10
$env:SAYZEN_TEST_CPU_PREVIEWS='0'
$env:SAYZEN_TEST_TEMPERATURE_RETRIES='0'
foreach($lang in @('en','tr')) { foreach($live in @($true,$false)) {
 & "$r/run.ps1" -Name "follow-after-cpu-$lang-$live" -Backend cpu -Model base -Lang $lang -Count 10 -Live $live
 Write-Output "finished CPU $lang $live"
}}
$env:SAYZEN_TEST_TEMPERATURE_RETRIES='1'
& "$r/run.ps1" -Name 'follow-retries-small-tr' -Backend gpu -Model small -Lang tr -Count 10
$env:SAYZEN_TEST_TEMPERATURE_RETRIES='0'
foreach($model in @('small','large-v3-v20240930_626MB')) { foreach($lang in @('en','tr')) {
 & "$r/run.ps1" -Name "follow-after-$model-$lang" -Backend gpu -Model $model -Lang $lang -Count 10
 Write-Output "finished $model $lang"
}}
