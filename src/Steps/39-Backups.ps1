<#
    Back up whatever asked to be backed up.

    Backup sets come from plugins and from config; nothing here knows what a game server
    or a save file is. A set is a name, some paths, and how many copies to keep.

    Two rotation classes, deliberately. Daily backups rotate to keepDaily, so tonight's
    replaces last night's. Deep runs additionally leave a snapshot the daily rotation
    never touches - because if data is quietly corrupted, the daily backup will have
    faithfully captured the damage, and the older snapshot is the one worth restoring.

    The profile directory is a backup set in its own right: it is the whole answer to
    rebuilding this machine after a drive swap, and a backup of everything except the
    thing that knows how to restore it would be a poor trade.
#>

@{
    Key      = 'backups'
    Title    = 'Back up registered data sets'
    DeepOnly = $false

    Action = {
        param($ctx)

        if (-not (Get-MaintSetting 'backups.enabled' $true)) { return }

        $backupRoot = Get-MaintPath Backups
        $stamp      = (Get-Date).ToString('yyyyMMdd_HHmmss')
        $keepDaily  = [int](Get-MaintSetting 'backups.keepDaily' 1)
        $keepSnaps  = [int](Get-MaintSetting 'backups.keepDeepSnapshots' 2)
        $prefix     = if ($ctx.IsDeep) { 'snapshot' } else { 'daily' }

        $sets = New-Object System.Collections.Generic.List[object]

        # The profile is what makes a rebuild cheap, so it backs itself up by default.
        if (Get-MaintSetting 'backups.includeProfile' $true) {
            $sets.Add([pscustomobject]@{ name = 'maintenance-profile'; paths = @(Get-MaintPath Profile) })
        }

        foreach ($s in @(Get-MaintSetting 'backups.sets' @())) {
            $sets.Add([pscustomobject]@{
                name  = Get-ConfigValue $s 'name' 'unnamed'
                paths = @(Get-ConfigValue $s 'paths' @())
            })
        }

        if (-not $ctx.NoPlugins) {
            foreach ($r in (Invoke-MaintPluginHook -Name 'backupSets' -TimeoutSeconds 120)) {
                if (-not $r.Ok -or -not $r.Value) { continue }
                foreach ($s in @($r.Value)) {
                    $sets.Add([pscustomobject]@{
                        name  = Get-ConfigValue $s 'name' $r.Plugin
                        paths = @(Get-ConfigValue $s 'paths' @())
                    })
                }
            }
        }

        if (-not $sets.Count) {
            Write-MaintLog '  no backup sets registered'
            return
        }

        $rows = New-Object System.Collections.Generic.List[object]

        foreach ($set in $sets) {
            $destDir = Join-Path $backupRoot ($set.name -replace '[\\/:*?"<>|]', '_')

            foreach ($src in $set.paths) {
                if (-not $src) { continue }

                # A path that has gone away is retired quietly, not reported as an error.
                # Configuration outlives the things it points at, and a set that fails
                # loudly every night for a folder deleted months ago trains you to ignore
                # the whole section.
                if (-not (Test-Path -LiteralPath $src)) {
                    Write-MaintLog "  $($set.name): $src no longer exists, skipping" 'WARN'
                    Add-MaintFinding -Title "Backup source no longer exists: $src" `
                        -Detail "Registered by '$($set.name)'. Nothing was backed up from it. Remove it from the configuration, or restore the path." `
                        -Severity 'Info' -Source 'backups'
                    continue
                }

                if (-not (Test-Path -LiteralPath $destDir)) {
                    if (Test-MaintChangeAllowed $ctx "create backup folder $destDir") {
                        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
                    }
                }

                $zip     = Join-Path $destDir ('{0}_{1}_{2}.zip' -f ($set.name -replace '\W', ''), $prefix, $stamp)
                $srcSize = Get-MaintDirSize $src

                if (Test-MaintChangeAllowed $ctx "back up $src to $(Split-Path $zip -Leaf)") {
                    try {
                        Compress-Archive -Path (Join-Path $src '*') -DestinationPath $zip `
                            -CompressionLevel Optimal -Force -ErrorAction Stop

                        $zipSize = [double](Get-Item -LiteralPath $zip).Length
                        $rows.Add([pscustomobject]@{
                            Set          = $set.name
                            Source       = $src
                            Archive      = Split-Path $zip -Leaf
                            'Source size'  = Format-MaintSize $srcSize
                            'Archive size' = Format-MaintSize $zipSize
                        })
                        Write-MaintLog "  $($set.name): $(Format-MaintSize $srcSize) -> $(Format-MaintSize $zipSize)"
                    } catch {
                        Write-MaintLog "  $($set.name): backup FAILED - $($_.Exception.Message)" 'FAIL'
                        Add-MaintFinding -Title "Backup failed for $($set.name)" -Detail $_.Exception.Message `
                            -Severity 'Warning' -Source 'backups'
                    }
                } else {
                    $rows.Add([pscustomobject]@{
                        Set          = $set.name
                        Source       = $src
                        Archive      = '(dry run)'
                        'Source size'  = Format-MaintSize $srcSize
                        'Archive size' = ''
                    })
                }

                $ctx.BackupSets.Add([pscustomobject]@{ name = $set.name; source = $src })

                # Rotate each class independently, so a fortnightly snapshot is never
                # aged out by the nightly ones.
                foreach ($class in @(@{ Tag = 'daily'; Keep = $keepDaily }, @{ Tag = 'snapshot'; Keep = $keepSnaps })) {
                    $existing = @(Get-ChildItem -LiteralPath $destDir -Filter "*_$($class.Tag)_*.zip" -File -ErrorAction SilentlyContinue |
                                  Sort-Object LastWriteTime -Descending)
                    $olds = @($existing | Select-Object -Skip $class.Keep)

                    foreach ($o in $olds) {
                        if (Test-MaintChangeAllowed $ctx "delete superseded $($class.Tag) backup $($o.Name)") {
                            Add-MaintFreed ([double]$o.Length)
                            Remove-Item -LiteralPath $o.FullName -Force -ErrorAction SilentlyContinue
                        }
                    }
                    if ($olds.Count) {
                        Write-MaintLog "  $($class.Tag): removed $($olds.Count) superseded archive(s), keeping newest $($class.Keep)"
                    }
                }
            }
        }

        if ($rows.Count) {
            Add-MaintSection -Title 'Backups' -Body $rows.ToArray() `
                -Note 'These live on the same machine. They protect against corruption and mistakes, not against the machine dying or being stolen. Copy them off-box periodically.'
        }
    }
}
