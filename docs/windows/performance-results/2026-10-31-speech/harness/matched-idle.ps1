$ErrorActionPreference='Stop';Set-ExecutionPolicy -Scope Process Bypass
$root='D:/dev/tools/speech-perf'
foreach($model in @('small','large-v3-v20240930_626MB')){
    foreach($repeat in 1..2){
        & "$root/run.ps1" -Name "idle-corrected-gpu-$model-$repeat" -Backend gpu -Model $model -Lang en -Count 10 -Mode idle -Threads 0
    }
}
