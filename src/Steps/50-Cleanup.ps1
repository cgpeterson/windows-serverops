<#
    Temporary files, caches and old logs.

    Every target is age-gated. Deleting a temp file something is still using is how
    "cleanup" turns into a support call, and an age threshold is a cheap, reliable proxy
    for "nothing is mid-way through using this".

    Recycle bins are enumerated per volume rather than assuming the system drive. The old
    version cleaned C:\$Recycle.Bin and nothing else, so on a machine with a second data
    volume the larger bin was the one it never touched.

    Clear-MaintPath reports its own freed bytes to the running total, so nothing here
    adds them a second time.
#>

@{
    Key      = 'cleanup'
    Title    = 'Clean temporary files'
    DeepOnly = $false

    Action = {
        param($ctx)

        $targets = @(
            @{ Path = $env:TEMP;                                            Days = [int](Get-MaintSetting 'cleanup.userTempOlderThanDays' 3);            Label = 'User temp' }
            @{ Path = "$env:SystemRoot\Temp";                               Days = [int](Get-MaintSetting 'cleanup.windowsTempOlderThanDays' 7);         Label = 'Windows temp' }
            @{ Path = "$env:LOCALAPPDATA\CrashDumps";                       Days = [int](Get-MaintSetting 'cleanup.crashDumpsOlderThanDays' 14);         Label = 'Crash dumps' }
            @{ Path = "$env:SystemRoot\SoftwareDistribution\Download";      Days = [int](Get-MaintSetting 'cleanup.windowsUpdateCacheOlderThanDays' 14); Label = 'Windows Update cache' }
            @{ Path = "$env:SystemRoot\Logs\CBS";                           Days = 30;                                                                   Label = 'CBS servicing logs' }
            @{ Path = "$env:ProgramData\Microsoft\Windows\WER\ReportQueue"; Days = 14;                                                                   Label = 'Error reporting queue' }
        )

        foreach ($t in $targets) {
            Clear-MaintPath -Path $t.Path -OlderThanDays $t.Days -Label $t.Label -WhatIf:$ctx.WhatIf | Out-Null
        }

        # Plugins clean up after themselves. A game server writing a log per restart is
        # the obvious case, and the maintenance side has no business knowing where those
        # logs live - only that something asked for them to be swept.
        if (-not $ctx.NoPlugins) {
            foreach ($r in (Invoke-MaintPluginHook -Name 'cleanupPaths' -TimeoutSeconds 60)) {
                if (-not $r.Ok -or -not $r.Value) { continue }
                foreach ($entry in @($r.Value)) {
                    $p = Get-ConfigValue $entry 'path'
                    if (-not $p) { continue }
                    $d = [int](Get-ConfigValue $entry 'olderThanDays' 7)
                    Clear-MaintPath -Path $p -OlderThanDays $d `
                        -Label "$($r.Plugin): $(Split-Path $p -Leaf)" -WhatIf:$ctx.WhatIf | Out-Null
                }
            }
        }

        # Recycle bin on every fixed volume, not just the system drive.
        $rbDays = [int](Get-MaintSetting 'cleanup.recycleBinOlderThanDays' 30)
        if ($rbDays -ge 0) {
            foreach ($vol in (Get-MaintVolume)) {
                if (-not $vol.DriveLetter) { continue }
                $bin = Join-Path "$($vol.DriveLetter):\" '$Recycle.Bin'
                Clear-MaintPath -Path $bin -OlderThanDays $rbDays `
                    -Label "Recycle bin $($vol.DriveLetter): (older than ${rbDays}d)" -WhatIf:$ctx.WhatIf | Out-Null
            }
        }

        # Our own logs. Reports are deliberately NOT swept by age: history.jsonl and
        # history.html live there and must survive. Report retention belongs to
        # Compress-MaintHistory on deep runs, which knows what is safe to delete.
        Clear-MaintPath -Path (Get-MaintPath Logs) `
            -OlderThanDays ([int](Get-MaintSetting 'cleanup.ownLogRetentionDays' 90)) `
            -Label 'Old maintenance logs' -WhatIf:$ctx.WhatIf | Out-Null
    }
}
