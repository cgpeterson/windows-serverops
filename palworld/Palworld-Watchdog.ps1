<#
    Palworld-Watchdog.ps1

    Memory-triggered restarts to sit alongside the existing scheduled restarts.

    Restart-PalServer.ps1 handles the clock: 01:30, 07:00, 12:00, 20:00. That leaves an
    8-hour gap between the noon and evening runs, which is exactly where the engine's
    memory leak starts to bite (hitching around hour 6, rubber-banding around hour 8).
    This watchdog fills those gaps: it polls the server process and calls the SAME
    restart script when memory gets bad, so there is one code path for shutting down
    and relaunching, not two.

    It does not stop or start anything itself. Everything is delegated to
    Restart-PalServer.ps1, including the player warning, the save, the graceful
    shutdown, and the detached relaunch.

    First run:
        .\Palworld-Watchdog.ps1 -RunOnce -WhatIf

    Then as a startup task:
        powershell.exe -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\PalServerTools\Palworld-Watchdog.ps1"
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    # The existing restart script. All shutdown/relaunch logic lives there.
    [string] $RestartScript = 'C:\PalServerTools\Restart-PalServer.ps1',

    # Extra arguments forwarded to it. Empty means "use its own defaults".
    [string[]] $RestartScriptArgs = @(),

    # Restart when the server is empty and memory is at or above this.
    [double] $SoftMemoryGB = 10,

    # Restart even with players online at or above this.
    [double] $HardMemoryGB = 14,

    [int] $CheckIntervalMinutes = 5,

    # Leave a freshly started server alone for this long. Also stops the watchdog from
    # stacking on top of a scheduled restart that just finished.
    [int] $MinUptimeMinutes = 45,

    # Never restart twice within this window.
    [int] $CooldownMinutes = 90,

    # Crash-loop guard: minimum gap between crash relaunches.
    [int] $CrashCooldownMinutes = 10,

    # If a scheduled restart is due within this many minutes, let it handle things.
    [int] $DeferWithinMinutes = 25,

    # Must match the Restart-PalServer.ps1 schedule in Task Scheduler.
    [string[]] $ScheduledTimes = @('01:30', '07:00', '12:00', '20:00'),

    # Crash recovery is ON by default: if the server process is gone between scheduled
    # runs, bring it back. Pass -NoAutoStart to disable and only ever act on memory.
    [switch] $NoAutoStart,

    [string] $ApiBase   = 'http://127.0.0.1:8212/v1/api',
    [string] $AdminUser = 'admin',

    # Read from PalWorldSettings.ini if not supplied.
    [string] $AdminPassword,
    [string] $ServerRoot = 'C:\PalServer',

    # Written by ServerOps while it owns the servers. While this exists and is fresh,
    # a missing server process means scheduled maintenance, not a crash.
    [string] $MaintenanceLockPath,
    [int]    $MaintenanceLockMaxAgeMinutes = 90,

    [string] $LogPath = 'C:\PalServerTools\watchdog.log',
    [switch] $RunOnce
)
# --- $PSScriptRoot-based defaults ------------------------------------------------
# Resolved here rather than in param(): Windows PowerShell 5.1 binds parameter
# defaults before $PSScriptRoot exists when this script is launched via
# `powershell.exe -File`, which made these blow up at binding time (and silently
# killed the scheduled tasks). Doing it in the body behaves the same under -File,
# -Command and dot-sourcing.
if ([string]::IsNullOrEmpty($MaintenanceLockPath)) { $MaintenanceLockPath = (Join-Path $PSScriptRoot 'ServerOps\logs\maintenance.lock') }


$ErrorActionPreference = 'Continue'

# Wildcard for the same reason the restart script uses one: PalServer.exe is only a
# launcher, the real process is PalServer-Win64-Shipping-Cmd.
$ProcPattern = 'PalServer*'

# ----------------------------------------------------------------------------- logging

$logDir = Split-Path -Path $LogPath -Parent
if ($logDir -and -not (Test-Path $logDir)) {
    New-Item -Path $logDir -ItemType Directory -Force | Out-Null
}

function Write-Log {
    param([string] $Message)
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    try { Add-Content -Path $LogPath -Value $line -ErrorAction Stop } catch { }
}

# ------------------------------------------------------------------------------- setup

if (-not $AdminPassword) {
    $ini = Join-Path $ServerRoot 'Pal\Saved\Config\WindowsServer\PalWorldSettings.ini'
    if (Test-Path -LiteralPath $ini) {
        $text = Get-Content -LiteralPath $ini -Raw -ErrorAction SilentlyContinue
        if ($text -match 'AdminPassword\s*=\s*"([^"]*)"') { $AdminPassword = $Matches[1] }
    }
}

$headers = $null
if ($AdminPassword) {
    $pair    = '{0}:{1}' -f $AdminUser, $AdminPassword
    $basic   = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair))
    $headers = @{ Authorization = "Basic $basic" }
}

# PowerShell invoked with -File binds "-ScheduledTimes 01:30,07:00" as ONE string rather
# than an array, and space-separating them collides with positional binding. So accept
# either shape and flatten here, instead of depending on how the task was written.
$script:NormalisedTimes = @(
    $ScheduledTimes |
        ForEach-Object { $_ -split '[,;\s]+' } |
        Where-Object   { $_ -and $_.Trim() -ne '' }
)

function Get-OnlineCount {
    # Returns player count, or -1 when the API does not answer.
    if (-not $headers) { return -1 }
    try {
        $r = Invoke-RestMethod -Uri "$ApiBase/players" -Method GET -Headers $headers -TimeoutSec 15
        if ($null -eq $r.players) { return 0 }
        return @($r.players).Count
    } catch {
        return -1
    }
}

function Test-MaintenanceRunning {
    <#
        True while ServerOps has the servers stopped deliberately.

        Without this the watchdog polls at 02:05, finds no server process, calls it a
        crash and restarts the server in the middle of the backup - which then captures
        a live save, and leaves the server running into the maintenance reboot where it
        dies ungracefully. The lock is what tells the two systems apart.

        A stale lock is ignored, so a maintenance run that dies without releasing it
        cannot silently disable crash recovery for good.
    #>
    if (-not $MaintenanceLockPath -or -not (Test-Path -LiteralPath $MaintenanceLockPath)) { return $false }
    try {
        $age = ((Get-Date) - (Get-Item -LiteralPath $MaintenanceLockPath).LastWriteTime).TotalMinutes
        if ($age -ge $MaintenanceLockMaxAgeMinutes) {
            Write-Log ("Maintenance lock is {0:N0} min old - treating as stale and ignoring it." -f $age)
            return $false
        }
        return $true
    } catch { return $false }
}

function Get-ServerProcess {
    # The launcher and the real server both match the wildcard. The real one is always
    # the heavier of the two by a wide margin.
    $all = @(Get-Process -Name $ProcPattern -ErrorAction SilentlyContinue)
    if ($all.Count -eq 0) { return $null }
    return ($all | Sort-Object -Property WorkingSet64 -Descending | Select-Object -First 1)
}

function Get-MinutesToNextScheduled {
    $now  = Get-Date
    $best = [double]::MaxValue
    foreach ($t in $script:NormalisedTimes) {
        # Parsed by hand rather than via [DateTime]::Parse so this is immune to the
        # machine's locale and to a malformed entry taking the whole guard down.
        if ($t -notmatch '^\s*(\d{1,2}):(\d{2})\s*$') {
            Write-Log "Ignoring unparseable -ScheduledTimes entry '$t' (expected HH:mm)."
            continue
        }
        $h = [int]$Matches[1]
        $m = [int]$Matches[2]
        if ($h -gt 23 -or $m -gt 59) {
            Write-Log "Ignoring out-of-range -ScheduledTimes entry '$t'."
            continue
        }
        $next = $now.Date.AddHours($h).AddMinutes($m)
        if ($next -le $now) { $next = $next.AddDays(1) }
        $delta = ($next - $now).TotalMinutes
        if ($delta -lt $best) { $best = $delta }
    }
    if ($best -eq [double]::MaxValue) { return [double]::MaxValue }
    return $best
}

function Get-LastWatchdogRestart {
    # Recover the cooldown across restarts of the watchdog itself by reading our own log.
    if (-not (Test-Path -LiteralPath $LogPath)) { return $null }
    try {
        $hit = Get-Content -LiteralPath $LogPath -Tail 400 -ErrorAction Stop |
               Where-Object { $_ -match 'RESTART TRIGGERED' } |
               Select-Object -Last 1
        if ($hit -and $hit -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') {
            return [DateTime]::Parse($Matches[1])
        }
    } catch { }
    return $null
}

function Invoke-RestartScript {
    param(
        [string] $Reason,
        # Restart-PalServer.ps1 checks for a game update while the server is down. That
        # is right for a planned restart, wrong for crash recovery: the server is
        # already unexpectedly down and players are waiting, so a steamcmd round trip
        # is time the outage does not need. Callers recovering from a crash pass this.
        [switch] $SkipUpdate
    )
    if (-not (Test-Path -LiteralPath $RestartScript)) {
        Write-Log "Restart script not found at $RestartScript. Nothing done."
        return
    }
    $extra = @($RestartScriptArgs)
    if ($SkipUpdate) { $extra += '-SkipUpdate' }
    Write-Log "Handing off to $RestartScript"
    try {
        & $RestartScript @extra
        Write-Log 'Restart script finished.'
    } catch {
        Write-Log "Restart script failed: $($_.Exception.Message)"
    }
}

# -------------------------------------------------------------------------------- main

Write-Log '--- watchdog started ---'
Write-Log ("Thresholds: soft {0} GB (empty server) / hard {1} GB (always). Poll every {2} min." -f $SoftMemoryGB, $HardMemoryGB, $CheckIntervalMinutes)
Write-Log ("Deferring to scheduled restarts at {0} when one is within {1} min." -f ($script:NormalisedTimes -join ', '), $DeferWithinMinutes)
if ($script:NormalisedTimes.Count -eq 0) {
    Write-Log 'WARNING: no usable scheduled times parsed. The deferral guard is inactive.'
}
Write-Log ("Crash recovery: {0}" -f $(if ($NoAutoStart) { 'DISABLED (-NoAutoStart)' } else { "on, min $CrashCooldownMinutes min between relaunches" }))
if (-not $headers)      { Write-Log 'WARNING: no admin password resolved, player count will read as unknown.' }
if ($WhatIfPreference)  { Write-Log 'WhatIf mode: decisions are logged but no restart is performed.' }

$script:LastRestart = Get-LastWatchdogRestart
if ($script:LastRestart) { Write-Log ("Last watchdog restart on record: {0}" -f $script:LastRestart) }

do {
    $proc = Get-ServerProcess

    if (Test-MaintenanceRunning) {
        Write-Log 'ServerOps maintenance is running and owns the servers. Standing down this cycle.'
        if (-not $RunOnce) { Start-Sleep -Seconds ($CheckIntervalMinutes * 60) }
        continue
    }

    if (-not $proc) {
        if ($NoAutoStart) {
            Write-Log 'Server process is not running. -NoAutoStart set, doing nothing.'
        }
        elseif ($script:LastRestart -and ((Get-Date) - $script:LastRestart).TotalMinutes -lt $CrashCooldownMinutes) {
            # A server that dies immediately after launch will otherwise get relaunched
            # every poll forever. Back off so a genuinely broken install stays down and
            # visible in the log instead of thrashing.
            $mins = [int]((Get-Date) - $script:LastRestart).TotalMinutes
            Write-Log "Server process is gone, but last restart was only $mins min ago. Backing off (crash loop guard)."
        }
        else {
            Write-Log 'Server process is gone. Treating as a crash.'
            if ($PSCmdlet.ShouldProcess('Palworld server', 'restart after crash')) {
                Write-Log 'RESTART TRIGGERED: server process not running'
                $script:LastRestart = Get-Date
                Invoke-RestartScript -Reason 'crash recovery' -SkipUpdate
            }
        }
    }
    else {
        $memGB = [math]::Round($proc.WorkingSet64 / 1GB, 2)

        $uptimeMin = $null
        try { $uptimeMin = ((Get-Date) - $proc.StartTime).TotalMinutes } catch { }

        $online = Get-OnlineCount
        $onlineText = if ($online -lt 0) { 'unknown' } else { "$online" }
        $upText = if ($null -ne $uptimeMin) { '{0:N0} min' -f $uptimeMin } else { 'unknown' }
        $toNext = Get-MinutesToNextScheduled

        Write-Log ("PID {0} | mem {1} GB | up {2} | players {3} | next scheduled in {4:N0} min" -f $proc.Id, $memGB, $upText, $onlineText, $toNext)

        $reason = $null
        $skip   = $null

        if ($null -ne $uptimeMin -and $uptimeMin -lt $MinUptimeMinutes) {
            $skip = "server only up $upText, under the $MinUptimeMinutes min floor"
        }
        elseif ($script:LastRestart -and ((Get-Date) - $script:LastRestart).TotalMinutes -lt $CooldownMinutes) {
            $mins = [int]((Get-Date) - $script:LastRestart).TotalMinutes
            $skip = "cooldown, last watchdog restart was $mins min ago"
        }
        elseif ($toNext -le $DeferWithinMinutes) {
            $skip = ('scheduled restart due in {0:N0} min, letting it handle this' -f $toNext)
        }

        if (-not $skip) {
            if ($memGB -ge $HardMemoryGB) {
                $reason = "memory ${memGB} GB at or above hard limit ${HardMemoryGB} GB"
            }
            elseif ($memGB -ge $SoftMemoryGB -and $online -eq 0) {
                $reason = "memory ${memGB} GB at or above soft limit ${SoftMemoryGB} GB and server is empty"
            }
            elseif ($memGB -ge $SoftMemoryGB -and $online -lt 0) {
                $reason = "memory ${memGB} GB at or above soft limit ${SoftMemoryGB} GB, player count unavailable"
            }
            elseif ($memGB -ge $SoftMemoryGB) {
                Write-Log ("Soft limit reached but {0} player(s) online. Waiting for an empty server or {1} GB." -f $online, $HardMemoryGB)
            }
        }

        if ($skip -and $memGB -ge $SoftMemoryGB) {
            Write-Log "Over the soft limit but holding off: $skip"
        }

        if ($reason) {
            Write-Log "RESTART TRIGGERED: $reason"
            if ($PSCmdlet.ShouldProcess('Palworld server', "restart ($reason)")) {
                $script:LastRestart = Get-Date
                Invoke-RestartScript -Reason $reason
            }
        }
    }

    if (-not $RunOnce) { Start-Sleep -Seconds ($CheckIntervalMinutes * 60) }
} while (-not $RunOnce)

Write-Log '--- watchdog exiting ---'
