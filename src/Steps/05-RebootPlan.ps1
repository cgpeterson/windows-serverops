<#
    Decide, up front, whether this run ends in a reboot.

    Runs first because later steps need the answer, not just the outcome: the updates step
    words its finding differently when the reboot that would apply them is not coming, and
    the memory diagnostic can only be queued against a reboot that is actually going to
    happen. Deciding once, early, is what keeps those consistent.

    The old version asked whether players were online, which required the maintenance suite
    to know what a player was. It no longer does - it asks the plugins, and whoever cares
    answers.
#>

@{
    Key      = 'rebootplan'
    Title    = 'Reboot decision'
    DeepOnly = $false

    Action = {
        param($ctx)

        $blocked = $null

        if ($ctx.NoReboot) {
            $blocked = 'the -NoReboot switch was passed'
        } elseif (-not (Get-MaintSetting 'reboot.enabled' $true)) {
            $blocked = 'reboot is disabled in maintenance.json'
        } elseif (-not (Get-MaintSetting 'reboot.force' $false) -and -not $ctx.NoPlugins) {
            $blocked = Test-MaintRebootBlocked
        }

        # Uptime floor last: a machine that just came up has nothing to gain from another
        # restart, and a reboot loop is worse than a postponed one.
        if (-not $blocked) {
            $minUp = [double](Get-MaintSetting 'reboot.minUptimeHoursBeforeReboot' 6)
            $up    = Get-MaintUptime
            if ($null -ne $up -and $up.TotalHours -lt $minUp) {
                $blocked = 'the machine has only been up {0:N1}h (minimum {1}h)' -f $up.TotalHours, $minUp
            }
        }

        $ctx.WillReboot      = ($null -eq $blocked)
        $ctx.RebootBlockedBy = $blocked

        if ($ctx.WillReboot) {
            Write-MaintLog 'Plan: reboot at the end of this run.' 'INFO'
        } else {
            Write-MaintLog "Plan: no reboot ($blocked)." 'INFO'

            if (Get-MaintPendingReboot) {
                Add-MaintFinding -Title 'Reboot pending but skipped' `
                    -Detail "Windows needs a restart to finish applying earlier changes, but this run skipped it because $blocked." `
                    -Severity 'Warning' -Source 'rebootplan'
            }
        }
    }
}
