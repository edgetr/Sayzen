$ErrorActionPreference='Stop'
$r='D:/dev/tools/speech-perf'
$env:SAYZEN_TEST_CPU_PREVIEWS='0'
foreach($lang in @('en','tr')) {
 $order=if($lang -eq 'en'){@('1','0')}else{@('0','1')}
 foreach($retry in $order) {
  $env:SAYZEN_TEST_TEMPERATURE_RETRIES=$retry
  & "$r/run.ps1" -Name "follow-control-turbo-$lang-$retry" -Backend gpu -Model large-v3-v20240930_626MB -Lang $lang -Count 10 -Threads 0
  Write-Output "finished $lang retries $retry"
 }
}
