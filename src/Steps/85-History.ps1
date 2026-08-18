<#
    Compact the rolling history and prune old full reports.

    Deep-only: this is the step that deletes things, and there is no reason to risk it
    nightly for a folder that grows by one HTML file a day.
#>

@{
    Key      = 'history'
    Title    = 'Compact report history'
    DeepOnly = $true

    Action = {
        param($ctx)

        Compress-MaintHistory -HistoryPath (Get-MaintPath History) -ReportDir (Get-MaintPath Reports) `
            -KeepFullReports ([int](Get-MaintSetting 'reports.keepFullReports' 14)) `
            -RollupAfterDays ([int](Get-MaintSetting 'reports.rollupAfterDays' 365)) `
            -WhatIf:$ctx.WhatIf
    }
}
