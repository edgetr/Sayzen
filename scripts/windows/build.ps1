# Run in a VS 2022 x64 Native Tools PowerShell, with CMake, libclang and Inno Setup 6.4+.
[CmdletBinding()]
param(
    # Short: ggml's nested Vulkan shader build passes the 250-character object path from D:\sz-release.
    [string]$TargetDir = "$($env:SystemDrive)\szr",
    [string]$Iscc = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'Build this installer on Windows.' }
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
# Public optional account configuration; never read clerk-dev.json or embed a secret.
$AccountFile = Join-Path $HOME '.config/sayzen/account.json'
if (Test-Path $AccountFile) {
    $AccountConfig = Get-Content -Raw $AccountFile | ConvertFrom-Json
    foreach ($Pair in @(@('SAYZEN_CLERK_FRONTEND_API', 'clerk_frontend_api'), @('SAYZEN_CLERK_CLIENT_ID', 'clerk_oauth_client_id'), @('SAYZEN_CONVEX_URL', 'convex_url'))) {
        if (-not [Environment]::GetEnvironmentVariable($Pair[0])) {
            $Property = $AccountConfig.PSObject.Properties[$Pair[1]]
            if ($Property) { [Environment]::SetEnvironmentVariable($Pair[0], [string]$Property.Value, 'Process') }
        }
    }
}
# Sayzen's Google sign-in client (Settings > Connections: Gmail, Google Calendar, Drive), compiled into the engine
# from SAYZEN_GOOGLE_CLIENT_ID and SAYZEN_GOOGLE_CLIENT_SECRET. When they aren't set they come from the JSON
# Google's console downloads, at %APPDATA%\sayzen\google-oauth.json or SAYZEN_GOOGLE_OAUTH_FILE: client_id and
# client_secret, under "installed" or at the top, as scripts/build-app.sh reads the Mac's. The values are never
# printed and never go into the repository; without them the build has no Google sign-in and says so.
$GoogleFile = if ($env:SAYZEN_GOOGLE_OAUTH_FILE) { $env:SAYZEN_GOOGLE_OAUTH_FILE } elseif ($env:APPDATA) { Join-Path $env:APPDATA 'sayzen\google-oauth.json' } else { $null }
if (-not $env:SAYZEN_GOOGLE_CLIENT_ID -and $GoogleFile -and (Test-Path -LiteralPath $GoogleFile -PathType Leaf)) {
    $GoogleConfig = Get-Content -Raw -LiteralPath $GoogleFile | ConvertFrom-Json
    if ($GoogleConfig.PSObject.Properties['installed']) { $GoogleConfig = $GoogleConfig.installed }
    foreach ($Pair in @(@('SAYZEN_GOOGLE_CLIENT_ID', 'client_id'), @('SAYZEN_GOOGLE_CLIENT_SECRET', 'client_secret'))) {
        $Property = $GoogleConfig.PSObject.Properties[$Pair[1]]
        if ($Property -and $Property.Value) { [Environment]::SetEnvironmentVariable($Pair[0], [string]$Property.Value, 'Process') }
    }
}
if ($env:SAYZEN_GOOGLE_CLIENT_ID) { Write-Output 'Including the Google sign-in client.' }

function Run([string]$Program, [string[]]$Arguments) {
    # Windows PowerShell turns redirected native stderr (including warnings) into errors.
    $PreviousPreference = $ErrorActionPreference
    try { $ErrorActionPreference = 'Continue'; & $Program @Arguments }
    finally { $ErrorActionPreference = $PreviousPreference }
    if ($LASTEXITCODE -ne 0) { throw "$Program failed ($LASTEXITCODE)" }
}
foreach ($Tool in @('npm.cmd', 'cargo', 'cmake', 'ninja', 'cl.exe', 'dumpbin.exe')) {
    if (-not (Get-Command $Tool -ErrorAction SilentlyContinue)) { throw "Missing $Tool" }
}
if (-not (Test-Path "$env:LIBCLANG_PATH\libclang.dll")) { throw 'Set LIBCLANG_PATH to the folder containing libclang.dll.' }
if (-not (Test-Path $Iscc)) { throw 'Install Inno Setup 6.4+ or pass -Iscc.' }
$Info = Get-Content (Join-Path $Repo 'Resources\Info.plist') -Raw
$Version = [regex]::Match($Info, '<key>CFBundleShortVersionString</key>\s*<string>(\d+\.\d+\.\d+)</string>').Groups[1].Value
$CargoVersion = [regex]::Match((Get-Content (Join-Path $Repo 'windows\Cargo.toml') -Raw), '(?m)^version = "([^"]+)"').Groups[1].Value
if (-not $Version -or $Version -ne $CargoVersion) { throw 'Info.plist and Cargo.toml release versions must agree.' }
$Dist = Join-Path $Repo 'dist\windows'
$Stage = Join-Path $Dist 'app'
# Dedicated target directory avoids stale native CMake caches and Windows path limits.
$env:CARGO_TARGET_DIR = [IO.Path]::GetFullPath($TargetDir)
$env:CARGO_ENCODED_RUSTFLAGS = '-C' + [char]31 + 'target-feature=+crt-static'
# Ninja avoids MSBuild FileTracker's path limit in Vulkan's nested shader build.
$env:CMAKE_GENERATOR = 'Ninja'
$env:CMAKE_POLICY_DEFAULT_CMP0091 = 'NEW'
$env:CMAKE_MSVC_RUNTIME_LIBRARY = 'MultiThreaded'
$env:SAYZEN_DYNAMIC_BACKENDS = '1'
$env:GGML_BACKEND_DL = 'ON'
$env:GGML_CPU = 'ON'
$env:GGML_CPU_ALL_VARIANTS = 'ON'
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
Push-Location $Repo
try {
    Push-Location web
    try { Run 'npm.cmd' @('ci'); Run 'npm.cmd' @('run', 'build') } finally { Pop-Location }
    Push-Location windows
    try { Run 'cargo' @('build', '--locked', '--release', '--target', 'x86_64-pc-windows-msvc', '--no-default-features', '--features', 'speech', '--bin', 'Sayzen') } finally { Pop-Location }
    if (Test-Path $Stage) { Remove-Item $Stage -Recurse -Force }
    New-Item "$Stage\Web", "$Stage\Menus", "$Stage\Sounds" -ItemType Directory -Force | Out-Null
    $BinaryDir = Join-Path $env:CARGO_TARGET_DIR 'x86_64-pc-windows-msvc\release'
    Copy-Item "$BinaryDir\Sayzen.exe" $Stage
    Copy-Item 'Resources\Web\app' "$Stage\Web" -Recurse
    foreach ($Lang in @('en')) { Copy-Item "i18n\$Lang\menu.json" "$Stage\Menus\$Lang.json" }
    Copy-Item 'Resources\Sounds\*' "$Stage\Sounds"
    foreach ($Notice in @('LICENSE', 'NOTICE', 'THIRD_PARTY_NOTICES.md')) { Copy-Item $Notice $Stage }
    # Only use the native output of this exact Cargo build (not stale DLLs elsewhere).
    $NativeRoots = @(Get-ChildItem "$BinaryDir\build\whisper-rs-sys-*\out\build\CMakeCache.txt" | Where-Object {
        (Get-Content $_ -Raw) -match 'GGML_BACKEND_DL:BOOL=ON'
    })
    if ($NativeRoots.Count -ne 1) { throw 'Expected exactly one dynamic whisper CMake build.' }
    $CpuVariants = @('x64', 'sse42', 'sandybridge', 'haswell', 'skylakex', 'cannonlake', 'cascadelake', 'icelake', 'alderlake')
    foreach ($Dll in (@('whisper', 'ggml', 'ggml-base', 'ggml-vulkan') + @($CpuVariants | ForEach-Object { "ggml-cpu-$_" }))) {
        $Candidates = @(Get-ChildItem $NativeRoots[0].Directory.FullName -Filter "$Dll.dll" -Recurse)
        if ($Candidates.Count -ne 1) { throw "Expected one $Dll.dll, found $($Candidates.Count)" }
        Copy-Item $Candidates[0].FullName $Stage
    }
    foreach ($Pe in Get-ChildItem $Stage -Recurse -File | Where-Object { $_.Extension -in @('.exe', '.dll') }) {
        $Imports = (& dumpbin.exe /DEPENDENTS $Pe.FullName | Out-String)
        if ($LASTEXITCODE -ne 0) { throw "dumpbin failed: $Pe" }
        $Imports | Set-Content (Join-Path $Dist "$($Pe.Name).imports.txt")
        if ($Imports -match '(?i)(vcruntime\w*|msvcp\w*|msvcr\w*|libomp\w*)\.dll' -or
            ($Pe.Name -ne 'ggml-vulkan.dll' -and $Imports -match '(?i)vulkan-1\.dll')) {
            throw "Unexpected runtime DLL dependency: $Pe"
        }
    }
    $Messages = @('[CustomMessages]')
    foreach ($Lang in @('en')) {
        $Strings = Get-Content "i18n\$Lang\installer.json" -Raw -Encoding UTF8 | ConvertFrom-Json
        $Messages += "$Lang.RemoveData=$($Strings.removeData)"
    }
    $MessagesFile = Join-Path $Dist 'messages.iss'
    [IO.File]::WriteAllLines($MessagesFile, $Messages, [Text.UTF8Encoding]::new($true))
    Run $Iscc @("/DAppVersion=$Version", "/DStageDir=$Stage", "/DOutputDir=$Dist", "/DMessagesFile=$MessagesFile", 'windows\installer\sayzen.iss')
    $Installer = Join-Path $Dist "Sayzen-$Version-setup.exe"
    $Imports = (& dumpbin.exe /DEPENDENTS $Installer | Out-String)
    if ($LASTEXITCODE -ne 0) { throw 'Installer import audit failed' }
    $Imports | Set-Content (Join-Path $Dist 'installer.imports.txt')
    if ($Imports -match '(?i)(vulkan-1|vcruntime\w*|msvcp\w*|msvcr\w*|libomp\w*)\.dll') {
        throw 'Unexpected installer runtime dependency'
    }
    Write-Output "Installer: $Dist\Sayzen-$Version-setup.exe"
} finally { Pop-Location }
