$ErrorActionPreference='Stop'
$root='D:\dev\tools\memory-trials'
Copy-Item D:\szg\x86_64-pc-windows-msvc\release\Sayzen.exe "$root\trial.exe"
# One restored A is the next candidate's A, with no other candidate enabled.
& "$root\run.ps1" -Name base0 -Policy 0
foreach($policy in @('b','c','d','e-a','e-b')){
if($policy -eq "e-a"){ & "$root\run.ps1" -Name e-A -Policy 0 -Tray }
& "$root\run.ps1" -Name "$policy-B" -Policy $policy -Tray:($policy.StartsWith('e-'))
& "$root\run.ps1" -Name "$policy-A2" -Policy 0 -Tray:($policy.StartsWith('e-'))
}
