<#
    Configuration drift: local admins, startup items, Defender exclusions, listening ports.

    A new local administrator, a new Defender exclusion, or an unexpected listening port
    are among the highest-signal indicators that something is wrong on a machine, and none
    of them show up in any of the health checks. Exclusions in particular are a favourite
    hiding place, which is why adding one is Critical here and adding a startup item is
    only a Warning.

    The comparison is against this machine's own recorded baseline, so it reports change
    rather than policy. That is the right shape for a personal machine: there is no
    correct list of startup items, only a list that used to be different.
#>

@{
    Key      = 'drift'
    Title    = 'Configuration drift (admins, startup, exclusions, ports)'
    DeepOnly = $false

    Action = {
        param($ctx)

        $state    = Get-MaintState
        $baseline = Get-ConfigValue $state 'baseline'
        $current  = [ordered]@{}

        $current['admins'] = @(
            try { Get-LocalGroupMember -Group 'Administrators' -ErrorAction Stop | ForEach-Object { $_.Name } }
            catch { }
        )

        $current['startup'] = @(
            try { Get-CimInstance Win32_StartupCommand -ErrorAction Stop | ForEach-Object { "$($_.Name) = $($_.Command)" } }
            catch { }
        )

        $current['exclusions'] = @(
            try {
                $mp = Get-MpPreference -ErrorAction Stop
                @($mp.ExclusionPath) + @($mp.ExclusionProcess) | Where-Object { $_ }
            } catch { }
        )

        $current['ports'] = @(
            if (Get-MaintSetting 'security.checkListeningPorts' $true) {
                try {
                    Get-NetTCPConnection -State Listen -ErrorAction Stop | ForEach-Object {
                        $pname = '?'
                        try { $pname = (Get-Process -Id $_.OwningProcess -ErrorAction Stop).ProcessName } catch { }
                        "$($_.LocalAddress):$($_.LocalPort) [$pname]"
                    } | Sort-Object -Unique
                } catch { }
            }
        )

        $rows = New-Object System.Collections.Generic.List[object]

        if ($baseline) {
            foreach ($key in @('admins', 'startup', 'exclusions', 'ports')) {
                $old = @(Get-ConfigValue $baseline $key @())
                $new = @($current[$key])

                $added   = @($new | Where-Object { $old -notcontains $_ })
                $removed = @($old | Where-Object { $new -notcontains $_ })

                foreach ($a in $added)   { $rows.Add([pscustomobject]@{ Category = $key; Change = 'ADDED';   Item = $a }) }
                foreach ($r in $removed) { $rows.Add([pscustomobject]@{ Category = $key; Change = 'removed'; Item = $r }) }

                if ($added.Count -gt 0) {
                    $sev = if ($key -in @('admins', 'exclusions')) { 'Critical' } else { 'Warning' }
                    Add-MaintFinding -Title "New $key entry since last run" `
                        -Detail ('{0} new: {1}' -f $added.Count, ($added -join ' | ')) `
                        -Severity $sev -Source 'drift'
                }
            }
        } else {
            Write-MaintLog '  baseline recorded'
        }

        $body = if (-not $baseline) {
            'First run - baseline recorded. Future runs will report anything that changes.'
        } elseif ($rows.Count) {
            $rows.ToArray()
        } else {
            'No changes to administrators, startup items, Defender exclusions, or listening ports since the last run.'
        }

        Set-MaintStateValue -Name 'baseline' -Value ([pscustomobject]$current)

        Add-MaintSection -Title 'Configuration drift' -Body $body `
            -Note 'Compared against this machine''s own last-recorded state, so it reports change rather than policy. A new administrator or Defender exclusion is treated as Critical because both are effective ways to hide something.'
        Add-MaintSection -Title 'Currently listening ports' -Body @($current['ports'])
    }
}
