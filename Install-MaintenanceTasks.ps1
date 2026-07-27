<#
.SYNOPSIS
    Registers the two ServerOps scheduled tasks.

.DESCRIPTION
        ServerOps Nightly Maintenance   daily at 02:00, escalates to deep on its own cadence
        ServerOps Start Servers         at startup, brings servers back after any reboot

    Both run as SYSTEM with highest privileges, because maintenance needs to read the
    Security event log, manage Defender, install updates and service the component store.

    Existing tasks with the same names are replaced. Nothing else on the machine is
    touched: any per-game restart or watchdog tasks you already have keep running.

.EXAMPLE
    .\Install-MaintenanceTasks.ps1 -WhatIf

.EXAMPLE
    .\Install-MaintenanceTasks.ps1

.EXAMPLE
    .\Install-MaintenanceTasks.ps1 -DailyTime 03:30
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Root = $PSScriptRoot,
    [string]$DailyTime = '02:00',
    [int]$BootDelaySeconds = 90,
    [string]$MaintenanceTaskName = 'ServerOps Nightly Maintenance',
    [string]$BootTaskName = 'ServerOps Start Servers',
    [string]$BriefingTaskName = 'ServerOps Morning Briefing',
    [switch]$SkipBootTask
)

$ErrorActionPreference = 'Stop'

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdmin)) {
    Write-Host 'This needs an elevated PowerShell. Right-click PowerShell, Run as administrator.' -ForegroundColor Red
    exit 1
}

$maintScript = Join-Path $Root 'Invoke-Maintenance.ps1'
$bootScript  = Join-Path $Root 'Start-Servers.ps1'

foreach ($p in @($maintScript, $bootScript)) {
    if (-not (Test-Path -LiteralPath $p)) {
        Write-Host "Missing script: $p" -ForegroundColor Red
        exit 1
    }
}

if ($DailyTime -notmatch '^\s*(\d{1,2}):(\d{2})\s*$') {
    Write-Host "-DailyTime must look like 02:00. Got '$DailyTime'." -ForegroundColor Red
    exit 1
}
$dailyHour   = [int]$Matches[1]
$dailyMinute = [int]$Matches[2]
if ($dailyHour -gt 23 -or $dailyMinute -gt 59) {
    Write-Host "-DailyTime is out of range: $DailyTime" -ForegroundColor Red
    exit 1
}

# Make sure the working folders exist before a SYSTEM task tries to write into them.
foreach ($sub in 'logs', 'reports', 'backups') {
    $d = Join-Path $Root $sub
    if (-not (Test-Path -LiteralPath $d)) {
        if ($PSCmdlet.ShouldProcess($d, 'create folder')) {
            New-Item -ItemType Directory -Path $d -Force | Out-Null
        }
    }
}

$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest

# A deep run with a full antivirus scan can take hours, so no execution time limit.
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Seconds 0) `
    -RestartCount 2 `
    -RestartInterval (New-TimeSpan -Minutes 10)

function Register-OpsTask {
    param(
        [string]$Name,
        [string]$ScriptPath,
        [string]$ExtraArgs,
        $Trigger,
        [string]$Describe
    )

    $arguments = '-ExecutionPolicy Bypass -WindowStyle Hidden -NonInteractive -File "{0}"' -f $ScriptPath
    if ($ExtraArgs) { $arguments = '{0} {1}' -f $arguments, $ExtraArgs }

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments -WorkingDirectory $Root

    Write-Host ''
    Write-Host "  Task    : $Name"
    Write-Host "  Trigger : $Describe"
    Write-Host "  Runs as : SYSTEM (highest privileges)"
    Write-Host "  Command : powershell.exe $arguments"

    if ($PSCmdlet.ShouldProcess($Name, 'register scheduled task')) {
        if (Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue) {
            Write-Host "  (replacing the existing task)" -ForegroundColor Yellow
        }
        Register-ScheduledTask -TaskName $Name -Action $action -Trigger $Trigger `
            -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        Write-Host "  Registered." -ForegroundColor Green
    } else {
        Write-Host '  WhatIf: not registered.' -ForegroundColor Yellow
    }
}

Write-Host ''
Write-Host '================================================================'
Write-Host '  ServerOps task installation'
Write-Host "  Root: $Root"
Write-Host '================================================================'

$dailyTrigger = New-ScheduledTaskTrigger -Daily -At ([datetime]::Today.AddHours($dailyHour).AddMinutes($dailyMinute))
Register-OpsTask -Name $MaintenanceTaskName -ScriptPath $maintScript -ExtraArgs '' `
    -Trigger $dailyTrigger -Describe "daily at $DailyTime local time"

if (-not $SkipBootTask) {
    $bootTrigger = New-ScheduledTaskTrigger -AtStartup
    $bootTrigger.Delay = 'PT{0}S' -f $BootDelaySeconds
    Register-OpsTask -Name $BootTaskName -ScriptPath $bootScript -ExtraArgs '' `
        -Trigger $bootTrigger -Describe "at system startup, after a ${BootDelaySeconds}s delay"
}

# ------------------------------------------------------- briefing, opened at logon

# This one runs as the logged-on USER, not SYSTEM: a browser launched by SYSTEM opens on
# an invisible desktop, which looks exactly like nothing happening.
$openBriefing = $true
try {
    $mcfg = Get-Content -LiteralPath (Join-Path $Root 'config\maintenance.json') -Raw | ConvertFrom-Json
    if ($null -ne $mcfg.briefing -and $null -ne $mcfg.briefing.openAtLogon) {
        $openBriefing = [bool]$mcfg.briefing.openAtLogon
    }
} catch { }

if ($openBriefing) {
    $briefingFile = Join-Path $Root 'reports\briefing.html'
    $userPrincipal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    $openAction = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument ('/c start "" "{0}"' -f $briefingFile)
    $logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User ([Security.Principal.WindowsIdentity]::GetCurrent().Name)
    $logonTrigger.Delay = 'PT30S'
    $openSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 5)

    Write-Host ''
    Write-Host "  Task    : $BriefingTaskName"
    Write-Host "  Trigger : at your logon, 30s delay"
    Write-Host "  Runs as : $([Security.Principal.WindowsIdentity]::GetCurrent().Name) (interactive, so the browser is visible)"
    Write-Host "  Opens   : $briefingFile"

    if ($PSCmdlet.ShouldProcess($BriefingTaskName, 'register scheduled task')) {
        try {
            Register-ScheduledTask -TaskName $BriefingTaskName -Action $openAction -Trigger $logonTrigger `
                -Principal $userPrincipal -Settings $openSettings -Force -ErrorAction Stop | Out-Null
            Write-Host '  Registered.' -ForegroundColor Green
        } catch {
            Write-Host "  Could not register the briefing task: $($_.Exception.Message)" -ForegroundColor Yellow
            Write-Host "  The briefing is still generated; just open $briefingFile yourself." -ForegroundColor Yellow
        }
    }
}

# ------------------------------------------------------------------ neighbouring tasks

Write-Host ''
Write-Host 'Other scheduled tasks on this machine that touch servers:' -ForegroundColor Cyan
try {
    $related = Get-ScheduledTask -ErrorAction Stop | Where-Object {
        $_.TaskName -notin @($MaintenanceTaskName, $BootTaskName) -and
        ($_.TaskName -match 'pal|server|minecraft|conan|watchdog|restart' -or
         ($_.Actions | Where-Object { $_.Arguments -match 'PalServer|Restart-Pal|Watchdog|minecraft|conan' }))
    }
    if ($related) {
        foreach ($t in $related) {
            $info = $t | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
            Write-Host ("  {0,-38} state={1} last={2}" -f $t.TaskName, $t.State, $info.LastRunTime)
        }
        Write-Host ''
        Write-Host '  These are left alone. Two things worth knowing:' -ForegroundColor Gray
        Write-Host '   - A per-game watchdog with crash recovery may start a server at boot before' -ForegroundColor Gray
        Write-Host "     '$BootTaskName' does. Both check first and skip if it is already up, so" -ForegroundColor Gray
        Write-Host '     either order is fine.' -ForegroundColor Gray
        Write-Host '   - If a per-game restart task fires close to 02:00, move one of them so the' -ForegroundColor Gray
        Write-Host '     nightly maintenance is not fighting a restart for the same process.' -ForegroundColor Gray
    } else {
        Write-Host '  none found'
    }
} catch { }

Write-Host ''
Write-Host 'Next steps:' -ForegroundColor Cyan
Write-Host '  1. Dry run first, it changes nothing:' -ForegroundColor Cyan
Write-Host ("     powershell -ExecutionPolicy Bypass -File ""{0}"" -WhatIf" -f $maintScript) -ForegroundColor Cyan
Write-Host '  2. Then let it run tonight, and read reports\latest.html in the morning.' -ForegroundColor Cyan
Write-Host ''
Write-Host 'To remove these tasks later:' -ForegroundColor Gray
Write-Host ("  Unregister-ScheduledTask -TaskName '{0}' -Confirm:`$false" -f $MaintenanceTaskName) -ForegroundColor Gray
if (-not $SkipBootTask) {
    Write-Host ("  Unregister-ScheduledTask -TaskName '{0}' -Confirm:`$false" -f $BootTaskName) -ForegroundColor Gray
}
Write-Host ''
