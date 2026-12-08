$ErrorActionPreference='Stop';Set-ExecutionPolicy -Scope Process Bypass
$root='D:/dev/tools/speech-perf'
foreach($r in 1..2){
& "$root/run.ps1" -Name "idle-$r" -Mode idle -Count 10
foreach($backendModel in @(@('cpu','base'),@('gpu','small'),@('gpu','large-v3-v20240930_626MB'))){
foreach($lang in @('en','tr')){
$name="baseline-$($backendModel[0])-$($backendModel[1])-$lang-$r"
& "$root/run.ps1" -Name $name -Backend $backendModel[0] -Model $backendModel[1] -Lang $lang -Count 10
$result=Get-Content "$root/$name.json" -Raw|ConvertFrom-Json
if($result.result -ne 'ok'){throw "failed $name : $($result.result)"}
}
}
}
