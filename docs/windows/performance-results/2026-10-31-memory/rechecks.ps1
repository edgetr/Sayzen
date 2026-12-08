$ErrorActionPreference='Stop'
foreach($policy in @('0','a','b','c','d','e-a','e-b')) {
& D:\dev\tools\memory-trials\smoke.ps1 -Name "recheck-$policy" -Policy $policy -Tray:($policy.StartsWith('e-'))
}
