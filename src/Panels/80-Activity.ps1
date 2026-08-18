<#
    Run history: how long runs take, how much they reclaim, how many findings they raise.

    Useful mainly as a shape. Duration creeping upward run after run usually means a
    growing folder somewhere; a reclaim figure that suddenly drops to zero usually means
    a cleanup target has stopped existing.
#>

@{
    Id    = 'activity'
    Title = 'Run history'

    Build = {
        param($ctx)

        $runs = @($ctx.Runs)
        if ($runs.Count -lt 2) {
            return @{
                Status = 'unavailable'
                Note   = 'Not enough runs on this hardware yet to show a trend.'
            }
        }

        $charts = New-Object System.Collections.Generic.List[object]
        $tiles  = New-Object System.Collections.Generic.List[object]

        $tiles.Add(@{ Label = 'Runs recorded'; Value = $runs.Count })

        $totalFreed = ($runs | Where-Object { $_.freedBytes } |
                       Measure-Object -Property freedBytes -Sum).Sum
        if ($totalFreed) {
            $tiles.Add(@{ Label = 'Reclaimed in total'; Value = (Format-MaintSize $totalFreed) })
        }

        if ($ctx.Segments.Count -gt 1) {
            $tiles.Add(@{
                Label = 'Hardware changes'
                Value = ($ctx.Segments.Count - 1)
                Note  = 'trends reset at each one'
            })
        }

        $withDuration = @($runs | Where-Object { $null -ne $_.durationMin })
        if ($withDuration.Count -ge 2) {
            $charts.Add(@{
                Type   = 'line'
                Title  = 'Run duration'
                Unit   = 'min'
                Series = @(@{
                    Name   = 'Duration'
                    Points = @($withDuration | ForEach-Object { @{ x = $_.timestamp; y = [double]$_.durationMin } })
                })
            })
        }

        $withFindings = @($runs | Where-Object { $null -ne $_.findingsWarning -or $null -ne $_.findingsCritical })
        if ($withFindings.Count -ge 2) {
            $charts.Add(@{
                Type   = 'line'
                Title  = 'Findings'
                Unit   = 'count'
                Series = @(
                    @{ Name = 'Critical'; Points = @($withFindings | ForEach-Object { @{ x = $_.timestamp; y = [double]$_.findingsCritical } }) }
                    @{ Name = 'Warning';  Points = @($withFindings | ForEach-Object { @{ x = $_.timestamp; y = [double]$_.findingsWarning } }) }
                )
            })
        }

        return @{
            Status = 'ok'
            Note   = 'Current hardware only. Earlier configurations are kept but never averaged into these lines.'
            Tiles  = $tiles.ToArray()
            Charts = $charts.ToArray()
        }
    }
}
