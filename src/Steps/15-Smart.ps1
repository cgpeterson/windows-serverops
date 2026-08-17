<#
    SMART and reliability counters per physical disk.

    Reads through Get-DriveEndurance so that "could not read" and "read it and it is
    fine" stay distinguishable. Get-StorageReliabilityCounter needs elevation; under the
    SYSTEM scheduled task it returns data, from an ordinary session it throws.
    Reporting an access-denied as a clean bill of health is the failure mode worth
    engineering against.
#>

@{
    Key      = 'smart'
    Title    = 'Physical drive health (SMART)'
    DeepOnly = $false

    Action = {
        param($ctx)

        $drives = @(Get-DriveEndurance)
        if (-not $drives.Count) {
            Write-MaintLog '  Get-PhysicalDisk unavailable on this system.' 'WARN'
            return
        }

        $wearWarn = [double](Get-MaintSetting 'endurance.wearWarnPercent'     80)
        $wearCrit = [double](Get-MaintSetting 'endurance.wearCriticalPercent' 90)

        $rows      = New-Object System.Collections.Generic.List[object]
        $unreadable = New-Object System.Collections.Generic.List[string]

        foreach ($d in $drives) {
            $rows.Add([pscustomobject]@{
                Disk         = $d.Name
                Bus          = $d.BusType
                Media        = $d.MediaType
                Size         = Format-MaintSize $d.SizeBytes
                Health       = $d.HealthStatus
                'Wear %'     = if ($null -ne $d.Wear)         { $d.Wear }         else { '' }
                'Temp C'     = if ($null -ne $d.Temperature)  { $d.Temperature }  else { '' }
                'Power-on h' = if ($null -ne $d.PowerOnHours) { $d.PowerOnHours } else { '' }
                'Read err'   = if ($null -ne $d.ReadErrors)   { $d.ReadErrors }   else { '' }
                'Write err'  = if ($null -ne $d.WriteErrors)  { $d.WriteErrors }  else { '' }
            })

            $ctx.DriveHealth.Add([pscustomobject]@{
                name        = $d.Name
                serial      = $d.SerialNumber
                kind        = $d.Kind
                media       = $d.MediaType
                health      = $d.HealthStatus
                available   = $d.Available
                wear        = $d.Wear
                temp        = $d.Temperature
                tempMax     = $d.TemperatureMax
                powerOnHours= $d.PowerOnHours
                readErrors  = $d.ReadErrors
                writeErrors = $d.WriteErrors
            })

            if (-not $d.Available) { $unreadable.Add($d.Name); continue }

            if ($d.HealthStatus -ne 'Healthy') {
                Add-MaintFinding -Title "Drive not healthy: $($d.Name)" `
                    -Detail "HealthStatus reports $($d.HealthStatus). Back up anything on this disk now, and do not run a defragment against it." `
                    -Severity 'Critical' -Source 'smart'
            }
            if ($null -ne $d.Wear -and [double]$d.Wear -ge $wearCrit) {
                Add-MaintFinding -Title "Write endurance nearly exhausted: $($d.Name)" `
                    -Detail "Wear indicator at $($d.Wear)%. At 100% the rated write endurance is used up. Plan a replacement." `
                    -Severity 'Critical' -Source 'smart'
            } elseif ($null -ne $d.Wear -and [double]$d.Wear -ge $wearWarn) {
                Add-MaintFinding -Title "Write endurance high: $($d.Name)" `
                    -Detail "Wear indicator at $($d.Wear)%." -Severity 'Warning' -Source 'smart'
            }
        }

        if ($unreadable.Count) {
            Add-MaintFinding -Title 'Drive reliability counters could not be read' `
                -Detail ("No SMART data for: {0}. Get-StorageReliabilityCounter needs an elevated session; the scheduled task runs as SYSTEM and does have access. This is not a clean bill of health - it is no reading at all." -f ($unreadable -join ', ')) `
                -Severity 'Info' -Source 'smart'
        }

        Add-MaintSection -Title 'Physical drives' -Body $rows.ToArray() `
            -Note 'Wear is the endurance indicator: 0 is new, 100 means the rated write endurance is used up. A blank column means the counter could not be read, not that it is zero.'
    }
}
