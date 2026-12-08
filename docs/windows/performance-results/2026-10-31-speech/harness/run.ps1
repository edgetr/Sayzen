param($Name='smoke',$Model='base',$Backend='cpu',$Lang='en',[int]$Count=1,[int]$Threads=8,[string]$Wake='off',[int]$Seconds=0,[bool]$Live=$true,[string]$Mode='dictation',[string]$Audio='',[switch]$Unload)
$ErrorActionPreference='Stop';$root='D:/dev/tools/speech-perf'
if($Name -in @('final-cpu-base-tr','final-cpu-base-en')){Write-Output 'Skipped unchanged CPU cases for superseded global cap; selected-rule CPU cases follow.';return}
if(Get-Process Sayzen -ErrorAction SilentlyContinue){throw 'app already running'}
if($Name -eq 'preview-gpu-A' -and !(Test-Path "$root/instrumentation2-ready")){
    & C:/Windows/System32/WindowsPowerShell/v1.0/powershell.exe -NoProfile -ExecutionPolicy Bypass -File D:/dev/tools/performance-next/build.ps1
    if($LASTEXITCODE -ne 0){throw 'Metrics build failed'}
    Copy-Item D:/szg/x86_64-pc-windows-msvc/release/Sayzen.exe "$root/cpu/Sayzen.exe"
    Copy-Item D:/szg/x86_64-pc-windows-msvc/release/Sayzen.exe "$root/gpu/Sayzen.exe"
    Copy-Item D:/dev/tools/performance-next/candidate-build.log "$root/instrumentation2-build.txt"
    [IO.File]::WriteAllText("$root/instrumentation2-ready",'ready')
    python "$root/fingerprint-candidate2.py"
    foreach($phase in @('A','B','A2')){
        $env:SAYZEN_TEST_PREVIEW_POLICY=$(if($phase -eq 'B'){'1'}else{'0'})
        & "$root/run.ps1" -Name "preview-refined-cpu-$phase" -Backend cpu -Model base -Count 10 -Threads 8
    }
    $env:SAYZEN_TEST_PREVIEW_POLICY='0'

}

if(-not ('SpeechTestPower' -as [type])) { Add-Type 'using System;using System.Runtime.InteropServices;public class SpeechTestPower{[DllImport("kernel32.dll")]public static extern uint SetThreadExecutionState(uint state);}' }
if([SpeechTestPower]::SetThreadExecutionState([uint32]2147483651) -eq 0){throw 'Could not keep the test display awake'}

$settings=Get-Content D:/dev/tools/warmup-settings.json -Raw|ConvertFrom-Json
$settings.live_words=$Live;$settings.learn_corrections=$true;$settings.selected_languages=@($Lang);$settings.wake_word=$Wake
[IO.File]::WriteAllText("$root/data/frontend-state.json",(@{completedOnboarding=$true;schemaVersion=2;formattingRules=@(@{id="all-apps";name="All apps";target=@{kind="all_apps"};mode="raw";style="formal";custom_prompt="";enabled=$true});settings=$settings;preferences=@{whisperModel=$Model};profile=@{has_completed_onboarding=$true}}|ConvertTo-Json -Depth 10))
$env:SAYZEN_TEST_SPEECH_TRACE="$root/$Name-trace.csv";$env:SAYZEN_SILENT='1';$env:SAYZEN_ACCEPT_INJECTED_KEYS='1';$env:SAYZEN_DATA_DIR="$root/data";$env:LOCALAPPDATA="$root/local";$env:SAYZEN_TEST_AUDIO="$root/$Lang.wav";if($Audio){$env:SAYZEN_TEST_AUDIO=$Audio};$env:SAYZEN_TEST_THREADS="$Threads";$env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS='--mute-audio --remote-debugging-port=9240'
$app=Start-Process "$root/$Backend/Sayzen.exe" -WindowStyle Hidden -PassThru
try{
Start-Sleep -Seconds 8
Remove-Item Env:SAYZEN_TEST_HOTKEY_ACTIONS -ErrorAction SilentlyContinue
'window.sayzen.invoke("sayzen_load_whisper", {})'|Set-Content "$root/load.js"
# Startup prepares an already downloaded model. Do not issue a duplicate load.
Start-Sleep -Seconds 15
'window.sayzen.invoke("sayzen_get_provider_settings", {})'|Set-Content "$root/state.js"
node D:/dev/tools/performance-next/eval.mjs "$root/state.js"|Set-Content "$root/$Name-state.json"
$check=(Get-Content "$root/$Name-state.json" -Raw|ConvertFrom-Json).result.result.value
if(!$check.model_ready -or $check.whisper_in_use -ne $Model){throw "Model is not ready: $($check.model_status)"}
if($Backend -eq 'cpu' -and $check.model_status -notmatch '\(cpu\)'){throw 'Expected CPU'}
if($Backend -eq 'gpu' -and $check.model_status -notmatch 'gpu:'){throw 'Expected Vulkan'}
Remove-Item "$root/command","$root/done" -ErrorAction SilentlyContinue
if($Seconds -eq 0){$bench=Start-Process "$root/Bench-v4.exe" -ArgumentList $root -PassThru}
Start-Sleep -Seconds 2
Remove-Item "$root/$Name-gpu.stop" -ErrorAction SilentlyContinue
$gpuArgs=@('-NoProfile','-ExecutionPolicy','Bypass','-File',"$root/gpu.ps1",'-TargetPid',"$($app.Id)",'-Output',"$root/$Name-gpu.csv",'-StopFile',"$root/$Name-gpu.stop")
$gpu=Start-Process C:/Windows/System32/WindowsPowerShell/v1.0/powershell.exe -ArgumentList $gpuArgs -WindowStyle Hidden -PassThru
if($Unload){
    $before=Get-Process -Id $app.Id
    @{private=$before.PrivateMemorySize64;ws=$before.WorkingSet64}|ConvertTo-Json|Set-Content "$root/$Name-loaded-memory.json"
    Start-Sleep -Seconds 60
    'window.sayzen.invoke("sayzen_test_unload_whisper",{})'|Set-Content "$root/unload.js"
    node D:/dev/tools/performance-next/eval.mjs "$root/unload.js"|Set-Content "$root/$Name-unload.json"
    Start-Sleep -Seconds 10
    $after=Get-Process -Id $app.Id
    @{private=$after.PrivateMemorySize64;ws=$after.WorkingSet64}|ConvertTo-Json|Set-Content "$root/$Name-unloaded-memory.json"
}
$rows=@();$clock=[Diagnostics.Stopwatch]::StartNew()
if(Test-Path "$root/done"){Remove-Item "$root/done"}
if($Seconds -eq 0){"$Name $Count $Mode"|Set-Content "$root/command"}
do{
$p=Get-Process -Id $app.Id
$rows+=@{utc=[DateTime]::UtcNow.Ticks;seconds=$clock.Elapsed.TotalSeconds;pid=$p.Id;start=$p.StartTime.ToUniversalTime().ToString('o');cpu=$p.TotalProcessorTime.TotalSeconds;private=$p.PrivateMemorySize64;ws=$p.WorkingSet64}
Start-Sleep -Milliseconds 250
if($Seconds -gt 0){$finished=$clock.Elapsed.TotalSeconds -ge $Seconds}else{$finished=Test-Path "$root/done"}
}while(!$finished -and $clock.Elapsed.TotalSeconds -lt 1800)
@{name=$Name;threads=$Threads;model=$Model;backend=$Backend;language=$Lang;live=$Live;wake=$Wake;scriptHash=(Get-FileHash $PSCommandPath).Hash;harnessHash=(Get-FileHash "$root/Bench-v4.exe").Hash;exeHash=(Get-FileHash "$root/$Backend/Sayzen.exe").Hash;rows=$rows;result=$(if(Test-Path "$root/done"){[IO.File]::ReadAllText("$root/done")}else{'timed'})}|ConvertTo-Json -Depth 6|Set-Content "$root/$Name.json"
if($Seconds -eq 0 -and (!(Test-Path "$root/done") -or [IO.File]::ReadAllText("$root/done") -ne 'ok')) { throw "Owned EDIT fixture failed: $Name" }
}finally{[void][SpeechTestPower]::SetThreadExecutionState([uint32]2147483648);[IO.File]::WriteAllText("$root/$Name-gpu.stop","stop");if($bench){Stop-Process -Id $bench.Id -ErrorAction SilentlyContinue};Stop-Process -Id $app.Id -ErrorAction SilentlyContinue;Start-Sleep -Seconds 3}
