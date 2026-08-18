<#
    System event log review: error and critical events, grouped.

    Grouped by provider and event ID because the count is the signal. Two hundred lines
    of the same DCOM timeout is one problem, not two hundred, and a list that says so is
    one somebody will actually read.

    Storage errors are deliberately NOT re-reported here - the endurance step owns them,
    filtered by explicit event ID. Reporting them in both places doubled the count on the
    same underlying events, which made the storage situation look twice as bad as it was.
#>

@{
    Key      = 'eventlog'
    Title    = 'Event log review'
    DeepOnly = $false

    Action = {
        param($ctx)

        $hours = [int](Get-MaintSetting 'health.eventLogLookbackHours' 26)
        $rows  = New-Object System.Collections.Generic.List[object]

        try {
            $events = @(Get-WinEvent -FilterHashtable @{
                LogName   = 'System'
                Level     = 1, 2
                StartTime = (Get-Date).AddHours(-$hours)
            } -ErrorAction Stop)
        } catch {
            if ("$($_.Exception.Message)" -match 'No events were found') {
                Write-MaintLog "  no error or critical events in the last ${hours}h" 'OK'
                Add-MaintSection -Title 'System event log' -Body "No error or critical events in the last $hours hours."
            } else {
                Write-MaintLog '  System event log unreadable.' 'WARN'
                Add-MaintSection -Title 'System event log' -Body 'The System event log could not be read.'
            }
            return
        }

        $grouped = $events | Group-Object ProviderName, Id | Sort-Object Count -Descending | Select-Object -First 15
        foreach ($g in $grouped) {
            $first = $g.Group[0]
            $msg = ($first.Message -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
            if ($msg -and $msg.Length -gt 130) { $msg = $msg.Substring(0, 130) + '...' }
            $rows.Add([pscustomobject]@{
                Count   = $g.Count
                Source  = $first.ProviderName
                EventId = $first.Id
                Message = $msg
            })
        }

        Write-MaintLog "  $($events.Count) error/critical event(s) in the last ${hours}h"

        Add-MaintSection -Title 'System event log' `
            -Body $(if ($rows.Count) { $rows.ToArray() } else { "No error or critical events in the last $hours hours." }) `
            -Note 'Grouped by source and event ID, busiest first. Storage errors are reported by the endurance step instead, so they are not counted twice.'
    }
}
