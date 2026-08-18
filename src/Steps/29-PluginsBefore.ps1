<#
    Tell plugins that maintenance is starting.

    Ordered after the read-only diagnostics and before anything that writes: the disk,
    SMART, temperature and endurance checks are all cheaper and more representative while
    the machine is still doing its normal work, and there is no reason to take services
    down for them.

    From here until the run ends, whatever a plugin stopped stays stopped. A hook that
    fails is a Warning and the run continues - a plugin that cannot stop its own service
    must not be able to stop PC maintenance.
#>

@{
    Key      = 'plugins-before'
    Title    = 'Notify plugins: maintenance starting'
    DeepOnly = $false

    Action = {
        param($ctx)

        if ($ctx.NoPlugins) {
            Write-MaintLog '  -NoPlugins: not notifying anything'
            return
        }

        $timeout = [int](Get-MaintSetting 'plugins.hookTimeoutSeconds' 300)
        $results = @(Invoke-MaintPluginHook -Name 'beforeMaintenance' -TimeoutSeconds $timeout `
                        -Arguments @{ mode = $ctx.Mode; whatIf = $ctx.WhatIf })

        if (-not $results.Count) {
            Write-MaintLog '  no plugin implements beforeMaintenance'
            return
        }

        $rows = New-Object System.Collections.Generic.List[object]
        foreach ($r in $results) {
            $message = if ($r.Ok) { Get-ConfigValue $r.Value 'message' 'ok' } else { $r.Error }
            $rows.Add([pscustomobject]@{
                Plugin  = $r.Plugin
                Result  = if ($r.Ok) { 'ok' } else { 'FAILED' }
                Message = $message
            })
            Write-MaintLog "  $($r.Plugin): $message" $(if ($r.Ok) { 'OK' } else { 'WARN' })
        }

        Add-MaintSection -Title 'Plugins: before maintenance' -Body $rows.ToArray()
    }
}
