<#
.SYNOPSIS
    Starts every server marked startAtBoot in servers.json. Registered as an
    "At startup" scheduled task so servers come back after the nightly maintenance
    reboot, a power cut, or any other restart.

.DESCRIPTION
    Idempotent by design: a server already running is left alone. That matters because
    a watchdog or another task may have started it first, and because Windows can fire
    a startup task more than once in some recovery scenarios.

.PARAMETER Wait
    Seconds to wait before doing anything. Gives disks, the network stack and Steam a
    moment to settle after boot. Default 45.

.EXAMPLE
    .\Start-Servers.ps1 -WhatIf
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ServersConfigPath,
    [string]$LogPath,
    # Deliberately longer than any watchdog's first poll. If a per-game watchdog is also
    # running with crash recovery, it wins the race and this run harmlessly finds the
    # server already up. Both paths are idempotent, so either order is safe.
    [int]$Wait = 90,
    [string]$Only,
    [switch]$NoBriefing,
    # Bring servers up on whatever build they have, without the steamcmd check. For
    # manual restarts where speed matters more than freshness.
    [switch]$SkipUpdates
)
# --- $PSScriptRoot-based defaults ------------------------------------------------
# Resolved here rather than in param(): Windows PowerShell 5.1 binds parameter
# defaults before $PSScriptRoot exists when this script is launched via
# `powershell.exe -File`, which made these blow up at binding time (and silently
# killed the scheduled tasks). Doing it in the body behaves the same under -File,
# -Command and dot-sourcing.
if ([string]::IsNullOrEmpty($ServersConfigPath)) { $ServersConfigPath = (Join-Path $PSScriptRoot 'config\servers.json') }
if ([string]::IsNullOrEmpty($LogPath)) { $LogPath = (Join-Path $PSScriptRoot 'logs\start-servers.log') }


$ErrorActionPreference = 'Continue'

Import-Module (Join-Path $PSScriptRoot 'Modules\MaintenanceCore.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Modules\ServerControl.psm1')   -Force -ErrorAction Stop

Initialize-MaintLog -Path $LogPath -Mode 'Boot'

Write-MaintLog '--- ServerOps boot start ---'

if ($Wait -gt 0 -and -not $WhatIfPreference) {
    Write-MaintLog "Waiting ${Wait}s for the system to settle."
    Start-Sleep -Seconds $Wait
}

$servers = @(Get-ServerDefinition -ConfigPath $ServersConfigPath)
if ($Only) { $servers = @($servers | Where-Object { $_.name -eq $Only }) }

$targets = @($servers | Where-Object { (Get-ConfigValue $_ 'startAtBoot' $true) -eq $true })

if ($targets.Count -eq 0) {
    Write-MaintLog 'No servers are marked startAtBoot. Nothing to do.'
    return
}

Write-MaintLog "$($targets.Count) server(s) to bring up."

$toolRoot = Join-Path $PSScriptRoot 'tools'
if (-not (Test-Path -LiteralPath $toolRoot)) {
    New-Item -ItemType Directory -Path $toolRoot -Force | Out-Null
}

foreach ($s in $targets) {
    if (Test-ServerRunning -Definition $s) {
        Write-MaintLog "$($s.name) is already running, skipping." 'INFO'
        continue
    }

    # Update BEFORE start: boot is the one moment the server is guaranteed down and its
    # files free, so this is where "check for updates whenever the machine reboots"
    # lives. An update failure never blocks the start - a slightly stale server that is
    # up beats a current one that is not. (-SkipUpdates for a fast manual bring-up.)
    if (-not $SkipUpdates) {
        $null = Update-GameServer -Definition $s -ToolRoot $toolRoot -WhatIf:$WhatIfPreference
    }

    if (Start-GameServer -Definition $s -WhatIf:$WhatIfPreference) {
        Write-MaintLog "$($s.name) is up." 'OK'
    } else {
        Write-MaintLog "$($s.name) FAILED to start." 'FAIL'
    }
}

# Maintenance held this across the reboot so no watchdog would mistake the deliberate
# downtime for a crash. Servers are up now, so hand ownership back.
$lockPath = Join-Path (Split-Path -Path $LogPath -Parent) 'maintenance.lock'
Remove-MaintenanceLock -Path $lockPath -WhatIf:$WhatIfPreference

Write-MaintLog '--- ServerOps boot start complete ---'

# The briefing is generated HERE rather than at the end of the maintenance run, so it
# reports the machine as it is this morning - post-reboot, servers back up - instead of
# as it was before the restart. That is the whole reason it lives in the boot path.
if (-not $NoBriefing) {
    $briefingScript = Join-Path $PSScriptRoot 'New-MorningBriefing.ps1'
    if (Test-Path -LiteralPath $briefingScript) {
        try {
            $cfg = Get-MaintConfig -Path (Join-Path $PSScriptRoot 'config\maintenance.json')
            if ((Get-ConfigValue $cfg.briefing 'enabled' $true) -eq $true) {
                Write-MaintLog 'Generating the morning briefing.'
                & $briefingScript | Out-Null
                Write-MaintLog 'Briefing ready.' 'OK'
            }
        } catch {
            Write-MaintLog "Briefing generation failed: $($_.Exception.Message)" 'WARN'
        }
    }
}
