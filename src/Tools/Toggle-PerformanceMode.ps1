<#
.SYNOPSIS
    Flips the machine between High performance and Balanced. Run it again to flip back.

.DESCRIPTION
    Made for a desktop shortcut: double-click to go fast, double-click to go back.
    A toast tells you which mode you landed in, so you never have to open Settings to
    find out where you are.

    Why bother: on an always-on box, High performance holds clock and voltage up around
    the clock, which is more heat and more wear on ageing silicon for no benefit while
    the machine idles between sessions. Balanced is the better resting state; flip to
    High performance when you actually want the machine to work hard.

.PARAMETER Set
    Force a mode instead of toggling.

.PARAMETER Quiet
    No toast. For calling from other scripts.

.EXAMPLE
    .\Toggle-PerformanceMode.ps1
    .\Toggle-PerformanceMode.ps1 -Set Balanced
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Toggle', 'High', 'Balanced')][string]$Set = 'Toggle',
    [switch]$Quiet
)

$ErrorActionPreference = 'Continue'

# Well-known scheme GUIDs. Looked up by GUID first, then by name, because OEM images
# sometimes ship renamed schemes and some builds hide High performance until it is
# duplicated into existence.
$HIGH     = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
$BALANCED = '381b4222-f694-41f0-9685-ff5bb260df2e'

function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

# Changing the active scheme needs elevation on most systems. Re-launch once, elevated,
# rather than failing with a permissions error the shortcut cannot show you.
if (-not (Test-IsAdmin)) {
    try {
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-Set', $Set)
        if ($Quiet) { $argList += '-Quiet' }
        Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -ErrorAction Stop
        exit 0
    } catch {
        Write-Host 'This needs administrator rights and elevation was declined.' -ForegroundColor Red
        Start-Sleep -Seconds 3
        exit 1
    }
}

function Get-Schemes {
    $list = @()
    try { $list = @(powercfg /list 2>$null) } catch { }
    $out = @{}
    foreach ($line in $list) {
        if ($line -match 'GUID:\s*([0-9a-fA-F-]{36})\s*\((.+?)\)') {
            $out[$Matches[1].ToLower()] = $Matches[2].Trim()
        }
    }
    return $out
}

function Get-ActiveGuid {
    try {
        $a = powercfg /getactivescheme 2>$null
        if ("$a" -match 'GUID:\s*([0-9a-fA-F-]{36})') { return $Matches[1].ToLower() }
    } catch { }
    return $null
}

function Resolve-Scheme {
    param([string]$Guid, [string[]]$NamePatterns)
    $schemes = Get-Schemes
    if ($schemes.ContainsKey($Guid)) { return $Guid }
    foreach ($p in $NamePatterns) {
        foreach ($k in $schemes.Keys) {
            if ($schemes[$k] -match $p) { return $k }
        }
    }
    return $null
}

$highGuid = Resolve-Scheme -Guid $HIGH     -NamePatterns @('High performance', 'Hohe Leistung', 'Alto rendimiento')
$balGuid  = Resolve-Scheme -Guid $BALANCED -NamePatterns @('Balanced', 'Ausbalanciert', 'Equilibrado')

if (-not $highGuid) {
    # Some Windows 11 images hide High performance until it is duplicated in.
    try {
        $dup = powercfg -duplicatescheme $HIGH 2>$null
        if ("$dup" -match '([0-9a-fA-F-]{36})') { $highGuid = $Matches[1].ToLower() }
    } catch { }
}

if (-not $highGuid -or -not $balGuid) {
    Write-Host 'Could not find both power schemes on this machine.' -ForegroundColor Red
    powercfg /list
    Start-Sleep -Seconds 6
    exit 1
}

$active = Get-ActiveGuid
$isHigh = ($active -eq $highGuid)

$targetGuid = switch ($Set) {
    'High'     { $highGuid }
    'Balanced' { $balGuid }
    default    { if ($isHigh) { $balGuid } else { $highGuid } }
}
$targetName = if ($targetGuid -eq $highGuid) { 'High performance' } else { 'Balanced' }

if ($targetGuid -eq $active) {
    $msg = "Already in $targetName."
} else {
    if ($PSCmdlet.ShouldProcess($targetName, 'set active power scheme')) {
        try {
            powercfg /setactive $targetGuid 2>$null
            if ((Get-ActiveGuid) -ne $targetGuid) { throw 'the scheme did not change' }
            $msg = if ($targetGuid -eq $highGuid) {
                'High performance ON. Clocks held up - expect more heat.'
            } else {
                'Balanced. Clocks drop when idle - cooler and easier on the hardware.'
            }
        } catch {
            $msg = "Could not switch: $($_.Exception.Message)"
        }
    } else {
        $msg = "WhatIf: would switch to $targetName."
    }
}

Write-Host ''
Write-Host "  $targetName" -ForegroundColor Cyan
Write-Host "  $msg" -ForegroundColor Gray
Write-Host ''

if (-not $Quiet) {
    # Balloon rather than a message box: it appears, it informs, and it goes away without
    # needing a click. A shortcut you double-click should not demand a second click.
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $icon = New-Object System.Windows.Forms.NotifyIcon
        $icon.Icon = [System.Drawing.SystemIcons]::Information
        $icon.BalloonTipTitle = "Power mode: $targetName"
        $icon.BalloonTipText  = $msg
        $icon.Visible = $true
        $icon.ShowBalloonTip(4000)
        Start-Sleep -Seconds 5
        $icon.Dispose()
    } catch {
        Start-Sleep -Seconds 3
    }
}
