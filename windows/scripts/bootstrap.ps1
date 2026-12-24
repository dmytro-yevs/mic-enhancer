# Fetches the pinned build dependencies into vendor/ and builds the DeepFilterNet C library.
# Needs git, Rust (x86_64-pc-windows-msvc) and the Visual Studio C++ build tools.
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$vendor = Join-Path $root 'vendor'
$df = Join-Path $vendor 'DeepFilterNet'
$commit = '7b14b895fe7fc42cab72b4a4c1e49c982bd6404b' # keep in sync with scripts/bootstrap.sh
$target = 'x86_64-pc-windows-msvc'

function Invoke-Native([scriptblock]$Command, [string]$What) {
    & $Command
    if ($LASTEXITCODE -ne 0) { throw "$What failed (exit code $LASTEXITCODE)" }
}

New-Item -ItemType Directory -Force $vendor | Out-Null
if (-not (Test-Path "$df\.git")) {
    Invoke-Native { git init -q $df } 'git init'
    Invoke-Native { git -C $df remote add origin https://github.com/Rikorose/DeepFilterNet.git } 'git remote add'
}
if ((git -C $df rev-parse -q --verify HEAD) -ne $commit) {
    Invoke-Native { git -C $df fetch -q --depth 1 origin $commit } 'git fetch'
    Invoke-Native { git -C $df checkout -q $commit } 'git checkout'
}

# crt-static: the finished DLL must not depend on the Visual C++ redistributable.
# --remap-path-prefix: panic messages name source paths; keep the builder's home directory out.
$separator = [string][char]0x1f
$env:CARGO_ENCODED_RUSTFLAGS = @('-C', 'target-feature=+crt-static', "--remap-path-prefix=$env:USERPROFILE=~") -join $separator
Push-Location $df
try {
    Invoke-Native { cargo build --release --target $target -p deep_filter --no-default-features --features capi --lib } 'cargo build'
} finally {
    Pop-Location
    Remove-Item Env:CARGO_ENCODED_RUSTFLAGS
}

# The app targets .NET 10. Use an installed SDK when there is one, else a private copy in vendor/.
$sdks = if (Get-Command dotnet -ErrorAction SilentlyContinue) { dotnet --list-sdks } else { @() }
if (-not ($sdks -match '^10\.') -and -not (Test-Path "$vendor\dotnet\dotnet.exe")) {
    $installer = Join-Path $vendor 'dotnet-install.ps1'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest https://dot.net/v1/dotnet-install.ps1 -OutFile $installer -UseBasicParsing
    & $installer -Channel 10.0 -InstallDir "$vendor\dotnet" -NoPath
}
Write-Host 'Dependencies are ready.'
