$ErrorActionPreference='Stop'
$root='D:\dev\tools\performance-round2'
foreach($entry in @(@('VA','0'),@('VB','1'),@('VA2','0'))){
 $name=$entry[0]
 $env:SAYZEN_TEST_CONTROLLER_VISIBILITY=$entry[1]
 Copy-Item "$root\C.exe" "$root\$name.exe"
 @{policy='controller visibility';enabled=$entry[1];sha256=(Get-FileHash "$root\C.exe").Hash;startUtc=[DateTime]::UtcNow.ToString('o')} | ConvertTo-Json | Set-Content "$root\$name-config.json"
 & "$root\run-vis.ps1" $name
}
