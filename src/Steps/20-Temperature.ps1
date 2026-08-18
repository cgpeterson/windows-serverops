<#
    Temperature readings, with creep measured against this machine's own past.

    A single reading is weather. A component several degrees warmer than it was a month
    ago at the same workload is dust, a failing fan, or thermal compound past its life -
    and that is the signal worth acting on, so the trend matters more than the instant.

    Where a drive states its own rated ceiling, that is recorded next to the reading. It
    is the drive naming its danger line, which is worth more than a threshold guessed in
    a config file - but it is a specification, not a measurement, and is labelled so. It
    reads 90 C on this machine's NVMe while the drive sits at 31 C.
#>

@{
    Key      = 'temps'
    Title    = 'Temperatures'
    DeepOnly = $false

    Action = {
        param($ctx)

        if (-not (Get-MaintSetting 'temperature.enabled' $true)) { return }

        $readings = @(Get-HardwareTemperature)
        if (-not $readings.Count) {
            Write-MaintLog '  no temperature sources responded' 'WARN'
            Add-MaintSection -Title 'Temperatures' -Body 'No temperature source available on this machine.' `
                -Note 'Windows exposes no universal temperature API. Installing LibreHardwareMonitor and leaving it running with WMI enabled gives per-core CPU and GPU readings; without it only drive temperatures and, with NVIDIA drivers, the GPU are visible.'
            Add-MaintFinding -Title 'No temperature readings available' `
                -Detail 'Install LibreHardwareMonitor and enable its WMI provider to trend CPU temperature. Drive and GPU readings need no extra software.' `
                -Severity 'Info' -Source 'temps'
            return
        }

        # Only this machine's own records: trending across a hardware change compares two
        # different sets of parts and invents a step change that never happened.
        $hist = @(Get-MaintCurrentSegment -Path (Get-MaintPath History))

        $thresholds = Get-MaintSetting 'temperature.thresholds'
        $recentRuns = [int](Get-MaintSetting 'temperature.creepRecentRuns'    7)
        $baseRuns   = [int](Get-MaintSetting 'temperature.creepBaselineRuns' 21)
        $minRuns    = [int](Get-MaintSetting 'temperature.creepMinimumRuns'  14)
        $creepWarnC = [double](Get-MaintSetting 'temperature.creepWarnC'      5)
        $creepCritC = [double](Get-MaintSetting 'temperature.creepCriticalC'  8)

        $rows = New-Object System.Collections.Generic.List[object]

        foreach ($r in $readings) {
            $sev = Get-TemperatureSeverity -Reading $r -Thresholds $thresholds

            $series = New-Object System.Collections.Generic.List[object]
            foreach ($h in $hist) {
                $match = $null
                if ($h.temperatures) {
                    $match = @($h.temperatures | Where-Object { $_.name -eq $r.name }) | Select-Object -First 1
                }
                $series.Add($(if ($match) { [double]$match.celsius } else { $null }))
            }
            $series.Add([double]$r.celsius)

            $creep = Get-TemperatureCreep -Series $series.ToArray() `
                -RecentRuns $recentRuns -BaselineRuns $baseRuns -MinimumRuns $minRuns

            $creepText = 'gathering baseline'
            if ($creep.enoughData) {
                $d = [double]$creep.deltaC
                $creepText = if ([math]::Abs($d) -lt 0.5) { 'steady' }
                             elseif ($d -gt 0) { '+{0} C vs baseline' -f $d }
                             else { '{0} C vs baseline' -f $d }

                if ($d -ge $creepCritC) {
                    Add-MaintFinding -Title "$($r.name) is running $d C hotter than it was" `
                        -Detail ('Recent average {0} C against a baseline of {1} C over {2} runs. At the same workload that means restricted airflow, a failing fan, or thermal compound past its life.' -f $creep.recentMean, $creep.baselineMean, $creep.runs) `
                        -Severity 'Critical' -Source 'temps'
                } elseif ($d -ge $creepWarnC) {
                    Add-MaintFinding -Title "$($r.name) is trending warmer" `
                        -Detail ('Up {0} C on its own baseline ({1} C to {2} C). Worth watching; if it keeps climbing, look at dust and fans.' -f $d, $creep.baselineMean, $creep.recentMean) `
                        -Severity 'Warning' -Source 'temps'
                }
            }

            if ($sev.severity -eq 'Critical') {
                Add-MaintFinding -Title "$($r.name) is too hot: $($r.celsius) C" `
                    -Detail ('Above the critical threshold of {0} C for a {1} component.' -f $sev.crit, $r.kind) `
                    -Severity 'Critical' -Source 'temps'
            } elseif ($sev.severity -eq 'Warning') {
                Add-MaintFinding -Title "$($r.name) is warm: $($r.celsius) C" `
                    -Detail ('Above the warning threshold of {0} C for a {1} component.' -f $sev.warn, $r.kind) `
                    -Severity 'Warning' -Source 'temps'
            }

            $rows.Add([pscustomobject]@{
                Component = $r.name
                Kind      = $r.kind
                'Temp C'  = $r.celsius
                'Rated max' = $(if ($null -ne $r.ratedMaxCelsius) { "$($r.ratedMaxCelsius) C" } else { '' })
                Status    = $sev.severity
                Trend     = $creepText
                Source    = $r.source
            })

            $ctx.Temperatures.Add([pscustomobject]@{
                name    = $r.name
                kind    = "$($r.kind)"
                celsius = [double]$r.celsius
                ratedMaxC = $r.ratedMaxCelsius
                source  = "$($r.source)"
            })

            Write-MaintLog ('  {0,-32} {1,5} C  {2}  [{3}]' -f $r.name, $r.celsius, $creepText, $r.source)
        }

        Add-MaintSection -Title 'Temperatures' -Body $rows.ToArray() `
            -Note 'Trend compares the last few runs against this machine''s own earlier baseline, and resets at a hardware change rather than averaging across it. Rated max is the ceiling the drive states for itself, not a temperature it has reached.'

        # Fan RPM is the other half of the thermal story: falling RPM at an unchanged
        # temperature is a bearing wearing out, and it leads the temperature creep it
        # eventually causes. Absent entirely without LibreHardwareMonitor.
        $fans = @(Get-FanSpeed)
        if ($fans.Count) {
            $fanRows = New-Object System.Collections.Generic.List[object]
            foreach ($f in $fans) {
                $fanRows.Add([pscustomobject]@{ Fan = $f.name; RPM = $f.rpm; Source = $f.source })
                $ctx.Fans.Add([pscustomobject]@{ name = "$($f.name)"; rpm = [double]$f.rpm; source = "$($f.source)" })

                if ($f.rpm -le 0) {
                    Add-MaintFinding -Title "$($f.name) is reporting 0 RPM" `
                        -Detail 'A fan reporting zero is either stopped or not reporting at all. If the component it cools is also trending warmer, treat it as stopped.' `
                        -Severity 'Warning' -Source 'temps'
                }
            }
            Add-MaintSection -Title 'Fan speeds' -Body $fanRows.ToArray() `
                -Note 'Trended over time, falling RPM at an unchanged temperature is a bearing wearing out. It shows up before the temperature creep it causes.'
        }
    }
}
