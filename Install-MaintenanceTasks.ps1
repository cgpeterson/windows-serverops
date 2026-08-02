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
    [string]$Root,
    [string]$DailyTime = '02:00',
    [int]$BootDelaySeconds = 90,
    [string]$MaintenanceTaskName = 'ServerOps Nightly Maintenance',
    [string]$BootTaskName = 'ServerOps Start Servers',
    [string]$BriefingTaskName = 'ServerOps Morning Briefing',
    [switch]$SkipBootTask,

    # Don't install anything - report what Task Scheduler actually did with the three
    # tasks: state, last fire time, what the last run returned, and when the next fire
    # is due. This is the first thing to run when a night goes silent.
    [switch]$Verify
)
# --- $PSScriptRoot-based defaults ------------------------------------------------
# Resolved here rather than in param(): Windows PowerShell 5.1 binds parameter
# defaults before $PSScriptRoot exists when this script is launched via
# `powershell.exe -File`, which made these blow up at binding time (and silently
# killed the scheduled tasks). Doing it in the body behaves the same under -File,
# -Command and dot-sourcing.
if ([string]::IsNullOrEmpty($Root)) { $Root = $PSScriptRoot }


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

# ============================================================================== verify

if ($Verify) {
    # Task Scheduler result codes are HRESULTs with no explanation attached. These are
    # the ones that actually come up, decoded into what they mean for THIS setup.
    # String keys on purpose: the codes span int32 and int64, and a hashtable keyed on
    # mixed numeric types silently fails to match across them.
    $known = @{
        '0'          = 'OK - last run completed'
        '1'          = 'FAILED - the script exited with an error. Check logs\task-launches.log and the newest maintenance log.'
        '267009'     = 'RUNNING right now'
        '267011'     = 'HAS NEVER FIRED. If NextRunTime looks right, the machine was off or asleep at every scheduled time so far.'
        '267014'     = 'last run was killed (stopped by user or shutdown mid-run)'
        '2147750687' = 'skipped - a previous instance was still running'
        '2147943645' = 'REFUSED - conditions not met at fire time. Usually the machine was asleep and wake-on-timer is off, or the task is set to run only on AC/logon.'
        '2147942402' = 'FAILED - file not found. The task points at a script path that no longer exists.'
        '2147942667' = 'FAILED - working directory invalid'
    }

    Write-Host ''
    Write-Host '================================================================'
    Write-Host '  ServerOps task verification'
    Write-Host '================================================================'
    $anyMissing = $false
    foreach ($name in @($MaintenanceTaskName, $BootTaskName, $BriefingTaskName)) {
        Write-Host ''
        Write-Host "  $name"
        $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        if (-not $task) {
            Write-Host '    NOT REGISTERED. Run the installer.' -ForegroundColor Red
            $anyMissing = $true
            continue
        }
        $info = $task | Get-ScheduledTaskInfo
        $stateColor = if ($task.State -eq 'Disabled') { 'Red' } else { 'Gray' }
        Write-Host ("    State        : {0}" -f $task.State) -ForegroundColor $stateColor
        if ($task.State -eq 'Disabled') {
            Write-Host '                   A disabled task never fires. Enable-ScheduledTask fixes it.' -ForegroundColor Red
        }
        Write-Host ("    Last fired   : {0}" -f $(if ($info.LastRunTime -and $info.LastRunTime.Year -gt 2000) { $info.LastRunTime } else { 'never' }))
        $code = [int64][uint32]$info.LastTaskResult
        $meaning = if ($known.ContainsKey("$code")) { $known["$code"] } else { 'unrecognised - look up HRESULT 0x{0:X}' -f $code }
        $codeColor = if ($code -in 0, 267009, 267011) { 'Gray' } else { 'Yellow' }
        Write-Host ("    Last result  : {0} (0x{0:X}) - {1}" -f $code, $meaning) -ForegroundColor $codeColor
        Write-Host ("    Next fire    : {0}" -f $(if ($info.NextRunTime) { $info.NextRunTime } else { 'NONE SCHEDULED' }))
        Write-Host ("    Missed runs  : {0}" -f $info.NumberOfMissedRuns)
    }

    Write-Host ''
    Write-Host '  Wake-on-timer support (needed for the 02:00 task if the box sleeps):'
    try {
        $wake = powercfg /waketimers 2>&1 | Out-String
        if ($wake -match 'no active wake timers') {
            Write-Host '    No wake timers currently armed. If the maintenance task is registered with' -ForegroundColor Yellow
            Write-Host '    WakeToRun (installer versions from 2026-07-28 on), re-running the installer' -ForegroundColor Yellow
            Write-Host '    arms one. Also check: powercfg /a  and  Power Options > Allow wake timers.' -ForegroundColor Yellow
        } else {
            Write-Host $wake
        }
    } catch { Write-Host '    powercfg not available.' -ForegroundColor Yellow }

    if ($anyMissing) { exit 1 }
    return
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
# -WakeToRun matters more than it looks: without it, a box that drifts into sleep at
# 02:00 never runs maintenance, and StartWhenAvailable only fires the missed task at
# the next wake - which on a headless server is whenever someone happens to sit down
# at it. The maintenance window should not depend on that.
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -WakeToRun `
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

# ------------------------------------------------- protocol handler for report buttons

# Registers serverops-backup: so a link in the HTML report can launch the USB backup.
#
# SECURITY: the command deliberately does NOT include %1. Without it, nothing from the
# URL reaches the command line - the handler can only ever run this one script with
# these fixed arguments. A handler that passes %1 into a shell is how a link on a web
# page turns into arbitrary local execution; this one cannot, because there is no
# argument to inject into.
$usbScript = Join-Path $Root 'Copy-BackupToUsb.ps1'
if (Test-Path -LiteralPath $usbScript) {
    Write-Host ''
    Write-Host '  Protocol : serverops-backup:'
    Write-Host "  Runs     : $usbScript"
    Write-Host '  Note     : registered under HKCU, and passes no URL content to the command line'

    if ($PSCmdlet.ShouldProcess('serverops-backup:', 'register URL protocol handler')) {
        try {
            $base = 'HKCU:\Software\Classes\serverops-backup'
            New-Item -Path $base -Force | Out-Null
            Set-ItemProperty -Path $base -Name '(Default)'   -Value 'URL:ServerOps backup to USB'
            Set-ItemProperty -Path $base -Name 'URL Protocol' -Value ''
            New-Item -Path "$base\DefaultIcon" -Force | Out-Null
            Set-ItemProperty -Path "$base\DefaultIcon" -Name '(Default)' -Value 'imageres.dll,-1'
            New-Item -Path "$base\shell\open\command" -Force | Out-Null
            Set-ItemProperty -Path "$base\shell\open\command" -Name '(Default)' `
                -Value ('"{0}\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "{1}"' -f $env:SystemRoot, $usbScript)
            Write-Host '  Registered.' -ForegroundColor Green
        } catch {
            Write-Host "  Could not register the protocol: $($_.Exception.Message)" -ForegroundColor Yellow
            Write-Host '  The report will still show the command to copy and run by hand.' -ForegroundColor Yellow
        }
    }
}

# --------------------------------------------------------------------- desktop shortcuts

$desktop = [Environment]::GetFolderPath('Desktop')
if ($desktop -and (Test-Path -LiteralPath $desktop)) {
    $shortcuts = @(
        @{ Name = 'Performance Mode Toggle'; Script = 'Toggle-PerformanceMode.ps1'; Icon = "$env:SystemRoot\System32\powercpl.dll,0"; Desc = 'Switch between High performance and Balanced' },
        @{ Name = 'Backup to USB';           Script = 'Copy-BackupToUsb.ps1';       Icon = "$env:SystemRoot\System32\imageres.dll,-1"; Desc = 'Move fortnightly snapshot backups to a thumb drive' },
        @{ Name = 'Morning Briefing';        File   = 'reports\briefing.html';      Icon = "$env:SystemRoot\System32\imageres.dll,-112"; Desc = 'Open the latest maintenance briefing' }
    )

    Write-Host ''
    Write-Host '  Desktop shortcuts:'
    foreach ($sc in $shortcuts) {
        $lnkPath = Join-Path $desktop ($sc.Name + '.lnk')
        $target  = $null
        $args    = $null

        if ($sc.Script) {
            $sp = Join-Path $Root $sc.Script
            if (-not (Test-Path -LiteralPath $sp)) { continue }
            $target = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
            $args   = ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $sp)
        } else {
            $target = Join-Path $Root $sc.File
        }

        Write-Host ("    {0}" -f $sc.Name)
        if ($PSCmdlet.ShouldProcess($lnkPath, 'create desktop shortcut')) {
            try {
                $ws = New-Object -ComObject WScript.Shell
                $lnk = $ws.CreateShortcut($lnkPath)
                $lnk.TargetPath = $target
                if ($args) { $lnk.Arguments = $args }
                $lnk.WorkingDirectory = $Root
                $lnk.Description = $sc.Desc
                try { $lnk.IconLocation = $sc.Icon } catch { }
                $lnk.Save()
            } catch {
                Write-Host ("      could not create it: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
            }
        }
    }
    Write-Host '    (the toggle self-elevates when you run it)' -ForegroundColor Gray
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
