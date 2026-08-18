<#
    The debloat candidate list: how fresh it is, and what it currently proposes.

    Freshness leads because a stale list is the failure this panel exists to prevent.
    When the list regenerated only on deep runs it was mostly entries for software that
    had already been removed, which reads like current advice and is not.
#>

@{
    Id    = 'debloat'
    Title = 'Removal candidates'

    Build = {
        param($ctx)

        # An empty setting means "the default location", not "a file called nothing".
        $csv = Get-MaintSetting 'debloat.reportPath' ''
        if (-not $csv) { $csv = Get-MaintPath Reports 'debloat-candidates.csv' }
        $age = Get-MaintFileAge -Path $csv

        if ($null -eq $age) {
            return @{
                Status = 'unavailable'
                Note   = 'No candidate list has been generated yet. Run: Maintenance.ps1 -Debloat'
            }
        }

        $staleDays = [int](Get-MaintSetting 'debloat.staleAfterDays' 3)
        $tiles = New-Object System.Collections.Generic.List[object]
        $cards = New-Object System.Collections.Generic.List[object]

        $tiles.Add(@{
            Label    = 'List age'
            Value    = '{0:N1} days' -f $age
            Note     = "regenerated when older than $staleDays days"
            Severity = $(if ($age -gt ($staleDays * 2)) { 'warning' } else { 'good' })
        })

        try {
            $entries = @(Import-Csv -LiteralPath $csv -ErrorAction Stop)
        } catch {
            return @{ Status = 'unavailable'; Note = "The candidate list could not be read: $($_.Exception.Message)" }
        }

        $remove = @($entries | Where-Object { $_.Decision -eq 'REMOVE' })
        $tiles.Add(@{ Label = 'Candidates'; Value = $entries.Count })
        $tiles.Add(@{ Label = 'Marked REMOVE'; Value = $remove.Count })

        $policy = Get-MaintSetting 'debloat.policy' 'Balanced'
        $tiles.Add(@{
            Label    = 'Policy'
            Value    = $policy
            Severity = $(if ($policy -eq 'Aggressive') { 'warning' } else { 'good' })
        })

        $rows = New-Object System.Collections.Generic.List[object]
        foreach ($e in ($remove | Sort-Object { [double]($_.SizeMB -as [double]) } -Descending | Select-Object -First 15)) {
            $rows.Add([ordered]@{
                Name     = $e.DisplayName
                Kind     = $e.Kind
                'Size MB' = $e.SizeMB
                'Last run' = $e.LastRun
                Reason   = $e.Reason
            })
        }

        if ($remove.Count) {
            $cards.Add(@{
                Severity = 'info'
                Title    = "$($remove.Count) item(s) proposed for removal"
                Detail   = 'Nothing is ever removed unattended. Review the list, set Decision to KEEP for anything you want to keep, then apply it deliberately.'
                Command  = "src\Debloat\Invoke-Debloat.ps1 -InputPath `"$csv`" -WhatIf"
            })
        }

        return @{
            Status = 'ok'
            Note   = 'Generated from usage evidence. Anything a plugin declares as protected is excluded from the list entirely and cannot appear here.'
            Tiles  = $tiles.ToArray()
            Cards  = $cards.ToArray()
            Table  = $(if ($rows.Count) { @{ Columns = @($rows[0].Keys); Rows = $rows.ToArray() } })
        }
    }
}
