<#
    Queue the Windows memory diagnostic for the next boot.

    The test runs before Windows loads, so it can only ride along with a reboot the
    machine was already going to perform. Queueing one otherwise would either do nothing
    or ambush the next restart with an extra half hour of downtime nobody scheduled -
    hence the WillReboot check rather than an unconditional queue.

    Ordered last so that nothing after this point can change the reboot decision out from
    under it.
#>

@{
    Key      = 'memtest'
    Title    = 'Queue memory diagnostic for next boot'
    DeepOnly = $true

    Action = {
        param($ctx)

        if (-not (Get-MaintSetting 'memoryDiagnostic.enabled' $true)) {
            Write-MaintLog '  disabled in config'
            return
        }
        if (-not $ctx.WillReboot) {
            Write-MaintLog "  not queued: this run is not rebooting ($($ctx.RebootBlockedBy))"
            return
        }

        $mix = Get-MaintSetting 'memoryDiagnostic.testMix' 'Standard'

        if (Request-MemoryDiagnostic -TestMix $mix -WhatIf:$ctx.WhatIf) {
            Write-MaintLog "  queued ($mix mix, single pass) - runs at the next boot, before Windows loads" 'OK'
            Add-MaintFinding -Title 'Memory diagnostic queued' `
                -Detail "Runs during tonight's restart, before Windows loads. Expect it to add roughly 15-30 minutes on a large memory configuration, during which the machine is unavailable. The result appears in tomorrow's briefing." `
                -Severity 'Info' -Source 'memtest'
        } else {
            Write-MaintLog '  could not queue the memory diagnostic' 'WARN'
        }
    }
}
