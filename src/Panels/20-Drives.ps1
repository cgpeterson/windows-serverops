<#
    Storage: free space now, the trend, and the health of the physical disks.

    The trend is drawn only from the current hardware segment. This machine's own history
    contains a disk replacement, and a free-space line drawn straight through it shows a
    cliff that is really just a different set of disks.
#>

@{
    Id    = 'drives'
    Title = 'Storage'

    Build = {
        param($ctx)

        $tiles  = New-Object System.Collections.Generic.List[object]
        $cards  = New-Object System.Collections.Generic.List[object]
        $charts = New-Object System.Collections.Generic.List[object]
        $rows   = New-Object System.Collections.Generic.List[object]

        $warnPct = [double](Get-MaintSetting 'health.lowDiskWarnPercent' 15)

        foreach ($vol in $ctx.Volumes) {
            if ($vol.SizeBytes -le 0) { continue }
            $pct = 100 * $vol.FreeBytes / $vol.SizeBytes

            $tiles.Add(@{
                Label    = "Free on $($vol.DriveLetter):"
                Value    = Format-MaintSize $vol.FreeBytes
                Note     = ('{0:N0}% of {1}' -f $pct, (Format-MaintSize $vol.SizeBytes))
                Severity = $(if ($pct -lt $warnPct) { 'warning' } else { 'good' })
            })
        }

        # ---- physical disks, live
        foreach ($d in (Get-DriveEndurance)) {
            $rows.Add([ordered]@{
                Disk       = $d.Name
                Bus        = $d.BusType
                Media      = $d.MediaType
                Size       = Format-MaintSize $d.SizeBytes
                Health     = $d.HealthStatus
                'Wear %'   = $(if ($null -ne $d.Wear) { $d.Wear } else { 'n/a' })
                'Temp C'   = $(if ($null -ne $d.Temperature) { $d.Temperature } else { 'n/a' })
                'On hours' = $(if ($null -ne $d.PowerOnHours) { $d.PowerOnHours } else { 'n/a' })
            })

            if ($d.Available -and $d.HealthStatus -ne 'Healthy') {
                $cards.Add(@{
                    Severity = 'critical'
                    Title    = "$($d.Name) is not reporting healthy"
                    Detail   = "HealthStatus is $($d.HealthStatus). Copy anything irreplaceable off this disk now, and do not defragment it."
                })
            }
        }

        # ---- free-space trend, current hardware only
        $runs = @($ctx.Runs | Where-Object { $_.diskFree })
        if ($runs.Count -ge 2) {
            $byVolume = @{}
            foreach ($r in $runs) {
                foreach ($p in $r.diskFree.PSObject.Properties) {
                    $label = $p.Name
                    $free  = $null
                    # Older records stored a bare number; newer ones an object keyed by
                    # volume id, which is what survives a re-lettering.
                    if ($p.Value -is [double] -or $p.Value -is [long] -or $p.Value -is [int]) {
                        $free = [double]$p.Value
                    } elseif ($p.Value -and $p.Value.PSObject.Properties['free']) {
                        $free  = [double]$p.Value.free
                        if ($p.Value.PSObject.Properties['letter']) { $label = $p.Value.letter }
                    }
                    if ($null -eq $free) { continue }

                    if (-not $byVolume.ContainsKey($label)) {
                        $byVolume[$label] = New-Object System.Collections.Generic.List[object]
                    }
                    $byVolume[$label].Add(@{ x = $r.timestamp; y = [math]::Round($free / 1GB, 1) })
                }
            }

            $series = New-Object System.Collections.Generic.List[object]
            foreach ($k in ($byVolume.Keys | Sort-Object)) {
                $series.Add(@{ Name = $k; Points = $byVolume[$k].ToArray() })
            }
            if ($series.Count) {
                $charts.Add(@{
                    Type   = 'line'
                    Title  = 'Free space'
                    Unit   = 'GB'
                    Series = $series.ToArray()
                })
            }
        }

        $note = 'Live readings; the trend covers this hardware only.'
        if ($ctx.Segments.Count -gt 1) {
            $note += ' {0} earlier hardware configuration(s) are on record and deliberately excluded.' -f ($ctx.Segments.Count - 1)
        }

        return @{
            Status = 'ok'
            Note   = $note
            Tiles  = $tiles.ToArray()
            Cards  = $cards.ToArray()
            Charts = $charts.ToArray()
            Table  = $(if ($rows.Count) { @{ Columns = @($rows[0].Keys); Rows = $rows.ToArray() } })
        }
    }
}
