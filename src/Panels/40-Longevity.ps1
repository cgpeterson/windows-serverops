<#
    How long the parts have left.

    Write endurance on a consumer NVMe doing 24/7 work, plus the two counters that lead a
    failure rather than follow it: storage errors and unexpected shutdowns. Zero of both
    is the baseline worth defending, so the panel says so rather than staying blank when
    everything is fine - a check that is invisible when it passes is a check nobody
    trusts when it fires.
#>

@{
    Id    = 'longevity'
    Title = 'Longevity'

    Build = {
        param($ctx)

        $tiles  = New-Object System.Collections.Generic.List[object]
        $cards  = New-Object System.Collections.Generic.List[object]
        $charts = New-Object System.Collections.Generic.List[object]

        $minDays = [int](Get-MaintSetting 'endurance.projectionMinimumDays' 30)
        $drives  = @(Get-DriveEndurance | Where-Object { $_.Available })

        if (-not $drives.Count) {
            return @{
                Status = 'unavailable'
                Note   = 'Drive reliability counters could not be read. They need an elevated session; the nightly task runs as SYSTEM and does have access, so this fills in from the scheduled runs.'
            }
        }

        foreach ($d in $drives) {
            # Wear history for this drive, by serial - the only identifier that survives
            # a re-image, a controller change, and being moved to another port.
            $series = New-Object System.Collections.Generic.List[object]
            $points = New-Object System.Collections.Generic.List[object]

            foreach ($r in $ctx.Runs) {
                if (-not $r.drives) { continue }
                $m = @($r.drives | Where-Object { $_.serial -and $_.serial -eq $d.SerialNumber }) | Select-Object -First 1
                if ($m -and $null -ne $m.wear) {
                    $series.Add([pscustomobject]@{ when = $r.timestamp; wear = $m.wear })
                    $points.Add(@{ x = $r.timestamp; y = [double]$m.wear })
                }
            }
            if ($null -ne $d.Wear) {
                $series.Add([pscustomobject]@{ when = (Get-Date); wear = $d.Wear })
            }

            $proj = Get-EnduranceProjection -Series $series.ToArray() -MinimumDays $minDays

            $value = if ($proj.enoughData) { '{0} years left' -f $proj.yearsRemaining }
                     elseif ($null -ne $d.Wear) { '{0}% worn' -f $d.Wear }
                     else { 'no reading' }

            $note = if ($proj.enoughData) {
                'exhausted around {0}, at {1}%/yr' -f $proj.exhaustedOn, $proj.perYear
            } else {
                $proj.reason
            }

            $sev = 'good'
            if ($proj.enoughData) {
                if ([double]$proj.yearsRemaining -lt 1) { $sev = 'critical' }
                elseif ([double]$proj.yearsRemaining -lt 2) { $sev = 'warning' }
            }

            $tiles.Add(@{ Label = $d.Name; Value = $value; Note = $note; Severity = $sev })

            if ($points.Count -ge 2) {
                $charts.Add(@{
                    Type   = 'line'
                    Title  = "Wear: $($d.Name)"
                    Unit   = '%'
                    Series = @(@{ Name = $d.Name; Points = $points.ToArray() })
                })
            }
        }

        # ---- leading indicators
        $days      = [int](Get-MaintSetting 'endurance.unexpectedShutdownDays' 30)
        $shutdowns = Get-UnexpectedShutdown -LookbackDays $days
        $warnCount = [int](Get-MaintSetting 'endurance.unexpectedShutdownWarnCount' 3)

        $tiles.Add(@{
            Label    = 'Unexpected shutdowns'
            Value    = $shutdowns
            Note     = "in $days days"
            Severity = $(if ($shutdowns -ge $warnCount) { 'warning' } else { 'good' })
        })

        $storage = Get-StorageErrorEvent -LookbackHours (24 * $days)
        if ($storage.available) {
            $tiles.Add(@{
                Label    = 'Storage errors'
                Value    = $storage.count
                Note     = "in $days days"
                Severity = $(if ($storage.count -gt 0) { 'warning' } else { 'good' })
            })
        }

        # WHEA corrected errors, trended: the count climbing run over run is the signal,
        # not any single entry.
        $wheaRuns = @($ctx.Runs | Where-Object { $null -ne $_.wheaCorrected })
        if ($wheaRuns.Count -ge 2) {
            $charts.Add(@{
                Type   = 'line'
                Title  = 'Corrected hardware errors'
                Unit   = 'events'
                Series = @(@{
                    Name   = 'WHEA corrected'
                    Points = @($wheaRuns | ForEach-Object { @{ x = $_.timestamp; y = [double]$_.wheaCorrected } })
                })
            })
        }

        return @{
            Status = 'ok'
            Note   = 'Write endurance is the likely limiting factor on a consumer NVMe under continuous load. The projection stays blank until the wear figure has actually moved, which on a healthy drive can take months.'
            Tiles  = $tiles.ToArray()
            Cards  = $cards.ToArray()
            Charts = $charts.ToArray()
        }
    }
}
