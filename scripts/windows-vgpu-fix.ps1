# Setup for Windows guests: applies every registry setting the NVIDIA driver
# (tested with 572.83 and 580.88) needs to start on an open-iov-rs vGPU.
#
# Run it INSIDE the Windows VM. Copy it to Downloads, open PowerShell and paste:
#
#   powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\Downloads\windows-vgpu-fix.ps1"
#
# Windows blocks scripts by default ("running scripts is disabled on this system",
# UnauthorizedAccess). This allows this one run and leaves the policy unchanged.
#
# New VM: run it, restart, install the driver, run it again, restart. After a
# driver update, or if code 43 stays after a crash: run it again and restart.
#
#   -Check   only show the current settings, change nothing
#   -Undo    put back the values from before the first run
#   -Force   run even if this does not look like a QEMU VM
#
# Never use it on a PC with a real NVIDIA card: RmForceGridDisplayless tells the
# driver that the card has no display outputs.

param([switch]$Check, [switch]$Undo, [switch]$Force, [switch]$NoPause)
$ErrorActionPreference = 'Stop'

$control  = 'HKLM:\SYSTEM\CurrentControlSet\Control'
$graphics = "$control\GraphicsDrivers"
$service  = 'HKLM:\SYSTEM\CurrentControlSet\Services\nvlddmkm'
$class    = "$control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}"
$saveDir  = Join-Path $env:ProgramData 'open-iov-rs'
$saveFile = Join-Path $saveDir 'windows-vgpu-fix-before.json'

function Stop-Here([int]$Code) {
    if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }
    exit $Code
}
function Get-Value([string]$Path, [string]$Name) {
    $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $item) { return $null }
    return $item.$Name
}

# Windows PowerShell returns a JSON array as one object, so unroll it.
function Read-Saved {
    if (-not (Test-Path -LiteralPath $saveFile)) { return }
    $list = Get-Content -Raw -LiteralPath $saveFile | ConvertFrom-Json
    foreach ($entry in $list) { $entry }
}

# The driver's own settings key: the one of each NVIDIA display device, plus any
# entry an NVIDIA display driver already owns.
function Get-DriverKeys {
    $names = @()
    foreach ($dev in @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object {
                $_.InstanceId -like 'PCI\VEN_10DE*' })) {
        $data = (Get-PnpDeviceProperty -InstanceId $dev.InstanceId -KeyName 'DEVPKEY_Device_Driver' `
                -ErrorAction SilentlyContinue).Data
        if ($data -match '^\{4d36e968-e325-11ce-bfc1-08002be10318\}\\(\d{4})$') { $names += $Matches[1] }
    }
    foreach ($key in @(Get-ChildItem -LiteralPath $class -ErrorAction SilentlyContinue)) {
        if ($key.PSChildName -match '^\d{4}$' -and "$($key.GetValue('DriverDesc'))" -like 'NVIDIA*') {
            $names += $key.PSChildName
        }
    }
    return @($names | Sort-Object -Unique | ForEach-Object { "$class\$_" })
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    foreach ($s in 'Check', 'Undo', 'Force', 'NoPause') {
        if ($PSBoundParameters.ContainsKey($s)) { $argList += " -$s" }
    }
    Write-Host 'Asking for administrator rights...'
    Start-Process powershell.exe -Verb RunAs -ArgumentList $argList
    exit 0
}

if ($Undo) {
    if (-not (Test-Path -LiteralPath $saveFile)) {
        Write-Host 'Nothing to undo: this script has not changed anything here.'
        Stop-Here 1
    }
    foreach ($old in @(Read-Saved)) {
        if (-not (Test-Path -LiteralPath $old.Path)) { continue }
        if ($null -eq $old.Value) {
            Remove-ItemProperty -LiteralPath $old.Path -Name $old.Name -ErrorAction SilentlyContinue
        } else {
            New-ItemProperty -LiteralPath $old.Path -Name $old.Name -Value $old.Value -PropertyType DWord -Force | Out-Null
        }
    }
    Remove-Item -LiteralPath $saveFile
    Write-Host 'The earlier values are back. Restart Windows.' -ForegroundColor Green
    Stop-Here 0
}

$computer = Get-CimInstance Win32_ComputerSystem
if (-not $Check -and -not $Force -and "$($computer.Manufacturer) $($computer.Model)" -notmatch 'QEMU|KVM') {
    Write-Host "This looks like a real PC ($($computer.Manufacturer) $($computer.Model)), not a QEMU VM." -ForegroundColor Red
    Write-Host 'Nothing was changed. On a real NVIDIA card this fix would turn off the display outputs.'
    Stop-Here 1
}

# HwSchMode=1 turns hardware GPU scheduling off; the host does not offer it.
# The longer timeouts keep Windows from resetting the GPU while the host works.
$settings = @(
    @{ Path = $graphics; Name = 'HwSchMode'; Value = 1 }
    @{ Path = $graphics; Name = 'TdrDelay'; Value = 30 }
    @{ Path = $graphics; Name = 'TdrDdiDelay'; Value = 30 }
    @{ Path = $service; Name = 'EnableGpuFirmware'; Value = 1 }
)
# Without EnableGpuFirmware here the driver crashes Windows (0x7E). Without
# RmForceGridDisplayless it reports a display output that Windows rejects (code 43).
$driverKeys = @(Get-DriverKeys)
foreach ($key in $driverKeys) {
    $settings += @{ Path = $key; Name = 'EnableGpuFirmware'; Value = 1 }
    $settings += @{ Path = $key; Name = 'RmForceGridDisplayless'; Value = 1 }
}

$saved = @(Read-Saved)
$wrong = 0
foreach ($s in $settings) {
    $now = Get-Value $s.Path $s.Name
    $label = "$(Split-Path $s.Path -Leaf)\$($s.Name)"
    if ($now -eq $s.Value) { Write-Host "  ok       $label = $now"; continue }
    $wrong++
    $was = if ($null -eq $now) { 'not set' } else { $now }
    if ($Check) { Write-Host "  WRONG    $label = $was, needs $($s.Value)" -ForegroundColor Yellow; continue }
    # Save the first value seen, before changing it.
    if (-not @($saved | Where-Object { $_.Path -eq $s.Path -and $_.Name -eq $s.Name })) {
        $saved += [pscustomobject]@{ Path = $s.Path; Name = $s.Name; Value = $now }
        New-Item -ItemType Directory -Force -Path $saveDir | Out-Null
        ConvertTo-Json -InputObject @($saved) | Set-Content -LiteralPath $saveFile -Encoding ascii
    }
    # New-Item -Force would erase an existing key, so create it only if missing.
    if (-not (Test-Path -LiteralPath $s.Path)) { New-Item -Path $s.Path | Out-Null }
    New-ItemProperty -LiteralPath $s.Path -Name $s.Name -Value $s.Value -PropertyType DWord -Force | Out-Null
    Write-Host "  changed  $label = $($s.Value) (was $was)" -ForegroundColor Green
}

# R580+ drivers count failed firmware starts here and then load the firmware at another
# offset, which does not work in a vGPU: after one crash code 43 would stay forever.
# It is the driver's own counter, so -Undo does not bring it back.
foreach ($key in $driverKeys) {
    $shift = Get-Value $key 'RmGspBootInitialShift'
    if (-not $shift) { continue }
    $wrong++
    $label = "$(Split-Path $key -Leaf)\RmGspBootInitialShift"
    if ($Check) { Write-Host "  WRONG    $label = $shift, left over from a failed start" -ForegroundColor Yellow; continue }
    Remove-ItemProperty -LiteralPath $key -Name 'RmGspBootInitialShift'
    Write-Host "  removed  $label (was $shift, left over from a failed start)" -ForegroundColor Green
}

Write-Host ''
foreach ($dev in @(Get-PnpDevice -PresentOnly -Class Display -ErrorAction SilentlyContinue | Where-Object {
            $_.InstanceId -like 'PCI\VEN_10DE*' })) {
    Write-Host "GPU right now: $($dev.FriendlyName): $($dev.Status) $($dev.Problem)"
}
if ($driverKeys.Count -eq 0) {
    Write-Host 'No NVIDIA driver entry was found, so the two driver settings could not be set yet.' -ForegroundColor Yellow
    Write-Host 'Restart, install the driver, then run this script again before restarting.'
} elseif ($Check) {
    if ($wrong) { Write-Host "$wrong setting(s) are wrong. Run this script without -Check to fix them." }
    else { Write-Host 'All settings are right.' -ForegroundColor Green }
} elseif ($wrong) {
    Write-Host 'Done. Restart Windows now.' -ForegroundColor Green
} else {
    Write-Host 'Everything was already set. Nothing changed.' -ForegroundColor Green
}
Stop-Here 0
