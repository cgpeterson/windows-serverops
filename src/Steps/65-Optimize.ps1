<#
    TRIM on SSDs, defrag on healthy spinning disks, nothing on anything unidentified.

    The rule that matters: never defragment an SSD, and never defragment a failing disk.
    Defragmenting is the heaviest sustained load a mechanical disk can be given, which is
    the worst possible thing to do to one that is already reporting problems.

    So this decides first and acts second, and anything whose media type cannot be
    positively identified is skipped rather than "analysed" - an analysis pass on a
    multi-terabyte volume costs the same IO as the operation it is deciding about.
#>

@{
    Key      = 'optimize'
    Title    = 'Optimize volumes (TRIM on SSD, defrag on HDD)'
    DeepOnly = $true

    Action = {
        param($ctx)

        $guard     = Get-MaintSetting 'health.skipOptimizeOnUnhealthyDrives' $true
        $timeout   = [int](Get-MaintSetting 'health.optimizeTimeoutMinutes' 60)
        $heartbeat = [int](Get-MaintSetting 'logging.heartbeatSeconds' 60)
        $rows      = New-Object System.Collections.Generic.List[object]

        foreach ($vol in (Get-MaintVolume)) {
            if (-not $vol.DriveLetter) { continue }
            $letter = $vol.DriveLetter

            # Resolving a volume to its physical disks fails on spanned and dynamic
            # volumes - the partition-to-disk chain simply does not apply there. Try the
            # direct route, fall back to matching by disk number, then report honestly.
            $disks = @()
            try {
                $disks = @(Get-Partition -DriveLetter $letter -ErrorAction Stop |
                           Get-Disk -ErrorAction Stop | Get-PhysicalDisk -ErrorAction Stop)
            } catch { }
            if (-not $disks.Count) {
                try {
                    $nums = @(Get-Partition -ErrorAction Stop |
                              Where-Object { $_.DriveLetter -eq $letter } |
                              Select-Object -ExpandProperty DiskNumber -Unique)
                    foreach ($n in $nums) {
                        $disks += @(Get-PhysicalDisk -ErrorAction SilentlyContinue |
                                    Where-Object { $_.DeviceId -eq "$n" })
                    }
                } catch { }
            }

            $mediaSet = @($disks | ForEach-Object { "$($_.MediaType)" } |
                          Where-Object { $_ -and $_ -ne 'Unspecified' } | Sort-Object -Unique)
            $media = if ($mediaSet.Count -eq 1) { $mediaSet[0] }
                     elseif ($mediaSet.Count -gt 1) { 'Mixed' }
                     else { 'Unknown' }

            $unhealthy = @($disks | Where-Object { $_.HealthStatus -ne 'Healthy' }).Count -gt 0
            $health = if (-not $disks.Count) { 'Unknown' } elseif ($unhealthy) { 'Unhealthy' } else { 'Healthy' }

            $op  = $null
            $why = $null
            if ($media -eq 'SSD') {
                $op = 'ReTrim'                      # cheap and safe even on a tired SSD
            } elseif ($media -eq 'HDD' -and $health -eq 'Healthy') {
                $op = 'Defrag'
            } elseif ($media -eq 'HDD' -and $guard) {
                $why = 'the underlying disk is not reporting Healthy'
            } elseif ($media -eq 'HDD') {
                $op = 'Defrag'
            } else {
                $why = "media type could not be determined (spanned or dynamic volume across $($disks.Count) disk(s))"
            }

            if (-not $op) {
                $rows.Add([pscustomobject]@{ Volume = "${letter}:"; Media = $media; Health = $health; Action = "SKIPPED - $why" })
                Write-MaintLog "  ${letter}: skipped - $why" 'WARN'
                if ($media -eq 'HDD') {
                    Add-MaintFinding -Title "Defrag skipped on ${letter}: - drive not healthy" `
                        -Detail 'Defragmenting is the heaviest sustained load a mechanical disk can be given, and this one already reports problems. Copy what matters off it instead. Override with health.skipOptimizeOnUnhealthyDrives.' `
                        -Severity 'Warning' -Source 'optimize'
                }
                continue
            }

            if (-not (Test-MaintChangeAllowed $ctx "optimize ${letter}: ($media, $op)")) {
                $rows.Add([pscustomobject]@{ Volume = "${letter}:"; Media = $media; Health = $health; Action = 'dry run' })
                continue
            }

            Write-MaintLog "  ${letter}: $media, $health -> $op"
            $res = Invoke-MaintLongOperation -Label "$op on ${letter}:" -TimeoutMinutes $timeout `
                -HeartbeatSeconds $heartbeat -Action ([scriptblock]::Create(@"
                    try { Optimize-Volume -DriveLetter '$letter' -$op -ErrorAction Stop; 'ok' }
                    catch { "failed: `$(`$_.Exception.Message)" }
"@))

            $action = if ($null -eq $res) { "$op timed out after $timeout min" }
                      elseif ("$res" -eq 'ok') { $op }
                      else { "$res" }
            $rows.Add([pscustomobject]@{ Volume = "${letter}:"; Media = $media; Health = $health; Action = $action })
        }

        Add-MaintSection -Title 'Volume optimization' -Body $rows.ToArray() `
            -Note 'TRIM on SSDs, defrag on healthy spinning disks, and nothing at all on a disk whose media or health cannot be positively identified.'
    }
}
