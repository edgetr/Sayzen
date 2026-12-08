$ErrorActionPreference='Continue'
. D:/dev/tools/gpu-env.ps1
$env:GGML_CPU_ALL_VARIANTS='ON'
cargo test -j 2 --manifest-path D:/dev/Sayzen/windows/Cargo.toml --locked --release --target x86_64-pc-windows-msvc --no-default-features --features speech,test-hooks --bin Sayzen *> D:/dev/tools/speech-perf/final-tests.txt
if($LASTEXITCODE -ne 0){exit $LASTEXITCODE}
cargo check -j 2 --manifest-path D:/dev/Sayzen/windows/Cargo.toml --locked --release --target x86_64-pc-windows-msvc --no-default-features --features speech --bin Sayzen *> D:/dev/tools/speech-perf/final-check.txt
exit $LASTEXITCODE
