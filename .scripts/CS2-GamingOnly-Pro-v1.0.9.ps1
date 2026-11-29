#requires -Version 5.1

<#
.SYNOPSIS
    Personal Windows 11 preferences for the CS2 gaming account.
.DESCRIPTION
    Applies personal user-interface and desktop input preferences, exact
    casual-game and OneDrive removal, and disables Energy Efficient Ethernet
    on physical adapters exposing *EEE. Other networking, power, security,
    services, updates and gaming infrastructure remain untouched.
    Does not restore changes made by older scripts.
#>

# ---------------------------------------------------------------------------
# LAUNCH BOOTSTRAP
# ---------------------------------------------------------------------------
# Use elevated 64-bit Windows PowerShell 5.1 for the retained app-removal path. If launched normally, from 32-bit PowerShell, or
# from PowerShell 7, relaunch this same file in the required host and request
# UAC elevation automatically. The new process keeps the same user identity,
# which is important because HKCU/AppX work must target the gaming account.
function Test-IsAdministratorToken {
    $Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $Principal = New-Object -TypeName Security.Principal.WindowsPrincipal -ArgumentList $Identity
    return $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

$NeedsWindowsPowerShell = ($PSVersionTable.PSEdition -ne 'Desktop')
$Needs64Bit             = (-not [Environment]::Is64BitProcess)
$NeedsElevation         = (-not (Test-IsAdministratorToken))

if ($NeedsWindowsPowerShell -or $Needs64Bit -or $NeedsElevation) {
    if ([string]::IsNullOrWhiteSpace($PSCommandPath)) {
        throw 'This baseline must be launched from its .ps1 file so it can relaunch itself in elevated 64-bit Windows PowerShell 5.1.'
    }

    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        $WindowsPowerShellExe = Join-Path $env:SystemRoot 'Sysnative\WindowsPowerShell\v1.0\powershell.exe'
    }
    else {
        $WindowsPowerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }

    if (-not (Test-Path -LiteralPath $WindowsPowerShellExe)) {
        throw "64-bit Windows PowerShell 5.1 was not found at: $WindowsPowerShellExe"
    }

    $WorkingDirectory = Split-Path -Parent $PSCommandPath
    $ArgumentLine = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath

    try {
        $Child = Start-Process `
            -FilePath $WindowsPowerShellExe `
            -ArgumentList $ArgumentLine `
            -WorkingDirectory $WorkingDirectory `
            -Verb RunAs `
            -Wait -PassThru `
            -ErrorAction Stop
    }
    catch {
        throw "Could not relaunch the baseline with administrator rights: $($_.Exception.Message)"
    }

    exit $Child.ExitCode
}

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptVersion = '1.0.9'
$TargetWorkload = 'Steam / Counter-Strike 2 / FACEIT Anti-Cheat'


# ============================================================================
# 00 - SAFETY / PRECONDITIONS
# ============================================================================

function Get-CurrentWindowsInfo {
    $CurrentVersion = Get-ItemProperty `
        -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' `
        -ErrorAction Stop

    [pscustomobject]@{
        ProductName    = [string]$CurrentVersion.ProductName
        EditionID      = [string]$CurrentVersion.EditionID
        DisplayVersion = [string]$CurrentVersion.DisplayVersion
        CurrentBuild   = [string]$CurrentVersion.CurrentBuild
        UBR            = [int]$CurrentVersion.UBR
    }
}

function Assert-TargetUserContext {
    [CmdletBinding()]
    param ()

    # This baseline writes HKCU settings and removes only the listed casual games.
    # UAC elevation with the same user is fine, but "Run as different user" would
    # silently target the administrator account instead of the interactive gaming
    # account. Compare the current token SID with Explorer in this same session.
    $CurrentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $CurrentSid = [string]$CurrentIdentity.User.Value
    $CurrentSessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId

    $Explorer = @(
        Get-CimInstance Win32_Process `
            -Filter "Name='explorer.exe'" `
            -ErrorAction Stop |
            Where-Object { [int]$_.SessionId -eq $CurrentSessionId }
    ) | Select-Object -First 1

    if ($null -eq $Explorer) {
        throw 'No Explorer shell was found in the current session. Run this script interactively from the target gaming account, then elevate that same PowerShell session.'
    }

    $OwnerResult = Invoke-CimMethod `
        -InputObject $Explorer `
        -MethodName GetOwnerSid `
        -ErrorAction Stop

    $ExplorerOwnerSid = [string]$OwnerResult.Sid
    if ([string]::IsNullOrWhiteSpace($ExplorerOwnerSid)) {
        throw 'Could not resolve the interactive Explorer owner SID. Aborting to avoid writing HKCU settings to the wrong user profile.'
    }

    if (-not [string]::Equals($CurrentSid, $ExplorerOwnerSid, [StringComparison]::OrdinalIgnoreCase)) {
        throw "The elevated PowerShell token belongs to a different user than the interactive gaming session. Current SID: $CurrentSid; Explorer SID: $ExplorerOwnerSid. Elevate PowerShell from the target gaming account instead of using different administrator credentials."
    }

    Write-Host "[CONTEXT] Interactive target user: $($CurrentIdentity.Name)"
}

function Assert-TargetEnvironment {
    if ($PSVersionTable.PSEdition -ne 'Desktop') {
        throw 'Execution-host bootstrap failed: this baseline requires 64-bit Windows PowerShell 5.1 (powershell.exe).'
    }

    if (-not [Environment]::Is64BitProcess) {
        throw 'Execution-host bootstrap failed: this baseline requires a 64-bit PowerShell process.'
    }

    $Windows = Get-CurrentWindowsInfo

    if ([int]$Windows.CurrentBuild -lt 22000) {
        throw "This script targets Windows 11. Detected build: $($Windows.CurrentBuild)."
    }

    if ($Windows.EditionID -ne 'Professional') {
        throw "This script targets Windows 11 Pro. Detected EditionID: $($Windows.EditionID)."
    }

    Write-Host "Windows : $($Windows.ProductName) $($Windows.DisplayVersion) build $($Windows.CurrentBuild).$($Windows.UBR)"
    Write-Host "Target  : $TargetWorkload (script v$ScriptVersion)"
}

$PackRoot = Split-Path -Parent $PSScriptRoot
$LogRoot = Join-Path $PackRoot 'Logs\CS2'
New-Item -ItemType Directory -Path $LogRoot -Force | Out-Null
$LogFile = Join-Path $LogRoot ("apply-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))
Start-Transcript -Path $LogFile -Force | Out-Null

# ============================================================================
# HELPERS
# ============================================================================

function Get-RegistryValueState {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Name
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{
            Exists = $false
            Kind   = $null
            Value  = $null
        }
    }

    $Key = Get-Item -LiteralPath $Path -ErrorAction Stop
    $Exists = @($Key.GetValueNames()) -ccontains $Name
    if (-not $Exists) {
        return [pscustomobject]@{
            Exists = $false
            Kind   = $null
            Value  = $null
        }
    }

    [pscustomobject]@{
        Exists = $true
        Kind   = $Key.GetValueKind($Name)
        Value  = $Key.GetValue(
            $Name,
            $null,
            [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames
        )
    }
}

function Set-RegistryDword {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [uint32]$Value
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -Path $Path -Force -ErrorAction Stop | Out-Null
    }

    $State = Get-RegistryValueState -Path $Path -Name $Name
    if ($State.Exists -and
        $State.Kind -eq [Microsoft.Win32.RegistryValueKind]::DWord -and
        [uint32]$State.Value -eq $Value) {
        return
    }

    New-ItemProperty `
        -LiteralPath $Path `
        -Name $Name `
        -PropertyType DWord `
        -Value $Value `
        -Force `
        -ErrorAction Stop | Out-Null

    Write-Host "[APPLIED] $Path :: $Name = $Value"
}

function Set-RegistryString {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Value
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -Path $Path -Force -ErrorAction Stop | Out-Null
    }

    $State = Get-RegistryValueState -Path $Path -Name $Name
    if ($State.Exists -and
        $State.Kind -eq [Microsoft.Win32.RegistryValueKind]::String -and
        [string]$State.Value -ceq $Value) {
        return
    }

    New-ItemProperty `
        -LiteralPath $Path `
        -Name $Name `
        -PropertyType String `
        -Value $Value `
        -Force `
        -ErrorAction Stop | Out-Null

    Write-Host "[APPLIED] $Path :: $Name = $Value"
}

function Set-DesktopWallpaperBlack {
    [CmdletBinding()]
    param ()

    # Use a real 1x1 black BMP without enforcing a wallpaper-lock policy.
    $AssetRoot = Join-Path $PackRoot 'State\CS2\Assets'
    New-Item -ItemType Directory -Path $AssetRoot -Force -ErrorAction Stop | Out-Null
    $WallpaperPath = Join-Path $AssetRoot 'Desktop-Black.bmp'
    $BitmapBytes = [Convert]::FromBase64String(
        'Qk06AAAAAAAAADYAAAAoAAAAAQAAAAEAAAABABgAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=='
    )

    if (-not (Test-Path -LiteralPath $WallpaperPath -PathType Leaf) -or
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($WallpaperPath)) -cne
        [Convert]::ToBase64String($BitmapBytes)) {
        [IO.File]::WriteAllBytes($WallpaperPath, $BitmapBytes)
        Write-Host "[APPLIED] Created fixed black desktop asset: $WallpaperPath"
    }

    Set-RegistryString -Path 'HKCU:\Control Panel\Colors' -Name 'Background' -Value '0 0 0'
    Set-RegistryString -Path 'HKCU:\Control Panel\Desktop' -Name 'WallPaper' -Value $WallpaperPath
    Set-RegistryString -Path 'HKCU:\Control Panel\Desktop' -Name 'WallpaperStyle' -Value '2'
    Set-RegistryString -Path 'HKCU:\Control Panel\Desktop' -Name 'TileWallpaper' -Value '0'

    if (-not ('Cs2GamingBaselineV106.DesktopParameters' -as [type])) {
        Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace Cs2GamingBaselineV106
{
    public static class DesktopParameters
    {
        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool SystemParametersInfo(
            uint uiAction,
            uint uiParam,
            string pvParam,
            uint fWinIni
        );
    }
}
'@
    }

    $SPI_SETDESKWALLPAPER = [uint32]0x0014
    $SPIF_UPDATEINIFILE   = [uint32]0x0001
    $SPIF_SENDCHANGE      = [uint32]0x0002

    $Result = [Cs2GamingBaselineV106.DesktopParameters]::SystemParametersInfo(
        $SPI_SETDESKWALLPAPER,
        0,
        $WallpaperPath,
        ($SPIF_UPDATEINIFILE -bor $SPIF_SENDCHANGE)
    )

    if (-not $Result) {
        $Win32Error = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        Write-Warning "Windows did not accept the live wallpaper refresh. Win32 error: $Win32Error. Sign out and back in to refresh the wallpaper."
    }
    else {
        Write-Host '[APPLIED] Solid-black desktop background set.'
    }
}

function Disable-EnergyEfficientEthernet {
    [CmdletBinding()]
    param ()

    # *EEE is the standardized NDIS/NetAdapterCx keyword for IEEE 802.3az
    # Energy Efficient Ethernet. Apply only when the installed NIC driver
    # explicitly exposes this property; never manufacture hidden driver values.
    $RequiredCommands = @(
        'Get-NetAdapter',
        'Get-NetAdapterAdvancedProperty',
        'Set-NetAdapterAdvancedProperty'
    )

    foreach ($CommandName in $RequiredCommands) {
        if (-not (Get-Command -Name $CommandName -ErrorAction SilentlyContinue)) {
            Write-Warning "NetAdapter cmdlet '$CommandName' is unavailable; skipped Energy Efficient Ethernet configuration."
            return
        }
    }

    $PhysicalAdapters = @(Get-NetAdapter -Physical -ErrorAction Stop)
    $MatchedAdapters = 0

    foreach ($Adapter in $PhysicalAdapters) {
        try {
            $EeeProperty = @(
                Get-NetAdapterAdvancedProperty `
                    -Name $Adapter.Name `
                    -AllProperties `
                    -IncludeHidden `
                    -ErrorAction Stop |
                    Where-Object { $_.RegistryKeyword -eq '*EEE' }
            ) | Select-Object -First 1
        }
        catch {
            Write-Warning "Could not query advanced properties for '$($Adapter.Name)': $($_.Exception.Message)"
            continue
        }

        if ($null -eq $EeeProperty) {
            continue
        }

        $MatchedAdapters++
        $CurrentValue = @($EeeProperty.RegistryValue) | Select-Object -First 1

        if ([string]$CurrentValue -eq '0') {
            Write-Host "[UNCHANGED] $($Adapter.Name) :: Energy Efficient Ethernet already disabled"
            continue
        }

        try {
            Set-NetAdapterAdvancedProperty `
                -InputObject $EeeProperty `
                -RegistryValue '0' `
                -NoRestart `
                -Confirm:$false `
                -ErrorAction Stop

            Write-Host "[APPLIED] $($Adapter.Name) :: *EEE = 0 (Energy Efficient Ethernet disabled)"
        }
        catch {
            Write-Warning "Failed to disable Energy Efficient Ethernet on '$($Adapter.Name)': $($_.Exception.Message)"
        }
    }

    if ($MatchedAdapters -eq 0) {
        Write-Warning 'No physical network adapter exposed the standardized *EEE property; nothing was changed.'
    }
}

function Clear-AccessibilityHotkeyFlag {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$Path
    )

    # StickyKeys/FilterKeys both use bit 0x4 for HOTKEYACTIVE.
    # Clear only that bit and preserve every other current accessibility flag.
    $State = Get-RegistryValueState -Path $Path -Name 'Flags'
    if (-not $State.Exists) {
        Write-Warning "Accessibility Flags value not found; skipped: $Path"
        return
    }

    $CurrentRaw = $State.Value

    $CurrentFlags = 0
    if (-not [int]::TryParse([string]$CurrentRaw, [ref]$CurrentFlags)) {
        Write-Warning "Unrecognized accessibility Flags value '$CurrentRaw'; skipped: $Path"
        return
    }

    $NewFlags = $CurrentFlags -band (-bnot 0x4)
    if ($NewFlags -eq $CurrentFlags) {
        return
    }

    Set-RegistryString -Path $Path -Name 'Flags' -Value ([string]$NewFlags)
}

function Uninstall-OneDriveIfPresent {
    [CmdletBinding()]
    param ()

    $Setup = @(
        (Join-Path $env:SystemRoot 'SysWOW64\OneDriveSetup.exe'),
        (Join-Path $env:SystemRoot 'System32\OneDriveSetup.exe')
    ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

    if ($null -ne $Setup) {
        try {
            $Process = Start-Process `
                -FilePath $Setup `
                -ArgumentList '/uninstall' `
                -Wait `
                -PassThru `
                -ErrorAction Stop

            if ($Process.ExitCode -eq 0) {
                Write-Host '[REMOVED] OneDrive'
                return
            }

            Write-Warning "OneDriveSetup.exe returned exit code $($Process.ExitCode); trying WinGet fallback."
        }
        catch {
            Write-Warning "OneDrive native uninstall failed: $($_.Exception.Message); trying WinGet fallback."
        }
    }

    Remove-WinGetPackageIfPresent -Id 'Microsoft.OneDrive'
}

function Remove-CurrentUserAppxPackage {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$Name
    )

    try {
        $Packages = @(
            Get-AppxPackage -Name $Name -ErrorAction Stop |
                Where-Object { $_.Name -eq $Name }
        )
    }
    catch {
        Write-Warning "Could not enumerate current-user AppX package '$Name': $($_.Exception.Message)"
        return
    }

    foreach ($Package in $Packages) {
        if ($Package.NonRemovable) {
            Write-Host "[SKIPPED] Non-removable AppX: $Name"
            continue
        }

        try {
            Remove-AppxPackage `
                -Package $Package.PackageFullName `
                -Confirm:$false `
                -ErrorAction Stop
            Write-Host "[REMOVED] AppX: $Name"
        }
        catch {
            Write-Warning "Failed to remove AppX '$Name': $($_.Exception.Message)"
        }
    }
}

function Remove-WinGetPackageIfPresent {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$Id
    )

    $WinGet = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($null -eq $WinGet) {
        Write-Warning "WinGet is unavailable; skipped package: $Id"
        return
    }

    & $WinGet.Source list `
        --id $Id `
        --exact `
        --accept-source-agreements `
        --disable-interactivity *> $null

    if ($LASTEXITCODE -ne 0) {
        return
    }

    & $WinGet.Source uninstall `
        --id $Id `
        --exact `
        --silent `
        --accept-source-agreements `
        --disable-interactivity

    if ($LASTEXITCODE -eq 0) {
        Write-Host "[REMOVED] WinGet package: $Id"
    }
    else {
        Write-Warning "WinGet failed to remove package: $Id"
    }
}

try {
    Assert-TargetUserContext
    Assert-TargetEnvironment

    # ========================================================================
    # 01 - WINDOWS UI / EXPLORER STANDARDIZATION
    # ========================================================================

    # Format-to-format UX baseline. These values standardize presentation and
    # Explorer behavior only; they do not alter DWM scheduling, visual-effects
    # performance policy, the Themes service, or shell/service topology.
    $PersonalizePath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
    $ExplorerAdvancedPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'

    # Dark Windows shell and dark mode for applications that honor the Windows
    # personalization preference.
    Set-RegistryDword -Path $PersonalizePath -Name 'SystemUsesLightTheme' -Value 0
    Set-RegistryDword -Path $PersonalizePath -Name 'AppsUseLightTheme' -Value 0

    # Use an opaque, consistent shell appearance. This is a visual baseline, not
    # an FPS optimization claim.
    Set-RegistryDword -Path $PersonalizePath -Name 'EnableTransparency' -Value 0
    # Show ordinary hidden files and file extensions; preserve other Explorer settings.
    Set-DesktopWallpaperBlack
    Set-RegistryDword -Path $ExplorerAdvancedPath -Name 'Hidden' -Value 1
    Set-RegistryDword -Path $ExplorerAdvancedPath -Name 'HideFileExt' -Value 0
    # ========================================================================
    # 02 - USER INTERFACE PREFERENCES
    # ========================================================================

    # Hide the Widgets taskbar button; do not disable the Widgets service.
    Set-RegistryDword -Path $ExplorerAdvancedPath -Name 'TaskbarDa' -Value 0

    # Turn off Search Highlights for the current user only.
    Set-RegistryDword -Path 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\SearchSettings' -Name 'IsDynamicSearchBoxEnabled' -Value 0

    # Turn off user notifications without disabling WNS or notification services.
    Set-RegistryDword -Path 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\PushNotifications' -Name 'ToastEnabled' -Value 0

    # ========================================================================
    # 03 - INPUT
    # ========================================================================

    # 1600-DPI desktop baseline:
    # MouseSensitivity=4 corresponds to the classic 3/11 pointer-speed step,
    # giving roughly 0.25x desktop scaling versus the neutral/default 6/11 step.
    # This preserves the intended 400-DPI @ neutral Windows desktop feel while
    # the physical mouse runs at 1600 DPI. CS2 sensitivity remains game-side.
    Set-RegistryString -Path 'HKCU:\Control Panel\Mouse' -Name 'MouseSensitivity' -Value '4'

    # Disable Windows pointer acceleration / Enhance Pointer Precision.
    Set-RegistryString -Path 'HKCU:\Control Panel\Mouse' -Name 'MouseSpeed'       -Value '0'
    Set-RegistryString -Path 'HKCU:\Control Panel\Mouse' -Name 'MouseThreshold1'  -Value '0'
    Set-RegistryString -Path 'HKCU:\Control Panel\Mouse' -Name 'MouseThreshold2'  -Value '0'

    # Disable only the activation hotkeys; preserve the rest of the user's
    # accessibility configuration.
    Clear-AccessibilityHotkeyFlag -Path 'HKCU:\Control Panel\Accessibility\StickyKeys'
    Clear-AccessibilityHotkeyFlag -Path 'HKCU:\Control Panel\Accessibility\Keyboard Response'

    # ========================================================================
    # 04 - NETWORK (EEE ONLY)
    # ========================================================================

    Disable-EnergyEfficientEthernet

    # ========================================================================
    # 05 - APP CLEANUP
    # ========================================================================

    # Remove only these casual games from the current gaming account.
    $GamingDebloatAppx = @(
        'Microsoft.MicrosoftSolitaireCollection',
        'king.com.CandyCrushSaga',
        'king.com.CandyCrushSodaSaga',
        'king.com.BubbleWitch3Saga'
    )

    foreach ($App in $GamingDebloatAppx) {
        Remove-CurrentUserAppxPackage -Name $App
    }

    # OneDrive is a standalone sync client. Prefer its own Windows-shipped
    # uninstaller and use WinGet only as a fallback; do not delete WinSxS/CBS or
    # residual registry/component-store state by hand.
    Uninstall-OneDriveIfPresent

    Write-Host ''
    Write-Host '[DONE] Personal Windows preferences and EEE step completed.' -ForegroundColor Green
    Write-Host 'Sign out or restart to refresh the desktop. Previous optimization settings are not automatically restored.'
    Write-Host "Log: $LogFile"
}
finally {
    Stop-Transcript | Out-Null
}
