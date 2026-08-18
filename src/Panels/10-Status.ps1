<#
    Overall status: what happened last night, and is anything wrong right now.

    First panel because it answers the only question most mornings have: do I need to do
    anything today. Everything below it is the evidence.
#>

@{
    Id    = 'status'
    Title = 'Status'

    Build = {
        param($ctx)

        $tiles = New-Object System.Collections.Generic.List[object]
        $cards = New-Object System.Collections.Generic.List[object]

        $last = $ctx.LastRun
        if (-not $last) {
            return @{
                Status = 'unavailable'
                Note   = 'No run has completed yet, so there is nothing to report. This fills in after the first nightly run.'
            }
        }

        $findings = @($last.findings)
        $critical = @($findings | Where-Object { $_.Severity -eq 'Critical' })
        $warning  = @($findings | Where-Object { $_.Severity -eq 'Warning' })

        $status = if ($critical.Count) { 'degraded' } else { 'ok' }

        $headline = if ($critical.Count) {
            '{0} thing(s) need attention' -f $critical.Count
        } elseif ($warning.Count) {
            '{0} thing(s) worth a look' -f $warning.Count
        } else {
            'Nothing needs attention'
        }

        $tiles.Add(@{
            Label    = 'Overall'
            Value    = $headline
            Severity = $(if ($critical.Count) { 'critical' } elseif ($warning.Count) { 'warning' } else { 'good' })
        })

        # Age of the last run matters as much as its result. A clean report from six days
        # ago is not reassurance, it is a missing scheduled task.
        $age = ((Get-Date) - [datetime]::Parse($last.timestamp))
        $ageText = if ($age.TotalHours -lt 1) { '{0:N0} minutes ago' -f $age.TotalMinutes }
                   elseif ($age.TotalDays -lt 1) { '{0:N0} hours ago' -f $age.TotalHours }
                   else { '{0:N0} days ago' -f $age.TotalDays }

        $tiles.Add(@{
            Label    = 'Last run'
            Value    = $ageText
            Note     = ('{0}, {1:N1} min' -f $last.mode, $last.durationMin)
            Severity = $(if ($age.TotalDays -gt 2) { 'warning' } else { 'good' })
        })

        if ($age.TotalDays -gt 2) {
            $cards.Add(@{
                Severity = 'warning'
                Title    = 'Maintenance has not run recently'
                Detail   = ('The last run finished {0}. Either the machine was off, or the scheduled task is not firing.' -f $ageText)
                Command  = 'Get-ScheduledTask -TaskName "Automated Maintenance*" | Get-ScheduledTaskInfo'
            })
        }

        $uptime = Get-MaintUptime
        if ($uptime) {
            $tiles.Add(@{ Label = 'Uptime'; Value = ('{0:N0}d {1:N0}h' -f $uptime.TotalDays, $uptime.Hours) })
        }

        # Machine identity and memory pressure. Carried over from Palworld-Diagnose.ps1,
        # which wrote a read-only text report to the Desktop on demand; the same facts
        # belong in the report that gets produced every night without being asked.
        try {
            $os  = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
            $cs  = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
            $cpu = Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1

            $totalRam = [double]$cs.TotalPhysicalMemory
            $freeRam  = [double]$os.FreePhysicalMemory * 1KB
            $usedPct  = if ($totalRam -gt 0) { 100 * ($totalRam - $freeRam) / $totalRam } else { 0 }

            $tiles.Add(@{
                Label    = 'Memory in use'
                Value    = ('{0:N0}%' -f $usedPct)
                Note     = ('{0} of {1}' -f (Format-MaintSize ($totalRam - $freeRam)), (Format-MaintSize $totalRam))
                Severity = $(if ($usedPct -ge 90) { 'warning' } else { 'good' })
            })

            # Commit charge is the number that actually predicts stalling. Free RAM on
            # Windows is mostly cache and looks alarming when nothing is wrong; commit
            # exceeding physical memory means the machine is leaning on the pagefile.
            $commitTotal = [double]$os.TotalVirtualMemorySize * 1KB
            $commitUsed  = $commitTotal - ([double]$os.FreeVirtualMemory * 1KB)
            $tiles.Add(@{
                Label    = 'Commit charge'
                Value    = (Format-MaintSize $commitUsed)
                Note     = ('of {0} limit' -f (Format-MaintSize $commitTotal))
                Severity = $(if ($commitUsed -gt $totalRam) { 'warning' } else { 'good' })
            })

            $tiles.Add(@{
                Label = 'Machine'
                Value = $cpu.Name.Trim()
                Note  = ('{0} cores / {1} threads - {2} build {3}' -f $cpu.NumberOfCores, $cpu.NumberOfLogicalProcessors, $os.Caption, $os.BuildNumber)
            })
        } catch { }

        $tiles.Add(@{ Label = 'Space reclaimed'; Value = (Format-MaintSize $last.freedBytes) })

        if ($last.updatesInstalled -gt 0) {
            $tiles.Add(@{ Label = 'Updates installed'; Value = $last.updatesInstalled })
        }

        # Findings become cards, most severe first, with whatever command was recorded
        # alongside them. Nothing here knows what any individual finding is about.
        $rank = @{ 'Critical' = 0; 'Warning' = 1; 'Info' = 2 }
        foreach ($f in ($findings | Sort-Object { $rank["$($_.Severity)"] })) {
            $cards.Add(@{
                Severity = "$($f.Severity)".ToLower()
                Title    = $f.Title
                Detail   = $f.Detail
                Command  = $f.Command
            })
        }

        return @{
            Status = $status
            Note   = 'From the run that finished {0}.' -f ([datetime]::Parse($last.timestamp).ToString('dddd HH:mm'))
            Tiles  = $tiles.ToArray()
            Cards  = $cards.ToArray()
        }
    }
}
