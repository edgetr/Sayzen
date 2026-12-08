$ErrorActionPreference='Continue'
. D:/dev/tools/gpu-env.ps1
$env:GGML_CPU_ALL_VARIANTS='ON'
$r='D:/dev/tools/speech-perf'
cargo build -j 2 --manifest-path D:/dev/Sayzen/windows/Cargo.toml --locked --release --target x86_64-pc-windows-msvc --no-default-features --features speech,test-hooks --example transcribe *> "$r/follow-example-build.txt"
if($LASTEXITCODE -ne 0){throw 'example build failed'}
Copy-Item D:/szg/x86_64-pc-windows-msvc/release/examples/transcribe.exe "$r/gpu/transcribe.exe"
$env:SAYZEN_DATA_DIR="$r/data";Remove-Item Env:SAYZEN_TEST_SPEECH_TRACE -ErrorAction SilentlyContinue
foreach($retry in @('1','0')) { $env:SAYZEN_TEST_TEMPERATURE_RETRIES=$retry
foreach($model in @('small','large-v3-v20240930_626MB')) { foreach($clip in 1..3) {
 & "$r/gpu/transcribe.exe" "$r/follow-accuracy-$clip.wav" --model $model --language tr --warm-up --runs 2 *> "$r/follow-accuracy-$model-$clip-$retry.txt"
 if($LASTEXITCODE -ne 0){throw 'accuracy failed'}
}}}
Write-Output 'silent accuracy comparison complete'
