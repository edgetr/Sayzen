$ErrorActionPreference='Stop';Set-ExecutionPolicy -Scope Process Bypass
$root='D:/dev/tools/speech-perf'
foreach($bm in @(@('cpu','base'),@('gpu','large-v3-v20240930_626MB'))){
& "$root/run.ps1" -Name "threads-$($bm[0])-A-8" -Backend $bm[0] -Model $bm[1] -Count 10 -Threads 8
foreach($threads in @(2,4,7)){
& "$root/run.ps1" -Name "threads-$($bm[0])-B-$threads" -Backend $bm[0] -Model $bm[1] -Count 10 -Threads $threads
& "$root/run.ps1" -Name "threads-$($bm[0])-A2-$threads" -Backend $bm[0] -Model $bm[1] -Count 10 -Threads 8
}
}
foreach($bm in @(@('cpu','base'),@('gpu','large-v3-v20240930_626MB'))){
foreach($phase in @('A','B','A2')){
$env:SAYZEN_TEST_PREVIEW_POLICY=$(if($phase -eq 'B'){'1'}else{'0'})
& "$root/run.ps1" -Name "preview-$($bm[0])-$phase" -Backend $bm[0] -Model $bm[1] -Count 10 -Threads 8
}
}
Remove-Item Env:SAYZEN_TEST_PREVIEW_POLICY -ErrorAction SilentlyContinue
foreach($r in 1..2){& "$root/run.ps1" -Name "idle-corrected-$r" -Count 10 -Mode idle;& "$root/run.ps1" -Name "correction-$r" -Backend gpu -Model small -Mode correction -Count 1}

foreach($bm in @(@('cpu','base'),@('gpu','small'),@('gpu','large-v3-v20240930_626MB'))){
foreach($phase in @('A','B','A2')){
$name="unload-$($bm[0])-$($bm[1])-$phase"
if($phase -eq 'B'){& "$root/run.ps1" -Name $name -Backend $bm[0] -Model $bm[1] -Count 1 -Unload}
else{& "$root/run.ps1" -Name $name -Backend $bm[0] -Model $bm[1] -Count 5}
}
}
foreach($r in 1..2){& "$root/run.ps1" -Name "wake-final-$r" -Model small -Backend gpu -Wake always -Audio "$root/wake-baseline.wav" -Seconds 610}
