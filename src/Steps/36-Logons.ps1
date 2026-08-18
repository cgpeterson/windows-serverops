<#
    Failed logon attempts, grouped by account and source address.

    On any machine reachable from the internet this is mostly automated password guessing
    against RDP or SMB, and the count matters more than the individual entries. Grouping
    by account and source is what turns ten thousand lines into "one host, one account,
    ten thousand tries".
#>

@{
    Key      = 'logons'
    Title    = 'Failed logon analysis'
    DeepOnly = $false

    Action = {
        param($ctx)

        if (-not (Get-MaintSetting 'security.checkFailedLogons' $true)) { return }

        $hours     = [int](Get-MaintSetting 'health.eventLogLookbackHours' 26)
        $threshold = [int](Get-MaintSetting 'security.failedLogonAlertThreshold' 25)
        $rows      = New-Object System.Collections.Generic.List[object]

        try {
            $events = @(Get-WinEvent -FilterHashtable @{
                LogName   = 'Security'
                Id        = 4625
                StartTime = (Get-Date).AddHours(-$hours)
            } -ErrorAction Stop)
        } catch {
            # "No events were found" arrives as a terminating error, and it is the good
            # outcome - distinct from the log being unreadable without elevation.
            if ("$($_.Exception.Message)" -match 'No events were found') {
                Add-MaintSection -Title 'Failed logons' -Body "No failed logons in the last $hours hours."
                Write-MaintLog "  no failed logons in the last ${hours}h" 'OK'
            } else {
                Write-MaintLog '  Security log unreadable (needs elevation).' 'WARN'
                Add-MaintSection -Title 'Failed logons' -Body 'The Security event log could not be read. It needs an elevated session; the scheduled task runs as SYSTEM and does have access.'
            }
            return
        }

        if (-not $events.Count) {
            Add-MaintSection -Title 'Failed logons' -Body "No failed logons in the last $hours hours."
            return
        }

        $grouped = $events | ForEach-Object {
            $x = [xml]$_.ToXml()
            [pscustomobject]@{
                Account = ($x.Event.EventData.Data | Where-Object { $_.Name -eq 'TargetUserName' }).'#text'
                Source  = ($x.Event.EventData.Data | Where-Object { $_.Name -eq 'IpAddress' }).'#text'
            }
        } | Group-Object Account, Source | Sort-Object Count -Descending | Select-Object -First 20

        foreach ($g in $grouped) {
            $parts = $g.Name -split ', '
            $rows.Add([pscustomobject]@{ Account = $parts[0]; Source = $parts[1]; Attempts = $g.Count })
        }

        Write-MaintLog "  $($events.Count) failed logon(s) in the last ${hours}h"

        if ($events.Count -ge $threshold) {
            $top = $grouped | Select-Object -First 1
            Add-MaintFinding -Title "$($events.Count) failed logons in ${hours}h" `
                -Detail "Above the alert threshold of $threshold. Busiest: $($top.Name) with $($top.Count) attempts. On an internet-exposed machine this is usually automated password guessing against RDP or SMB." `
                -Severity 'Warning' -Source 'logons'
        }

        Add-MaintSection -Title 'Failed logons' -Body $rows.ToArray()
    }
}
