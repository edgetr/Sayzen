$env:CARGO_HOME='D:\dev\tools\cargo'
$env:RUSTUP_HOME='D:\dev\tools\rustup'
$env:CARGO_TARGET_DIR='D:\szg'
$env:LIBCLANG_PATH='D:\dev\tools\libclang\clang\native'
$env:VULKAN_SDK='D:\dev\tools\vulkan-local'
$env:SAYZEN_SILENT='1'
$env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS='--mute-audio'
$env:PATH='D:\dev\tools\cargo\bin;C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin;'+$env:PATH
& 'C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\Common7\Tools\Launch-VsDevShell.ps1' -Arch amd64 -HostArch amd64 -SkipAutomaticLocation
$env:LIB='C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Tools\MSVC\14.44.35207\lib\x64;C:\Program Files (x86)\Windows Kits\10\Lib\10.0.26100.0\um\x64;C:\Program Files (x86)\Windows Kits\10\Lib\10.0.26100.0\ucrt\x64'
$env:INCLUDE='C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Tools\MSVC\14.44.35207\include;C:\Program Files (x86)\Windows Kits\10\Include\10.0.26100.0\ucrt;C:\Program Files (x86)\Windows Kits\10\Include\10.0.26100.0\um;C:\Program Files (x86)\Windows Kits\10\Include\10.0.26100.0\shared'
$env:PATH='C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x64;'+$env:PATH

$env:CARGO_ENCODED_RUSTFLAGS = '-C' + [char]31 + 'target-feature=+crt-static'
$env:CMAKE_POLICY_DEFAULT_CMP0091 = 'NEW'
$env:CMAKE_MSVC_RUNTIME_LIBRARY = 'MultiThreaded'
$env:SAYZEN_DYNAMIC_BACKENDS = '1'
$env:GGML_BACKEND_DL = 'ON'
$env:GGML_CPU = 'ON'
$env:GGML_STATIC = 'OFF'
$env:GGML_NATIVE = 'OFF' # Do not require the build laptop's CPU instruction set.
$env:GGML_VULKAN = 'ON'
# x64/SSE2 baseline: ggml otherwise enables AVX/FMA even with NATIVE off.
foreach ($Feature in @('SSE42', 'AVX', 'AVX2', 'AVX_VNNI', 'AVX512', 'AVX512_VBMI', 'AVX512_VNNI', 'AVX512_BF16', 'FMA', 'F16C', 'BMI2')) {
    [Environment]::SetEnvironmentVariable("GGML_$Feature", 'OFF', 'Process')
}
$env:GGML_OPENMP = 'OFF'
foreach ($Lang in @('C', 'CXX')) {
    foreach ($Config in @('RELEASE', 'RELWITHDEBINFO', 'DEBUG')) {
        [Environment]::SetEnvironmentVariable("CMAKE_${Lang}_FLAGS_${Config}", '/O2 /Ob2 /DNDEBUG /MT', 'Process')
    }
}

$env:CMAKE_GENERATOR='Ninja'
$env:PATH='C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja;'+$env:PATH
