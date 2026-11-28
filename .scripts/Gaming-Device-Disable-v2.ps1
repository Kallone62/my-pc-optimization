#requires -RunAsAdministrator
<#
.SYNOPSIS
  Legacy gaming-device audit and restore helper.

.DESCRIPTION
  The gaming launcher no longer disables devices. This helper cannot disable
  any device. Audit is the default and does not change device state.
  Restore explicitly re-enables only devices recorded as disabled by the
  previous v2 script, using the existing managed state file.

.EXAMPLE
  .\Gaming-Device-Disable-v2.ps1 -Mode Restore
#>

[CmdletBinding()]
param(
    [ValidateSet('Audit','Restore')]
    [string]$Mode = 'Audit'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$PackRoot  = Split-Path -Parent $PSScriptRoot
$StateDir  = Join-Path $PackRoot 'State\Devices'
$LogDir    = Join-Path $PackRoot 'Logs\Devices'
$StateFile = Join-Path $StateDir 'disabled-devices-v2.json'
$LogFile   = Join-Path $LogDir 'device-disable-v2.log'

New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

function Write-Log {
    param([Parameter(Mandatory)][string]$Message)

    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line
}

function Get-DeviceProblemCode {
    param([Parameter(Mandatory)][string]$InstanceId)

    try {
        $p = Get-PnpDeviceProperty `
            -InstanceId $InstanceId `
            -KeyName 'DEVPKEY_Device_ProblemCode' `
            -ErrorAction Stop

        if ($null -eq $p.Data) {
            return $null
        }

        return [int]$p.Data
    }
    catch {
        return $null
    }
}

function Get-ManagedStateItems {
    if (-not (Test-Path -LiteralPath $StateFile)) {
        return @()
    }

    try {
        $state = Get-Content -LiteralPath $StateFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        return @($state.Disabled)
    }
    catch {
        Write-Log ("WARNING: Could not read existing state file; preserving it as backup before continuing. {0}" -f $_.Exception.Message)

        try {
            $backup = '{0}.corrupt-{1}.bak' -f $StateFile, (Get-Date -Format 'yyyyMMdd-HHmmss')
            Copy-Item -LiteralPath $StateFile -Destination $backup -Force
            Write-Log ("Corrupt/unreadable state backup: {0}" -f $backup)
        }
        catch {
            Write-Log ("WARNING: Could not back up unreadable state file: {0}" -f $_.Exception.Message)
        }

        return @()
    }
}

function Save-ManagedState {
    param([Parameter(Mandatory)][object[]]$Items)

    $deduped = @(
        $Items |
        Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.InstanceId) } |
        Group-Object { ([string]$_.InstanceId).ToUpperInvariant() } |
        ForEach-Object { $_.Group[0] }
    )

    $state = [pscustomobject]@{
        Version   = 3
        UpdatedAt = (Get-Date).ToString('o')
        Computer  = $env:COMPUTERNAME
        Disabled  = $deduped
    }

    $tmp = "$StateFile.tmp"

    $state |
        ConvertTo-Json -Depth 6 |
        Set-Content -LiteralPath $tmp -Encoding utf8

    Move-Item -LiteralPath $tmp -Destination $StateFile -Force
}

function Get-DeviceChildren {
    param([Parameter(Mandatory)][string]$InstanceId)

    try {
        $p = Get-PnpDeviceProperty `
            -InstanceId $InstanceId `
            -KeyName 'DEVPKEY_Device_Children' `
            -ErrorAction Stop

        return @($p.Data | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    }
    catch {
        return @()
    }
}

function Test-SataControllerSafeToDisable {
    param([Parameter(Mandatory)]$Device)

    $reasons = New-Object System.Collections.Generic.List[string]

    # Any disk Windows explicitly identifies as SATA => do not disable.
    try {
        $sataDisks = @(
            Get-Disk -ErrorAction Stop |
            Where-Object { [string]$_.BusType -eq 'SATA' }
        )

        if ($sataDisks.Count -gt 0) {
            $reasons.Add("Windows reports $($sataDisks.Count) SATA disk(s).")
        }
    }
    catch {
        $reasons.Add('Could not verify disk bus types.')
    }

    # Conservative check: if the AHCI controller has PnP children, assume it may be in use.
    $children = @(Get-DeviceChildren -InstanceId $Device.InstanceId)
    if ($children.Count -gt 0) {
        $reasons.Add("AHCI controller has $($children.Count) PnP child device(s).")
    }

    # If a physical/optical ATA/SATA-looking device is present, skip.
    try {
        $diskDrives = @(
            Get-CimInstance Win32_DiskDrive -ErrorAction Stop |
            Where-Object {
                ([string]$_.InterfaceType -match '(?i)IDE|ATA') -or
                ([string]$_.PNPDeviceID -match '(?i)^IDE\\|^SCSI\\.*ATA')
            }
        )

        if ($diskDrives.Count -gt 0) {
            $reasons.Add("Detected $($diskDrives.Count) ATA/IDE-looking disk device(s).")
        }
    }
    catch {
        $reasons.Add('Could not complete ATA/IDE disk cross-check.')
    }

    if ($reasons.Count -gt 0) {
        return [pscustomobject]@{
            Safe    = $false
            Reasons = @($reasons)
        }
    }

    return [pscustomobject]@{
        Safe    = $true
        Reasons = @()
    }
}

function Test-HardExcluded {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$InstanceId
    )

    if ($Name -match '(?i)I226|Ethernet Controller|Corsair|HS80|USB Input Device|USB Composite Device|Root Hub|Host Controller|Root Port|Upstream Switch|Downstream Switch|NVM Express|NVMe|SMBUS|GPIO|I2C|PSP|3D V-Cache|Application Compatibility|Provisioning|ACPI|Hyper-V|TPM|High precision event timer|WAN Miniport') {
        return $true
    }

    if ($InstanceId -match '(?i)VID_1B1C') {
        return $true
    }

    return $false
}

function Get-SafeTargets {
    $devices = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue)

    foreach ($d in $devices) {
        $name = [string]$d.FriendlyName
        $cls  = [string]$d.Class
        $id   = [string]$d.InstanceId

        if ([string]::IsNullOrWhiteSpace($name) -or [string]::IsNullOrWhiteSpace($id)) {
            continue
        }

        if (Test-HardExcluded -Name $name -InstanceId $id) {
            continue
        }

        # Bluetooth radio only.
        if (
            $cls -eq 'Bluetooth' -and
            $name -match '(?i)^(Generic Bluetooth Adapter|Intel\(R\) Wireless Bluetooth\(R\)|Realtek Bluetooth Adapter|MediaTek Bluetooth Adapter|.*Bluetooth.*Adapter)$'
        ) {
            [pscustomobject]@{
                Category   = 'Bluetooth radio'
                Name       = $name
                Class      = $cls
                InstanceId = $id
                Reason     = 'Bluetooth is unused; radio endpoint only.'
            }
            continue
        }

        # Wi-Fi/WLAN. Includes the machine's already user-verified generic Network Controller.
        if (
            (
                ($cls -eq 'Net' -and $name -match '(?i)(Wi-?Fi|Wireless|WLAN|802\.11)') -or
                ($name -match '(?i)^Network Controller$')
            ) -and
            $name -notmatch '(?i)(Bluetooth|Virtual|VPN|Hyper-V|I226|Ethernet)'
        ) {
            [pscustomobject]@{
                Category   = 'Wi-Fi adapter'
                Name       = $name
                Class      = $cls
                InstanceId = $id
                Reason     = 'Wi-Fi is unused.'
            }
            continue
        }

        # NVIDIA HDMI / DisplayPort audio function only.
        if (
            $name -match '(?i)^NVIDIA High Definition Audio( Controller)?$'
        ) {
            [pscustomobject]@{
                Category   = 'NVIDIA display audio'
                Name       = $name
                Class      = $cls
                InstanceId = $id
                Reason     = 'HDMI/DP audio is unused.'
            }
            continue
        }

        # Realtek USB audio. Corsair/HS80 is hard-excluded above.
        if (
            $name -match '(?i)^Realtek USB2\.0 Audio$'
        ) {
            [pscustomobject]@{
                Category   = 'Realtek USB audio'
                Name       = $name
                Class      = $cls
                InstanceId = $id
                Reason     = 'Onboard/unused Realtek USB audio endpoint.'
            }
            continue
        }

        # ASUS AURA USB LED controller only. No generic USB/RGB matching.
        if (
            $name -match '(?i)^AURA LED Controller$'
        ) {
            [pscustomobject]@{
                Category   = 'AURA RGB controller'
                Name       = $name
                Class      = $cls
                InstanceId = $id
                Reason     = 'RGB is unused; exact AURA LED Controller match.'
            }
            continue
        }

        # SATA controller only if conservative safety checks pass.
        if (
            $name -match '(?i)^Standard SATA AHCI Controller$'
        ) {
            $safety = Test-SataControllerSafeToDisable -Device $d

            if ($safety.Safe) {
                [pscustomobject]@{
                    Category   = 'Unused SATA AHCI'
                    Name       = $name
                    Class      = $cls
                    InstanceId = $id
                    Reason     = 'No SATA disk or PnP child detected; controller appears unused.'
                }
            }
            else {
                Write-Host ''
                Write-Host 'SATA AHCI controller NOT targeted:' -ForegroundColor Yellow
                Write-Host ('  {0}' -f $name) -ForegroundColor Yellow
                foreach ($r in $safety.Reasons) {
                    Write-Host ('  - {0}' -f $r) -ForegroundColor Yellow
                }
            }

            continue
        }
    }
}

function Show-AsusRgbSoftware {
    $svcPatterns = '(?i)Aura|LightingService|Armoury|ROG Live|ASUS'

    $services = @(
        Get-Service -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -match $svcPatterns -or $_.DisplayName -match $svcPatterns
        }
    )

    if ($services.Count -gt 0) {
        Write-Host ''
        Write-Host 'ASUS/Aura-related services found (REPORT ONLY; not changed):' -ForegroundColor Yellow
        $services |
            Select-Object Status, Name, DisplayName |
            Sort-Object Name |
            Format-Table -AutoSize
    }
}

function Enable-Instance {
    param(
        [Parameter(Mandatory)][string]$InstanceId,
        [string]$Name = $InstanceId
    )

    Write-Log ("ENABLE request: {0} | {1}" -f $Name, $InstanceId)

    & "$env:windir\System32\pnputil.exe" /enable-device "$InstanceId"
    $code = $LASTEXITCODE

    if ($code -eq 0) {
        Write-Log ("ENABLED: {0}" -f $Name)
        return $true
    }

    Write-Log ("FAILED ({0}): {1}" -f $code, $Name)
    return $false
}

Write-Host ''
Write-Host '=== Legacy Gaming Device Audit / Restore ===' -ForegroundColor Cyan
Write-Host ('Mode: {0}' -f $Mode) -ForegroundColor Cyan
Write-Host ''

if ($Mode -eq 'Restore') {
    $items = @(Get-ManagedStateItems)

    if ($items.Count -eq 0) {
        Write-Host 'No devices are currently recorded as managed-disabled.' -ForegroundColor Yellow
        exit 0
    }

    $remaining = @()
    $restoreFailures = 0

    foreach ($item in $items) {
        $id = [string]$item.InstanceId
        $name = [string]$item.Name
        $problemCode = Get-DeviceProblemCode -InstanceId $id

        if ($problemCode -ne 22) {
            Write-Log ("ALREADY ENABLED / NOT CODE 22: {0} | {1}" -f $name, $id)
            continue
        }

        if (-not (Enable-Instance -InstanceId $id -Name $name)) {
            $remaining += $item
            $restoreFailures++
        }
    }

    Save-ManagedState -Items $remaining

    Write-Host ''
    if ($restoreFailures -eq 0) {
        Write-Host 'Restore completed. Managed state is now clean.' -ForegroundColor Green
        exit 0
    }

    Write-Host ("Restore completed with {0} failure(s). Failed entries remain in the state file." -f $restoreFailures) -ForegroundColor Red
    exit 1
}

$targets = @(Get-SafeTargets)

if ($targets.Count -eq 0) {
    Write-Host 'No previously eligible targets matched on this install.' -ForegroundColor Yellow
}
else {
    Write-Host 'Previously eligible targets (audit only):' -ForegroundColor Green
    $targets |
        Select-Object Category, Name, Class, InstanceId |
        Format-Table -AutoSize
}

Show-AsusRgbSoftware

Write-Host ''
Write-Host 'AUDIT ONLY: no devices were changed.' -ForegroundColor Cyan
Write-Host 'To restore previously managed devices, run explicitly:'
Write-Host '  .\Gaming-Device-Disable-v2.ps1 -Mode Restore'
exit 0
