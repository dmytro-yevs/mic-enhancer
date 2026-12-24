# Installs the setup program silently, checks the driver and the running app, and uninstalls everything.
# Made for a disposable machine (the release workflow): it installs a driver and changes the sound devices.
param([Parameter(Mandatory)][string]$Setup)
$ErrorActionPreference = 'Stop'
$app = Join-Path $env:LOCALAPPDATA 'Programs\Mic Enhancer'
$exe = Join-Path $app 'Mic Enhancer.exe'
$log = Join-Path $env:LOCALAPPDATA 'Mic Enhancer\log.txt'
$devices = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio'

function Invoke-Program([string]$Path, [string[]]$Arguments) {
    $process = Start-Process $Path $Arguments -Wait -PassThru
    if ($process.ExitCode -ne 0) { throw "$(Split-Path $Path -Leaf) $Arguments failed with exit code $($process.ExitCode)" }
}

# Name and state (1 = active) of the cable's devices.
function Get-CableDevice {
    foreach ($flow in 'Capture', 'Render') {
        foreach ($key in Get-ChildItem "$devices\$flow" -ErrorAction SilentlyContinue) {
            $properties = Get-ItemProperty "$($key.PSPath)\Properties"
            if ($properties.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6' -match 'VB-Audio') {
                [pscustomobject]@{ Flow = $flow; Name = $properties.'{a45c254e-df1c-4efd-8020-67d146a850e0},2'; State = (Get-ItemProperty $key.PSPath).DeviceState -band 0xFFFFFFF }
            }
        }
    }
}

try {
    Start-Service AudioEndpointBuilder, Audiosrv # off by default on Windows Server
    Invoke-Program $Setup '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/LOG=setup.log'
    foreach ($file in 'mic_enhancer_core.dll', 'DeepFilterNet3_onnx.tar.gz', 'LICENSE.md', 'THIRD_PARTY_NOTICES.md') {
        if (-not (Test-Path (Join-Path $app $file))) { throw "$file is not installed" }
    }
    $cable = @(Get-CableDevice)
    $cable | Format-Table | Out-String | Write-Host
    foreach ($name in 'Enhanced Microphone', 'Mic Enhancer Feed (do not select)') {
        if (-not ($cable | Where-Object { $_.Name -eq $name -and $_.State -eq 1 })) { throw "'$name' is not an active device" }
    }

    Start-Process $exe
    Start-Sleep 8
    if (-not (Get-Process 'Mic Enhancer' -ErrorAction SilentlyContinue)) { throw 'The app is not running' }
    $text = Get-Content $log -Raw
    if ($text -notmatch 'Driver found' -or $text -match 'Unexpected error|Could not load') { throw 'The app did not start properly' }

    # An update over the running app.
    Invoke-Program $Setup '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'

    Start-Process $exe
    Start-Sleep 4
    Invoke-Program (Join-Path $app 'unins000.exe') '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'
    Start-Sleep 5 # the uninstaller finishes from a copy of itself
    if (Get-Process 'Mic Enhancer' -ErrorAction SilentlyContinue) { throw 'The app is still running' }
    if (Test-Path $exe) { throw 'The app files are still there' }
    if (Get-CableDevice | Where-Object State -eq 1) { throw 'The driver is still installed' }
    Write-Host 'The setup program works: install, start, update, uninstall.'
} finally {
    if (Test-Path $log) { Write-Host '--- app log'; Get-Content $log }
    if (Test-Path setup.log) { Write-Host '--- setup log'; Get-Content setup.log -Tail 40 }
}
