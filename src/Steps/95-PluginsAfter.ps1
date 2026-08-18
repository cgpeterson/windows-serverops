<#
    Tell plugins that maintenance has finished.

    Skipped when the run ends in a reboot: starting a service back up thirty seconds
    before the machine restarts wastes time and, for anything with a slow or stateful
    startup, risks a dirty shutdown mid-initialisation. The boot task brings things back
    instead, which is also the path that gets exercised after an unplanned restart - so
    it is the one worth relying on.
#>

@{
    Key      = 'plugins-after'
    Title    = 'Notify plugins: maintenance finished'
    DeepOnly = $false

    Action = {
        param($ctx)

        if ($ctx.NoPlugins) { return }

        if ($ctx.WillReboot) {
            Write-MaintLog '  rebooting, so plugins are left down for the boot task to restore'
            return
        }

        $timeout = [int](Get-MaintSetting 'plugins.hookTimeoutSeconds' 300)
        $results = @(Invoke-MaintPluginHook -Name 'afterMaintenance' -TimeoutSeconds $timeout `
                        -Arguments @{ mode = $ctx.Mode; whatIf = $ctx.WhatIf })

        if (-not $results.Count) { return }

        $rows = New-Object System.Collections.Generic.List[object]
        foreach ($r in $results) {
            $message = if ($r.Ok) { Get-ConfigValue $r.Value 'message' 'ok' } else { $r.Error }
            $rows.Add([pscustomobject]@{
                Plugin  = $r.Plugin
                Result  = if ($r.Ok) { 'ok' } else { 'FAILED' }
                Message = $message
            })
            Write-MaintLog "  $($r.Plugin): $message" $(if ($r.Ok) { 'OK' } else { 'WARN' })

            if (-not $r.Ok) {
                Add-MaintFinding -Title "Plugin '$($r.Plugin)' did not restart cleanly" `
                    -Detail "$($r.Error). Whatever it stopped for maintenance may still be down." `
                    -Severity 'Warning' -Source 'plugins-after'
            }
        }

        Add-MaintSection -Title 'Plugins: after maintenance' -Body $rows.ToArray()
    }
}
