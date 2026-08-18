<#
    What was backed up, when, and how big.

    Age is the number that matters. A backup folder full of archives all older than the
    retention window means the backup step has been failing quietly, which looks exactly
    like success from a distance.
#>

@{
    Id    = 'backups'
    Title = 'Backups'

    Build = {
        param($ctx)

        $root = Get-MaintPath Backups
        if (-not (Test-Path -LiteralPath $root)) {
            return @{
                Status = 'unavailable'
                Note   = 'No backups have been taken yet.'
            }
        }

        $tiles = New-Object System.Collections.Generic.List[object]
        $cards = New-Object System.Collections.Generic.List[object]
        $rows  = New-Object System.Collections.Generic.List[object]

        $staleAfterHours = [int](Get-MaintSetting 'backups.staleAfterHours' 48)
        $totalBytes = 0.0

        foreach ($dir in (Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
            $archives = @(Get-ChildItem -LiteralPath $dir.FullName -Filter '*.zip' -File -ErrorAction SilentlyContinue |
                          Sort-Object LastWriteTime -Descending)
            if (-not $archives.Count) { continue }

            $newest = $archives[0]
            $ageH   = ((Get-Date) - $newest.LastWriteTime).TotalHours
            $size   = ($archives | Measure-Object Length -Sum).Sum
            $totalBytes += $size

            $rows.Add([ordered]@{
                Set      = $dir.Name
                Archives = $archives.Count
                Newest   = $newest.LastWriteTime.ToString('MMM d HH:mm')
                Age      = '{0:N0}h' -f $ageH
                Size     = Format-MaintSize $size
            })

            if ($ageH -gt $staleAfterHours) {
                $cards.Add(@{
                    Severity = 'warning'
                    Title    = "Backup set '$($dir.Name)' is stale"
                    Detail   = ('The newest archive is {0:N0} hours old. Either the source path has gone away or the backup step is failing.' -f $ageH)
                })
            }
        }

        if (-not $rows.Count) {
            return @{ Status = 'unavailable'; Note = 'No backup archives found.' }
        }

        $tiles.Add(@{ Label = 'Sets'; Value = $rows.Count })
        $tiles.Add(@{ Label = 'Total size'; Value = (Format-MaintSize $totalBytes) })

        return @{
            Status = 'ok'
            Note   = 'These live on this machine. They protect against corruption and mistakes, not against the machine dying or being stolen - copy them off-box periodically.'
            Tiles  = $tiles.ToArray()
            Cards  = $cards.ToArray()
            Table  = @{ Columns = @($rows[0].Keys); Rows = $rows.ToArray() }
        }
    }
}
