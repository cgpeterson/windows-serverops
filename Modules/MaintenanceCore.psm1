<#
    MaintenanceCore.psm1

    Shared plumbing for the ServerOps maintenance system: logging, sizing, guarded
    deletion, step timing, and HTML report generation.

    Nothing in here is specific to any game or application.
#>

# Deliberately no Set-StrictMode: config objects from ConvertFrom-Json are probed for
# optional properties throughout, and strict mode turns every absent optional key into
# a terminating error.

$script:LogPath      = $null
$script:Sections     = New-Object System.Collections.Generic.List[object]
$script:Findings     = New-Object System.Collections.Generic.List[object]
$script:FreedBytes   = 0.0
$script:RunMode      = 'Daily'
$script:ActiveLockPath = $null
$script:StartTime    = Get-Date

# ------------------------------------------------------------------------------ config

function Get-MaintConfig {
    <#
    .SYNOPSIS
        Loads a JSON config file and returns it as an object. Returns $null if absent.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json)
    } catch {
        throw "Config at $Path is not valid JSON: $($_.Exception.Message)"
    }
}

function Save-MaintState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$State)
    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $State | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding UTF8
}

# ----------------------------------------------------------------------------- logging

function Initialize-MaintLog {
    <#
    .PARAMETER LivePath
        A single always-current log that mirrors this run line by line. Truncated at
        the start of each run, so `Get-Content -Wait` on it shows whatever is running
        now without having to work out tonight's archive filename first.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Mode = 'Daily',
        [string]$LivePath,
        [switch]$Trace
    )
    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $script:LogPath    = $Path
    $script:LiveLogPath = $LivePath
    $script:TraceOn    = [bool]$Trace
    $script:RunMode    = $Mode
    $script:StartTime  = Get-Date
    $script:Sections   = New-Object System.Collections.Generic.List[object]
    $script:Findings   = New-Object System.Collections.Generic.List[object]
    $script:FreedBytes = 0.0

    if ($LivePath) {
        try {
            $ldir = Split-Path -Path $LivePath -Parent
            if ($ldir -and -not (Test-Path -LiteralPath $ldir)) {
                New-Item -ItemType Directory -Path $ldir -Force | Out-Null
            }
            Set-Content -LiteralPath $LivePath -Value ("=== run started {0} ({1}) - archive: {2} ===" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Mode, $Path) -Encoding UTF8 -ErrorAction Stop
        } catch {
            $script:LiveLogPath = $null
        }
    }
}

function Write-MaintTrace {
    <#
    .SYNOPSIS
        Detail-level line, written only when tracing is on. Use for per-operation
        noise that would drown the normal log but is what you want when diagnosing.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Message)
    if (-not $script:TraceOn) { return }
    Write-MaintLog "    . $Message" 'INFO'
}

function Write-MaintLog {
    <#
    .SYNOPSIS
        Timestamped log line to console and file.
    .PARAMETER Level
        INFO, OK, WARN, FAIL, STEP. Levels other than INFO/OK also surface in the report.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Message,
        # Position is load-bearing: this is called as `Write-MaintLog 'text' 'WARN'`
        # throughout. Without it the second argument has nowhere to bind and every
        # non-INFO log line throws instead of logging.
        [Parameter(Position = 1)]
        [ValidateSet('INFO', 'OK', 'WARN', 'FAIL', 'STEP')][string]$Level = 'INFO'
    )

    $line = '{0} [{1,-4}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message

    $color = 'Gray'
    switch ($Level) {
        'OK'   { $color = 'Green' }
        'WARN' { $color = 'Yellow' }
        'FAIL' { $color = 'Red' }
        'STEP' { $color = 'Cyan' }
    }
    Write-Host $line -ForegroundColor $color

    if ($script:LogPath) {
        try { Add-Content -LiteralPath $script:LogPath -Value $line -ErrorAction Stop } catch { }
    }
    # Mirrored, not moved: if the run dies the archive still holds everything written
    # up to that point, and the live file still shows where it stopped.
    if ($script:LiveLogPath) {
        try { Add-Content -LiteralPath $script:LiveLogPath -Value $line -ErrorAction Stop } catch { }
    }
}

function Set-MaintenanceLock {
    <#
    .SYNOPSIS
        Declares that maintenance owns the servers right now.
    .DESCRIPTION
        External watchdogs poll for a missing server process and restart it. During
        maintenance the process is missing ON PURPOSE, and a watchdog that does not know
        that will restart the server mid-backup and leave it running into the reboot.

        This lock is the signal. It is a file rather than a mutex so that a separate
        process, started at a different time by a different account, can see it.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path, [string]$Reason = 'maintenance')

    if (-not $PSCmdlet.ShouldProcess($Path, 'take maintenance lock')) { return }
    try {
        $dir = Split-Path -Path $Path -Parent
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        [pscustomobject]@{
            taken   = (Get-Date).ToString('o')
            pid     = $PID
            reason  = $Reason
            machine = $env:COMPUTERNAME
        } | ConvertTo-Json -Compress | Set-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop
        $script:ActiveLockPath = $Path
        Write-MaintLog "Maintenance lock taken: $Path" 'INFO'
    } catch {
        Write-MaintLog "Could not take the maintenance lock: $($_.Exception.Message)" 'WARN'
    }
}

function Update-MaintenanceLock {
    <#
    .SYNOPSIS
        Touches the active lock so it stays fresh while the run is alive.
    .DESCRIPTION
        The lock is read by age, so a one-shot write is a promise with an expiry date -
        and a full antivirus scan across a few terabytes outlives any sane expiry. Once
        it lapses, a watchdog concludes the missing server is a crash and restarts it
        mid-maintenance, which is precisely what the lock exists to prevent.

        Refreshing on every step and every heartbeat makes the staleness window mean
        what it should: "no sign of life from maintenance in N minutes", not "maintenance
        started more than N minutes ago".
    #>
    [CmdletBinding()]
    param([string]$Path)
    if (-not $Path) { $Path = $script:ActiveLockPath }
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return }
    try { (Get-Item -LiteralPath $Path).LastWriteTime = Get-Date } catch { }
}

function Remove-MaintenanceLock {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    if (-not $PSCmdlet.ShouldProcess($Path, 'release maintenance lock')) { return }
    try {
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
        $script:ActiveLockPath = $null
        Write-MaintLog 'Maintenance lock released.' 'INFO'
    } catch {
        Write-MaintLog "Could not release the maintenance lock: $($_.Exception.Message)" 'WARN'
    }
}

function Test-MaintenanceLock {
    <#
    .SYNOPSIS
        True when maintenance currently owns the servers.
    .PARAMETER MaxAgeMinutes
        A lock older than this is treated as stale and ignored. Without this, a run that
        died before releasing its lock would silently disable the watchdog forever -
        trading one failure mode for a worse, quieter one.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$MaxAgeMinutes = 90
    )
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $age = ((Get-Date) - (Get-Item -LiteralPath $Path).LastWriteTime).TotalMinutes
        return ($age -lt $MaxAgeMinutes)
    } catch { return $false }
}

function Get-MaintShadowUsage {
    <#
    .SYNOPSIS
        How much disk System Restore is currently holding, and its ceiling.
    #>
    [CmdletBinding()]
    param()
    try {
        $ss = Get-CimInstance Win32_ShadowStorage -ErrorAction Stop | Select-Object -First 1
        if (-not $ss) { return $null }
        return @{
            Used      = [double]$ss.UsedSpace
            Allocated = [double]$ss.AllocatedSpace
            Max       = [double]$ss.MaxSpace
        }
    } catch { return $null }
}

function New-MaintRestorePoint {
    <#
    .SYNOPSIS
        Takes a System Restore checkpoint. This is what makes unattended driver and
        update installs safe rather than reckless.
    .OUTPUTS
        $true if a checkpoint exists to fall back on.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$Description = 'ServerOps maintenance',
        [switch]$SkipRateLimit,
        [double]$MinFreeSpaceGB = 10,
        [double]$MaxShadowStorageGB = 10
    )

    # A restore point on a nearly-full disk either fails or evicts the older points
    # you were relying on. Better to say so than to pretend one was taken.
    try {
        $sys = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'" -ErrorAction Stop
        $freeGB = [double]$sys.FreeSpace / 1GB
        if ($freeGB -lt $MinFreeSpaceGB) {
            Write-MaintLog ("  only {0:N1} GB free on {1}; skipping the restore point (needs {2} GB)" -f $freeGB, $env:SystemDrive, $MinFreeSpaceGB) 'WARN'
            Add-MaintFinding -Title 'No restore point taken - low disk space' -Detail ("Only {0:N1} GB free on {1}. Automatic driver and update installs are running WITHOUT a rollback point until this is resolved." -f $freeGB, $env:SystemDrive) -Severity 'Critical'
            return $false
        }
    } catch { }

    if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'create system restore point')) { return $false }

    # Bound how much disk restore points may ever consume. Without a cap, a nightly
    # checkpoint on a small system drive quietly eats the free space it depends on -
    # and a restore point you cannot create because the disk is full is worth nothing.
    # Resizing also evicts older shadow copies immediately to fit the new ceiling.
    if ($MaxShadowStorageGB -gt 0) {
        try {
            $before = Get-MaintShadowUsage
            & vssadmin.exe resize shadowstorage /for="$env:SystemDrive" /on="$env:SystemDrive" /maxsize=${MaxShadowStorageGB}GB 2>&1 | Out-Null
            $after = Get-MaintShadowUsage
            if ($before -and $after) {
                Write-MaintLog ("  restore point storage capped at {0} GB (was using {1}, now {2})" -f $MaxShadowStorageGB, (Format-MaintSize $before.Used), (Format-MaintSize $after.Used))
            } else {
                Write-MaintLog "  restore point storage capped at $MaxShadowStorageGB GB"
            }
        } catch {
            Write-MaintLog "  could not cap restore point storage: $($_.Exception.Message)" 'WARN'
        }
    }

    try {
        if ($SkipRateLimit) {
            New-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' `
                -Name 'SystemRestorePointCreationFrequency' -Value 0 -PropertyType DWord -Force -ErrorAction SilentlyContinue | Out-Null
        }
        Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction SilentlyContinue
        Checkpoint-Computer -Description $Description -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
        Write-MaintLog '  restore point created' 'OK'
        return $true
    } catch {
        Write-MaintLog "  restore point FAILED: $($_.Exception.Message)" 'WARN'
        Add-MaintFinding -Title 'Restore point could not be created' -Detail "$($_.Exception.Message) Updates and drivers still installed, but without a one-click rollback. Check that System Protection is enabled on $env:SystemDrive." -Severity 'Warning'
        return $false
    }
}

function Add-MaintFinding {
    <#
    .SYNOPSIS
        Records something the human should actually look at. These are collected into a
        prominent block at the top of the report so a 200-line log does not bury the
        one line that mattered.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Detail,
        [ValidateSet('Critical', 'Warning', 'Info')][string]$Severity = 'Warning'
    )
    $script:Findings.Add([pscustomobject]@{
        Severity = $Severity
        Title    = $Title
        Detail   = $Detail
        Time     = Get-Date
    })
    $lvl = 'WARN'
    if ($Severity -eq 'Critical') { $lvl = 'FAIL' }
    if ($Severity -eq 'Info')     { $lvl = 'INFO' }
    Write-MaintLog "FINDING [$Severity] $Title - $Detail" $lvl
}

function Get-MaintFindings { return $script:Findings }

# --------------------------------------------------------------------------- reporting

function Add-MaintSection {
    <#
    .SYNOPSIS
        Adds a titled block to the HTML report. Body can be text, or an array of objects
        that will be rendered as a table.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Title,
        $Body,
        [string]$Note
    )
    $script:Sections.Add([pscustomobject]@{
        Title = $Title
        Body  = $Body
        Note  = $Note
    })
}

function Add-MaintFreed {
    [CmdletBinding()]
    param([Parameter(Mandatory)][double]$Bytes)
    $script:FreedBytes += $Bytes
}

function Get-MaintFreed { return $script:FreedBytes }

function Set-MaintStepFilter {
    <#
    .SYNOPSIS
        Restricts which steps run. Lets a single concern be exercised on a live box
        without running - or skipping - everything else.
    #>
    [CmdletBinding()]
    param([string[]]$Only, [string[]]$Skip)
    $script:StepOnly = @($Only | Where-Object { $_ })
    $script:StepSkip = @($Skip | Where-Object { $_ })
}

function Test-MaintStepEnabled {
    param([string]$Key)
    if (-not $Key) { return $true }
    if ($script:StepSkip -and ($script:StepSkip -contains $Key)) { return $false }
    if ($script:StepOnly -and $script:StepOnly.Count -gt 0) {
        return ($script:StepOnly -contains $Key)
    }
    return $true
}

function Invoke-MaintStep {
    <#
    .SYNOPSIS
        Runs a named step, times it, and never lets a failure kill the whole run.
    .DESCRIPTION
        Maintenance that aborts halfway leaves the machine in a worse state than
        maintenance that skips one step and tells you. Every step is isolated.

        IMPORTANT for callers: the scriptblock runs in a CHILD scope. Reading an outer
        variable works; assigning to one does not - `$x += ...` silently creates a local
        copy and the caller never sees it. If a step needs to hand data back, use a
        [List] and .Add(), or Add-Member on an object. Both mutate in place and cross
        the boundary correctly.
    .PARAMETER Key
        Short stable identifier used by -Only / -Skip filtering.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action,
        [string]$Key,
        [switch]$ContinueOnError
    )

    if (-not (Test-MaintStepEnabled -Key $Key)) {
        Write-MaintLog "--- $Name (skipped by filter)" 'INFO'
        return $true
    }

    # Set here, not just in the caller: preference variables do NOT flow from a script
    # into a module's scope, so a cmdlet called from inside this function still draws
    # its own progress bar unless the module suppresses it too. That is what paints
    # Defender's scanning banner over the log.
    $ProgressPreference = 'SilentlyContinue'
    Update-MaintenanceLock

    Write-MaintLog "--- $Name" 'STEP'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        & $Action
        $sw.Stop()
        Write-MaintLog ("    done in {0:N1}s" -f $sw.Elapsed.TotalSeconds) 'OK'
        return $true
    } catch {
        $sw.Stop()
        Write-MaintLog "    FAILED after $([math]::Round($sw.Elapsed.TotalSeconds,1))s: $($_.Exception.Message)" 'FAIL'
        Add-MaintFinding -Title "Step failed: $Name" -Detail $_.Exception.Message -Severity 'Warning'
        return $false
    }
}

function Invoke-MaintLongOperation {
    <#
    .SYNOPSIS
        Runs something slow while proving it is still alive.
    .DESCRIPTION
        A full antivirus scan, SFC, or DISM can run for an hour with no output at all.
        Silence for that long is indistinguishable from a hang, and the natural response
        to a hang is to kill it - which is how a half-finished DISM run happens.

        So the work goes into a background job and this polls it, logging elapsed time
        at a steady interval. An optional probe adds live detail from the current
        session, which is how the antivirus step can say the scan really is running
        rather than just that time is passing.
    .PARAMETER TimeoutMinutes
        Zero means wait indefinitely. Otherwise the job is stopped and the caller told.
    .OUTPUTS
        Whatever the scriptblock produced. $null if it timed out.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][scriptblock]$Action,
        [int]$HeartbeatSeconds = 60,
        # 0 means wait indefinitely. A fractional value binds to 0 on an [int], which
        # would silently turn a short limit into no limit, so anything that rounds to
        # zero from a non-zero request is rejected rather than quietly ignored.
        [double]$TimeoutMinutes = 0,
        [scriptblock]$StatusProbe
    )

    if ($TimeoutMinutes -lt 0) { throw "TimeoutMinutes cannot be negative (got $TimeoutMinutes)." }
    if ($HeartbeatSeconds -lt 1) { $HeartbeatSeconds = 1 }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $job = $null
    try {
        $job = Start-Job -ScriptBlock $Action -ErrorAction Stop
    } catch {
        Write-MaintLog "    could not start '$Label' as a job: $($_.Exception.Message)" 'WARN'
        Write-MaintLog '    running it inline instead - no progress will be shown until it finishes' 'WARN'
        return (& $Action)
    }

    Write-MaintLog "    $Label started; progress every $HeartbeatSeconds s"

    while ($true) {
        $done = Wait-Job -Job $job -Timeout $HeartbeatSeconds -ErrorAction SilentlyContinue
        if ($done) { break }

        $mins = [math]::Round($sw.Elapsed.TotalMinutes, 1)
        $extra = ''
        if ($StatusProbe) {
            try {
                $p = & $StatusProbe
                if ($p) { $extra = " - $p" }
            } catch { }
        }
        Update-MaintenanceLock
        Write-MaintLog ("    still running: {0} min elapsed{1}" -f $mins, $extra)

        if ($TimeoutMinutes -gt 0 -and $sw.Elapsed.TotalMinutes -ge $TimeoutMinutes) {
            Write-MaintLog "    '$Label' passed its $TimeoutMinutes minute limit. Stopping it." 'WARN'
            Add-MaintFinding -Title "$Label timed out" -Detail "Stopped after $TimeoutMinutes minutes so the rest of maintenance could finish. On a slow or very full disk this can be normal; raise the limit in maintenance.json if it recurs." -Severity 'Warning'
            try { Stop-Job -Job $job -ErrorAction SilentlyContinue } catch { }
            try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
            $sw.Stop()
            return $null
        }
    }

    $sw.Stop()
    $out = $null
    try { $out = Receive-Job -Job $job -ErrorAction SilentlyContinue } catch { }
    try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
    Write-MaintLog ("    $Label finished in {0:N1} min" -f $sw.Elapsed.TotalMinutes) 'OK'
    return $out
}

function ConvertTo-MaintHtmlText {
    <#
    .SYNOPSIS
        HTML-escapes a string without depending on System.Web, which is not reliably
        present outside Windows PowerShell 5.1.
    #>
    param([Parameter(ValueFromPipeline)][AllowNull()][string]$Text)
    if ($null -eq $Text) { return '' }
    $t = $Text -replace '&', '&amp;'
    $t = $t -replace '<', '&lt;'
    $t = $t -replace '>', '&gt;'
    $t = $t -replace '"', '&quot;'
    $t = $t -replace "'", '&#39;'
    return $t
}

function ConvertTo-MaintHtml {
    param($Body)

    if ($null -eq $Body) { return '<p class="muted">No data.</p>' }

    if ($Body -is [string]) {
        return '<pre>' + (ConvertTo-MaintHtmlText $Body) + '</pre>'
    }

    # NOT @($Body). PowerShell's array subexpression routes a generic collection through
    # the non-generic ICollection.CopyTo, which throws "Argument types do not match" on a
    # List[object] no matter what it holds. Callers legitimately build sections with a
    # List, so enumerate by hand and never trip over the container type.
    $items = @()
    if ($Body -is [System.Collections.IEnumerable] -and $Body -isnot [string]) {
        foreach ($x in $Body) { $items += , $x }
    } else {
        $items = , $Body
    }

    if ($items.Count -eq 0) { return '<p class="muted">Nothing to report.</p>' }

    if ($items[0] -is [string]) {
        $enc = $items | ForEach-Object { ConvertTo-MaintHtmlText $_ }
        return '<pre>' + ($enc -join "`n") + '</pre>'
    }

    # Object array -> table
    $props = $items[0].PSObject.Properties.Name
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<table><thead><tr>')
    foreach ($p in $props) {
        [void]$sb.Append('<th>' + (ConvertTo-MaintHtmlText $p) + '</th>')
    }
    [void]$sb.Append('</tr></thead><tbody>')
    foreach ($row in $items) {
        [void]$sb.Append('<tr>')
        foreach ($p in $props) {
            $v = $row.$p
            if ($null -eq $v) { $v = '' }
            [void]$sb.Append('<td>' + (ConvertTo-MaintHtmlText ([string]$v)) + '</td>')
        }
        [void]$sb.Append('</tr>')
    }
    [void]$sb.Append('</tbody></table>')
    return $sb.ToString()
}

function Save-MaintReport {
    <#
    .SYNOPSIS
        Renders the accumulated sections and findings to a self-contained HTML file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Title = 'Maintenance Report'
    )

    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $duration = (Get-Date) - $script:StartTime
    $crit = @($script:Findings | Where-Object { $_.Severity -eq 'Critical' }).Count
    $warn = @($script:Findings | Where-Object { $_.Severity -eq 'Warning' }).Count

    $status = 'All clear'
    $statusClass = 'ok'
    if ($warn -gt 0) { $status = "$warn warning$(if($warn -ne 1){'s'})"; $statusClass = 'warn' }
    if ($crit -gt 0) { $status = "$crit critical, $warn warning$(if($warn -ne 1){'s'})"; $statusClass = 'crit' }

    $css = @'
:root{color-scheme:light dark}
*{box-sizing:border-box}
body{font:14px/1.55 -apple-system,Segoe UI,Roboto,sans-serif;margin:0;padding:32px;
     background:#f6f7f9;color:#16181d}
.wrap{max-width:1100px;margin:0 auto}
h1{font-size:22px;margin:0 0 4px}
h2{font-size:15px;margin:32px 0 10px;padding-bottom:6px;border-bottom:1px solid #dfe2e8;
   text-transform:uppercase;letter-spacing:.06em;color:#5b6270}
.meta{color:#6b7280;font-size:13px;margin-bottom:22px}
.badge{display:inline-block;padding:3px 11px;border-radius:99px;font-weight:600;font-size:12px}
.badge.ok{background:#dcf5e4;color:#186a3b}
.badge.warn{background:#fdf0d5;color:#8a5a00}
.badge.crit{background:#fde0e0;color:#94202a}
.card{background:#fff;border:1px solid #e3e6eb;border-radius:10px;padding:16px 18px;margin-bottom:14px}
.find{border-left:4px solid #d9a441;padding:11px 15px;margin-bottom:9px;background:#fff;
      border-radius:0 8px 8px 0;border-top:1px solid #e3e6eb;border-right:1px solid #e3e6eb;
      border-bottom:1px solid #e3e6eb}
.find.Critical{border-left-color:#c0392b}
.find.Info{border-left-color:#5b8def}
.find b{display:block;margin-bottom:2px}
.find span{color:#5b6270;font-size:13px}
table{border-collapse:collapse;width:100%;font-size:13px}
th{text-align:left;background:#f0f2f5;padding:7px 10px;font-weight:600;border-bottom:1px solid #dfe2e8}
td{padding:6px 10px;border-bottom:1px solid #eef0f3;vertical-align:top}
tr:last-child td{border-bottom:none}
pre{background:#f0f2f5;padding:12px 14px;border-radius:8px;overflow-x:auto;font-size:12.5px;
    margin:0;white-space:pre-wrap;word-break:break-word}
.muted{color:#8b919c;font-style:italic}
.note{color:#6b7280;font-size:12.5px;margin:0 0 9px}
.tiles{display:flex;gap:12px;flex-wrap:wrap;margin-bottom:8px}
.tile{background:#fff;border:1px solid #e3e6eb;border-radius:10px;padding:13px 17px;min-width:150px}
.tile .k{color:#6b7280;font-size:11.5px;text-transform:uppercase;letter-spacing:.05em}
.tile .v{font-size:19px;font-weight:600;margin-top:3px}
@media(prefers-color-scheme:dark){
 body{background:#111318;color:#e6e8ec}
 .card,.find,.tile{background:#1a1d24;border-color:#2a2f39}
 h2{border-color:#2a2f39;color:#9aa3b2}
 th{background:#20242c;border-color:#2a2f39}
 td{border-color:#232830}
 pre{background:#20242c}
 .badge.ok{background:#12381f;color:#7ee2a2}
 .badge.warn{background:#3a2c0d;color:#f0c674}
 .badge.crit{background:#3d1518;color:#f28b8b}
}
'@

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<!doctype html><html><head><meta charset="utf-8">')
    [void]$sb.AppendLine("<title>$(ConvertTo-MaintHtmlText $Title)</title>")
    [void]$sb.AppendLine("<style>$css</style></head><body><div class=""wrap"">")
    [void]$sb.AppendLine("<h1>$(ConvertTo-MaintHtmlText $Title)</h1>")
    [void]$sb.AppendLine("<div class=""meta"">$env:COMPUTERNAME &middot; $script:RunMode run &middot; $(Get-Date -Format 'dddd, MMMM d yyyy, HH:mm') &middot; took $([math]::Round($duration.TotalMinutes,1)) min &middot; <span class=""badge $statusClass"">$status</span></div>")

    # Tiles
    [void]$sb.AppendLine('<div class="tiles">')
    [void]$sb.AppendLine("<div class=""tile""><div class=""k"">Space reclaimed</div><div class=""v"">$(Format-MaintSize $script:FreedBytes)</div></div>")
    # Decorative tiles only. Never let them take the whole report down with them - the
    # report is the deliverable, the tiles are garnish.
    try {
        foreach ($d in (Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue)) {
            $pct = 0
            if ($d.Size -gt 0) { $pct = [math]::Round(100 * $d.FreeSpace / $d.Size) }
            [void]$sb.AppendLine("<div class=""tile""><div class=""k"">$($d.DeviceID) free</div><div class=""v"">$(Format-MaintSize ([double]$d.FreeSpace)) <span style=""font-size:13px;color:#6b7280"">($pct%)</span></div></div>")
        }
    } catch { }
    [void]$sb.AppendLine('</div>')

    # Findings
    if ($script:Findings.Count -gt 0) {
        [void]$sb.AppendLine('<h2>Needs your attention</h2>')
        foreach ($f in ($script:Findings | Sort-Object @{E={switch($_.Severity){'Critical'{0}'Warning'{1}default{2}}}})) {
            [void]$sb.AppendLine("<div class=""find $($f.Severity)""><b>$(ConvertTo-MaintHtmlText $f.Title)</b><span>$(ConvertTo-MaintHtmlText $f.Detail)</span></div>")
        }
    } else {
        [void]$sb.AppendLine('<h2>Needs your attention</h2><div class="card"><span class="muted">Nothing flagged this run.</span></div>')
    }

    foreach ($sec in $script:Sections) {
        [void]$sb.AppendLine("<h2>$(ConvertTo-MaintHtmlText $sec.Title)</h2>")
        [void]$sb.AppendLine('<div class="card">')
        if ($sec.Note) {
            [void]$sb.AppendLine("<p class=""note"">$(ConvertTo-MaintHtmlText $sec.Note)</p>")
        }
        [void]$sb.AppendLine((ConvertTo-MaintHtml $sec.Body))
        [void]$sb.AppendLine('</div>')
    }

    [void]$sb.AppendLine('</div></body></html>')

    Set-Content -LiteralPath $Path -Value $sb.ToString() -Encoding UTF8
    Write-MaintLog "Report written to $Path" 'OK'
    return $Path
}

# ----------------------------------------------------------------------------- history

function Add-MaintHistoryRecord {
    <#
    .SYNOPSIS
        Appends one compact record for this run to the rolling history.
    .DESCRIPTION
        JSON Lines, deliberately: appending is a single atomic write with no parse of the
        existing file, so a run that dies mid-write corrupts one line rather than the
        whole history.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][hashtable]$Record
    )
    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    try {
        $line = ([pscustomobject]$Record | ConvertTo-Json -Depth 6 -Compress)
        Add-Content -LiteralPath $Path -Value $line -Encoding UTF8 -ErrorAction Stop
    } catch {
        Write-MaintLog "Could not append history record: $($_.Exception.Message)" 'WARN'
    }
}

function Get-MaintHistory {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($line in (Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)) {
        if (-not $line -or $line.Trim() -eq '') { continue }
        try { $out.Add(($line | ConvertFrom-Json)) } catch { }   # skip a torn line, keep the rest
    }
    return $out.ToArray()
}

function Compress-MaintHistory {
    <#
    .SYNOPSIS
        Deep-run housekeeping for reports: roll old history into monthly summaries,
        prune superseded full reports, and rebuild the trend view.
    .DESCRIPTION
        The point is that the newest report stays complete while everything older
        collapses into one queryable record. Trends across months are what actually
        matter for aging hardware; the individual 200-line report from six weeks ago
        is not.
    .PARAMETER KeepFullReports
        How many individual HTML reports to keep. Older ones are deleted - their
        summary already lives in the history.
    .PARAMETER RollupAfterDays
        History entries older than this collapse into one row per month.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$HistoryPath,
        [Parameter(Mandatory)][string]$ReportDir,
        [int]$KeepFullReports = 14,
        [int]$RollupAfterDays = 365
    )

    $records = @(Get-MaintHistory -Path $HistoryPath)
    if ($records.Count -eq 0) {
        Write-MaintLog '  no history yet, nothing to compact'
        return
    }

    # ---- roll up anything past the horizon into one row per month
    $cutoff = (Get-Date).AddDays(-$RollupAfterDays)
    $recent = New-Object System.Collections.Generic.List[object]
    $old    = New-Object System.Collections.Generic.List[object]

    foreach ($r in $records) {
        $t = $null
        try { $t = [datetime]::Parse($r.timestamp) } catch { }
        if ($t -and $t -lt $cutoff -and $r.kind -ne 'monthly') { $old.Add($r) } else { $recent.Add($r) }
    }

    $rolled = 0
    if ($old.Count -gt 0) {
        $byMonth = $old | Group-Object { ([datetime]::Parse($_.timestamp)).ToString('yyyy-MM') }
        foreach ($g in $byMonth) {
            $recent.Add([pscustomobject]@{
                kind             = 'monthly'
                timestamp        = ($g.Group | Sort-Object timestamp | Select-Object -Last 1).timestamp
                month            = $g.Name
                runs             = $g.Count
                deepRuns         = @($g.Group | Where-Object { $_.mode -eq 'Deep' }).Count
                freedBytes       = ($g.Group | Measure-Object -Property freedBytes -Sum).Sum
                findingsCritical = ($g.Group | Measure-Object -Property findingsCritical -Sum).Sum
                findingsWarning  = ($g.Group | Measure-Object -Property findingsWarning -Sum).Sum
                mode             = 'Rollup'
            })
            $rolled += $g.Count
        }
        Write-MaintLog "  rolled $rolled old run(s) into $($byMonth.Count) monthly summary row(s)"
    }

    $sorted = @($recent | Sort-Object { try { [datetime]::Parse($_.timestamp) } catch { [datetime]::MinValue } })

    if ($PSCmdlet.ShouldProcess($HistoryPath, 'rewrite compacted history')) {
        $tmp = "$HistoryPath.tmp"
        try {
            $sorted | ForEach-Object { $_ | ConvertTo-Json -Depth 6 -Compress } |
                Set-Content -LiteralPath $tmp -Encoding UTF8 -ErrorAction Stop
            Move-Item -LiteralPath $tmp -Destination $HistoryPath -Force -ErrorAction Stop
        } catch {
            Write-MaintLog "  could not rewrite history: $($_.Exception.Message)" 'WARN'
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }

    # ---- prune superseded full reports
    $reports = @(Get-ChildItem -LiteralPath $ReportDir -Filter 'maintenance_*.html' -File -ErrorAction SilentlyContinue |
                 Sort-Object LastWriteTime -Descending)
    $doomed = @($reports | Select-Object -Skip $KeepFullReports)
    $freed = 0.0
    foreach ($d in $doomed) {
        $freed += [double]$d.Length
        if ($PSCmdlet.ShouldProcess($d.FullName, 'delete superseded report')) {
            Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    if ($doomed.Count -gt 0) {
        Write-MaintLog ("  pruned {0} superseded report(s), {1}; newest {2} kept in full" -f $doomed.Count, (Format-MaintSize $freed), $KeepFullReports)
        Add-MaintFreed $freed
    }

    # ---- rebuild the trend view
    $historyHtml = Join-Path $ReportDir 'history.html'
    if ($PSCmdlet.ShouldProcess($historyHtml, 'rebuild history view')) {
        Write-MaintHistoryReport -Records $sorted -Path $historyHtml
    }
}

function Write-MaintHistoryReport {
    <#
    .SYNOPSIS
        Renders the compacted history as a single trend page.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Records,
        [Parameter(Mandatory)][string]$Path
    )

    $all = @($Records | Sort-Object { try { [datetime]::Parse($_.timestamp) } catch { [datetime]::MinValue } } -Descending)
    if ($all.Count -eq 0) { return }

    # Run log
    $runRows = foreach ($r in ($all | Select-Object -First 120)) {
        $ts = $r.timestamp
        try { $ts = ([datetime]::Parse($r.timestamp)).ToString('yyyy-MM-dd HH:mm') } catch { }
        [pscustomobject]@{
            When       = if ($r.kind -eq 'monthly') { "$($r.month) (rollup)" } else { $ts }
            Mode       = $r.mode
            Runs       = if ($r.kind -eq 'monthly') { $r.runs } else { 1 }
            Minutes    = if ($r.kind -eq 'monthly') { '' } else { $r.durationMin }
            Reclaimed  = Format-MaintSize ([double]$r.freedBytes)
            Critical   = $r.findingsCritical
            Warnings   = $r.findingsWarning
            Updates    = if ($null -ne $r.updatesInstalled) { $r.updatesInstalled } else { '' }
        }
    }

    # Free-space trend, one column per drive
    $spaceRows = @()
    $driveNames = @($all | Where-Object { $_.diskFree } |
                    ForEach-Object { $_.diskFree.PSObject.Properties.Name } | Sort-Object -Unique)
    foreach ($r in ($all | Where-Object { $_.diskFree } | Select-Object -First 60)) {
        $ts = $r.timestamp
        try { $ts = ([datetime]::Parse($r.timestamp)).ToString('yyyy-MM-dd') } catch { }
        $row = [ordered]@{ When = $ts }
        foreach ($d in $driveNames) {
            $v = $r.diskFree.$d
            $row[$d] = if ($null -ne $v) { Format-MaintSize ([double]$v) } else { '' }
        }
        $spaceRows += [pscustomobject]$row
    }

    # Drive health trend
    $healthRows = @()
    foreach ($r in ($all | Where-Object { $_.driveHealth } | Select-Object -First 40)) {
        $ts = $r.timestamp
        try { $ts = ([datetime]::Parse($r.timestamp)).ToString('yyyy-MM-dd') } catch { }
        foreach ($d in @($r.driveHealth)) {
            $healthRows += [pscustomobject]@{
                When = $ts; Disk = $d.name; Health = $d.health
                'Wear %' = $d.wear; 'Temp C' = $d.temp
                'Read err' = $d.readErrors; 'Write err' = $d.writeErrors
            }
        }
    }

    # Every critical finding ever recorded, newest first
    $critRows = @()
    foreach ($r in $all) {
        foreach ($c in @($r.criticalTitles)) {
            if (-not $c) { continue }
            $ts = $r.timestamp
            try { $ts = ([datetime]::Parse($r.timestamp)).ToString('yyyy-MM-dd') } catch { }
            $critRows += [pscustomobject]@{ When = $ts; Finding = $c }
        }
    }
    $critRows = @($critRows | Select-Object -First 60)

    # Reuse the standard renderer by staging sections into module state, then restore.
    $savedSections = $script:Sections
    $savedFindings = $script:Findings
    $savedMode     = $script:RunMode
    $savedFreed    = $script:FreedBytes

    $script:Sections = New-Object System.Collections.Generic.List[object]
    $script:Findings = New-Object System.Collections.Generic.List[object]
    $script:RunMode  = 'History'
    $script:FreedBytes = ($all | Measure-Object -Property freedBytes -Sum).Sum

    Add-MaintSection -Title 'Run history' -Body $runRows -Note 'One row per maintenance run, newest first. Rows marked rollup are a whole month collapsed into one entry.'
    if ($spaceRows.Count -gt 0)  { Add-MaintSection -Title 'Free space over time' -Body $spaceRows -Note 'A drive that only ever goes down is the early warning that cleanup is losing to growth.' }
    if ($healthRows.Count -gt 0) { Add-MaintSection -Title 'Drive health over time' -Body $healthRows -Note 'Rising error counts or wear across runs matter far more than any single reading.' }
    if ($critRows.Count -gt 0)   { Add-MaintSection -Title 'Critical findings recorded' -Body $critRows }

    Save-MaintReport -Path $Path -Title "Maintenance History - $env:COMPUTERNAME" | Out-Null

    $script:Sections   = $savedSections
    $script:Findings   = $savedFindings
    $script:RunMode    = $savedMode
    $script:FreedBytes = $savedFreed
}

# ------------------------------------------------------------------------ file helpers

function Format-MaintSize {
    [CmdletBinding()]
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function Get-MaintDirSize {
    [CmdletBinding()]
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return 0.0 }
    try {
        $m = Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue |
             Measure-Object -Property Length -Sum
        if ($null -eq $m -or $null -eq $m.Sum) { return 0.0 }
        return [double]$m.Sum
    } catch { return 0.0 }
}

function Clear-MaintPath {
    <#
    .SYNOPSIS
        Deletes files under a path, optionally only those older than N days, accounting
        for freed space and honouring -WhatIf.
    .DESCRIPTION
        Files in use are skipped silently rather than treated as errors, which is normal
        for temp folders on a running system.
    .OUTPUTS
        Bytes freed.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        # AllowEmptyString, because an unset environment variable in the SYSTEM context
        # should skip one target rather than abort the entire cleanup step.
        [Parameter(Mandatory)][AllowEmptyString()][string]$Path,
        [int]$OlderThanDays = 0,
        [string]$Label,
        [switch]$RemoveEmptyDirs
    )

    if ([string]::IsNullOrWhiteSpace($Path)) { return 0.0 }
    if (-not (Test-Path -LiteralPath $Path)) { return 0.0 }
    if (-not $Label) { $Label = $Path }

    $cutoff  = (Get-Date).AddDays(-$OlderThanDays)
    $freed   = 0.0
    $skipped = 0
    $removed = 0

    try {
        $files = Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue
    } catch {
        Write-MaintLog "    cannot enumerate $Path" 'WARN'
        return 0.0
    }

    foreach ($f in $files) {
        if ($OlderThanDays -gt 0 -and $f.LastWriteTime -ge $cutoff) { continue }
        $len = [double]$f.Length
        if ($PSCmdlet.ShouldProcess($f.FullName, 'delete')) {
            try {
                Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
                $freed += $len
                $removed++
            } catch {
                $skipped++
            }
        } else {
            $freed += $len
            $removed++
        }
    }

    if ($RemoveEmptyDirs) {
        try {
            Get-ChildItem -LiteralPath $Path -Recurse -Force -Directory -ErrorAction SilentlyContinue |
                Sort-Object -Property { $_.FullName.Length } -Descending |
                ForEach-Object {
                    $hasChildren = @(Get-ChildItem -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue).Count
                    if ($hasChildren -eq 0 -and $PSCmdlet.ShouldProcess($_.FullName, 'remove empty dir')) {
                        Remove-Item -LiteralPath $_.FullName -Force -Recurse -ErrorAction SilentlyContinue
                    }
                }
        } catch { }
    }

    $msg = "    $Label - freed $(Format-MaintSize $freed) from $removed file(s)"
    if ($skipped -gt 0) { $msg += ", $skipped in use and skipped" }
    Write-MaintLog $msg
    Add-MaintFreed $freed
    return $freed
}

function Test-MaintAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Get-MaintPendingReboot {
    <#
    .SYNOPSIS
        True if Windows has a reboot pending from updates, servicing, or a rename queue.
    #>
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootInProgress'
    )
    foreach ($k in $keys) {
        if (Test-Path -LiteralPath $k) { return $true }
    }
    try {
        $v = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction Stop
        if ($v.PendingFileRenameOperations) { return $true }
    } catch { }
    return $false
}

Export-ModuleMember -Function *-Maint*, Get-MaintConfig, Save-MaintState, Initialize-MaintLog, Write-MaintLog, Clear-MaintPath, ConvertTo-MaintHtml
