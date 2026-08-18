<#
    Free space per volume, with the change since the last run.

    Keyed on VolumeId rather than drive letter. A letter is assigned in mount order and
    is not identity: re-image a machine, or add a disk that claims D: first, and a
    letter-keyed trend silently starts comparing two different volumes.
#>

@{
    Key      = 'disk'
    Title    = 'Disk space'
    DeepOnly = $false

    Action = {
        param($ctx)

        $warnPct = [double](Get-MaintSetting 'health.lowDiskWarnPercent'     15)
        $critPct = [double](Get-MaintSetting 'health.lowDiskCriticalPercent'  8)

        $state    = Get-MaintState
        $prevFree = Get-ConfigValue $state 'diskFree' ([pscustomobject]@{})
        $newFree  = @{}
        $rows     = New-Object System.Collections.Generic.List[object]

        foreach ($vol in (Get-MaintVolume)) {
            if ($vol.SizeBytes -le 0) { continue }

            $pct = 100 * $vol.FreeBytes / $vol.SizeBytes
            $newFree[$vol.VolumeId] = $vol.FreeBytes

            # Fall back to the old drive-letter key so the first run after this change
            # still shows a delta instead of a blank column.
            $delta = ''
            $prev  = Get-ConfigValue $prevFree $vol.VolumeId
            if ($null -eq $prev) { $prev = Get-ConfigValue $prevFree "$($vol.DriveLetter):" }
            if ($null -ne $prev) {
                $diff = $vol.FreeBytes - [double]$prev
                $delta = '{0}{1}' -f $(if ($diff -ge 0) { '+' } else { '-' }), (Format-MaintSize ([math]::Abs($diff)))
            }

            $rows.Add([pscustomobject]@{
                Drive            = "$($vol.DriveLetter):"
                Label            = $vol.Label
                Total            = Format-MaintSize $vol.SizeBytes
                Free             = Format-MaintSize $vol.FreeBytes
                'Free %'         = '{0:N1}%' -f $pct
                'Since last run' = $delta
            })

            $ctx.DiskFree[$vol.VolumeId] = [pscustomobject]@{
                letter = "$($vol.DriveLetter):"
                label  = $vol.Label
                free   = $vol.FreeBytes
                size   = $vol.SizeBytes
            }

            $detail = '{0:N1}% free ({1} of {2}) on {3}:' -f $pct,
                      (Format-MaintSize $vol.FreeBytes), (Format-MaintSize $vol.SizeBytes), $vol.DriveLetter

            if ($pct -lt $critPct) {
                Add-MaintFinding -Title "$($vol.DriveLetter): critically low on space" `
                    -Detail $detail -Severity 'Critical' -Source 'disk' `
                    -Command 'Maintenance.ps1 -Run -Only cleanup,deepcache'
            } elseif ($pct -lt $warnPct) {
                Add-MaintFinding -Title "$($vol.DriveLetter): low on space" `
                    -Detail $detail -Severity 'Warning' -Source 'disk' `
                    -Command 'Maintenance.ps1 -Run -Only cleanup,deepcache'
            }
        }

        Set-MaintStateValue -Name 'diskFree' -Value $newFree
        Add-MaintSection -Title 'Disk space' -Body $rows.ToArray()
    }
}
