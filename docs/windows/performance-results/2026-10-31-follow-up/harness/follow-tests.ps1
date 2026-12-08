$ErrorActionPreference='Continue'
. D:/dev/tools/gpu-env.ps1
$env:GGML_CPU_ALL_VARIANTS='ON'
$r='D:/dev/tools/speech-perf'
& C:/Windows/System32/WindowsPowerShell/v1.0/powershell.exe -NoProfile -ExecutionPolicy Bypass -File D:/dev/tools/performance-next/build.ps1
if($LASTEXITCODE -ne 0){throw 'final source build failed'}
Copy-Item D:/dev/tools/performance-next/candidate-build.log "$r/follow-narrowed-build.txt"
Copy-Item D:/szg/x86_64-pc-windows-msvc/release/Sayzen.exe "$r/cpu/Sayzen.exe"
Copy-Item D:/szg/x86_64-pc-windows-msvc/release/Sayzen.exe "$r/gpu/Sayzen.exe"
$env:SAYZEN_TEST_CPU_PREVIEWS='0';Remove-Item Env:SAYZEN_TEST_TEMPERATURE_RETRIES -ErrorAction SilentlyContinue
foreach($lang in @('en','tr')) {
 & "$r/run.ps1" -Name "follow-narrowed-cpu-$lang" -Backend cpu -Model base -Lang $lang -Count 10 -Threads 0
}
cargo test -j 2 --manifest-path D:/dev/Sayzen/windows/Cargo.toml --locked --release --target x86_64-pc-windows-msvc --no-default-features --features speech,test-hooks --bin Sayzen *> "$r/follow-tests.txt"
if($LASTEXITCODE -ne 0){throw 'tests failed'}
cargo check -j 2 --manifest-path D:/dev/Sayzen/windows/Cargo.toml --locked --release --target x86_64-pc-windows-msvc --no-default-features --features speech --bin Sayzen *> "$r/follow-check.txt"
if($LASTEXITCODE -ne 0){throw 'check failed'}
Write-Output 'final verification, tests and normal check complete'
