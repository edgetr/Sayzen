param([int]$TargetPid,[string]$Output,[string]$StopFile)
$ErrorActionPreference='Stop'
$lines=New-Object IO.StreamWriter $Output
try{while(!(Test-Path $StopFile)){
try{$samples=Get-Counter '\GPU Engine(*)\Utilization Percentage' -SampleInterval 1 -MaxSamples 2 -ErrorAction SilentlyContinue
foreach($s in $samples){foreach($c in $s.CounterSamples){if($c.Path -match "pid_${TargetPid}_"){$lines.WriteLine(('{0},{1},{2},{3}' -f $s.Timestamp.ToUniversalTime().Ticks,$c.Status,$c.CookedValue,$c.Path))}}};$lines.Flush()
}catch{$lines.WriteLine('error,'+$_.Exception.Message);$lines.Flush();break}
}}finally{$lines.Dispose()}
