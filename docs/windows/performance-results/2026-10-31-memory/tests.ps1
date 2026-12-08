. D:\dev\tools\gpu-env.ps1
$env:GGML_CPU_ALL_VARIANTS='ON'
$ErrorActionPreference='Continue'
cargo test -j 2 --manifest-path D:\dev\Sayzen\windows\Cargo.toml --locked --release --target x86_64-pc-windows-msvc --no-default-features --features speech,test-hooks --bin Sayzen *> D:\dev\tools\memory-trials\unit-tests.log
exit $LASTEXITCODE
