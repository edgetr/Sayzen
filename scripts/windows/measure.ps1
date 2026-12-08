# Counter references and interpretation: docs/windows/performance-measurement.md.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][int]$RootProcessId,
    [ValidateRange(0.01,1440)][double]$Minutes = 5,
    [ValidateRange(0,600)][int]$SettleSeconds = 30,
    [Parameter(Mandatory)][string]$Out,
    [string]$Scenario = 'unspecified'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$harnessSha256 = (Get-FileHash -LiteralPath $PSCommandPath).Hash
if (-not ('SayzenMeasurePower' -as [type])) { Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class SayzenMeasurePower {
 [StructLayout(LayoutKind.Sequential)] public struct Status {
  public byte AC, Flags, Percent, Saver; public uint Remaining, Full;
 }
 [DllImport("kernel32.dll")] public static extern bool GetSystemPowerStatus(out Status status);
 public delegate void ModeCallback(int mode, IntPtr context);
 private static readonly ModeCallback Callback = (mode, context) => Mode = mode;
 public static volatile int Mode = -1;
 private static IntPtr Registration;
 [DllImport("powrprof.dll")] private static extern int PowerRegisterForEffectivePowerModeNotifications(uint version, ModeCallback callback, IntPtr context, out IntPtr registration);
 [DllImport("powrprof.dll")] private static extern int PowerUnregisterFromEffectivePowerModeNotifications(IntPtr registration);
 public static int Start() { Mode = -1; return PowerRegisterForEffectivePowerModeNotifications(2, Callback, IntPtr.Zero, out Registration); }
 public static void Stop() { if (Registration != IntPtr.Zero) PowerUnregisterFromEffectivePowerModeNotifications(Registration); Registration = IntPtr.Zero; }
}
'@
}
$root = Get-Process -Id $RootProcessId
if ($root.ProcessName -ne 'Sayzen') { throw 'RootProcessId must identify Sayzen.exe.' }
$started = $root.StartTime
$logical = (Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors
$outputDirectory = Split-Path ([IO.Path]::GetFullPath($Out))
New-Item $outputDirectory -ItemType Directory -Force | Out-Null
$paths = @(
 '\Thread(Sayzen*)\ID Process','\Thread(Sayzen*)\ID Thread','\Thread(Sayzen*)\Context Switches/sec','\Thread(Sayzen*)\% Processor Time',
 '\Thread(msedgewebview2*)\ID Process','\Thread(msedgewebview2*)\ID Thread','\Thread(msedgewebview2*)\Context Switches/sec','\Thread(msedgewebview2*)\% Processor Time',
 '\GPU Engine(*)\Utilization Percentage','\GPU Process Memory(*)\Dedicated Usage')
foreach ($processName in @('Sayzen','msedgewebview2')) {
 foreach ($counter in @('ID Process','Creating Process ID','% Processor Time','Working Set','Private Bytes')) {
  $paths += "\Process($processName*)\$counter"
 }
}
# Perflib's numeric title indexes are shared by the English and current-language tables.
$english = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Perflib\009').Counter
$local = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Perflib\CurrentLanguage').Counter
$titles = @{}; $translated = @{}; $canonical = @{}
for ($i=0; $i -lt $local.Count-1; $i+=2) { $titles[$local[$i]] = $local[$i+1] }
for ($i=0; $i -lt $english.Count-1; $i+=2) {
 if ($titles.ContainsKey($english[$i])) {
  if (-not $translated.ContainsKey($english[$i+1])) { $translated[$english[$i+1]] = $titles[$english[$i]] }
  $canonical[$titles[$english[$i]]] = $english[$i+1].ToLowerInvariant()
 }
}
$canonical[$translated['ID Process']] = 'id process'
$canonical[$translated['Creating Process ID']] = 'creating process id'
$canonical[$translated['Context Switches/sec']] = 'context switches/sec'
$paths = @($paths | ForEach-Object {
 $parts = $_ -split '\\'; $object = $parts[1] -replace '\(.*$', ''; $instances = $parts[1].Substring($object.Length)
 $objectName = if ($translated.ContainsKey($object)) { $translated[$object] } else { $object }
 $counterName = if ($translated.ContainsKey($parts[2])) { $translated[$parts[2]] } else { $parts[2] }
 "\$objectName$instances\$counterName"
})
# Fail rather than turn unavailable counters into apparent zero utilization.
$probeErrors = @()
$probe = Get-Counter -Counter $paths -MaxSamples 1 -ErrorAction SilentlyContinue -ErrorVariable probeErrors
if (-not $probe -or @($probeErrors | Where-Object { $_.FullyQualifiedErrorId -notlike 'CounterApiError*' }).Count) { throw 'Performance counters unavailable.' }
Start-Sleep -Seconds $SettleSeconds
$rows = [Collections.Generic.List[object]]::new()
$inventory = @{}
$progressPath = "$Out.progress.json"
$counterErrors = @()
$modeStatus = [SayzenMeasurePower]::Start()
try {
$duration = [Diagnostics.Stopwatch]::StartNew()
do {
 # Re-expand wildcard instances on each interval: a long-lived PDH query retains
 # exited threads and cannot describe renderer replacements reliably.
 $collections = @(Get-Counter -Counter $paths -SampleInterval 1 -MaxSamples 2 -ErrorAction SilentlyContinue -ErrorVariable +counterErrors)
 if (-not $collections.Count) { throw 'Performance counter collection failed.' }
 $collections[-1] | ForEach-Object {
 if ((Get-Process -Id $RootProcessId -ErrorAction SilentlyContinue).StartTime -ne $started) { throw 'Sayzen exited or PID was reused.' }
 $processes = @{}; $threads = @{}
 $firstThreads = @{}
 foreach ($s in $collections[0].CounterSamples) {
  $parts = $s.Path -split '\\'
  if ($canonical[($parts[-2] -replace '\(.*$', '')] -ne 'thread') { continue }
  $key = $parts[-2]
  if (-not $firstThreads.ContainsKey($key)) { $firstThreads[$key] = @{} }
  $firstThreads[$key][$canonical[$parts[-1]]] = $s.RawValue
 }
 foreach ($sample in $_.CounterSamples) {
  if ($sample.Status -ne 0) { continue }
  if ($sample.Path -match '\\gpu ') { continue }
  $objectName = (($sample.Path -split '\\')[-2] -replace '\(.*$', '')
  $map = if ($canonical[$objectName] -eq 'thread') { $threads } else { $processes }
  # InstanceName omits the #n suffix on Windows PowerShell; retain the full path instance.
  $instance = (($sample.Path -split '\\')[-2] -replace '^[^(]*\(', '') -replace '\)$', ''
  if (-not $map.ContainsKey($instance)) { $map[$instance] = @{} }
  $counterName = ($sample.Path -split '\\')[-1]
  if ($canonical.ContainsKey($counterName)) { $counterName = $canonical[$counterName] }
  $map[$instance][$counterName] = $sample.CookedValue
  if ($map -eq $threads -and $counterName -eq 'context switches/sec') {
   $map[$instance]['rawSwitches'] = $sample.RawValue
   $map[$instance]['pathInstance'] = ($sample.Path -split '\\')[-2]
  }
 }
 $ids = [Collections.Generic.HashSet[int]]::new(); [void]$ids.Add($RootProcessId)
 do {
  $changed = $false
  foreach ($name in $processes.Keys) {
   $p = $processes[$name]
   if ($name -like 'msedgewebview2*' -and $p.ContainsKey('creating process id') -and $ids.Contains([int]$p['creating process id'])) {
    if ($ids.Add([int]$p['id process'])) { $changed = $true }
   }
  }
 } while ($changed)
 if (-not @($processes.Values | Where-Object { $_['id process'] -eq $RootProcessId }).Count) { throw 'Root process counter missing; refusing a false zero.' }
 $cpu=0.0; $ws=0.0; $private=0.0; $switches=0.0; $gpu=0.0; $dedicated=0.0
 $engines = @{}
 $byProcess = @{}
 foreach ($id in $ids) {
  $byProcess[$id] = @{pid=$id;cpuPercent=0.0;workingSetBytes=0.0;privateBytes=0.0;contextSwitchesPerSecond=0.0;unverifiedContextSwitchesPerSecond=0.0;gpuEngineSumPercent=0.0;dedicatedGpuBytes=0.0;threads=@();rejectedThreads=0;rejectedThreadDetails=@()}
  if (-not $inventory.ContainsKey($id)) {
   $info = Get-CimInstance Win32_Process -Filter "ProcessId=$id"
   $role = 'browser'
   if ($id -eq $RootProcessId) { $role = 'Sayzen' }
   elseif ($info.CommandLine -match '--type=([^ ]+)') { $role = $Matches[1] }
   $inventory[$id] = @{pid=$id;parentPid=$info.ParentProcessId;role=$role;commandLine=$info.CommandLine;created=$info.CreationDate.ToUniversalTime().ToString('o')}
  }
 }
 foreach ($p in $processes.Values) {
  if ($p.ContainsKey('id process') -and $ids.Contains([int]$p['id process'])) {
   $cpu += $p['% processor time']; $ws += $p['working set']; $private += $p['private bytes']
   $b = $byProcess[[int]$p['id process']]
   $b.cpuPercent=$p['% processor time']/$logical; $b.workingSetBytes=$p['working set']; $b.privateBytes=$p['private bytes']
  }
 }
 $seenThreads = [Collections.Generic.HashSet[string]]::new()
 foreach ($t in $threads.Values) {
  if ($t.ContainsKey('id process') -and $ids.Contains([int]$t['id process'])) {
   if ($t.ContainsKey('id thread')) { [void]$seenThreads.Add("$($t['id process']):$($t['id thread'])") }
   $b = $byProcess[[int]$t['id process']]
   $b.unverifiedContextSwitchesPerSecond += $t['context switches/sec']
   if (-not $t.ContainsKey('pathInstance') -or -not $t.ContainsKey('id thread')) { $b.rejectedThreads++; continue }
   $first = $firstThreads[$t['pathInstance']]
   if (-not $first -or $first['id thread'] -ne $t['id thread'] -or $first['id process'] -ne $t['id process'] -or $t['rawSwitches'] -lt $first['context switches/sec']) {
    $b.rejectedThreads++
    $b.rejectedThreadDetails += @{instance=$t['pathInstance'];first=$first;second=$t}
    continue
   }
   $seconds = ($collections[-1].Timestamp - $collections[0].Timestamp).TotalSeconds
   $rate = ($t['rawSwitches'] - $first['context switches/sec']) / $seconds
   $switches += $rate; $b.contextSwitchesPerSecond += $rate
   $b.threads += @{tid=$t['id thread'];switchesPerSecond=$rate;cookedSwitchesPerSecond=$t['context switches/sec'];cpuPercent=$t['% processor time']/$logical}
  }
 }
 foreach ($first in $firstThreads.Values) {
  if ($first.ContainsKey('id process') -and $first.ContainsKey('id thread') -and $ids.Contains([int]$first['id process']) -and -not $seenThreads.Contains("$($first['id process']):$($first['id thread'])")) {
   $b = $byProcess[[int]$first['id process']]
   $b.rejectedThreads++
   $b.rejectedThreadDetails += @{reason='thread disappeared';first=$first}
  }
 }
 foreach ($s in $_.CounterSamples) {
  if ($s.Status -eq 0 -and $s.InstanceName -match '^pid_(\d+)_' -and $ids.Contains([int]$Matches[1])) {
   if ($s.Path -like '*\utilization percentage') {
    $engines[$s.InstanceName] = $s.CookedValue
    $gpu += $s.CookedValue
    $byProcess[[int]$Matches[1]].gpuEngineSumPercent += $s.CookedValue
   } elseif ($s.Path -like '*\dedicated usage') { $dedicated += $s.CookedValue; $byProcess[[int]$Matches[1]].dedicatedGpuBytes += $s.CookedValue }
  }
 }
 $power = New-Object SayzenMeasurePower+Status
 if (-not [SayzenMeasurePower]::GetSystemPowerStatus([ref]$power)) { throw 'Power status unavailable.' }
 $invalidCounters = @($_.CounterSamples | Where-Object { $_.Status -ne 0 } | Select-Object Path,Status)
 $rows.Add([pscustomobject]@{utc=$_.Timestamp.ToUniversalTime().ToString('o');pids=@($ids);cpuPercent=$cpu/$logical;
  workingSetBytes=$ws;privateBytes=$private;contextSwitchesPerSecond=$switches;
  gpuEngineSumPercent=$gpu;gpuEngines=$engines;dedicatedGpuBytes=$dedicated;
  ac=$power.AC;batteryPercent=$power.Percent;batterySaver=$power.Saver;effectivePowerMode=[SayzenMeasurePower]::Mode;powerModeStatus=$modeStatus;
  processes=@($byProcess.Values);contextSwitchesComplete=(($byProcess.Values | ForEach-Object { $_.rejectedThreads } | Measure-Object -Sum).Sum -eq 0);
  countersValid=($invalidCounters.Count -eq 0);invalidCounters=$invalidCounters})
 if ($rows.Count % 5 -eq 0) {
  @{scenario=$Scenario;samples=$rows.Count;lastSample=$rows[-1].utc} | ConvertTo-Json | Set-Content -LiteralPath $progressPath -Encoding UTF8
 }
}
} while ($duration.Elapsed.TotalMinutes -lt $Minutes)
} finally { [SayzenMeasurePower]::Stop() }
function Stats([string]$property, [int]$ProcessId = 0) {
 $values = @($rows | Where-Object { $_.countersValid -and ($property -ne 'contextSwitchesPerSecond' -or $_.contextSwitchesComplete) } | ForEach-Object {
  if ($ProcessId) { $_.processes | Where-Object { $_.pid -eq $ProcessId } | ForEach-Object { $_[$property] } }
  else { $_.$property }
 } | Sort-Object)
 if (-not $values.Count) { return @{validSamples=0;average=$null;p95=$null;maximum=$null} }
 @{validSamples=$values.Count;average=($values | Measure-Object -Average).Average;p95=$values[[Math]::Ceiling(.95*$values.Count)-1];maximum=$values[-1]}
}
$summary = @{}
foreach ($property in @('cpuPercent','workingSetBytes','privateBytes','contextSwitchesPerSecond','gpuEngineSumPercent','dedicatedGpuBytes')) { $summary[$property] = Stats $property }
$processSummary = @($inventory.Keys | Sort-Object | ForEach-Object {
 $processId = $_; $metrics = @{}
 foreach ($property in $summary.Keys) { $metrics[$property] = Stats $property $processId }
 @{pid=$processId;role=$inventory[$processId].role;summary=$metrics}
})
@{scenario=$Scenario;harnessSha256=$harnessSha256;executable=$root.Path;sha256=(Get-FileHash $root.Path).Hash;logicalProcessors=$logical;
 minutes=$Minutes;elapsedSeconds=$duration.Elapsed.TotalSeconds;processInventory=@($inventory.Values);processSummary=$processSummary;settleSeconds=$SettleSeconds;sampleCount=$rows.Count;summary=$summary;
 counterErrors=@($counterErrors | ForEach-Object { $_.ToString() });samples=$rows} |
 ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $Out -Encoding UTF8
if (Test-Path -LiteralPath $progressPath) { Remove-Item -LiteralPath $progressPath }
$summary | ConvertTo-Json -Depth 4
