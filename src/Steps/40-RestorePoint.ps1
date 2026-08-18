<#
    System restore point, taken before anything is installed.

    Order 40 is deliberate and load-bearing: this runs after backups and before drivers
    and Windows Update. The checkpoint is only worth having if it captures a machine that
    still works, so everything capable of breaking it has to happen downstream.
#>

@{
    Key      = 'restorepoint'
    Title    = 'System restore point'
    DeepOnly = $false

    Action = {
        param($ctx)

        if (-not (Get-MaintSetting 'restorePoint.enabled' $true)) {
            Write-MaintLog '  disabled in config'
            return
        }

        $ctx.RestorePointTaken = New-MaintRestorePoint `
            -Description ('Automated maintenance ({0})' -f $ctx.Mode) `
            -SkipRateLimit:([bool](Get-MaintSetting 'restorePoint.skipRateLimit' $true)) `
            -MinFreeSpaceGB ([double](Get-MaintSetting 'restorePoint.minFreeSpaceGB' 10)) `
            -MaxShadowStorageGB ([double](Get-MaintSetting 'restorePoint.maxShadowStorageGB' 10)) `
            -WhatIf:$ctx.WhatIf
    }
}
