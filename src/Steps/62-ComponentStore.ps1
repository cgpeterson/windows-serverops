<#
    WinSxS component store cleanup.

    Runs after the integrity step, deliberately: StartComponentCleanup discards the
    superseded component versions that DISM RestoreHealth would otherwise have repaired
    from. Cleaning first and repairing second is how a machine ends up needing its
    installation media.
#>

@{
    Key      = 'componentstore'
    Title    = 'Component store cleanup'
    DeepOnly = $true

    Action = {
        param($ctx)

        if (-not (Get-MaintSetting 'cleanup.deepRunComponentCleanup' $true)) { return }
        if (-not (Test-MaintChangeAllowed $ctx 'run DISM StartComponentCleanup against WinSxS')) { return }

        Invoke-MaintLongOperation -Label 'DISM component cleanup' `
            -TimeoutMinutes ([int](Get-MaintSetting 'health.integrityTimeoutMinutes' 90)) `
            -HeartbeatSeconds ([int](Get-MaintSetting 'logging.heartbeatSeconds' 60)) -Action {
                & dism.exe /Online /Cleanup-Image /StartComponentCleanup 2>&1 | Out-Null
            } | Out-Null
    }
}
