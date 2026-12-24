# Builds the native audio core and the app into windows/build/publish, with the .NET runtime included.
# Run scripts/bootstrap.ps1 once first. -Installer also builds the setup program into dist/ (needs Inno Setup 6).
param(
    [ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version = '0.0.1',
    [switch]$Installer
)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot\..").Path
$build = Join-Path $PSScriptRoot 'build'
$publish = Join-Path $build 'publish'

function Invoke-Native([scriptblock]$Command, [string]$What) {
    & $Command
    if ($LASTEXITCODE -ne 0) { throw "$What failed (exit code $LASTEXITCODE)" }
}

$private = Join-Path $root 'vendor\dotnet\dotnet.exe'
$dotnet = if (Test-Path $private) { $private } else { 'dotnet' }

Invoke-Native { cmake -S "$PSScriptRoot\core" -B "$build\core" -G 'Visual Studio 17 2022' -A x64 } 'cmake configure'
Invoke-Native { cmake --build "$build\core" --config Release } 'cmake build'
if (Test-Path $publish) { Remove-Item $publish -Recurse -Force }
Invoke-Native { & $dotnet publish "$PSScriptRoot\app\MicEnhancer.csproj" -c Release -r win-x64 --self-contained -p:Version=$Version -o $publish --nologo } 'dotnet publish'
Write-Host "Built $publish\Mic Enhancer.exe"

if ($Installer) {
    $bash = Join-Path (git --exec-path) '..\..\..\bin\bash.exe' # Git Bash; a plain "bash" can be WSL
    Push-Location $root
    $env:DOTNET_HOME = Split-Path (Get-Command $dotnet).Source # its license files go into the notices
    try { Invoke-Native { & $bash scripts/release/third-party-notices.sh windows/build/publish/THIRD_PARTY_NOTICES.md windows } 'third-party notices' }
    finally { Pop-Location }

    $iscc = @("${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe", "$env:ProgramFiles\Inno Setup 6\ISCC.exe", "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe") |
        Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $iscc) { throw 'Inno Setup 6 is not installed (https://jrsoftware.org/isinfo.php).' }
    Invoke-Native { & $iscc /Qp "/DVersion=$Version" "$PSScriptRoot\installer\setup.iss" } 'Inno Setup'
    $setup = "$root\dist\MicEnhancer-Setup-v$Version-windows-x64.exe"
    $hash = (Get-FileHash $setup -Algorithm SHA256).Hash.ToLower()
    [IO.File]::WriteAllText("$setup.sha256", "$hash  $(Split-Path $setup -Leaf)`n")
    Write-Host "Built $setup"
}
