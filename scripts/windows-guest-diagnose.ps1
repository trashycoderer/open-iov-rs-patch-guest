# Collects why the NVIDIA driver failed to install or start in a Windows guest.
# Run in the VM, in PowerShell as administrator, right after the failure:
#
#   powershell -ExecutionPolicy Bypass -File .\windows-guest-diagnose.ps1
#
# It only reads settings and logs, and writes one report file next to itself.
# The computer name and user name are removed from the report.

$ErrorActionPreference = 'Continue'
$report = New-Object System.Collections.Generic.List[string]
$findings = New-Object System.Collections.Generic.List[string]

function Add-Line([string]$Text) { $report.Add($Text) }
function Add-Head([string]$Text) { $report.Add(''); $report.Add("==== $Text ====") }
function Add-Finding([string]$Text) { $findings.Add($Text) }
function Get-RegValue([string]$Path, [string]$Name) {
    $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $item) { return $null }
    return $item.$Name
}
function Format-Value($Value) { if ($null -eq $Value) { 'not set' } else { "$Value" } }

# The logs are open in other processes, so they need shared access.
function Read-Shared([string]$Path) {
    $stream = $null
    try {
        $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite,Delete')
        $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::Default, $true)
        return @($reader.ReadToEnd() -split "`r?`n")
    } catch {
        Add-Line "Could not read ${Path}: $($_.Exception.Message)"
        return @()
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = (New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Add-Finding 'Not run as administrator, so parts of this report may be missing.' }

# ---- Windows -----------------------------------------------------------------
Add-Head 'Windows'
$cv = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
Add-Line ("{0} {1}, build {2}.{3}" -f (Get-RegValue $cv 'ProductName'), (Get-RegValue $cv 'DisplayVersion'),
    (Get-RegValue $cv 'CurrentBuildNumber'), (Get-RegValue $cv 'UBR'))
$secureBoot = try { Confirm-SecureBootUEFI -ErrorAction Stop } catch { 'unknown' }
Add-Line "Secure Boot: $secureBoot"
$guard = Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard -ClassName Win32_DeviceGuard -ErrorAction SilentlyContinue
if ($guard) {
    $hvci = @($guard.SecurityServicesRunning) -contains 2
    Add-Line "Memory Integrity (HVCI) running: $hvci"
    if ($hvci) { Add-Finding 'Memory Integrity is on. The upstream guide was only tested with it off.' }
}

# ---- Settings ----------------------------------------------------------------
Add-Head 'vGPU settings'
$hags = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode'
Add-Line "HwSchMode: $(Format-Value $hags) (needs 1)"
if ($hags -ne 1) { Add-Finding 'HwSchMode is not 1. Set it and reboot before installing the driver.' }

$svcPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\nvlddmkm'
$gspService = Get-RegValue $svcPath 'EnableGpuFirmware'
Add-Line "EnableGpuFirmware in Services\nvlddmkm: $(Format-Value $gspService) (needs 1)"
Add-Line "nvlddmkm driver file: $(Format-Value (Get-RegValue $svcPath 'ImagePath'))"
if ($gspService -ne 1) { Add-Finding 'EnableGpuFirmware is not 1 in Services\nvlddmkm.' }

$class = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
foreach ($key in Get-ChildItem -LiteralPath $class -ErrorAction SilentlyContinue) {
    if ($key.PSChildName -notmatch '^\d{4}$') { continue }
    $match = Get-RegValue $key.PSPath 'MatchingDeviceId'
    if ("$match" -notmatch 'ven_10de') { continue }
    $value = Get-RegValue $key.PSPath 'EnableGpuFirmware'
    Add-Line ("EnableGpuFirmware in class key {0}: {1} ({2}, driver {3})" -f $key.PSChildName,
        (Format-Value $value), $match, (Get-RegValue $key.PSPath 'DriverVersion'))
    if ($value -ne 1) {
        Add-Finding "EnableGpuFirmware is not 1 in the display class key $($key.PSChildName)."
    }
}

# ---- Device ------------------------------------------------------------------
Add-Head 'NVIDIA devices'
$codes = @{
    0 = 'working'; 1 = 'not configured'; 10 = 'the driver could not start'; 14 = 'needs a reboot'
    18 = 'the driver must be reinstalled'; 22 = 'disabled'; 28 = 'no driver installed'
    31 = 'Windows could not load the driver'; 37 = 'the driver failed to initialize'
    39 = 'the driver file is missing or damaged'; 43 = 'the driver reported a failure'
    52 = 'the driver signature was rejected'
}
$devices = @(Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue | Where-Object { $_.PNPDeviceID -like 'PCI\VEN_10DE*' })
$gpuIds = @()
if ($devices.Count -eq 0) {
    Add-Line 'none'
    Add-Finding 'Windows sees no NVIDIA device. Check the PCI device in the VM settings.'
}
foreach ($dev in $devices) {
    $code = [int]$dev.ConfigManagerErrorCode
    $meaning = if ($codes.ContainsKey($code)) { $codes[$code] } else { 'see Device Manager' }
    Add-Line "$($dev.Name)"
    Add-Line "  id: $($dev.PNPDeviceID)"
    Add-Line "  code: $code ($meaning)"
    foreach ($prop in 'DEVPKEY_Device_ProblemStatus', 'DEVPKEY_Device_DriverVersion', 'DEVPKEY_Device_DriverInfPath', 'DEVPKEY_Device_Service') {
        $data = (Get-PnpDeviceProperty -InstanceId $dev.PNPDeviceID -KeyName $prop -ErrorAction SilentlyContinue).Data
        if ($null -eq $data) { continue }
        if ($prop -eq 'DEVPKEY_Device_ProblemStatus') { $data = '0x{0:X8}' -f $data }
        Add-Line "  $($prop -replace 'DEVPKEY_Device_', ''): $data"
    }
    if ($code -ne 0) { Add-Finding "Device Manager code $code on '$($dev.Name)': $meaning." }
    if ($dev.PNPDeviceID -match 'DEV_([0-9A-Fa-f]{4})&SUBSYS_([0-9A-Fa-f]{8})') {
        $gpuIds += [pscustomobject]@{ Device = $Matches[1]; Subsys = $Matches[2] }
    }
}

# ---- Does the extracted driver list this card? -------------------------------
Add-Head 'Extracted driver packages (C:\NVIDIA)'
# Without the check, PowerShell searches the whole drive when the folder is missing.
$infs = @()
if (Test-Path -LiteralPath 'C:\NVIDIA') {
    $infs = @(Get-ChildItem -LiteralPath 'C:\NVIDIA' -Recurse -Filter 'nv_disp*.inf' -ErrorAction SilentlyContinue)
}
if ($infs.Count -eq 0) { Add-Line 'none found' }
foreach ($inf in $infs) {
    $text = Read-Shared $inf.FullName
    Add-Line "$($inf.FullName)"
    Add-Line "  $(($text | Where-Object { $_ -match '^\s*DriverVer' } | Select-Object -First 1))"
    foreach ($id in $gpuIds) {
        $rows = @($text | Where-Object { $_ -match "DEV_$($id.Device)" })
        $exact = @($rows | Where-Object { $_ -match "SUBSYS_$($id.Subsys)" })
        $generic = @($rows | Where-Object { $_ -notmatch 'SUBSYS_' })
        Add-Line "  DEV_$($id.Device): $($rows.Count) entries, $($exact.Count) for this exact board, $($generic.Count) for any board"
        if ($exact.Count -eq 0 -and $generic.Count -eq 0) {
            Add-Finding "$($inf.Name) has no entry for this card (DEV_$($id.Device), SUBSYS_$($id.Subsys))."
        }
    }
}

# ---- Windows driver installation log -----------------------------------------
Add-Head 'Driver installation log (setupapi.dev.log, last NVIDIA entries)'
$setup = Read-Shared "$env:windir\INF\setupapi.dev.log"
$sections = New-Object System.Collections.Generic.List[object]
$current = $null
foreach ($line in $setup) {
    if ($line -like '>>>  `[*') { $current = New-Object System.Collections.Generic.List[string] }
    if ($null -ne $current) {
        $current.Add($line)
        if ($line -like '<<<  `[Exit status*') { $sections.Add($current); $current = $null }
    }
}
$nvidia = @($sections | Where-Object { ($_ -join "`n") -match 'VEN_10DE|nv_disp|nvlddmkm' })
if ($nvidia.Count -eq 0) {
    Add-Line 'none'
    Add-Finding 'Windows has no record of installing an NVIDIA driver, so the installer stopped before that step.'
}
foreach ($section in @($nvidia | Select-Object -Last 6)) {
    Add-Line ''
    $errors = @($section | Where-Object { $_ -match '^!!!|^!  ' })
    if ($section.Count -le 160) { $section | ForEach-Object { Add-Line $_ } } else {
        $section | Select-Object -First 30 | ForEach-Object { Add-Line $_ }
        Add-Line "... $($section.Count - 110) lines left out, errors among all lines follow ..."
        $errors | Select-Object -Last 40 | ForEach-Object { Add-Line $_ }
        Add-Line '... end of the entry ...'
        $section | Select-Object -Last 80 | ForEach-Object { Add-Line $_ }
    }
}
if ($nvidia.Count -gt 0) {
    $last = $nvidia[-1]
    $fatal = @($last | Where-Object { $_ -match '^!!!' }) | Select-Object -First 1
    if ($fatal) { Add-Finding "Last NVIDIA install entry: $($fatal.Trim())" }
    $exit = @($last | Where-Object { $_ -like '<<<  `[Exit status*' }) | Select-Object -Last 1
    if ($exit -and $exit -notmatch 'SUCCESS') { Add-Finding "Last NVIDIA install entry ended with $($exit.Trim('<', ' '))" }
}

# ---- NVIDIA installer logs ---------------------------------------------------
Add-Head 'NVIDIA installer logs (error lines from the last 3 days)'
$roots = @("$env:ProgramData\NVIDIA", "$env:ProgramData\NVIDIA Corporation", "$env:ProgramFiles\NVIDIA Corporation",
    'C:\NVIDIA') | Where-Object { Test-Path -LiteralPath $_ }
# Temp folders can hold very many files, so only their top level and NVIDIA folders are searched.
$roots += @($env:TEMP, "$env:windir\Temp" | Where-Object { $_ -and (Test-Path -LiteralPath $_) } |
    ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter 'nv*' -ErrorAction SilentlyContinue } | ForEach-Object { $_.FullName })
$logs = @($roots | ForEach-Object { Get-ChildItem -LiteralPath $_ -Recurse -File -ErrorAction SilentlyContinue } |
    Where-Object { $_.Name -match '\.log(\.|$)' -and $_.LastWriteTime -gt (Get-Date).AddDays(-3) -and $_.FullName -match 'nv' } |
    Sort-Object FullName -Unique | Sort-Object LastWriteTime | Select-Object -Last 12)
if ($logs.Count -eq 0) { Add-Line 'none' }
foreach ($log in $logs) {
    Add-Line "-- $($log.FullName) ($($log.LastWriteTime))"
    Read-Shared $log.FullName | Where-Object { $_ -match 'error|fail|0x[89ae][0-9a-f]{7}' } |
        Select-Object -Last 25 | ForEach-Object { Add-Line "  $_" }
}

# ---- Event log ---------------------------------------------------------------
Add-Head 'System events from the last 3 days'
$events = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = (Get-Date).AddDays(-3) } -ErrorAction SilentlyContinue |
    Where-Object {
        $_.ProviderName -match 'nvlddmkm|^Display$|WHEA' -or
        ($_.ProviderName -match 'Kernel-PnP|UserPnp|Service Control Manager' -and $_.Message -match 'nvidia|nvlddmkm|VEN_10DE') -or
        ($_.ProviderName -match 'BugCheck|WER-SystemErrorReporting|Kernel-Power' -and $_.Id -in 1001, 41)
    } | Select-Object -First 40)
if ($events.Count -eq 0) { Add-Line 'none' }
foreach ($entry in $events) {
    $message = ("$($entry.Message)" -replace '\s+', ' ')
    if (-not $message.Trim()) { $message = ($entry.Properties | ForEach-Object { $_.Value }) -join ' | ' }
    Add-Line ("{0:yyyy-MM-dd HH:mm:ss} {1} {2}: {3}" -f $entry.TimeCreated, $entry.ProviderName, $entry.Id,
        $message.Substring(0, [Math]::Min(400, $message.Length)))
}
$dumps = @("$env:windir\Minidump", "$env:windir\LiveKernelReports" | Where-Object { Test-Path -LiteralPath $_ } |
    ForEach-Object { Get-ChildItem -LiteralPath $_ -Recurse -Filter *.dmp -ErrorAction SilentlyContinue } |
    Where-Object { $_.LastWriteTime -gt (Get-Date).AddDays(-3) })
foreach ($dump in $dumps) { Add-Line "crash dump: $($dump.FullName) ($($dump.LastWriteTime))" }
if ($dumps.Count -gt 0) { Add-Finding "Windows saved $($dumps.Count) crash dump(s) in the last 3 days." }

# ---- Write -------------------------------------------------------------------
if ($findings.Count -eq 0) { $findings.Add('No known problem found. Send the whole report.') }
$text = (@('==== Findings ====') + ($findings | Select-Object -Unique | ForEach-Object { "- $_" }) + $report) -join "`r`n"
foreach ($private in @($env:USERNAME, $env:COMPUTERNAME) | Where-Object { $_ -and $_.Length -ge 3 }) {
    $text = $text -replace "(?<![A-Za-z0-9])$([regex]::Escape($private))(?![A-Za-z0-9])", '<removed>'
}
$folder = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$out = Join-Path $folder ("windows-gpu-report-{0:yyyyMMdd-HHmmss}.txt" -f (Get-Date))
[IO.File]::WriteAllText($out, $text, (New-Object Text.UTF8Encoding($false)))

Write-Host ''
Write-Host 'Findings:'
$findings | Select-Object -Unique | ForEach-Object { Write-Host "- $_" }
Write-Host ''
Write-Host "Full report: $out"
