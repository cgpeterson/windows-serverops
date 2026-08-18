<#
    Regenerate the debloat candidate list.

    Refreshed whenever the list is older than debloat.staleAfterDays on ANY run, not only
    on deep runs. That is the fix for a real failure: regenerating fortnightly meant the
    results CSV was mostly "not found - already gone", because it described a machine that
    had since changed. A stale list is worse than no list, because it still reads like
    current advice.

    This only ever writes the list. Nothing here removes anything - Invoke-Debloat.ps1
    applies it, deliberately, by hand.
#>

@{
    Key      = 'debloat'
    Title    = 'Regenerate debloat candidate report'
    DeepOnly = $false

    Action = {
        param($ctx)

        if (-not (Get-MaintSetting 'debloat.enabled' $true)) { return }

        # An empty setting means "the default location", not "a file called nothing".
        $out = Get-MaintSetting 'debloat.reportPath' ''
        if (-not $out) { $out = Get-MaintPath Reports 'debloat-candidates.csv' }

        $staleDays = [int](Get-MaintSetting 'debloat.staleAfterDays' 3)
        $age       = Get-MaintFileAge -Path $out

        if ($null -ne $age -and $age -lt $staleDays -and -not $ctx.IsDeep) {
            Write-MaintLog ('  candidate list is {0:N1} days old (stale after {1}), leaving it' -f $age, $staleDays)
            return
        }

        $policy = Get-MaintSetting 'debloat.policy' 'Balanced'
        if ($policy -notin @('Balanced', 'Aggressive')) {
            Write-MaintLog "  debloat.policy '$policy' is neither Balanced nor Aggressive, using Balanced" 'WARN'
            $policy = 'Balanced'
        }

        $days = [int](Get-MaintSetting 'debloat.unusedAfterDays' 14)

        # Paths a plugin depends on are never proposed for removal. A dedicated server is
        # installed software nobody ever "launches", so every usage heuristic reads it as
        # abandoned - which makes the running configuration the only safe veto.
        $protected = @()
        if (-not $ctx.NoPlugins) {
            $protected = @(Get-MaintPluginProtectedPath)
            foreach ($p in $protected) { $ctx.ProtectedPaths.Add([string]$p) }
            if ($protected.Count) {
                Write-MaintLog "  $($protected.Count) path(s) protected by plugins"
            }
        }

        if (-not (Test-MaintChangeAllowed $ctx "regenerate the debloat candidate list ($policy)")) { return }

        # Under Aggressive these are what rescue software you genuinely use but that
        # leaves no launch record Windows can see - most Store apps, and anything opened
        # by file association rather than from a Start menu tile.
        $alwaysKeep   = @(Get-MaintSetting 'debloat.alwaysKeep'   @())
        $alwaysRemove = @(Get-MaintSetting 'debloat.alwaysRemove' @())

        New-MaintDebloatReport -OutputPath $out -Policy $policy `
            -UnusedAfterDays $days -ProtectedPath $protected `
            -AlwaysKeep $alwaysKeep -AlwaysRemove $alwaysRemove -Quiet

        $reason = if ($null -eq $age) { 'no list existed' } else { '{0:N1} days old' -f $age }
        Write-MaintLog "  debloat candidates written to $out ($reason, policy $policy, $days-day window)" 'OK'

        Add-MaintFinding -Title 'Debloat candidate list refreshed' `
            -Detail "Policy: $policy. Review $out, set Decision to KEEP for anything you want to keep, then apply it deliberately. Nothing is ever removed unattended." `
            -Severity 'Info' -Source 'debloat'
    }
}
