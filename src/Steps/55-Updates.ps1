<#
    Windows Update.

    Driver updates are excluded here by default and handled by the drivers step, which
    reports them without installing. Software updates through this path are the safe
    ones; a driver arriving the same way can take the machine off the network or stop it
    booting, and there is nobody watching at 02:00.
#>

@{
    Key      = 'updates'
    Title    = 'Windows Update'
    DeepOnly = $false

    Action = {
        param($ctx)

        $mode           = Get-MaintSetting 'windowsUpdate.mode' 'install'
        $excludeDrivers = Get-MaintSetting 'windowsUpdate.excludeDriverUpdates' $true
        $rows           = New-Object System.Collections.Generic.List[object]

        try {
            $session  = New-Object -ComObject Microsoft.Update.Session
            $searcher = $session.CreateUpdateSearcher()
            Write-MaintLog '  searching for updates'
            $result = $searcher.Search('IsInstalled=0 AND IsHidden=0')

            if ($result.Updates.Count -eq 0) {
                Write-MaintLog '  no updates available' 'OK'
                Add-MaintSection -Title 'Windows Update' -Body 'No updates available.'
                return
            }

            $toInstall = New-Object -ComObject Microsoft.Update.UpdateColl
            foreach ($u in $result.Updates) {
                $isDriver = ($u.Type -eq 2)
                $skip     = $excludeDrivers -and $isDriver

                $rows.Add([pscustomobject]@{
                    Title  = $u.Title
                    Type   = if ($isDriver) { 'Driver' } else { 'Software' }
                    Size   = Format-MaintSize ([double]$u.MaxDownloadSize)
                    Action = if ($skip) { 'skipped (driver)' }
                             elseif ($mode -eq 'install') { 'install' }
                             else { 'reported only' }
                })

                if (-not $skip -and $mode -eq 'install') {
                    if ($u.EulaAccepted -eq $false) { try { $u.AcceptEula() } catch { } }
                    [void]$toInstall.Add($u)
                }
            }

            Write-MaintLog "  $($result.Updates.Count) update(s) found, $($toInstall.Count) to install"

            if ($mode -eq 'install' -and $toInstall.Count -gt 0) {
                if (Test-MaintChangeAllowed $ctx "download and install $($toInstall.Count) update(s)") {
                    $downloader = $session.CreateUpdateDownloader()
                    $downloader.Updates = $toInstall
                    Write-MaintLog '  downloading'
                    $dl = $downloader.Download()
                    Write-MaintLog "  download result code $($dl.ResultCode)"

                    $installer = $session.CreateUpdateInstaller()
                    $installer.Updates = $toInstall
                    Write-MaintLog '  installing'
                    $ir = $installer.Install()
                    Write-MaintLog "  install result code $($ir.ResultCode), reboot required: $($ir.RebootRequired)" 'OK'

                    $ctx.UpdatesInstalled = $toInstall.Count

                    if ($ir.RebootRequired) {
                        $ctx.UpdatesNeedReboot = $true
                        if (-not $ctx.WillReboot) {
                            Add-MaintFinding -Title 'Updates installed but need a reboot' `
                                -Detail "This run is not rebooting ($($ctx.RebootBlockedBy)). The updates finish applying at the next restart." `
                                -Severity 'Warning' -Source 'updates'
                        }
                    }
                }
            } elseif ($mode -ne 'install') {
                Add-MaintFinding -Title "$($result.Updates.Count) update(s) available" `
                    -Detail 'windowsUpdate.mode is not "install", so nothing was applied.' `
                    -Severity 'Info' -Source 'updates'
            }
        } catch {
            Write-MaintLog "  Windows Update check failed: $($_.Exception.Message)" 'WARN'
            Add-MaintFinding -Title 'Windows Update check failed' -Detail $_.Exception.Message `
                -Severity 'Warning' -Source 'updates'
        }

        if ($rows.Count) { Add-MaintSection -Title 'Windows Update' -Body $rows.ToArray() }
    }
}
