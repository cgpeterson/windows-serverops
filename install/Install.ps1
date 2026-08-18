<#
.SYNOPSIS
    Registers the scheduled tasks, desktop shortcut and protocol handler.

.DESCRIPTION
    Run this after cloning, after moving the install, and after renaming it. It is
    idempotent: registering over an existing task replaces it, so re-running is the
    supported way to repair a broken install rather than something to avoid.

    Every path is derived from where this script actually sits, so the tasks point at
    wherever the tree has been put. That is the whole reason a drive swap or a rename
    costs one command instead of an afternoon.

.PARAMETER Uninstall
    Remove the tasks, shortcut and handler. Leaves logs, reports and profile alone -
    the data outlives the installation.

.EXAMPLE
    .\install\Install.ps1
    .\install\Install.ps1 -Uninstall
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Root,
    [string]$NightlyTaskName  = 'Automated Maintenance - Nightly',
    [string]$BriefingTaskName = 'Automated Maintenance - Briefing',
    [datetime]$NightlyAt      = ([datetime]::Today.AddHours(2)),
    [switch]$NoShortcut,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'

if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }
$entry = Join-Path $Root 'Maintenance.ps1'

if (-not (Test-Path -LiteralPath $entry)) {
    throw "Maintenance.ps1 not found at $entry. Pass -Root with the install directory."
}

function Test-Elevated {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Elevated)) {
    throw 'This needs an elevated session: the nightly task runs as SYSTEM, which an ordinary session cannot register.'
}

Write-Host ''
Write-Host '  Automated Maintenance - install' -ForegroundColor Cyan
Write-Host "  Root: $Root"
Write-Host ''

# ------------------------------------------------------------------------ uninstall

if ($Uninstall) {
    foreach ($n in @($NightlyTaskName, $BriefingTaskName)) {
        if (Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue) {
            if ($PSCmdlet.ShouldProcess($n, 'unregister scheduled task')) {
                Unregister-ScheduledTask -TaskName $n -Confirm:$false
                Write-Host "  removed task: $n"
            }
        }
    }
    if (Test-Path 'HKCU:\Software\Classes\automaint') {
        if ($PSCmdlet.ShouldProcess('automaint:', 'remove protocol handler')) {
            Remove-Item 'HKCU:\Software\Classes\automaint' -Recurse -Force
            Write-Host '  removed protocol handler: automaint:'
        }
    }
    $lnk = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Maintenance Briefing.lnk'
    if (Test-Path -LiteralPath $lnk) {
        if ($PSCmdlet.ShouldProcess($lnk, 'delete shortcut')) {
            Remove-Item -LiteralPath $lnk -Force
            Write-Host '  removed desktop shortcut'
        }
    }
    Write-Host ''
    Write-Host '  Logs, reports and profile were left in place.' -ForegroundColor Yellow
    return
}

# -------------------------------------------------------------------- nightly task

# -File, not -Command: -Command re-parses the argument string, so a path containing a
# space or an ampersand becomes several arguments and the task fails with an error that
# points at the wrong thing entirely.
$nightlyAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ('-ExecutionPolicy Bypass -WindowStyle Hidden -NonInteractive -File "{0}" -Run' -f $entry)

$nightlyTrigger = New-ScheduledTaskTrigger -Daily -At $NightlyAt

# StartWhenAvailable matters on a machine that is not always awake: without it, a run
# missed because the machine was off is simply skipped, and the fortnightly deep run can
# go a month without happening.
$nightlySettings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -DontStopOnIdleEnd `
    -ExecutionTimeLimit (New-TimeSpan -Hours 6) `
    -MultipleInstances IgnoreNew

$nightlyPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest

if ($PSCmdlet.ShouldProcess($NightlyTaskName, 'register scheduled task')) {
    Register-ScheduledTask -TaskName $NightlyTaskName -Action $nightlyAction `
        -Trigger $nightlyTrigger -Settings $nightlySettings -Principal $nightlyPrincipal `
        -Description 'Nightly PC maintenance: health checks, cleanup, updates, backups.' `
        -Force | Out-Null
    Write-Host ("  registered: {0}  (daily {1}, as SYSTEM)" -f $NightlyTaskName, $NightlyAt.ToString('HH:mm')) -ForegroundColor Green
}

# ------------------------------------------------------------------- briefing task

# Runs as the logged-on user, not SYSTEM: it renders the briefing and opens it, and a
# window opened by SYSTEM appears on a desktop nobody is looking at.
$briefingAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ('-ExecutionPolicy Bypass -WindowStyle Hidden -NonInteractive -File "{0}" -Briefing' -f $entry)

$briefingTrigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$briefingTrigger.Delay = 'PT30S'

$briefingSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 15) -MultipleInstances IgnoreNew

if ($PSCmdlet.ShouldProcess($BriefingTaskName, 'register scheduled task')) {
    Register-ScheduledTask -TaskName $BriefingTaskName -Action $briefingAction `
        -Trigger $briefingTrigger -Settings $briefingSettings `
        -Description 'Renders the morning briefing at logon.' `
        -Force | Out-Null
    Write-Host ("  registered: {0}  (at logon, 30s delay, as {1})" -f $BriefingTaskName, $env:USERNAME) -ForegroundColor Green
}

# --------------------------------------------------------------- protocol handler

# Lets a briefing link run a maintenance action - "automaint:run?only=cleanup" - without
# the browser needing a shell. Registered per-user under HKCU so it needs no elevation
# of its own and does not affect anyone else on the machine.
if ($PSCmdlet.ShouldProcess('automaint:', 'register protocol handler')) {
    $key = 'HKCU:\Software\Classes\automaint'
    New-Item -Path $key -Force | Out-Null
    Set-ItemProperty -Path $key -Name '(default)' -Value 'URL:Automated Maintenance'
    Set-ItemProperty -Path $key -Name 'URL Protocol' -Value ''
    New-Item -Path "$key\shell\open\command" -Force | Out-Null
    Set-ItemProperty -Path "$key\shell\open\command" -Name '(default)' `
        -Value ('powershell.exe -ExecutionPolicy Bypass -NoProfile -File "{0}" -Root "{1}" %1' -f (Join-Path $PSScriptRoot 'Invoke-Protocol.ps1'), $Root)
    Write-Host '  registered: automaint: protocol handler' -ForegroundColor Green
}

# -------------------------------------------------------------------- shortcut

if (-not $NoShortcut) {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $lnkPath = Join-Path $desktop 'Maintenance Briefing.lnk'
    $target  = Join-Path $Root 'reports\briefing.html'

    if ($PSCmdlet.ShouldProcess($lnkPath, 'create desktop shortcut')) {
        $shell = New-Object -ComObject WScript.Shell
        $lnk = $shell.CreateShortcut($lnkPath)
        $lnk.TargetPath       = $target
        $lnk.WorkingDirectory = $Root
        $lnk.Description      = 'Open the latest maintenance briefing'
        $lnk.IconLocation     = "$env:SystemRoot\System32\imageres.dll,-112"
        $lnk.Save()
        Write-Host '  created: desktop shortcut "Maintenance Briefing"' -ForegroundColor Green
    }
}

Write-Host ''
Write-Host '  Done. Verify with:' -ForegroundColor Cyan
Write-Host ('    & "{0}" -Verify' -f $entry)
Write-Host ''
