<#
    History.psm1

    The rolling record of every run: append, read, compact, and render the trend view.

    JSON Lines specifically. Appending is one atomic write with no parse of the existing
    file, so a run that dies mid-write damages one line rather than the whole history.

    Each record now carries a machineFingerprint. When it changes, the hardware under
    the history changed and trends must not be drawn across the boundary. This project's
    own history contains exactly that discontinuity: the 2026-07-27 run recorded three
    volumes across two spinning disks and an SSD, and every run after it recorded a
    single NVMe. Averaging free space or temperature across that line produces a number
    describing no machine that ever existed.
#>

# No Set-StrictMode: history records are read back from JSON and probed for optional
# keys that older records will not have.

# ---------------------------------------------------------------------------- returns
#
# The readers here return arrays PLAINLY, and every caller wraps the result in @().
# Do not "fix" one of them to `return , $array`.
#
# Both idioms are individually correct and they do not compose. `return , $x` emits a
# one-element wrapper so that a single item cannot unroll to a bare object; an @() at the
# call site then wraps that wrapper, and the caller receives one element which is the
# entire array. That is not theoretical - it is what made the briefing see one history
# record out of eighteen, and the result read as "this machine has no history worth
# trending" rather than as a failure.
#
# Findings.psm1 uses the comma form deliberately, because its callers read .Count off the
# result without wrapping. The convention is per-module, and each states its own.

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

function Get-MaintHistorySegment {
    <#
    .SYNOPSIS
        Splits history into runs of records that describe the same hardware.

    .DESCRIPTION
        A trend line may only be drawn within a segment. Crossing a hardware boundary
        and averaging anyway is how free space "trends" across a disk replacement, or
        how a temperature mean blends a spinning disk with the NVMe that replaced it.

        Records written before fingerprinting existed carry no machineFingerprint. Those
        fall back to the set of volumes the record observed - which is exactly the signal
        that changed in this project's own history. Inference is marked, so the briefing
        can say a boundary was deduced rather than recorded.

        Two records belong together when EITHER identifier agrees:

            both carry a fingerprint  ->  the fingerprints must match
            either one does not       ->  the volume sets must match

        The second rule is what stops the arrival of fingerprinting from looking like a
        hardware change. Comparing on fingerprint alone put the day fingerprints were
        introduced in its own segment and orphaned the sixteen runs before it, on
        identical hardware - manufacturing precisely the false boundary this function
        exists to prevent, and hiding the real trend behind it.

    .OUTPUTS
        One object per segment: Fingerprint, Inferred, From, To, Records.
    #>
    [CmdletBinding()]
    param($History = @())

    $segments = New-Object System.Collections.Generic.List[object]
    $current  = $null

    foreach ($r in @($History)) {
        $fp  = $null
        $vol = $null

        if ($r.PSObject.Properties['machineFingerprint'] -and $r.machineFingerprint) {
            $fp = [string]$r.machineFingerprint
        }
        if ($r.PSObject.Properties['diskFree'] -and $r.diskFree) {
            # Normalised to drive letters. diskFree used to be keyed by letter and is now
            # keyed by volume id, which is the right identity to trend against but makes
            # old and new records incomparable as raw keys - so the newer form is read
            # back down to the letter it carries. Without this the switch to volume ids
            # reads as a disk replacement, which is the same false boundary the switch to
            # fingerprints caused.
            $vol = (@($r.diskFree.PSObject.Properties | ForEach-Object {
                if ($_.Value -and $_.Value.PSObject.Properties['letter'] -and $_.Value.letter) {
                    [string]$_.Value.letter
                } else {
                    [string]$_.Name
                }
            }) | Sort-Object) -join ','
        }

        $sameMachine = $false
        if ($current) {
            if ($fp -and $current.Fingerprint) {
                $sameMachine = ($fp -eq $current.Fingerprint)
            } elseif ($null -ne $vol -and $null -ne $current.VolumeKey) {
                $sameMachine = ($vol -eq $current.VolumeKey)
            } else {
                # Nothing to compare on. Assume continuity rather than inventing a
                # boundary: a spurious split silently discards real trend data, while a
                # missed one at worst averages two runs it should not have.
                $sameMachine = $true
            }
        }

        if (-not $sameMachine) {
            if ($current) { $segments.Add((Close-Segment $current)) }
            $current = [pscustomobject]@{
                Fingerprint = $fp
                VolumeKey   = $vol
                Inferred    = (-not $fp)
                From        = $r.timestamp
                To          = $r.timestamp
                Records     = New-Object System.Collections.Generic.List[object]
            }
        } else {
            # A segment that began before fingerprinting adopts the first real
            # fingerprint it meets, so it stops being reported as merely deduced.
            if ($fp -and -not $current.Fingerprint) {
                $current.Fingerprint = $fp
                $current.Inferred    = $false
            }
            if ($null -ne $vol -and $null -eq $current.VolumeKey) { $current.VolumeKey = $vol }
        }

        $current.To = $r.timestamp
        $current.Records.Add($r)
    }

    if ($current) { $segments.Add((Close-Segment $current)) }
    return $segments.ToArray()
}

function Close-Segment {
    <#
    .SYNOPSIS
        Freezes a segment's Records from a List into a plain array.

    .DESCRIPTION
        Callers naturally write @($segment.Records), and PowerShell's array subexpression
        routes a generic collection through the non-generic ICollection.CopyTo, which
        throws "Argument types do not match" on a List[object] regardless of what it
        holds. ConvertTo-MaintHtml already carries a comment about this exact trap.

        Handing back an array rather than a List means no caller has to know that.
    #>
    param([Parameter(Mandatory)]$Segment)
    $Segment.Records = $Segment.Records.ToArray()
    return $Segment
}

function Get-MaintCurrentSegment {
    <#
    .SYNOPSIS
        Only the records describing the hardware currently in the machine.

    .DESCRIPTION
        This is what every trend, creep calculation and projection should be built from.
        Anything earlier belongs to a different machine and is history in the other
        sense of the word.

    .PARAMETER Path
        Read the history from disk first. Every caller wants the current segment rather
        than the raw file, so taking a path here keeps a two-step load out of a dozen
        step and panel files.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Records')]
    param(
        [Parameter(ParameterSetName = 'Records')]$History = @(),
        [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path
    )

    if ($PSCmdlet.ParameterSetName -eq 'Path') { $History = Get-MaintHistory -Path $Path }

    $segments = @(Get-MaintHistorySegment -History $History)
    if (-not $segments.Count) { return @() }
    return @($segments[-1].Records)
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

    # Build the sections locally and hand them to the renderer, rather than staging them
    # into the collector's state and restoring afterwards. The old approach worked but
    # was one early return away from leaving the run's real findings replaced by an
    # empty list.
    $sections = New-Object System.Collections.Generic.List[object]

    $sections.Add([pscustomobject]@{
        Title = 'Run history'; Body = $runRows
        Note  = 'One row per maintenance run, newest first. Rows marked rollup are a whole month collapsed into one entry.'
    })

    # A boundary means the machine changed underneath the history. Saying so is the whole
    # point: without it, free space and temperature are averaged across two different
    # sets of hardware and the resulting trend describes neither.
    $segments = @(Get-MaintHistorySegment -History $all)
    if ($segments.Count -gt 1) {
        $boundaryRows = @()
        foreach ($seg in $segments) {
            $from = $seg.From; $to = $seg.To
            try { $from = ([datetime]::Parse($seg.From)).ToString('yyyy-MM-dd') } catch { }
            try { $to   = ([datetime]::Parse($seg.To)).ToString('yyyy-MM-dd')   } catch { }
            $boundaryRows += [pscustomobject]@{
                From    = $from
                To      = $to
                Runs    = $seg.Records.Count
                Basis   = if ($seg.Inferred) { 'inferred from the drive set' } else { 'recorded fingerprint' }
            }
        }
        $sections.Add([pscustomobject]@{
            Title = 'Hardware changes'; Body = $boundaryRows
            Note  = 'The machine changed between these periods, so trends are only meaningful within one of them. Rows marked inferred pre-date fingerprinting and were deduced from the set of drives each run observed.'
        })
    }

    if ($spaceRows.Count -gt 0)  { $sections.Add([pscustomobject]@{ Title = 'Free space over time';  Body = $spaceRows;  Note = 'A drive that only ever goes down is the early warning that cleanup is losing to growth.' }) }
    if ($healthRows.Count -gt 0) { $sections.Add([pscustomobject]@{ Title = 'Drive health over time'; Body = $healthRows; Note = 'Rising error counts or wear across runs matter far more than any single reading.' }) }
    if ($critRows.Count -gt 0)   { $sections.Add([pscustomobject]@{ Title = 'Critical findings recorded'; Body = $critRows }) }

    Save-MaintReport -Path $Path -Title "Maintenance History - $env:COMPUTERNAME" `
        -Sections $sections `
        -Findings @() `
        -Mode 'History' `
        -FreedBytes (($all | Measure-Object -Property freedBytes -Sum).Sum) | Out-Null
}

# ------------------------------------------------------------------------ file helpers


Export-ModuleMember -Function Add-MaintHistoryRecord, Get-MaintHistory,
                              Get-MaintHistorySegment, Get-MaintCurrentSegment,
                              Compress-MaintHistory, Write-MaintHistoryReport
