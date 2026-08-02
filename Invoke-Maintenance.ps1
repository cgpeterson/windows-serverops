<#
.SYNOPSIS
    Nightly maintenance for an always-on Windows box, with automatic escalation to a
    deeper service every N days.

.DESCRIPTION
    One scheduled task runs this every night. It decides for itself whether tonight is
    also a deep-maintenance night, so the two can never collide or double up.

    Daily:
        pre-flight health   disk space, SMART, pending reboot
        graceful server stop
        security            signature update, quick scan, threat history, firewall,
                            failed logons, listening ports, admin/startup/exclusion drift
        cleanup             temp, recycle bin, crash dumps, update cache, own logs
        backup              server save data, rotated
        windows update      install
        reboot              or restart servers if not rebooting

    Deep, additionally:
        full antivirus scan
        SFC and DISM health restore
        component store cleanup
        TRIM on SSDs, defrag on spinning disks
        read-only chkdsk scan
        browser/Steam/thumbnail cache purge
        debloat candidate report
        largest-folders storage report

    Every step is isolated. A step that fails is logged and flagged; it does not abort
    the run, because maintenance that stops halfway leaves the machine worse off than
    maintenance that skips one thing and tells you.

.PARAMETER Mode
    Auto (default) decides Daily vs Deep from the cadence in maintenance.json.
    Force with -Mode Deep or -Mode Daily.

.PARAMETER NoReboot
    Never reboot, regardless of config. Servers are restarted in place instead.

.PARAMETER SkipServers
    Leave game servers alone entirely. Useful for testing on a live box.

.EXAMPLE
    .\Invoke-Maintenance.ps1 -WhatIf
    Full dry run. Touches nothing, produces a real report.

.EXAMPLE
    .\Invoke-Maintenance.ps1 -Mode Deep -NoReboot

.NOTES
    Needs an elevated session. The installer registers it to run as SYSTEM.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigPath,
    [string]$ServersConfigPath,
    [ValidateSet('Auto', 'Daily', 'Deep')][string]$Mode = 'Auto',
    [switch]$NoReboot,
    [switch]$SkipServers,

    # Run only these steps. Keys: disk smart servers backup antivirus threats firewall
    # logons drift drivers cleanup deepcache updates integrity componentstore optimize
    # chkdsk storage debloat eventlog history
    [string[]]$Only,

    # Run everything except these.
    [string[]]$Skip
)
# --- $PSScriptRoot-based defaults ------------------------------------------------
# Resolved here rather than in param(): Windows PowerShell 5.1 binds parameter
# defaults before $PSScriptRoot exists when this script is launched via
# `powershell.exe -File`, which made these blow up at binding time (and silently
# killed the scheduled tasks). Doing it in the body behaves the same under -File,
# -Command and dot-sourcing.
if ([string]::IsNullOrEmpty($ConfigPath)) { $ConfigPath = (Join-Path $PSScriptRoot 'config\maintenance.json') }
if ([string]::IsNullOrEmpty($ServersConfigPath)) { $ServersConfigPath = (Join-Path $PSScriptRoot 'config\servers.json') }


$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

# Launch beacon: the very first thing that happens, before any module import or config
# read can fail. When a night goes silent, this file is what tells "the task never
# fired" apart from "the task fired and the script died before it could log" - two
# problems with completely different fixes.
try {
    $beaconDir = Join-Path $PSScriptRoot 'logs'
    if (-not (Test-Path -LiteralPath $beaconDir)) { New-Item -ItemType Directory -Path $beaconDir -Force | Out-Null }
    Add-Content -LiteralPath (Join-Path $beaconDir 'task-launches.log') -Value (
        '{0} launched as {1}\{2}, PID {3}, PowerShell {4}, mode {5}' -f `
        (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $env:USERDOMAIN, $env:USERNAME, $PID,
        $PSVersionTable.PSVersion, $Mode) -ErrorAction Stop
} catch { }

Import-Module (Join-Path $PSScriptRoot 'Modules\MaintenanceCore.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Modules\ServerControl.psm1')   -Force -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Modules\HardwareTelemetry.psm1') -Force -ErrorAction Stop

# =============================================================================== setup

$cfg = Get-MaintConfig -Path $ConfigPath
if (-not $cfg) { throw "Missing config at $ConfigPath" }

function Resolve-WorkDir {
    <#
        Returns a usable directory. If the configured path cannot be created - a drive
        letter that no longer exists, a permissions problem - it falls back to a folder
        beside this script rather than losing the run's output. That matters when drive
        letters change, which is exactly what a disk replacement does.
    #>
    param([string]$Configured, [string]$Fallback, [string]$Label)

    foreach ($candidate in @($Configured, $Fallback)) {
        if (-not $candidate) { continue }
        try {
            if (-not (Test-Path -LiteralPath $candidate)) {
                New-Item -ItemType Directory -Path $candidate -Force -ErrorAction Stop | Out-Null
            }
            if ($Configured -and $candidate -ne $Configured) {
                Write-Warning "$Label path '$Configured' is unusable; falling back to '$candidate'."
            }
            return $candidate
        } catch { }
    }
    throw "Neither '$Configured' nor '$Fallback' is usable for $Label."
}

$logDir    = Resolve-WorkDir (Get-ConfigValue $cfg.paths 'logs')    (Join-Path $PSScriptRoot 'logs')    'logs'
$reportDir = Resolve-WorkDir (Get-ConfigValue $cfg.paths 'reports') (Join-Path $PSScriptRoot 'reports') 'reports'
$backupDir = Resolve-WorkDir (Get-ConfigValue $cfg.paths 'backups') (Join-Path $PSScriptRoot 'backups') 'backups'

$statePath = Get-ConfigValue $cfg.paths 'state' (Join-Path $PSScriptRoot 'config\state.json')
try {
    $stateDir = Split-Path -Path $statePath -Parent
    if ($stateDir -and -not (Test-Path -LiteralPath $stateDir)) {
        New-Item -ItemType Directory -Path $stateDir -Force -ErrorAction Stop | Out-Null
    }
} catch {
    $statePath = Join-Path $PSScriptRoot 'config\state.json'
    Write-Warning "State path unusable; falling back to $statePath"
}

$stamp = Get-Date -Format 'yyyy-MM-dd_HHmm'

# ---- decide the mode before the log name is fixed
$state = Get-MaintConfig -Path $statePath
if (-not $state) {
    $state = [pscustomobject]@{
        firstRun       = (Get-Date).ToString('o')
        lastRun        = $null
        lastDeepRun    = $null
        diskFree       = @{}
        baseline       = $null
    }
}

$deepEvery   = [int](Get-ConfigValue $cfg.schedule 'deepEveryDays' 14)
$isDeep      = $false
$deepReason  = ''

if ($Mode -eq 'Deep') {
    $isDeep = $true; $deepReason = 'forced with -Mode Deep'
} elseif ($Mode -eq 'Daily') {
    $isDeep = $false; $deepReason = 'forced with -Mode Daily'
} else {
    $lastDeep = Get-ConfigValue $state 'lastDeepRun'
    if (-not $lastDeep) {
        $isDeep = $true; $deepReason = 'no deep run on record, running one now'
    } else {
        try {
            $days = ((Get-Date) - [datetime]::Parse($lastDeep)).TotalDays
            if ($days -ge $deepEvery) {
                $isDeep = $true
                $deepReason = ('{0:N1} days since the last deep run (cadence {1})' -f $days, $deepEvery)
            } else {
                $deepReason = ('{0:N1} of {1} days since the last deep run' -f $days, $deepEvery)
            }
        } catch {
            $isDeep = $true; $deepReason = 'last deep run timestamp unreadable, running one now'
        }
    }
}

$runMode = if ($isDeep) { 'Deep' } else { 'Daily' }
$logPath = Join-Path $logDir ("maintenance_{0}_{1}.log" -f $runMode.ToLower(), $stamp)

$liveLogName = Get-ConfigValue $cfg.logging 'liveLogName' 'current.log'
$liveLogPath = if ($liveLogName) { Join-Path $logDir $liveLogName } else { $null }
$traceOn     = (Get-ConfigValue $cfg.logging 'trace' $false) -eq $true
$hb          = [int](Get-ConfigValue $cfg.logging 'heartbeatSeconds' 60)

Initialize-MaintLog -Path $logPath -Mode $runMode -LivePath $liveLogPath -Trace:$traceOn
$script:MaintStart = Get-Date

Write-MaintLog '=================================================================='
Write-MaintLog "ServerOps maintenance - $runMode run on $env:COMPUTERNAME"
Write-MaintLog "Mode decision: $deepReason"
if ($liveLogPath) { Write-MaintLog "Live log: $liveLogPath (tail it with: Get-Content -Wait '$liveLogPath')" }
if ($WhatIfPreference) { Write-MaintLog 'DRY RUN (-WhatIf): nothing will actually be changed.' 'WARN' }
Write-MaintLog '=================================================================='

if (-not (Test-MaintAdmin)) {
    Write-MaintLog 'Not running elevated. Most steps will fail or return partial data.' 'FAIL'
    Add-MaintFinding -Title 'Not elevated' -Detail 'Run this from an elevated session, or via the SYSTEM scheduled task.' -Severity 'Critical'
}

Set-MaintStepFilter -Only $Only -Skip $Skip
if ($Only)  { Write-MaintLog ("Step filter: running ONLY {0}" -f ($Only -join ', ')) 'WARN' }
if ($Skip)  { Write-MaintLog ("Step filter: skipping {0}" -f ($Skip -join ', ')) 'WARN' }

# Collectors that steps write into. These MUST be mutable objects rather than plain
# arrays: a step's scriptblock runs in a child scope, so `$x += ...` inside one creates
# a local copy and the caller never sees it. .Add() mutates in place and crosses the
# boundary correctly.
$script:DriveHealth      = New-Object System.Collections.Generic.List[object]
$script:UpdatesInstalled = 0
$script:Temperatures     = New-Object System.Collections.Generic.List[object]
$script:WheaCorrected    = 0
$script:WheaFatal        = 0

# =========================================================== 1. pre-flight health

$diskRows = New-Object System.Collections.Generic.List[object]
$null = Invoke-MaintStep 'Disk space and health' -Key 'disk' {
    $warnPct = [double](Get-ConfigValue $cfg.health 'lowDiskWarnPercent' 15)
    $critPct = [double](Get-ConfigValue $cfg.health 'lowDiskCriticalPercent' 8)
    $prevFree = Get-ConfigValue $state 'diskFree' @{}
    $newFree  = @{}

    foreach ($d in (Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue)) {
        $size = [double]$d.Size
        $free = [double]$d.FreeSpace
        if ($size -le 0) { continue }
        $pct  = 100 * $free / $size
        $newFree[$d.DeviceID] = $free

        $delta = ''
        $prev = Get-ConfigValue $prevFree $d.DeviceID
        if ($null -ne $prev) {
            $diff = $free - [double]$prev
            $sign = if ($diff -ge 0) { '+' } else { '-' }
            $delta = '{0}{1}' -f $sign, (Format-MaintSize ([math]::Abs($diff)))
        }

        $diskRows.Add([pscustomobject]@{
            Drive       = $d.DeviceID
            Label       = $d.VolumeName
            Total       = Format-MaintSize $size
            Free        = Format-MaintSize $free
            'Free %'    = '{0:N1}%' -f $pct
            'Since last run' = $delta
        })

        if ($pct -lt $critPct) {
            Add-MaintFinding -Title "$($d.DeviceID) critically low on space" -Detail ("{0:N1}% free ({1} of {2})" -f $pct, (Format-MaintSize $free), (Format-MaintSize $size)) -Severity 'Critical'
        } elseif ($pct -lt $warnPct) {
            Add-MaintFinding -Title "$($d.DeviceID) low on space" -Detail ("{0:N1}% free ({1} of {2})" -f $pct, (Format-MaintSize $free), (Format-MaintSize $size)) -Severity 'Warning'
        }
    }
    $state | Add-Member -NotePropertyName diskFree -NotePropertyValue $newFree -Force
    Add-MaintSection -Title 'Disk space' -Body $diskRows
}

$null = Invoke-MaintStep 'Physical drive health (SMART)' -Key 'smart' {
    $rows = @()
    try {
        foreach ($pd in (Get-PhysicalDisk -ErrorAction Stop)) {
            $rc = $null
            try { $rc = $pd | Get-StorageReliabilityCounter -ErrorAction Stop } catch { }

            $row = [pscustomobject]@{
                Disk        = $pd.FriendlyName
                Media       = $pd.MediaType
                Size        = Format-MaintSize ([double]$pd.Size)
                Health      = $pd.HealthStatus
                Operational = ($pd.OperationalStatus -join ', ')
                'Wear %'    = if ($rc -and $null -ne $rc.Wear) { $rc.Wear } else { '' }
                'Temp C'    = if ($rc -and $null -ne $rc.Temperature) { $rc.Temperature } else { '' }
                'Power-on h'= if ($rc -and $null -ne $rc.PowerOnHours) { $rc.PowerOnHours } else { '' }
                'Read err'  = if ($rc -and $null -ne $rc.ReadErrorsTotal) { $rc.ReadErrorsTotal } else { '' }
                'Write err' = if ($rc -and $null -ne $rc.WriteErrorsUncorrected) { $rc.WriteErrorsUncorrected } else { '' }
            }
            $rows += $row
            $script:DriveHealth.Add([pscustomobject]@{
                name        = $pd.FriendlyName
                media       = "$($pd.MediaType)"
                health      = "$($pd.HealthStatus)"
                wear        = $row.'Wear %'
                temp        = $row.'Temp C'
                readErrors  = $row.'Read err'
                writeErrors = $row.'Write err'
            })

            if ($pd.HealthStatus -ne 'Healthy') {
                Add-MaintFinding -Title "Drive not healthy: $($pd.FriendlyName)" -Detail "HealthStatus=$($pd.HealthStatus), OperationalStatus=$($pd.OperationalStatus -join ', '). Back up anything on this disk now." -Severity 'Critical'
            }
            if ($rc -and $rc.Wear -ne $null -and $rc.Wear -gt 80) {
                Add-MaintFinding -Title "SSD wear high: $($pd.FriendlyName)" -Detail "Wear indicator at $($rc.Wear)%." -Severity 'Warning'
            }
        }
    } catch {
        Write-MaintLog '  Get-PhysicalDisk unavailable on this system.' 'WARN'
    }
    Add-MaintSection -Title 'Physical drives' -Body $rows -Note 'Wear is the SSD endurance indicator: 0 is new, 100 means the rated write endurance is used up.'
}

$pendingReboot = Get-MaintPendingReboot
if ($pendingReboot) { Write-MaintLog 'Windows reports a reboot is already pending.' 'WARN' }

$null = Invoke-MaintStep 'Temperatures' -Key 'temps' {
    if ((Get-ConfigValue $cfg.temperature 'enabled' $true) -ne $true) { return }

    $readings = @(Get-HardwareTemperature)
    if ($readings.Count -eq 0) {
        Write-MaintLog '  no temperature sources responded' 'WARN'
        Add-MaintSection -Title 'Temperatures' -Body 'No temperature source available on this machine.' `
            -Note 'Windows exposes no universal temperature API. Installing LibreHardwareMonitor and leaving it running with WMI enabled gives per-core CPU and GPU readings; without it, only drive temperatures and (with NVIDIA drivers) the GPU are visible.'
        Add-MaintFinding -Title 'No temperature readings available' -Detail 'Install LibreHardwareMonitor and enable its WMI provider to trend CPU temperature. Drive and GPU readings need no extra software.' -Severity 'Info'
        return
    }

    # Historic series per sensor, so creep is measured against this machine's own past
    # rather than against a generic number.
    $hist = @(Get-MaintHistory -Path (Join-Path $reportDir 'history.jsonl') | Where-Object { $_.kind -ne 'monthly' })
    $rows = @()

    foreach ($r in $readings) {
        $sev = Get-TemperatureSeverity -Reading $r -Thresholds (Get-ConfigValue $cfg.temperature 'thresholds')

        $series = @()
        foreach ($h in $hist) {
            $match = $null
            if ($h.temperatures) { $match = @($h.temperatures | Where-Object { $_.name -eq $r.name }) | Select-Object -First 1 }
            $series += $(if ($match) { [double]$match.celsius } else { $null })
        }
        $series += [double]$r.celsius

        $creep = Get-TemperatureCreep -Series $series `
            -RecentRuns   ([int](Get-ConfigValue $cfg.temperature 'creepRecentRuns' 7)) `
            -BaselineRuns ([int](Get-ConfigValue $cfg.temperature 'creepBaselineRuns' 21)) `
            -MinimumRuns  ([int](Get-ConfigValue $cfg.temperature 'creepMinimumRuns' 14))

        $creepText = 'gathering baseline'
        if ($creep.enoughData) {
            $d = [double]$creep.deltaC
            $creepText = if ([math]::Abs($d) -lt 0.5) { 'steady' }
                         elseif ($d -gt 0) { '+{0} C vs baseline' -f $d }
                         else { '{0} C vs baseline' -f $d }

            $warnC = [double](Get-ConfigValue $cfg.temperature 'creepWarnC' 5)
            $critC = [double](Get-ConfigValue $cfg.temperature 'creepCriticalC' 8)
            if ($d -ge $critC) {
                Add-MaintFinding -Title "$($r.name) is running $d C hotter than it was" -Detail ("Recent average {0} C against a baseline of {1} C over {2} runs. At the same workload that means restricted airflow, a failing fan, or thermal compound past its life." -f $creep.recentMean, $creep.baselineMean, $creep.runs) -Severity 'Critical'
            } elseif ($d -ge $warnC) {
                Add-MaintFinding -Title "$($r.name) is trending warmer" -Detail ("Up {0} C on its own baseline ({1} C to {2} C). Worth watching; if it keeps climbing, look at dust and fans." -f $d, $creep.baselineMean, $creep.recentMean) -Severity 'Warning'
            }
        }

        if ($sev.severity -eq 'Critical') {
            Add-MaintFinding -Title "$($r.name) is too hot: $($r.celsius) C" -Detail ("Above the critical threshold of {0} C for a {1} component." -f $sev.crit, $r.kind) -Severity 'Critical'
        } elseif ($sev.severity -eq 'Warning') {
            Add-MaintFinding -Title "$($r.name) is warm: $($r.celsius) C" -Detail ("Above the warning threshold of {0} C for a {1} component." -f $sev.warn, $r.kind) -Severity 'Warning'
        }

        $rows += [pscustomobject]@{
            Component = $r.name
            Kind      = $r.kind
            'Temp C'  = $r.celsius
            Status    = $sev.severity
            Trend     = $creepText
            Source    = $r.source
        }

        $script:Temperatures.Add([pscustomobject]@{
            name = $r.name; kind = "$($r.kind)"; celsius = [double]$r.celsius; source = "$($r.source)"
        })
        Write-MaintLog ("  {0,-32} {1,5} C  {2}  [{3}]" -f $r.name, $r.celsius, $creepText, $r.source)
    }

    Add-MaintSection -Title 'Temperatures' -Body $rows -Note 'Trend compares the last few runs against this machine''s own earlier baseline. A single reading is weather; a component several degrees warmer than it was a month ago at the same workload is a fan, dust, or thermal compound.'
}

$null = Invoke-MaintStep 'Hardware error events (WHEA)' -Key 'whea' {
    $hours = [int](Get-ConfigValue $cfg.health 'eventLogLookbackHours' 26)
    $whea = Get-WheaEvent -LookbackHours $hours

    if (-not $whea.available) {
        Write-MaintLog '  WHEA log unreadable (needs elevation)' 'WARN'
        return
    }

    $script:WheaCorrected = [int]$whea.corrected
    $script:WheaFatal     = [int]$whea.fatal
    Write-MaintLog ("  {0} corrected, {1} fatal in the last {2}h" -f $whea.corrected, $whea.fatal, $hours)

    if ($whea.fatal -gt 0) {
        Add-MaintFinding -Title "$($whea.fatal) FATAL hardware error(s) logged" -Detail 'WHEA recorded an uncorrectable hardware error. This is CPU, memory, or PCIe level and is not a Windows problem. Check the WHEA section, and treat memory and power delivery as prime suspects.' -Severity 'Critical'
    } elseif ($whea.corrected -gt 0) {
        Add-MaintFinding -Title "$($whea.corrected) corrected hardware error(s) logged" -Detail 'The machine recovered, so nothing looked wrong. Corrected errors are the earliest software-visible sign of failing hardware, and a count that climbs run over run often precedes real failure by weeks. One-off entries are common and not alarming.' -Severity 'Warning'
    }

    Add-MaintSection -Title 'Hardware errors (WHEA)' `
        -Body $(if ($whea.events.Count -gt 0) { $whea.events } else { "No WHEA events in the last $hours hours." }) `
        -Note 'Windows Hardware Error Architecture. Corrected entries mean the hardware recovered; the number mattering more than any single event.'

    $mem = Get-MemoryDiagnosticResult -LookbackDays 45
    if ($mem) {
        $when = $mem.when.ToString('yyyy-MM-dd HH:mm')
        if ($mem.passed) {
            Add-MaintSection -Title 'Memory diagnostic' -Body "Last run $when - no errors detected."
            Write-MaintLog "  memory diagnostic $when : passed" 'OK'
        } else {
            Add-MaintFinding -Title 'Memory diagnostic found errors' -Detail "Run at $when. Failing RAM corrupts data silently long before it crashes anything. Test sticks individually to find the bad one." -Severity 'Critical'
            Add-MaintSection -Title 'Memory diagnostic' -Body "Last run $when - ERRORS DETECTED."
        }
    }
}

# =========================================================== 2. capture player state

$servers = @()
$playersBefore = @{}
if (-not $SkipServers) {
    $servers = @(Get-ServerDefinition -ConfigPath $ServersConfigPath)
    Write-MaintLog "$($servers.Count) enabled server definition(s) found."
    foreach ($s in $servers) {
        $running = Test-ServerRunning -Definition $s
        $count = -1
        if ($running) { $count = Get-ServerPlayerCount -Definition $s }
        $playersBefore[$s.name] = $count
        Write-MaintLog ("  {0}: {1}, players {2}" -f $s.name, $(if ($running) { 'running' } else { 'stopped' }), $(if ($count -lt 0) { 'unknown' } else { $count }))
    }
}

$anyPlayersOnline = ($playersBefore.Values | Where-Object { $_ -gt 0 }).Count -gt 0

# =========================================================== 3. decide about rebooting

$rebootWanted  = (Get-ConfigValue $cfg.reboot 'enabled' $true) -eq $true
$rebootBlocked = $null

if ($NoReboot)          { $rebootBlocked = 'the -NoReboot switch was passed' }
elseif (-not $rebootWanted) { $rebootBlocked = 'reboot is disabled in maintenance.json' }
elseif ($anyPlayersOnline -and (Get-ConfigValue $cfg.reboot 'skipIfPlayersOnline' $true) -eq $true -and -not (Get-ConfigValue $cfg.reboot 'force' $false)) {
    $rebootBlocked = 'players are online'
}
else {
    $minUp = [double](Get-ConfigValue $cfg.reboot 'minUptimeHoursBeforeReboot' 6)
    try {
        $upHours = ((Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime).TotalHours
        if ($upHours -lt $minUp) {
            $rebootBlocked = ('the machine has only been up {0:N1}h (minimum {1}h)' -f $upHours, $minUp)
        }
    } catch { }
}

$willReboot = ($null -eq $rebootBlocked)
if ($willReboot) {
    Write-MaintLog 'Plan: reboot at the end of this run. Servers restart via the boot task.' 'INFO'
} else {
    Write-MaintLog "Plan: no reboot ($rebootBlocked). Servers will be restarted in place." 'INFO'
    if ($pendingReboot) {
        Add-MaintFinding -Title 'Reboot pending but skipped' -Detail "Windows needs a reboot to finish applying updates, but this run skipped it because $rebootBlocked." -Severity 'Warning'
    }
}

# =========================================================== 4. stop servers

# A List, not an array: this is populated inside a step scriptblock and consumed
# outside it. With `$stopped += $s` the child scope would shadow the variable and the
# restart loop below would silently find nothing to restart.
# Taken before any server is stopped and held until they are back up - across the
# reboot, released by Start-Servers. Any external watchdog checks this before deciding
# a missing server process means a crash.
$lockPath = Join-Path $logDir 'maintenance.lock'
if (-not $SkipServers -and $servers.Count -gt 0) {
    Set-MaintenanceLock -Path $lockPath -Reason "$runMode maintenance" -WhatIf:$WhatIfPreference
}

$stopped = New-Object System.Collections.Generic.List[object]
if (-not $SkipServers -and $servers.Count -gt 0) {
    $null = Invoke-MaintStep 'Stop game servers' -Key 'servers' {
        foreach ($s in $servers) {
            if (-not (Test-ServerRunning -Definition $s)) { continue }
            if (Stop-GameServer -Definition $s -WhatIf:$WhatIfPreference) {
                $stopped.Add($s)
            } else {
                Add-MaintFinding -Title "Could not stop $($s.name)" -Detail 'Maintenance continued, but files belonging to this server may have been in use.' -Severity 'Warning'
            }
        }
    }
}

# =========================================================== 5. backups

$null = Invoke-MaintStep 'Back up server save data' -Key 'backup' {
    $rows = @()
    foreach ($s in $servers) {
        foreach ($src in @(Get-ConfigValue $s 'backupPaths' @())) {
            if (-not (Test-Path -LiteralPath $src)) {
                Write-MaintLog "  $($s.name): $src does not exist, skipping" 'WARN'
                continue
            }
            $destDir = Join-Path $backupDir $s.name
            if (-not (Test-Path -LiteralPath $destDir)) {
                if ($PSCmdlet.ShouldProcess($destDir, 'create backup folder')) {
                    New-Item -ItemType Directory -Path $destDir -Force | Out-Null
                }
            }
            # Daily backups rotate to keepDaily (1 by default: tonight's replaces last
            # night's). Deep runs additionally leave a snapshot that the daily rotation
            # never touches - if a save is quietly corrupted, the daily backup will have
            # faithfully captured the damage, and the fortnightly snapshot is what you
            # actually restore from.
            $prefix  = if ($isDeep) { 'snapshot' } else { 'daily' }
            $zip = Join-Path $destDir ("{0}_{1}_{2}.zip" -f ($s.name -replace '\W', ''), $prefix, $stamp)
            $srcSize = Get-MaintDirSize $src

            if ($PSCmdlet.ShouldProcess($src, "back up to $zip")) {
                try {
                    Compress-Archive -Path (Join-Path $src '*') -DestinationPath $zip -CompressionLevel Optimal -Force -ErrorAction Stop
                    $zipSize = [double](Get-Item -LiteralPath $zip).Length
                    $rows += [pscustomobject]@{ Server = $s.name; Source = $src; Archive = Split-Path $zip -Leaf; Source_Size = Format-MaintSize $srcSize; Archive_Size = Format-MaintSize $zipSize }
                    Write-MaintLog "  $($s.name): $(Format-MaintSize $srcSize) -> $(Format-MaintSize $zipSize)"
                } catch {
                    Write-MaintLog "  $($s.name): backup FAILED - $($_.Exception.Message)" 'FAIL'
                    Add-MaintFinding -Title "Backup failed for $($s.name)" -Detail $_.Exception.Message -Severity 'Warning'
                }
            } else {
                $rows += [pscustomobject]@{ Server = $s.name; Source = $src; Archive = '(dry run)'; Source_Size = Format-MaintSize $srcSize; Archive_Size = '' }
            }

            # rotate each class independently
            $keepDaily = [int](Get-ConfigValue $cfg.backups 'keepDaily' 1)
            $keepSnaps = [int](Get-ConfigValue $cfg.backups 'keepDeepSnapshots' 2)

            foreach ($class in @(@{ Tag = 'daily'; Keep = $keepDaily }, @{ Tag = 'snapshot'; Keep = $keepSnaps })) {
                $existing = @(Get-ChildItem -LiteralPath $destDir -Filter "*_$($class.Tag)_*.zip" -File -ErrorAction SilentlyContinue |
                              Sort-Object LastWriteTime -Descending)
                $olds = @($existing | Select-Object -Skip $class.Keep)
                foreach ($o in $olds) {
                    if ($PSCmdlet.ShouldProcess($o.FullName, "delete superseded $($class.Tag) backup")) {
                        Add-MaintFreed ([double]$o.Length)
                        Remove-Item -LiteralPath $o.FullName -Force -ErrorAction SilentlyContinue
                    }
                }
                if ($olds.Count -gt 0) {
                    Write-MaintLog "  $($class.Tag): removed $($olds.Count) superseded archive(s), keeping newest $($class.Keep)"
                }
            }
        }
    }
    if ($rows.Count -gt 0) {
        Add-MaintSection -Title 'Backups' -Body $rows -Note 'These live on the same machine. They protect against corruption and mistakes, not against the machine dying. Copy them off-box periodically.'
    }
}

# =========================================================== 6. security

$null = Invoke-MaintStep 'Antivirus status and scan' -Key 'antivirus' {
    $rows = @()
    try {
        $mp = Get-MpComputerStatus -ErrorAction Stop
        $rows += [pscustomobject]@{ Check = 'Real-time protection'; Value = $mp.RealTimeProtectionEnabled }
        $rows += [pscustomobject]@{ Check = 'Antivirus enabled';    Value = $mp.AntivirusEnabled }
        $rows += [pscustomobject]@{ Check = 'Signature age (days)'; Value = $mp.AntivirusSignatureAge }
        $rows += [pscustomobject]@{ Check = 'Last quick scan';      Value = $mp.QuickScanEndTime }
        $rows += [pscustomobject]@{ Check = 'Last full scan';       Value = $mp.FullScanEndTime }
        $rows += [pscustomobject]@{ Check = 'Tamper protection';    Value = $mp.IsTamperProtected }

        if (-not $mp.RealTimeProtectionEnabled) {
            Add-MaintFinding -Title 'Real-time protection is OFF' -Detail 'Windows Defender real-time protection is disabled. Turn it back on unless a third-party AV has deliberately taken over.' -Severity 'Critical'
        }
        if ($mp.AntivirusSignatureAge -gt 3) {
            Add-MaintFinding -Title 'Antivirus signatures are stale' -Detail "Definitions are $($mp.AntivirusSignatureAge) days old." -Severity 'Warning'
        }

        if ($PSCmdlet.ShouldProcess('Defender', 'update signatures')) {
            Update-MpSignature -ErrorAction SilentlyContinue
            Write-MaintLog '  signatures updated'
        }

        $doQuick = (Get-ConfigValue $cfg.security 'runQuickScanDaily' $true) -eq $true
        $doFull  = $isDeep -and ((Get-ConfigValue $cfg.security 'runFullScanOnDeep' $true) -eq $true)

        $probe = {
            try {
                $st = Get-MpComputerStatus -ErrorAction Stop
                if ($st.ScanInProgress) { "Defender reports a scan in progress" } else { "Defender no longer reports a scan running" }
            } catch { $null }
        }

        if ($doFull) {
            if ($PSCmdlet.ShouldProcess('Defender', 'full scan')) {
                $limit = [int](Get-ConfigValue $cfg.security 'fullScanTimeoutMinutes' 240)
                Write-MaintLog "  full scan - this is the long one. Limit $limit min."
                Invoke-MaintLongOperation -Label 'Full antivirus scan' -TimeoutMinutes $limit `
                    -HeartbeatSeconds $hb -StatusProbe $probe -Action {
                        Start-MpScan -ScanType FullScan -ErrorAction Stop
                    } | Out-Null
            }
        } elseif ($doQuick) {
            if ($PSCmdlet.ShouldProcess('Defender', 'quick scan')) {
                Write-MaintLog '  quick scan'
                Invoke-MaintLongOperation -Label 'Quick antivirus scan' -TimeoutMinutes 60 `
                    -HeartbeatSeconds $hb -StatusProbe $probe -Action {
                        Start-MpScan -ScanType QuickScan -ErrorAction Stop
                    } | Out-Null
            }
        }
    } catch {
        Write-MaintLog "  Defender cmdlets unavailable: $($_.Exception.Message)" 'WARN'
    }
    Add-MaintSection -Title 'Antivirus' -Body $rows
}

$null = Invoke-MaintStep 'Threat history' -Key 'threats' {
    $rows = @()
    try {
        $threats = @(Get-MpThreatDetection -ErrorAction Stop |
                     Where-Object { $_.InitialDetectionTime -gt (Get-Date).AddDays(-30) } |
                     Sort-Object InitialDetectionTime -Descending | Select-Object -First 25)
        foreach ($t in $threats) {
            $name = $t.ThreatID
            try {
                $info = Get-MpThreat -ThreatID $t.ThreatID -ErrorAction SilentlyContinue
                if ($info) { $name = $info.ThreatName }
            } catch { }
            $rows += [pscustomobject]@{
                Detected = $t.InitialDetectionTime
                Threat   = $name
                Action   = $t.CleaningActionID
                Status   = $t.ThreatStatusID
                Resource = ($t.Resources -join '; ')
            }
        }
        if ($threats.Count -gt 0) {
            Add-MaintFinding -Title "$($threats.Count) threat detection(s) in the last 30 days" -Detail 'Review the Threat history section. Most are handled automatically, but repeated detections of the same item mean something is re-introducing it.' -Severity 'Warning'
        }
    } catch { }
    if ($rows.Count -eq 0) { $rows = 'No threat detections in the last 30 days.' }
    Add-MaintSection -Title 'Threat history' -Body $rows
}

$null = Invoke-MaintStep 'Firewall and encryption' -Key 'firewall' {
    $rows = @()
    try {
        foreach ($p in (Get-NetFirewallProfile -ErrorAction Stop)) {
            $rows += [pscustomobject]@{ Profile = $p.Name; Enabled = $p.Enabled; Inbound = $p.DefaultInboundAction; Outbound = $p.DefaultOutboundAction }
            if (-not $p.Enabled) {
                Add-MaintFinding -Title "Firewall profile '$($p.Name)' is disabled" -Detail 'This machine accepts inbound game traffic; leaving a profile off widens the exposure well beyond those ports.' -Severity 'Critical'
            }
        }
    } catch { }
    try {
        foreach ($v in (Get-BitLockerVolume -ErrorAction Stop)) {
            $rows += [pscustomobject]@{ Profile = "BitLocker $($v.MountPoint)"; Enabled = $v.ProtectionStatus; Inbound = $v.VolumeStatus; Outbound = '' }
        }
    } catch { }
    Add-MaintSection -Title 'Firewall and encryption' -Body $rows
}

$null = Invoke-MaintStep 'Failed logon analysis' -Key 'logons' {
    if ((Get-ConfigValue $cfg.security 'checkFailedLogons' $true) -ne $true) { return }
    $hours = [int](Get-ConfigValue $cfg.health 'eventLogLookbackHours' 26)
    $threshold = [int](Get-ConfigValue $cfg.security 'failedLogonAlertThreshold' 25)
    $rows = @()
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4625; StartTime = (Get-Date).AddHours(-$hours) } -ErrorAction Stop)
        if ($events.Count -gt 0) {
            $grouped = $events | ForEach-Object {
                $x = [xml]$_.ToXml()
                [pscustomobject]@{
                    Account = ($x.Event.EventData.Data | Where-Object { $_.Name -eq 'TargetUserName' }).'#text'
                    Source  = ($x.Event.EventData.Data | Where-Object { $_.Name -eq 'IpAddress' }).'#text'
                }
            } | Group-Object Account, Source | Sort-Object Count -Descending | Select-Object -First 20

            foreach ($g in $grouped) {
                $parts = $g.Name -split ', '
                $rows += [pscustomobject]@{ Account = $parts[0]; Source = $parts[1]; Attempts = $g.Count }
            }
            Write-MaintLog "  $($events.Count) failed logon(s) in the last ${hours}h"
            if ($events.Count -ge $threshold) {
                $top = $grouped | Select-Object -First 1
                Add-MaintFinding -Title "$($events.Count) failed logons in ${hours}h" -Detail "Above the alert threshold of $threshold. Busiest: $($top.Name) with $($top.Count) attempts. On an internet-exposed box this is usually automated password guessing against RDP or SMB." -Severity 'Warning'
            }
        }
    } catch {
        Write-MaintLog '  Security log unreadable (needs elevation).' 'WARN'
    }
    if ($rows.Count -eq 0) { $rows = "No failed logons in the last ${hours} hours." }
    Add-MaintSection -Title 'Failed logons' -Body $rows
}

$null = Invoke-MaintStep 'Configuration drift (admins, startup, exclusions, ports)' -Key 'drift' {
    $baseline = Get-ConfigValue $state 'baseline'
    $current = [ordered]@{}

    # local admins
    $admins = @()
    try {
        $admins = @(Get-LocalGroupMember -Group 'Administrators' -ErrorAction Stop | ForEach-Object { $_.Name })
    } catch { }
    $current['admins'] = $admins

    # startup items
    $startup = @()
    try {
        $startup = @(Get-CimInstance Win32_StartupCommand -ErrorAction Stop | ForEach-Object { "$($_.Name) = $($_.Command)" })
    } catch { }
    $current['startup'] = $startup

    # defender exclusions
    $excl = @()
    try {
        $mp = Get-MpPreference -ErrorAction Stop
        $excl = @($mp.ExclusionPath) + @($mp.ExclusionProcess) | Where-Object { $_ }
    } catch { }
    $current['exclusions'] = @($excl)

    # listening ports
    $ports = @()
    if ((Get-ConfigValue $cfg.security 'checkListeningPorts' $true) -eq $true) {
        try {
            $ports = @(Get-NetTCPConnection -State Listen -ErrorAction Stop | ForEach-Object {
                $pname = ''
                try { $pname = (Get-Process -Id $_.OwningProcess -ErrorAction Stop).ProcessName } catch { $pname = '?' }
                "$($_.LocalAddress):$($_.LocalPort) [$pname]"
            } | Sort-Object -Unique)
        } catch { }
    }
    $current['ports'] = $ports

    $rows = @()
    if ($baseline) {
        foreach ($key in @('admins', 'startup', 'exclusions', 'ports')) {
            $old = @(Get-ConfigValue $baseline $key @())
            $new = @($current[$key])
            $added   = @($new | Where-Object { $old -notcontains $_ })
            $removed = @($old | Where-Object { $new -notcontains $_ })

            foreach ($a in $added)   { $rows += [pscustomobject]@{ Category = $key; Change = 'ADDED';   Item = $a } }
            foreach ($r in $removed) { $rows += [pscustomobject]@{ Category = $key; Change = 'removed'; Item = $r } }

            if ($added.Count -gt 0) {
                $sev = if ($key -in @('admins', 'exclusions')) { 'Critical' } else { 'Warning' }
                Add-MaintFinding -Title "New $key entry since last run" -Detail ("{0} new: {1}" -f $added.Count, ($added -join ' | ')) -Severity $sev
            }
        }
        if ($rows.Count -eq 0) { $rows = 'No changes to administrators, startup items, Defender exclusions, or listening ports since the last run.' }
    } else {
        $rows = 'First run - baseline recorded. Future runs will report anything that changes.'
        Write-MaintLog '  baseline recorded'
    }

    $state | Add-Member -NotePropertyName baseline -NotePropertyValue ([pscustomobject]$current) -Force
    Add-MaintSection -Title 'Configuration drift' -Body $rows -Note 'A new local administrator, a new Defender exclusion, or an unexpected listening port are among the highest-signal indicators that something is wrong. Exclusions in particular are a favourite hiding place.'
    Add-MaintSection -Title 'Currently listening ports' -Body (@($current['ports']))
}

# =============================================== 6a. restore point, before installs

# Deliberately placed AFTER servers are stopped and backed up, and BEFORE anything is
# installed. That ordering is the whole point: the checkpoint captures a known-good
# machine, and everything that could break it happens downstream of here.
$script:RestorePointTaken = $false
$null = Invoke-MaintStep 'System restore point' -Key 'restorepoint' {
    if ((Get-ConfigValue $cfg.restorePoint 'enabled' $true) -ne $true) {
        Write-MaintLog '  disabled in config'
        return
    }
    $script:RestorePointTaken = New-MaintRestorePoint `
        -Description ("ServerOps {0} maintenance" -f $runMode) `
        -SkipRateLimit:((Get-ConfigValue $cfg.restorePoint 'skipRateLimit' $true) -eq $true) `
        -MinFreeSpaceGB ([double](Get-ConfigValue $cfg.restorePoint 'minFreeSpaceGB' 10)) `
        -MaxShadowStorageGB ([double](Get-ConfigValue $cfg.restorePoint 'maxShadowStorageGB' 10)) `
        -WhatIf:$WhatIfPreference
}

# =========================================================== 6b. drivers and firmware

$null = Invoke-MaintStep 'Driver inventory and updates' -Key 'drivers' {
    $dcfg     = Get-ConfigValue $cfg 'drivers'
    $staleDays= [int](Get-ConfigValue $dcfg 'staleAfterDays' 1095)
    $doInstall= (Get-ConfigValue $dcfg 'installFromWindowsUpdate' $false) -eq $true
    $deepOnly = (Get-ConfigValue $dcfg 'installOnDeepRunOnly' $true) -eq $true
    $mayInstall = $doInstall -and ($isDeep -or -not $deepOnly)

    # ---- devices Windows is unhappy about. This catches a failing or half-installed
    # driver long before it turns into a mystery crash.
    try {
        $problem = @(Get-CimInstance Win32_PnPEntity -ErrorAction Stop |
                     Where-Object { $_.ConfigManagerErrorCode -ne 0 -and $_.Present })
        if ($problem.Count -gt 0) {
            $names = ($problem | Select-Object -ExpandProperty Name -First 6) -join '; '
            Add-MaintFinding -Title "$($problem.Count) device(s) reporting a driver problem" -Detail "$names. Check Device Manager for yellow warning icons." -Severity 'Warning'
        }
        Add-MaintSection -Title 'Devices with driver problems' -Body $(
            if ($problem.Count -gt 0) {
                $problem | Select-Object @{n='Device';e={$_.Name}}, @{n='Error code';e={$_.ConfigManagerErrorCode}}, @{n='Status';e={$_.Status}}
            } else { 'No devices are reporting driver problems.' })
    } catch {
        Write-MaintLog '  device status unavailable' 'WARN'
    }

    # ---- versions and ages for the parts that actually matter on this box
    $watch = 'DISPLAY', 'SCSIAdapter', 'HDC', 'Net', 'System', 'USB'
    $rows = @()
    try {
        $drivers = @(Get-CimInstance Win32_PnPSignedDriver -ErrorAction Stop |
                     Where-Object { $_.DeviceClass -and ($watch -contains $_.DeviceClass) -and $_.DriverVersion })
        $byDevice = $drivers | Sort-Object DeviceName -Unique
        foreach ($d in $byDevice) {
            $age = ''
            $dateStr = ''
            if ($d.DriverDate) {
                try {
                    $dt = [Management.ManagementDateTimeConverter]::ToDateTime($d.DriverDate)
                    $dateStr = $dt.ToString('yyyy-MM-dd')
                    $age = [int]((Get-Date) - $dt).TotalDays
                } catch { }
            }
            $rows += [pscustomobject]@{
                Class      = $d.DeviceClass
                Device     = $d.DeviceName
                Provider   = $d.DriverProviderName
                Version    = $d.DriverVersion
                Date       = $dateStr
                'Age days' = $age
            }
        }
        $stale = @($rows | Where-Object { $_.'Age days' -ne '' -and [int]$_.'Age days' -gt $staleDays -and $_.Class -in @('DISPLAY', 'Net', 'SCSIAdapter', 'HDC') })
        if ($stale.Count -gt 0) {
            Add-MaintFinding -Title "$($stale.Count) graphics/storage/network driver(s) older than $([int]($staleDays/365)) year(s)" -Detail (($stale | Select-Object -First 4 | ForEach-Object { "$($_.Device) $($_.Version) ($($_.Date))" }) -join '; ') -Severity 'Info'
        }
    } catch {
        Write-MaintLog '  driver inventory unavailable' 'WARN'
    }
    Add-MaintSection -Title 'Driver inventory' -Body $rows -Note 'Graphics, storage, network, chipset and USB only. A driver being old is not by itself a problem - it matters when it is a storage or GPU driver on hardware showing other symptoms.'

    # ---- firmware. Reported, never touched.
    if ((Get-ConfigValue $dcfg 'reportBios' $true) -eq $true) {
        try {
            $bios = Get-CimInstance Win32_BIOS -ErrorAction Stop
            $bd = ''
            try { $bd = ([Management.ManagementDateTimeConverter]::ToDateTime($bios.ReleaseDate)).ToString('yyyy-MM-dd') } catch { }
            Add-MaintSection -Title 'Firmware' -Note 'BIOS and firmware updates are never automated here, and should not be. A failed flash on an always-on box with nobody watching is unrecoverable without a spare board. Check the vendor page manually if a specific fix applies to you.' -Body @(
                [pscustomobject]@{ Item = 'BIOS version'; Value = $bios.SMBIOSBIOSVersion }
                [pscustomobject]@{ Item = 'Manufacturer'; Value = $bios.Manufacturer }
                [pscustomobject]@{ Item = 'Release date'; Value = $bd })
        } catch { }
    }

    # ---- driver updates offered by Windows Update
    try {
        $session  = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        $result   = $searcher.Search("IsInstalled=0 AND IsHidden=0 AND Type='Driver'")

        if ($result.Updates.Count -eq 0) {
            Write-MaintLog '  no driver updates offered'
            return
        }

        $offered = @()
        $coll = New-Object -ComObject Microsoft.Update.UpdateColl
        foreach ($u in $result.Updates) {
            $offered += [pscustomobject]@{
                Driver = $u.Title
                Size   = Format-MaintSize ([double]$u.MaxDownloadSize)
                Action = if ($mayInstall) { 'install' } else { 'reported only' }
            }
            if ($mayInstall) {
                if ($u.EulaAccepted -eq $false) { try { $u.AcceptEula() } catch { } }
                [void]$coll.Add($u)
            }
        }
        Add-MaintSection -Title 'Driver updates available' -Body $offered

        if ($mayInstall -and $coll.Count -gt 0) {
            if ($PSCmdlet.ShouldProcess("$($coll.Count) driver update(s)", 'download and install')) {
                $dl = $session.CreateUpdateDownloader(); $dl.Updates = $coll; $dl.Download() | Out-Null
                $inst = $session.CreateUpdateInstaller(); $inst.Updates = $coll
                $ir = $inst.Install()
                Write-MaintLog "  driver install result code $($ir.ResultCode), reboot required: $($ir.RebootRequired)" 'OK'
                Add-MaintFinding -Title "$($coll.Count) driver update(s) installed" -Detail 'If anything misbehaves after tonight, Device Manager can roll a driver back individually, and the deep run made a restore point.' -Severity 'Info'
            }
        } else {
            Add-MaintFinding -Title "$($result.Updates.Count) driver update(s) available, not installed" -Detail 'Driver installs are off by default: a bad GPU or storage driver on a headless box at 2am has nobody to roll it back. Review the Driver updates section, then install deliberately, or set drivers.installFromWindowsUpdate to true in maintenance.json.' -Severity 'Info'
        }
    } catch {
        Write-MaintLog "  driver update check failed: $($_.Exception.Message)" 'WARN'
    }
}

# =========================================================== 7. cleanup

$null = Invoke-MaintStep 'Clean temporary files' -Key 'cleanup' {
    $c = $cfg.cleanup
    $targets = @(
        @{ Path = $env:TEMP;                                                    Days = [int](Get-ConfigValue $c 'userTempOlderThanDays' 3);            Label = 'User temp' },
        @{ Path = "$env:SystemRoot\Temp";                                       Days = [int](Get-ConfigValue $c 'windowsTempOlderThanDays' 7);         Label = 'Windows temp' },
        @{ Path = "$env:LOCALAPPDATA\CrashDumps";                               Days = [int](Get-ConfigValue $c 'crashDumpsOlderThanDays' 14);         Label = 'Crash dumps' },
        @{ Path = "$env:SystemRoot\SoftwareDistribution\Download";              Days = [int](Get-ConfigValue $c 'windowsUpdateCacheOlderThanDays' 14); Label = 'Windows Update cache' },
        @{ Path = "$env:SystemRoot\Logs\CBS";                                   Days = 30;                                                             Label = 'CBS servicing logs' },
        @{ Path = "$env:ProgramData\Microsoft\Windows\WER\ReportQueue";          Days = 14;                                                             Label = 'Error reporting queue' }
    )
    foreach ($t in $targets) {
        Clear-MaintPath -Path $t.Path -OlderThanDays $t.Days -Label $t.Label -WhatIf:$WhatIfPreference | Out-Null
    }

    # Server-specific cleanup paths
    foreach ($s in $servers) {
        foreach ($cp in @(Get-ConfigValue $s 'cleanupPaths' @())) {
            $p = Get-ConfigValue $cp 'path'
            $d = [int](Get-ConfigValue $cp 'olderThanDays' 7)
            if ($p) { Clear-MaintPath -Path $p -OlderThanDays $d -Label "$($s.name) $(Split-Path $p -Leaf)" -WhatIf:$WhatIfPreference | Out-Null }
        }
    }

    # Recycle bin
    $rbDays = [int](Get-ConfigValue $c 'recycleBinOlderThanDays' 30)
    if ($rbDays -ge 0) {
        Clear-MaintPath -Path 'C:\$Recycle.Bin' -OlderThanDays $rbDays -Label "Recycle bin (older than ${rbDays}d)" -WhatIf:$WhatIfPreference | Out-Null
    }

    # Our own logs. Reports are deliberately NOT swept by age here: history.jsonl and
    # history.html live in that folder and must survive. Report retention is handled by
    # Compress-MaintHistory on deep runs, which knows what it is safe to delete.
    Clear-MaintPath -Path $logDir -OlderThanDays ([int](Get-ConfigValue $c 'ownLogRetentionDays' 90)) -Label 'Old maintenance logs' -WhatIf:$WhatIfPreference | Out-Null
}

if ($isDeep) {
    $null = Invoke-MaintStep 'Deep clean: caches' -Key 'deepcache' {
        $c = $cfg.cleanup

        if ((Get-ConfigValue $c 'deepCleanBrowserCaches' $true) -eq $true) {
            $browsers = @(
                "$env:LOCALAPPDATA\Google\Chrome\User Data\Default\Cache",
                "$env:LOCALAPPDATA\Google\Chrome\User Data\Default\Code Cache",
                "$env:LOCALAPPDATA\Microsoft\Edge\User Data\Default\Cache",
                "$env:LOCALAPPDATA\Microsoft\Edge\User Data\Default\Code Cache",
                "$env:LOCALAPPDATA\Mozilla\Firefox\Profiles"
            )
            foreach ($b in $browsers) {
                Clear-MaintPath -Path $b -OlderThanDays 7 -Label "Browser cache $(Split-Path $b -Leaf)" -WhatIf:$WhatIfPreference | Out-Null
            }
        }

        if ((Get-ConfigValue $c 'deepCleanThumbnailCache' $true) -eq $true) {
            Clear-MaintPath -Path "$env:LOCALAPPDATA\Microsoft\Windows\Explorer" -OlderThanDays 30 -Label 'Thumbnail cache' -WhatIf:$WhatIfPreference | Out-Null
        }

        if ((Get-ConfigValue $c 'deepCleanSteamCaches' $true) -eq $true) {
            foreach ($root in @("${env:ProgramFiles(x86)}\Steam", 'D:\Steam', 'C:\Steam')) {
                foreach ($sub in 'steamapps\downloading', 'steamapps\temp', 'steamapps\shadercache', 'appcache\httpcache') {
                    $p = Join-Path $root $sub
                    if (Test-Path -LiteralPath $p) {
                        Clear-MaintPath -Path $p -OlderThanDays 0 -Label "Steam $sub" -WhatIf:$WhatIfPreference | Out-Null
                    }
                }
            }
        }

        # Delivery Optimization cache
        try {
            if ($PSCmdlet.ShouldProcess('Delivery Optimization cache', 'purge')) {
                Delete-DeliveryOptimizationCache -Force -ErrorAction SilentlyContinue
            }
        } catch { }
    }
}

# =========================================================== 8. windows update

$null = Invoke-MaintStep 'Windows Update' -Key 'updates' {
    $mode = Get-ConfigValue $cfg.windowsUpdate 'mode' 'install'
    $excludeDrivers = (Get-ConfigValue $cfg.windowsUpdate 'excludeDriverUpdates' $true) -eq $true
    $rows = @()

    try {
        $session  = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        Write-MaintLog '  searching for updates'
        $result = $searcher.Search('IsInstalled=0 AND IsHidden=0')

        if ($result.Updates.Count -eq 0) {
            Write-MaintLog '  no updates available' 'OK'
            Add-MaintSection -Title 'Windows Update' -Body 'No updates available.'
            return
        }

        $toInstall = New-Object -ComObject Microsoft.Update.UpdateColl
        foreach ($u in $result.Updates) {
            $isDriver = ($u.Type -eq 2)
            $skip = $excludeDrivers -and $isDriver
            $rows += [pscustomobject]@{
                Title    = $u.Title
                Type     = if ($isDriver) { 'Driver' } else { 'Software' }
                Size     = Format-MaintSize ([double]$u.MaxDownloadSize)
                Action   = if ($skip) { 'skipped (driver)' } elseif ($mode -eq 'install') { 'install' } else { 'reported only' }
            }
            if (-not $skip -and $mode -eq 'install') {
                if ($u.EulaAccepted -eq $false) { try { $u.AcceptEula() } catch { } }
                [void]$toInstall.Add($u)
            }
        }
        Write-MaintLog "  $($result.Updates.Count) update(s) found, $($toInstall.Count) to install"

        if ($mode -eq 'install' -and $toInstall.Count -gt 0) {
            if ($PSCmdlet.ShouldProcess("$($toInstall.Count) update(s)", 'download and install')) {
                $downloader = $session.CreateUpdateDownloader()
                $downloader.Updates = $toInstall
                Write-MaintLog '  downloading'
                $dl = $downloader.Download()
                Write-MaintLog "  download result code $($dl.ResultCode)"

                $installer = $session.CreateUpdateInstaller()
                $installer.Updates = $toInstall
                Write-MaintLog '  installing'
                $ir = $installer.Install()
                Write-MaintLog "  install result code $($ir.ResultCode), reboot required: $($ir.RebootRequired)" 'OK'
                $script:UpdatesInstalled = $toInstall.Count

                if ($ir.RebootRequired) {
                    $script:UpdatesNeedReboot = $true
                    if (-not $willReboot) {
                        Add-MaintFinding -Title 'Updates installed but need a reboot' -Detail "This run is not rebooting ($rebootBlocked). The updates finish applying at the next restart." -Severity 'Warning'
                    }
                }
            }
        } elseif ($mode -ne 'install') {
            Add-MaintFinding -Title "$($result.Updates.Count) update(s) available" -Detail 'windowsUpdate.mode is not "install", so nothing was applied.' -Severity 'Info'
        }
    } catch {
        Write-MaintLog "  Windows Update check failed: $($_.Exception.Message)" 'WARN'
        Add-MaintFinding -Title 'Windows Update check failed' -Detail $_.Exception.Message -Severity 'Warning'
    }

    if ($rows.Count -gt 0) { Add-MaintSection -Title 'Windows Update' -Body $rows }
}

# =========================================================== 9. deep-only servicing

if ($isDeep) {

    $null = Invoke-MaintStep 'System file integrity (DISM + SFC)' -Key 'integrity' {
        if (-not $PSCmdlet.ShouldProcess('Windows component store', 'DISM RestoreHealth and SFC scan')) { return }

        Write-MaintLog '  DISM /RestoreHealth'
        $dism = Invoke-MaintLongOperation -Label 'DISM RestoreHealth' -TimeoutMinutes 90 -HeartbeatSeconds $hb -Action {
            & dism.exe /Online /Cleanup-Image /RestoreHealth 2>&1 | Out-String
        }
        $dism = "$dism"
        if ($dism -match 'The restore operation completed successfully|The operation completed successfully') {
            Write-MaintLog '  DISM reports the component store is healthy' 'OK'
        } else {
            Write-MaintLog '  DISM did not report clean success' 'WARN'
            Add-MaintFinding -Title 'DISM RestoreHealth did not report success' -Detail 'Check the deep maintenance log and C:\Windows\Logs\DISM\dism.log.' -Severity 'Warning'
        }

        Write-MaintLog '  SFC /scannow'
        $sfc = Invoke-MaintLongOperation -Label 'SFC scannow' -TimeoutMinutes 90 -HeartbeatSeconds $hb -Action {
            & sfc.exe /scannow 2>&1 | Out-String
        }
        $sfc = "$sfc"
        if ($sfc -match 'did not find any integrity violations') {
            Write-MaintLog '  SFC found no integrity violations' 'OK'
        } elseif ($sfc -match 'successfully repaired') {
            Add-MaintFinding -Title 'SFC repaired corrupted system files' -Detail 'Files were found damaged and repaired. Worth noting if it recurs - on aging drives, repeated corruption is a storage symptom rather than a Windows one.' -Severity 'Warning'
        } elseif ($sfc -match 'unable to fix') {
            Add-MaintFinding -Title 'SFC found corruption it could not repair' -Detail 'See C:\Windows\Logs\CBS\CBS.log.' -Severity 'Critical'
        }
    }

    $null = Invoke-MaintStep 'Component store cleanup' -Key 'componentstore' {
        if ((Get-ConfigValue $cfg.cleanup 'deepRunComponentCleanup' $true) -ne $true) { return }
        if (-not $PSCmdlet.ShouldProcess('WinSxS component store', 'StartComponentCleanup')) { return }
        Invoke-MaintLongOperation -Label 'DISM component cleanup' -TimeoutMinutes 90 -HeartbeatSeconds $hb -Action {
            & dism.exe /Online /Cleanup-Image /StartComponentCleanup 2>&1 | Out-Null
        } | Out-Null
    }

    $null = Invoke-MaintStep 'Optimize volumes (TRIM on SSD, defrag on HDD)' -Key 'optimize' {
        $rows = @()
        $guard   = (Get-ConfigValue $cfg.health 'skipOptimizeOnUnhealthyDrives' $true) -eq $true
        $timeout = [int](Get-ConfigValue $cfg.health 'optimizeTimeoutMinutes' 60)

        try {
            foreach ($vol in (Get-Volume -ErrorAction Stop | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' })) {
                $letter = $vol.DriveLetter

                # Resolving a volume to its physical disks fails on spanned and dynamic
                # volumes - the partition-to-disk chain simply does not apply. So this
                # tries the direct route, then falls back to matching by disk number,
                # and reports honestly when neither works.
                $disks = @()
                try {
                    $disks = @(Get-Partition -DriveLetter $letter -ErrorAction Stop |
                               Get-Disk -ErrorAction Stop | Get-PhysicalDisk -ErrorAction Stop)
                } catch { }
                if ($disks.Count -eq 0) {
                    try {
                        $nums = @(Get-Partition -ErrorAction Stop |
                                  Where-Object { $_.DriveLetter -eq $letter } |
                                  Select-Object -ExpandProperty DiskNumber -Unique)
                        foreach ($n in $nums) {
                            $disks += @(Get-PhysicalDisk -ErrorAction SilentlyContinue |
                                        Where-Object { $_.DeviceId -eq "$n" })
                        }
                    } catch { }
                }

                $mediaSet = @($disks | ForEach-Object { "$($_.MediaType)" } | Where-Object { $_ -and $_ -ne 'Unspecified' } | Sort-Object -Unique)
                $media    = if ($mediaSet.Count -eq 1) { $mediaSet[0] } elseif ($mediaSet.Count -gt 1) { 'Mixed' } else { 'Unknown' }
                $unhealthy = @($disks | Where-Object { $_.HealthStatus -ne 'Healthy' }).Count -gt 0
                $health    = if ($disks.Count -eq 0) { 'Unknown' } elseif ($unhealthy) { 'Unhealthy' } else { 'Healthy' }

                # Decide first, act second. Anything not positively identified is skipped
                # rather than "analyzed": a defrag analysis pass on a multi-terabyte
                # spinning volume costs just as much I/O as the thing it is analysing and
                # tells you nothing you will act on.
                $op = $null; $why = $null
                if ($media -eq 'SSD') {
                    $op = 'ReTrim'          # cheap and safe even on a tired SSD
                } elseif ($media -eq 'HDD' -and $health -eq 'Healthy') {
                    $op = 'Defrag'
                } elseif ($media -eq 'HDD' -and $guard) {
                    $why = 'the underlying disk is not reporting Healthy'
                } elseif ($media -eq 'HDD') {
                    $op = 'Defrag'
                } else {
                    $why = "media type could not be determined (spanned or dynamic volume across $($disks.Count) disk(s))"
                }

                if (-not $op) {
                    $rows += [pscustomobject]@{ Volume = "${letter}:"; Media = $media; Health = $health; Action = "SKIPPED - $why" }
                    Write-MaintLog "  ${letter}: skipped - $why" 'WARN'
                    if ($media -eq 'HDD') {
                        Add-MaintFinding -Title "Defrag skipped on ${letter}: - drive not healthy" -Detail 'Defragmenting is the heaviest sustained load a mechanical disk can be given, and this one already reports problems. Copy what matters off it instead. Override with health.skipOptimizeOnUnhealthyDrives.' -Severity 'Warning'
                    }
                    continue
                }

                if (-not $PSCmdlet.ShouldProcess("${letter}:", "optimize ($media, $op)")) {
                    $rows += [pscustomobject]@{ Volume = "${letter}:"; Media = $media; Health = $health; Action = 'dry run' }
                    continue
                }

                Write-MaintLog "  ${letter}: $media, $health -> $op"
                $res = Invoke-MaintLongOperation -Label "$op on ${letter}:" -TimeoutMinutes $timeout -HeartbeatSeconds $hb -Action ([scriptblock]::Create(@"
                    try { Optimize-Volume -DriveLetter '$letter' -$op -ErrorAction Stop; 'ok' }
                    catch { "failed: `$(`$_.Exception.Message)" }
"@))
                $action = if ($null -eq $res) { "$op timed out after $timeout min" } elseif ("$res" -eq 'ok') { $op } else { "$res" }
                $rows += [pscustomobject]@{ Volume = "${letter}:"; Media = $media; Health = $health; Action = $action }
            }
        } catch {
            Write-MaintLog "  volume optimization unavailable: $($_.Exception.Message)" 'WARN'
        }
        Add-MaintSection -Title 'Volume optimization' -Body $rows -Note 'TRIM on SSDs, defrag on healthy spinning disks, and nothing at all on a disk whose media or health cannot be positively identified. Never defragment an SSD, and never defragment a failing disk.'
    }

    $null = Invoke-MaintStep 'Read-only filesystem scan' -Key 'chkdsk' {
        $rows = @()
        foreach ($vol in (Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' })) {
            if (-not $PSCmdlet.ShouldProcess("$($vol.DriveLetter):", 'chkdsk scan')) { continue }
            try {
                $scan = Repair-Volume -DriveLetter $vol.DriveLetter -Scan -ErrorAction Stop
                $rows += [pscustomobject]@{ Volume = "$($vol.DriveLetter):"; Result = $scan }
                if ($scan -ne 'NoErrorsFound') {
                    Add-MaintFinding -Title "Filesystem errors on $($vol.DriveLetter):" -Detail "Repair-Volume -Scan returned '$scan'. Run 'Repair-Volume -DriveLetter $($vol.DriveLetter) -OfflineScanAndFix' during a maintenance window." -Severity 'Critical'
                }
            } catch {
                $rows += [pscustomobject]@{ Volume = "$($vol.DriveLetter):"; Result = "scan failed: $($_.Exception.Message)" }
            }
        }
        Add-MaintSection -Title 'Filesystem scan' -Body $rows
    }

    $null = Invoke-MaintStep 'Storage report: largest folders' -Key 'storage' {
        $rows = @()
        foreach ($d in (Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue)) {
            $drive = $d.DeviceID
            $tops = Get-ChildItem -LiteralPath "$drive\" -Directory -Force -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -notin @('$Recycle.Bin', 'System Volume Information', 'Config.Msi') }
            $results = @()
            foreach ($top in $tops) {
                if ($top.Name -in @('Program Files', 'Program Files (x86)', 'Users', 'ProgramData', 'Steam', 'SteamLibrary', 'Games', 'Servers')) {
                    foreach ($kid in (Get-ChildItem -LiteralPath $top.FullName -Directory -Force -ErrorAction SilentlyContinue)) {
                        $results += [pscustomobject]@{ Path = $kid.FullName; Bytes = (Get-MaintDirSize $kid.FullName) }
                    }
                } else {
                    $results += [pscustomobject]@{ Path = $top.FullName; Bytes = (Get-MaintDirSize $top.FullName) }
                }
            }
            foreach ($r in ($results | Sort-Object Bytes -Descending | Select-Object -First 15)) {
                $rows += [pscustomobject]@{ Drive = $drive; Size = Format-MaintSize $r.Bytes; Path = $r.Path }
            }
        }
        Add-MaintSection -Title 'Largest folders' -Body $rows
    }

    $null = Invoke-MaintStep 'Regenerate debloat candidate report' -Key 'debloat' {
        if ((Get-ConfigValue $cfg.debloat 'reportOnDeepRun' $true) -ne $true) { return }
        $gen = Join-Path $PSScriptRoot 'New-DebloatReport.ps1'
        if (-not (Test-Path -LiteralPath $gen)) {
            Write-MaintLog '  New-DebloatReport.ps1 not found, skipping' 'WARN'
            return
        }
        $out    = Get-ConfigValue $cfg.debloat 'reportPath' (Join-Path $reportDir 'debloat-candidates.csv')
        $policy = Get-ConfigValue $cfg.debloat 'policy' 'Balanced'
        $days   = [int](Get-ConfigValue $cfg.debloat 'unusedAfterDays' 14)
        if ($policy -notin @('Balanced', 'Aggressive')) {
            Write-MaintLog "  debloat.policy '$policy' is not Balanced or Aggressive, using Balanced" 'WARN'
            $policy = 'Balanced'
        }
        if ($PSCmdlet.ShouldProcess($out, "generate debloat report ($policy)")) {
            & $gen -OutputPath $out -Policy $policy -UnusedAfterDays $days -Quiet
            Write-MaintLog "  debloat candidates written to $out (policy: $policy, $days-day window)" 'OK'
            Add-MaintFinding -Title 'Debloat report refreshed' -Detail "Policy: $policy. Review $out, set Decision to KEEP for anything you want to keep, then run Invoke-Debloat.ps1." -Severity 'Info'
        }
    }
}

# =========================================================== 10. event log review

$null = Invoke-MaintStep 'Event log review' -Key 'eventlog' {
    $hours = [int](Get-ConfigValue $cfg.health 'eventLogLookbackHours' 26)
    $rows = @()
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2; StartTime = (Get-Date).AddHours(-$hours) } -ErrorAction Stop)
        $grouped = $events | Group-Object ProviderName, Id | Sort-Object Count -Descending | Select-Object -First 15
        foreach ($g in $grouped) {
            $first = $g.Group[0]
            $msg = ($first.Message -split "`n")[0]
            if ($msg.Length -gt 130) { $msg = $msg.Substring(0, 130) + '...' }
            $rows += [pscustomobject]@{ Count = $g.Count; Source = $first.ProviderName; EventId = $first.Id; Message = $msg }
        }

        # Disk and storage errors deserve their own alarm on a box with aging drives.
        $diskErrors = @($events | Where-Object { $_.ProviderName -match 'disk|storahci|stornvme|Ntfs|volmgr' })
        if ($diskErrors.Count -gt 0) {
            Add-MaintFinding -Title "$($diskErrors.Count) storage-related error(s) in the last ${hours}h" -Detail "Sources: $((($diskErrors | Select-Object -ExpandProperty ProviderName -Unique) -join ', ')). On aging drives these precede failure - treat as an early warning, not noise." -Severity 'Critical'
        }
        Write-MaintLog "  $($events.Count) error/critical event(s) in the last ${hours}h"
    } catch {
        Write-MaintLog '  System event log unreadable.' 'WARN'
    }
    if ($rows.Count -eq 0) { $rows = "No error or critical events in the last ${hours} hours." }
    Add-MaintSection -Title 'System event log' -Body $rows
}

# =========================================================== 11. finish

$state | Add-Member -NotePropertyName lastRun -NotePropertyValue ((Get-Date).ToString('o')) -Force
if ($isDeep) {
    $state | Add-Member -NotePropertyName lastDeepRun -NotePropertyValue ((Get-Date).ToString('o')) -Force
}
if (-not $WhatIfPreference) {
    Save-MaintState -Path $statePath -State $state
}

$nextDeep = 'unknown'
try {
    $ld = if ($isDeep) { Get-Date } else { [datetime]::Parse((Get-ConfigValue $state 'lastDeepRun')) }
    $nextDeep = $ld.AddDays($deepEvery).ToString('yyyy-MM-dd')
} catch { }

Add-MaintSection -Title 'Run summary' -Body @(
    [pscustomobject]@{ Item = 'Mode';              Value = "$runMode ($deepReason)" }
    [pscustomobject]@{ Item = 'Space reclaimed';   Value = (Format-MaintSize (Get-MaintFreed)) }
    [pscustomobject]@{ Item = 'Servers stopped';   Value = $(if ($stopped.Count -gt 0) { ($stopped | ForEach-Object { $_.name }) -join ', ' } else { 'none' }) }
    [pscustomobject]@{ Item = 'Reboot';            Value = $(if ($willReboot) { 'yes' } else { "no - $rebootBlocked" }) }
    [pscustomobject]@{ Item = 'Next deep run due'; Value = $nextDeep }
    [pscustomobject]@{ Item = 'Log file';          Value = $logPath }
)

$reportPath = Join-Path $reportDir ("maintenance_{0}_{1}.html" -f $runMode.ToLower(), $stamp)
Save-MaintReport -Path $reportPath -Title "$runMode Maintenance - $env:COMPUTERNAME"

# ---- append this run to the rolling history, then compact on deep runs
$historyPath = Join-Path $reportDir 'history.jsonl'
$findings = Get-MaintFindings

if (-not $WhatIfPreference) {
    Add-MaintHistoryRecord -Path $historyPath -Record @{
        timestamp        = (Get-Date).ToString('o')
        mode             = $runMode
        durationMin      = [math]::Round(((Get-Date) - $script:MaintStart).TotalMinutes, 1)
        freedBytes       = Get-MaintFreed
        findingsCritical = @($findings | Where-Object { $_.Severity -eq 'Critical' }).Count
        findingsWarning  = @($findings | Where-Object { $_.Severity -eq 'Warning' }).Count
        criticalTitles   = @($findings | Where-Object { $_.Severity -eq 'Critical' } | ForEach-Object { $_.Title })
        diskFree         = (Get-ConfigValue $state 'diskFree' @{})
        temperatures     = $script:Temperatures.ToArray()
        wheaCorrected    = $script:WheaCorrected
        wheaFatal        = $script:WheaFatal
        driveHealth      = $script:DriveHealth.ToArray()
        updatesInstalled = $script:UpdatesInstalled
        serversStopped   = @($stopped | ForEach-Object { $_.name })
        rebooted         = $willReboot
    }
}

if ($isDeep) {
    $null = Invoke-MaintStep 'Compact report history' -Key 'history' {
        $rcfg = Get-ConfigValue $cfg 'reports'
        Compress-MaintHistory -HistoryPath $historyPath -ReportDir $reportDir `
            -KeepFullReports ([int](Get-ConfigValue $rcfg 'keepFullReports' 14)) `
            -RollupAfterDays ([int](Get-ConfigValue $rcfg 'rollupAfterDays' 365)) `
            -WhatIf:$WhatIfPreference
    }
}

# Convenience: a stable filename that always points at the newest report.
try {
    Copy-Item -LiteralPath $reportPath -Destination (Join-Path $reportDir 'latest.html') -Force -ErrorAction SilentlyContinue
} catch { }

Write-MaintLog '=================================================================='
Write-MaintLog ("Finished. Reclaimed {0}. Findings: {1}." -f (Format-MaintSize (Get-MaintFreed)), (Get-MaintFindings).Count)
Write-MaintLog "Report: $reportPath"
Write-MaintLog '=================================================================='

# =========================================================== 12. reboot or restart

if ($willReboot) {

    # The memory test runs before Windows loads, so it can only ride along with a reboot
    # the machine was already going to do. Queued last, immediately before the restart,
    # so nothing after this point can change its mind.
    if ($isDeep) {
        $null = Invoke-MaintStep 'Queue memory diagnostic for next boot' -Key 'memtest' {
            if ((Get-ConfigValue $cfg.memoryDiagnostic 'enabled' $true) -ne $true) {
                Write-MaintLog '  disabled in config'
                return
            }
            $mix = Get-ConfigValue $cfg.memoryDiagnostic 'testMix' 'Standard'
            if (Request-MemoryDiagnostic -TestMix $mix -WhatIf:$WhatIfPreference) {
                Write-MaintLog "  queued ($mix mix, single pass) - runs at the next boot, before Windows loads" 'OK'
                Add-MaintFinding -Title 'Memory diagnostic queued' -Detail "Runs during tonight's restart, before Windows loads. On 64 GB expect it to add roughly 15-30 minutes, during which servers stay down. The result appears in tomorrow's briefing." -Severity 'Info'
            } else {
                Write-MaintLog '  could not queue the memory diagnostic' 'WARN'
            }
        }
    }

    Write-MaintLog 'Rebooting in 60 seconds. Servers come back via the ServerOps boot task.' 'WARN'
    if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'reboot')) {
        & shutdown.exe /r /t 60 /c "ServerOps scheduled maintenance reboot" /d p:4:1
    }
} elseif (-not $SkipServers -and $stopped.Count -eq 0) {
    Remove-MaintenanceLock -Path $lockPath -WhatIf:$WhatIfPreference
} elseif (-not $SkipServers -and $stopped.Count -gt 0) {
    $null = Invoke-MaintStep 'Restart game servers' -Key 'servers' {
        foreach ($s in $stopped) {
            if (Start-GameServer -Definition $s -WhatIf:$WhatIfPreference) {
                Write-MaintLog "$($s.name) is back up." 'OK'
            } else {
                Add-MaintFinding -Title "$($s.name) did not come back up" -Detail 'Maintenance stopped it but it failed to restart or report healthy. Check the server log.' -Severity 'Critical'
                Write-MaintLog "$($s.name) FAILED to come back." 'FAIL'
            }
        }
    }
    # Servers are back, so the watchdog can resume owning them again.
    Remove-MaintenanceLock -Path $lockPath -WhatIf:$WhatIfPreference

    # Re-save the report so late findings are captured.
    Save-MaintReport -Path $reportPath -Title "$runMode Maintenance - $env:COMPUTERNAME" | Out-Null
    try { Copy-Item -LiteralPath $reportPath -Destination (Join-Path $reportDir 'latest.html') -Force -ErrorAction SilentlyContinue } catch { }
}

# On a rebooting run the briefing is built by the boot task instead, once servers are
# back - it should describe this morning's machine, not the one about to restart.
if (-not $willReboot -and (Get-ConfigValue $cfg.briefing 'enabled' $true) -eq $true) {
    $briefingScript = Join-Path $PSScriptRoot 'New-MorningBriefing.ps1'
    if (Test-Path -LiteralPath $briefingScript) {
        try {
            & $briefingScript -ConfigPath $ConfigPath -ServersConfigPath $ServersConfigPath | Out-Null
            Write-MaintLog "Briefing: $(Join-Path $reportDir 'briefing.html')" 'OK'
        } catch {
            Write-MaintLog "Briefing generation failed: $($_.Exception.Message)" 'WARN'
        }
    }
}
