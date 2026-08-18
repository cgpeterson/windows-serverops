<#
    Deep-run cache purges: browsers, thumbnails, Steam, Delivery Optimization.

    Deep-only because these all regenerate. Clearing a browser cache nightly trades disk
    IO and a slow first page load for space that fills straight back up; doing it on the
    deep cadence keeps the benefit and drops most of the cost.

    Steam roots are discovered per volume rather than listed. The previous version
    hardcoded D:\Steam and C:\Steam, which found nothing at all once this machine was
    rebuilt onto a single drive.
#>

@{
    Key      = 'deepcache'
    Title    = 'Deep clean: caches'
    DeepOnly = $true

    Action = {
        param($ctx)

        if (Get-MaintSetting 'cleanup.deepCleanBrowserCaches' $true) {
            $browsers = @(
                "$env:LOCALAPPDATA\Google\Chrome\User Data\Default\Cache"
                "$env:LOCALAPPDATA\Google\Chrome\User Data\Default\Code Cache"
                "$env:LOCALAPPDATA\Microsoft\Edge\User Data\Default\Cache"
                "$env:LOCALAPPDATA\Microsoft\Edge\User Data\Default\Code Cache"
                "$env:LOCALAPPDATA\Mozilla\Firefox\Profiles"
            )
            foreach ($b in $browsers) {
                Clear-MaintPath -Path $b -OlderThanDays 7 -Label "Browser cache $(Split-Path $b -Leaf)" -WhatIf:$ctx.WhatIf | Out-Null
            }
        }

        if (Get-MaintSetting 'cleanup.deepCleanThumbnailCache' $true) {
            Clear-MaintPath -Path "$env:LOCALAPPDATA\Microsoft\Windows\Explorer" -OlderThanDays 30 `
                -Label 'Thumbnail cache' -WhatIf:$ctx.WhatIf | Out-Null
        }

        if (Get-MaintSetting 'cleanup.deepCleanSteamCaches' $true) {
            $roots = New-Object System.Collections.Generic.List[string]
            if (${env:ProgramFiles(x86)}) { $roots.Add((Join-Path ${env:ProgramFiles(x86)} 'Steam')) }
            foreach ($vol in (Get-MaintVolume)) {
                if ($vol.DriveLetter) { $roots.Add((Join-Path "$($vol.DriveLetter):\" 'Steam')) }
            }

            $subs = @('steamapps\downloading', 'steamapps\temp', 'steamapps\shadercache', 'appcache\httpcache')
            foreach ($root in ($roots | Sort-Object -Unique)) {
                foreach ($sub in $subs) {
                    $p = Join-Path $root $sub
                    if (Test-Path -LiteralPath $p) {
                        Clear-MaintPath -Path $p -OlderThanDays 0 -Label "Steam $sub" -WhatIf:$ctx.WhatIf | Out-Null
                    }
                }
            }
        }

        if (Test-MaintChangeAllowed $ctx 'purge the Delivery Optimization cache') {
            try { Delete-DeliveryOptimizationCache -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}
