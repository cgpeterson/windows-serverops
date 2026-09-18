<#
    Driver inventory, device problems, firmware version, and offered driver updates.

    Driver installs are off by default and that default is deliberate. A bad GPU or
    storage driver installed unattended at 02:00 has nobody there to roll it back, and
    the failure mode is a machine that does not come back up. Reporting what is on offer
    costs nothing and loses nothing.

    Firmware is reported and never touched, for the same reason taken further: a failed
    BIOS flash on an always-on machine with nobody watching is unrecoverable without a
    spare board.

    When installs are on, drivers.hold can still keep named drivers out of them -- a GPU
    driver pinned for a CUDA stack, say (Drivers.psm1). Held updates are listed with
    their reason and never installed.
#>

@{
    Key      = 'drivers'
    Title    = 'Driver inventory and updates'
    DeepOnly = $false

    Action = {
        param($ctx)

        $staleDays  = [int](Get-MaintSetting 'drivers.staleAfterDays' 1095)
        $doInstall  = Get-MaintSetting 'drivers.installFromWindowsUpdate' $false
        $deepOnly   = Get-MaintSetting 'drivers.installOnDeepRunOnly' $true
        $mayInstall = $doInstall -and ($ctx.IsDeep -or -not $deepOnly)

        # ---- devices Windows itself is unhappy about. Catches a failing or half-installed
        # driver long before it turns into a mystery crash.
        try {
            $problem = @(Get-CimInstance Win32_PnPEntity -ErrorAction Stop |
                         Where-Object { $_.ConfigManagerErrorCode -ne 0 -and $_.Present })

            if ($problem.Count -gt 0) {
                $names = ($problem | Select-Object -ExpandProperty Name -First 6) -join '; '
                Add-MaintFinding -Title "$($problem.Count) device(s) reporting a driver problem" `
                    -Detail "$names. These show as yellow warning icons in Device Manager." `
                    -Severity 'Warning' -Source 'drivers' -Command 'devmgmt.msc'
            }

            Add-MaintSection -Title 'Devices with driver problems' -Body $(
                if ($problem.Count -gt 0) {
                    $problem | Select-Object @{n='Device';e={$_.Name}},
                                             @{n='Error code';e={$_.ConfigManagerErrorCode}},
                                             @{n='Status';e={$_.Status}}
                } else { 'No devices are reporting driver problems.' })
        } catch {
            Write-MaintLog '  device status unavailable' 'WARN'
        }

        # ---- versions and ages for the classes that actually matter
        $watch = @('DISPLAY', 'SCSIAdapter', 'HDC', 'Net', 'System', 'USB')
        $rows  = New-Object System.Collections.Generic.List[object]

        try {
            $drivers = @(Get-CimInstance Win32_PnPSignedDriver -ErrorAction Stop |
                         Where-Object { $_.DeviceClass -and ($watch -contains $_.DeviceClass) -and $_.DriverVersion })

            foreach ($d in ($drivers | Sort-Object DeviceName -Unique)) {
                $age = ''
                $dateStr = ''
                if ($d.DriverDate) {
                    try {
                        $dt = [Management.ManagementDateTimeConverter]::ToDateTime($d.DriverDate)
                        $dateStr = $dt.ToString('yyyy-MM-dd')
                        $age = [int]((Get-Date) - $dt).TotalDays
                    } catch { }
                }
                $rows.Add([pscustomobject]@{
                    Class      = $d.DeviceClass
                    Device     = $d.DeviceName
                    Provider   = $d.DriverProviderName
                    Version    = $d.DriverVersion
                    Date       = $dateStr
                    'Age days' = $age
                })
            }

            $stale = @($rows | Where-Object {
                $_.'Age days' -ne '' -and [int]$_.'Age days' -gt $staleDays -and
                $_.Class -in @('DISPLAY', 'Net', 'SCSIAdapter', 'HDC')
            })
            if ($stale.Count -gt 0) {
                Add-MaintFinding -Title "$($stale.Count) graphics/storage/network driver(s) older than $([int]($staleDays / 365)) year(s)" `
                    -Detail (($stale | Select-Object -First 4 | ForEach-Object { "$($_.Device) $($_.Version) ($($_.Date))" }) -join '; ') `
                    -Severity 'Info' -Source 'drivers'
            }
        } catch {
            Write-MaintLog '  driver inventory unavailable' 'WARN'
        }

        Add-MaintSection -Title 'Driver inventory' -Body $rows.ToArray() `
            -Note 'Graphics, storage, network, chipset and USB only. An old driver is not by itself a problem; it matters when it is a storage or GPU driver on hardware showing other symptoms. A Microsoft inbox driver in place of the vendor''s is usually the right choice, not a gap.'

        # ---- firmware: reported, never touched
        if (Get-MaintSetting 'drivers.reportBios' $true) {
            try {
                $bios = Get-CimInstance Win32_BIOS -ErrorAction Stop
                $bd = ''
                try { $bd = ([Management.ManagementDateTimeConverter]::ToDateTime($bios.ReleaseDate)).ToString('yyyy-MM-dd') } catch { }

                Add-MaintSection -Title 'Firmware' -Body @(
                    [pscustomobject]@{ Item = 'BIOS version'; Value = $bios.SMBIOSBIOSVersion }
                    [pscustomobject]@{ Item = 'Manufacturer'; Value = $bios.Manufacturer }
                    [pscustomobject]@{ Item = 'Release date'; Value = $bd }
                ) -Note 'BIOS and firmware updates are never automated here, and should not be. A failed flash on an always-on machine with nobody watching is unrecoverable without a spare board. Check the vendor page by hand if a specific fix applies to you.'
            } catch { }
        }

        # ---- driver updates offered by Windows Update
        try {
            $session  = New-Object -ComObject Microsoft.Update.Session
            $searcher = $session.CreateUpdateSearcher()
            $result   = $searcher.Search("IsInstalled=0 AND IsHidden=0 AND Type='Driver'")

            if ($result.Updates.Count -eq 0) {
                Write-MaintLog '  no driver updates offered'
                return
            }

            $offered = New-Object System.Collections.Generic.List[object]
            $coll    = New-Object -ComObject Microsoft.Update.UpdateColl
            $rules   = @(Get-MaintDriverHold)
            $held    = New-Object System.Collections.Generic.List[string]

            foreach ($u in $result.Updates) {
                # A held driver is still listed, with why: a hold nobody can see is a driver
                # that silently never updates.
                $reason = Test-MaintDriverHeld -Update $u -Rules $rules
                if ($reason) { $held.Add("$($u.Title) ($reason)") }
                $offered.Add([pscustomobject]@{
                    Driver = $u.Title
                    Size   = Format-MaintSize ([double]$u.MaxDownloadSize)
                    Action = if ($reason) { "held: $reason" } elseif ($mayInstall) { 'install' } else { 'reported only' }
                })
                if ($mayInstall -and -not $reason) {
                    if ($u.EulaAccepted -eq $false) { try { $u.AcceptEula() } catch { } }
                    [void]$coll.Add($u)
                }
            }
            Add-MaintSection -Title 'Driver updates available' -Body $offered.ToArray()

            if ($held.Count) {
                Add-MaintFinding -Title "$($held.Count) driver update(s) held back by drivers.hold" `
                    -Detail ((@($held) | Select-Object -First 4) -join '; ') `
                    -Severity 'Info' -Source 'drivers'
            }

            if ($mayInstall -and $coll.Count -eq 0) {
                # Everything on offer was held: the finding above already says so.
            } elseif ($mayInstall) {
                if (Test-MaintChangeAllowed $ctx "download and install $($coll.Count) driver update(s)") {
                    $dl = $session.CreateUpdateDownloader(); $dl.Updates = $coll; $dl.Download() | Out-Null
                    $inst = $session.CreateUpdateInstaller(); $inst.Updates = $coll
                    $ir = $inst.Install()

                    Write-MaintLog "  driver install result code $($ir.ResultCode), reboot required: $($ir.RebootRequired)" 'OK'
                    Add-MaintFinding -Title "$($coll.Count) driver update(s) installed" `
                        -Detail 'If anything misbehaves after tonight, Device Manager can roll an individual driver back, and this run took a restore point first.' `
                        -Severity 'Info' -Source 'drivers'
                }
            } else {
                Add-MaintFinding -Title "$($result.Updates.Count) driver update(s) available, not installed" `
                    -Detail 'Driver installs are off by default: a bad GPU or storage driver on a headless machine at 2am has nobody to roll it back. Review the Driver updates section and install deliberately, or set drivers.installFromWindowsUpdate to true.' `
                    -Severity 'Info' -Source 'drivers'
            }
        } catch {
            Write-MaintLog "  driver update check failed: $($_.Exception.Message)" 'WARN'
        }
    }
}
