$ErrorActionPreference='Stop';Set-ExecutionPolicy -Scope Process Bypass
$root='D:/dev/tools/speech-perf'
Remove-Item Env:SAYZEN_TEST_PREVIEW_POLICY -ErrorAction SilentlyContinue
foreach($bm in @(@('gpu','small'),@('gpu','large-v3-v20240930_626MB'),@('cpu','base'))){
foreach($lang in @('tr','en')){
& "$root/run.ps1" -Name "final-selected-$($bm[0])-$($bm[1])-$lang" -Backend $bm[0] -Model $bm[1] -Lang $lang -Count 10 -Threads 0
}
}
