$ErrorActionPreference='Stop'
$r='D:/dev/tools/speech-perf'
Remove-Item Env:SAYZEN_TEST_TEMPERATURE_RETRIES -ErrorAction SilentlyContinue
$env:SAYZEN_TEST_CPU_PREVIEWS='0'
foreach($model in @('small','large-v3-v20240930_626MB')) {
 & "$r/run.ps1" -Name "follow-narrowed-$model-tr" -Backend gpu -Model $model -Lang tr -Count 10 -Threads 0
 Write-Output "finished default $model Turkish"
}
