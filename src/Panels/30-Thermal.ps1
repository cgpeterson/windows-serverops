<#
    Temperatures and fans, now and over time.

    The trend is the point. A component several degrees warmer than it was a month ago at
    the same workload is dust, a failing fan, or thermal compound past its life, and none
    of those announce themselves in a single reading.
#>

@{
    Id    = 'thermal'
    Title = 'Temperatures'

    Build = {
        param($ctx)

        $readings = @(Get-HardwareTemperature)
        $fans     = @(Get-FanSpeed)

        if (-not $readings.Count -and -not $fans.Count) {
            return @{
                Status = 'unavailable'
                Note   = 'No temperature source responded. Windows exposes no universal temperature API; installing LibreHardwareMonitor and leaving it running with its WMI provider enabled adds per-core CPU and GPU readings and fan RPM. Drive temperatures need no extra software.'
            }
        }

        $tiles      = New-Object System.Collections.Generic.List[object]
        $charts     = New-Object System.Collections.Generic.List[object]
        $thresholds = Get-MaintSetting 'temperature.thresholds'

        foreach ($r in $readings) {
            $sev = Get-TemperatureSeverity -Reading $r -Thresholds $thresholds
            $tiles.Add(@{
                Label    = $r.name
                Value    = '{0} C' -f $r.celsius
                Note     = $r.kind
                Severity = $(switch ($sev.severity) {
                    'Critical' { 'critical' }
                    'Warning'  { 'warning' }
                    default    { 'good' }
                })
            })
        }

        foreach ($f in $fans) {
            $tiles.Add(@{
                Label    = $f.name
                Value    = '{0} RPM' -f $f.rpm
                Severity = $(if ($f.rpm -le 0) { 'warning' } else { 'good' })
            })
        }

        # ---- per-sensor trend across the current hardware only
        $runs = @($ctx.Runs | Where-Object { $_.temperatures })
        if ($runs.Count -ge 2) {
            $bySensor = @{}
            foreach ($r in $runs) {
                foreach ($t in @($r.temperatures)) {
                    if (-not $t.name -or $null -eq $t.celsius) { continue }
                    if (-not $bySensor.ContainsKey($t.name)) {
                        $bySensor[$t.name] = New-Object System.Collections.Generic.List[object]
                    }
                    $bySensor[$t.name].Add(@{ x = $r.timestamp; y = [double]$t.celsius })
                }
            }

            $series = New-Object System.Collections.Generic.List[object]
            foreach ($k in ($bySensor.Keys | Sort-Object)) {
                if ($bySensor[$k].Count -lt 2) { continue }
                $series.Add(@{ Name = $k; Points = $bySensor[$k].ToArray() })
            }
            if ($series.Count) {
                $charts.Add(@{ Type = 'line'; Title = 'Temperature'; Unit = 'C'; Series = $series.ToArray() })
            }
        }

        $note = if ($runs.Count -ge 2) {
            'Trend covers {0} runs on the current hardware.' -f $runs.Count
        } else {
            'Building a baseline. Creep detection needs a few weeks of runs before it can say anything useful.'
        }

        return @{
            Status = 'ok'
            Note   = $note
            Tiles  = $tiles.ToArray()
            Charts = $charts.ToArray()
        }
    }
}
