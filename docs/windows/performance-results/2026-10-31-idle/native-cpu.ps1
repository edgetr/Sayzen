param([string]$Out)
$ErrorActionPreference='Stop'
$d=Get-Content D:\dev\tools\performance-next\candidate-main-1.json -Raw |ConvertFrom-Json
$rows=@(foreach($info in $d.processInventory){$p=Get-Process -Id $info.pid; [pscustomobject]@{pid=$p.Id;role=$info.role;utc=[DateTime]::UtcNow.ToString('o');cpuMs=$p.TotalProcessorTime.TotalMilliseconds;threads=@($p.Threads|ForEach-Object {try{[pscustomobject]@{tid=$_.Id;cpuMs=$_.TotalProcessorTime.TotalMilliseconds}}catch{[pscustomobject]@{tid=$_.Id;cpuMs=$null}}})}})
$rows|ConvertTo-Json -Depth 5|Set-Content -LiteralPath $Out -Encoding UTF8
