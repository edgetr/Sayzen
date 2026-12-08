$ErrorActionPreference='Stop';Set-ExecutionPolicy -Scope Process Bypass
$root='D:/dev/tools/speech-perf'
foreach($lang in @('en','tr')){
    & "$root/run.ps1" -Name "final-restored-gpu-large-v3-v20240930_626MB-$lang" -Backend gpu -Model large-v3-v20240930_626MB -Lang $lang -Count 10 -Threads 0
}
