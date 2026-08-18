<#
    Write endurance, storage errors and unexpected shutdowns.

    On a DRAM-less consumer NVMe doing 24/7 server work, write endurance is the likely
    limiting factor on lifespan - more than heat, and far more than anything a benchmark
    would show. The useful output is not the instantaneous wear figure but the rate of
    change: "roughly N years remaining at the current rate" is actionable, "wear 1%" is
    not.

    Storage timeout and reset events sit here rather than in the general event-log sweep
    because they are the leading indicators of a drive failing, and they need counting
    and trending rather than listing once and scrolling past. Currently zero, which is
    the baseline worth defending.
#>

@{
    Key      = 'endurance'
    Title    = 'Write endurance and storage errors'
    DeepOnly = $false

    Action = {
        param($ctx)

        if (-not (Get-MaintSetting 'endurance.enabled' $true)) { return }

        $minDays = [int](Get-MaintSetting 'endurance.projectionMinimumDays' 30)
        $hist    = @(Get-MaintCurrentSegment -Path (Get-MaintPath History))
        $drives  = @(Get-DriveEndurance)
        $rows    = New-Object System.Collections.Generic.List[object]

        foreach ($d in $drives) {
            if (-not $d.Available) { continue }

            # Rebuild this drive's wear history by serial. Serial, not name or index:
            # a drive keeps its serial across a re-image, a controller change, or being
            # moved to another port, and none of the others survive all three.
            $series = New-Object System.Collections.Generic.List[object]
            foreach ($h in $hist) {
                if (-not $h.drives) { continue }
                $match = @($h.drives | Where-Object { $_.serial -and $_.serial -eq $d.SerialNumber }) |
                         Select-Object -First 1
                if ($match -and $null -ne $match.wear) {
                    $series.Add([pscustomobject]@{ when = $h.when; wear = $match.wear })
                }
            }
            if ($null -ne $d.Wear) {
                $series.Add([pscustomobject]@{ when = (Get-Date); wear = $d.Wear })
            }

            $proj = Get-EnduranceProjection -Series $series.ToArray() -MinimumDays $minDays

            $outlook = if ($proj.enoughData) {
                '{0} years left (exhausted ~{1}, {2}%/yr)' -f $proj.yearsRemaining, $proj.exhaustedOn, $proj.perYear
            } else {
                $proj.reason
            }

            $rows.Add([pscustomobject]@{
                Drive        = $d.Name
                'Wear %'     = $(if ($null -ne $d.Wear) { $d.Wear } else { '' })
                'Power-on h' = $(if ($null -ne $d.PowerOnHours) { $d.PowerOnHours } else { '' })
                Readings     = $series.Count
                Outlook      = $outlook
            })

            Write-MaintLog ('  {0,-28} wear {1,3}%  {2}' -f $d.Name, $d.Wear, $outlook)

            # Only worth a finding when the drive would wear out inside a horizon you
            # could actually plan a replacement against.
            if ($proj.enoughData -and [double]$proj.yearsRemaining -lt 2) {
                $sev = if ([double]$proj.yearsRemaining -lt 1) { 'Critical' } else { 'Warning' }
                Add-MaintFinding -Title "$($d.Name) will exhaust its write endurance around $($proj.exhaustedOn)" `
                    -Detail ('Wear is climbing {0}% a year and sits at {1}%, which is roughly {2} years of rated endurance left, measured over {3} days. Plan a replacement rather than waiting for it to go read-only.' -f $proj.perYear, $proj.wearPercent, $proj.yearsRemaining, $proj.basedOnDays) `
                    -Severity $sev -Source 'endurance'
            }
        }

        if ($rows.Count) {
            Add-MaintSection -Title 'Write endurance outlook' -Body $rows.ToArray() `
                -Note 'Projected from this drive''s own wear history, linearly. It stays blank until the wear figure has actually moved and enough time has passed to measure a rate - on a healthy NVMe that can take months, and "not yet" is the honest answer until then.'
        }

        # ---- storage errors: the leading indicator of a drive dying ----
        $hours   = [int](Get-MaintSetting 'health.eventLogLookbackHours' 26)
        $storage = Get-StorageErrorEvent -LookbackHours $hours

        if ($storage.available) {
            $ctx.StorageErrors = [int]$storage.count
            if ($storage.count -gt 0) {
                Add-MaintFinding -Title "$($storage.count) storage error event(s) in the last $hours hours" `
                    -Detail 'Disk timeouts, controller resets and retried IO show up months before a drive dies, while everything else still looks healthy. Check the cable and the drive''s SMART data, and make sure the backups are current.' `
                    -Severity 'Warning' -Source 'endurance'
                Add-MaintSection -Title 'Storage errors' -Body $storage.events `
                    -Note 'Timeouts, resets and retried IO from the disk, NVMe, AHCI and NTFS providers.'
            } else {
                Write-MaintLog "  no storage error events in the last $hours hours" 'OK'
            }
        }

        # ---- unexpected shutdowns: PSU, thermal cutout, or memory ----
        $days      = [int](Get-MaintSetting 'endurance.unexpectedShutdownDays' 30)
        $warnCount = [int](Get-MaintSetting 'endurance.unexpectedShutdownWarnCount' 3)
        $shutdowns = Get-UnexpectedShutdown -LookbackDays $days

        if ($shutdowns -ge $warnCount) {
            Add-MaintFinding -Title "$shutdowns unexpected shutdowns in the last $days days" `
                -Detail 'One is a power cut. A pattern is a part: a power supply on the way out, a thermal cutout, or failing memory. Correlate the timestamps against the temperature and WHEA sections.' `
                -Severity 'Warning' -Source 'endurance'
        } else {
            Write-MaintLog "  $shutdowns unexpected shutdown(s) in the last $days days"
        }
    }
}
