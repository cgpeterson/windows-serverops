<#
    Install-WatchdogTask.ps1

    Registers Palworld-Watchdog.ps1 as a Windows scheduled task that starts at boot.

    Rather than guessing, this reads the EXISTING Restart-PalServer.ps1 task and copies
    two things off it:

      1. The account and logon type, so the watchdog launches the server in the same
         security context the scheduled restarts already do. A mismatch here is the
         usual cause of "it works when I run it by hand but not from the task".
      2. The trigger times, which get passed to the watchdog as -ScheduledTimes so its
         deferral guard can never drift out of sync with the real schedule.

    Run this from an elevated PowerShell.

        .\Install-WatchdogTask.ps1 -WhatIf     # show what it would register
        .\Install-WatchdogTask.ps1             # register it
        .\Install-WatchdogTask.ps1 -StartNow   # register and start immediately
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $TaskName       = 'Palworld Watchdog',
    [string] $WatchdogScript = 'C:\ServerOps\palworld\Palworld-Watchdog.ps1',

    # Used to locate the existing restart task. Matched against task action arguments.
    [string] $RestartScriptName = 'Restart-PalServer.ps1',

    # Fallback if the existing task cannot be found or has no daily triggers.
    [string[]] $FallbackScheduledTimes = @('01:30', '07:00', '12:00', '20:00'),

    [double] $SoftMemoryGB,
    [double] $HardMemoryGB,

    [switch] $StartNow
)

$ErrorActionPreference = 'Stop'

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdmin)) {
    Write-Host 'This needs an elevated PowerShell. Right-click PowerShell, Run as administrator, then re-run.' -ForegroundColor Red
    exit 1
}

if (-not (Test-Path -LiteralPath $WatchdogScript)) {
    Write-Host "Watchdog script not found at $WatchdogScript" -ForegroundColor Red
    exit 1
}

Write-Host ''
Write-Host 'Looking for the existing restart task...'

$existing = $null
try {
    $existing = Get-ScheduledTask -ErrorAction Stop | Where-Object {
        $_.Actions | Where-Object { $_.Arguments -and $_.Arguments -match [regex]::Escape($RestartScriptName) }
    } | Select-Object -First 1
} catch {
    Write-Host "  Could not enumerate scheduled tasks: $($_.Exception.Message)" -ForegroundColor Yellow
}

# ------------------------------------------------------------------ principal + times

$scheduledTimes = $FallbackScheduledTimes
$principal      = $null

if ($existing) {
    Write-Host ("  Found: '{0}' in {1}" -f $existing.TaskName, $existing.TaskPath) -ForegroundColor Green

    # --- times
    $times = @()
    foreach ($trig in $existing.Triggers) {
        if ($trig.StartBoundary -and $trig.StartBoundary -match 'T(\d{2}):(\d{2})') {
            $times += ('{0}:{1}' -f $Matches[1], $Matches[2])
        }
    }
    $times = @($times | Sort-Object -Unique)
    if ($times.Count -gt 0) {
        $scheduledTimes = $times
        Write-Host ("  Trigger times: {0}" -f ($scheduledTimes -join ', ')) -ForegroundColor Green
    } else {
        Write-Host ("  No daily trigger times readable. Using fallback: {0}" -f ($FallbackScheduledTimes -join ', ')) -ForegroundColor Yellow
    }

    # --- principal
    $uid   = $existing.Principal.UserId
    $ltype = $existing.Principal.LogonType
    $rlvl  = $existing.Principal.RunLevel
    Write-Host ("  Runs as: {0} (logon type {1}, run level {2})" -f $uid, $ltype, $rlvl) -ForegroundColor Green

    if ($ltype -eq 'Password') {
        Write-Host '  That task stores a password. Registering the watchdog with S4U instead,' -ForegroundColor Yellow
        Write-Host '  which runs as the same account without storing credentials. Everything the' -ForegroundColor Yellow
        Write-Host '  watchdog touches is local, so this is equivalent here.' -ForegroundColor Yellow
        $ltype = 'S4U'
    }

    try {
        $principal = New-ScheduledTaskPrincipal -UserId $uid -LogonType $ltype -RunLevel $rlvl
    } catch {
        Write-Host "  Could not mirror that principal: $($_.Exception.Message)" -ForegroundColor Yellow
        $principal = $null
    }
} else {
    Write-Host "  No task referencing $RestartScriptName found." -ForegroundColor Yellow
    Write-Host ("  Using fallback times: {0}" -f ($FallbackScheduledTimes -join ', ')) -ForegroundColor Yellow
    Write-Host '  If your restart task lives elsewhere, re-run with -RestartScriptName or' -ForegroundColor Yellow
    Write-Host '  set -FallbackScheduledTimes to match it.' -ForegroundColor Yellow
}

if (-not $principal) {
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Write-Host '  Falling back to SYSTEM.' -ForegroundColor Yellow
}

# --------------------------------------------------------------------- build the task

$argList = @(
    '-ExecutionPolicy Bypass'
    '-WindowStyle Hidden'
    '-NonInteractive'
    ('-File "{0}"' -f $WatchdogScript)
    ('-ScheduledTimes {0}' -f ($scheduledTimes -join ','))
)
if ($PSBoundParameters.ContainsKey('SoftMemoryGB')) { $argList += ('-SoftMemoryGB {0}' -f $SoftMemoryGB) }
if ($PSBoundParameters.ContainsKey('HardMemoryGB')) { $argList += ('-HardMemoryGB {0}' -f $HardMemoryGB) }
$arguments = $argList -join ' '

$action  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments -WorkingDirectory (Split-Path $WatchdogScript -Parent)
$trigger = New-ScheduledTaskTrigger -AtStartup

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 5) `
    -ExecutionTimeLimit (New-TimeSpan -Seconds 0)   # 0 = run indefinitely

Write-Host ''
Write-Host 'About to register:'
Write-Host ("  Task      : {0}" -f $TaskName)
Write-Host ("  Trigger   : at system startup")
Write-Host ("  Runs as   : {0} ({1})" -f $principal.UserId, $principal.LogonType)
Write-Host ("  Command   : powershell.exe {0}" -f $arguments)
Write-Host ''

if ($PSCmdlet.ShouldProcess($TaskName, 'register scheduled task')) {
    try {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Write-Host "  Replacing the existing '$TaskName' task."
        }
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        Write-Host "Registered '$TaskName'." -ForegroundColor Green
    } catch {
        Write-Host "Registration failed: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }

    if ($StartNow) {
        try {
            Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
            Write-Host 'Started. Watch C:\ServerOps\palworld\watchdog.log for the first poll.' -ForegroundColor Green
        } catch {
            Write-Host "Could not start it: $($_.Exception.Message)" -ForegroundColor Red
        }
    } else {
        Write-Host ''
        Write-Host 'It will start at the next boot. To start it now without rebooting:' -ForegroundColor Cyan
        Write-Host ("  Start-ScheduledTask -TaskName '{0}'" -f $TaskName) -ForegroundColor Cyan
    }

    Write-Host ''
    Write-Host 'To remove it later:' -ForegroundColor Gray
    Write-Host ("  Unregister-ScheduledTask -TaskName '{0}' -Confirm:`$false" -f $TaskName) -ForegroundColor Gray
} else {
    Write-Host 'WhatIf: nothing registered.' -ForegroundColor Yellow
}
