<#
    Defender, firewall, and what has changed about who can do what.
#>

@{
    Id    = 'security'
    Title = 'Security'

    Build = {
        param($ctx)

        $tiles = New-Object System.Collections.Generic.List[object]
        $cards = New-Object System.Collections.Generic.List[object]

        try {
            $mp = Get-MpComputerStatus -ErrorAction Stop
            $tiles.Add(@{
                Label    = 'Real-time protection'
                Value    = $(if ($mp.RealTimeProtectionEnabled) { 'on' } else { 'OFF' })
                Severity = $(if ($mp.RealTimeProtectionEnabled) { 'good' } else { 'critical' })
            })
            $tiles.Add(@{
                Label    = 'Signatures'
                Value    = '{0} day(s) old' -f $mp.AntivirusSignatureAge
                Severity = $(if ($mp.AntivirusSignatureAge -gt 3) { 'warning' } else { 'good' })
            })
            if ($mp.QuickScanEndTime) {
                $tiles.Add(@{ Label = 'Last quick scan'; Value = ([datetime]$mp.QuickScanEndTime).ToString('MMM d HH:mm') })
            }
            $tiles.Add(@{
                Label    = 'Tamper protection'
                Value    = $(if ($mp.IsTamperProtected) { 'on' } else { 'off' })
                Severity = $(if ($mp.IsTamperProtected) { 'good' } else { 'warning' })
            })
        } catch {
            $tiles.Add(@{ Label = 'Defender'; Value = 'unavailable'; Severity = 'warning' })
        }

        try {
            $off = @(Get-NetFirewallProfile -ErrorAction Stop | Where-Object { -not $_.Enabled })
            $tiles.Add(@{
                Label    = 'Firewall'
                Value    = $(if ($off.Count) { '{0} profile(s) off' -f $off.Count } else { 'all profiles on' })
                Severity = $(if ($off.Count) { 'critical' } else { 'good' })
            })
        } catch { }

        # The drift baseline is the high-signal part: a new local administrator or a new
        # Defender exclusion is among the most reliable indicators that something is
        # wrong, and neither shows up in any health check.
        $baseline = Get-ConfigValue (Get-MaintState) 'baseline'
        if ($baseline) {
            foreach ($pair in @(
                @{ Key = 'admins';     Label = 'Local administrators' }
                @{ Key = 'exclusions'; Label = 'Defender exclusions' }
                @{ Key = 'ports';      Label = 'Listening ports' }
            )) {
                $items = @(Get-ConfigValue $baseline $pair.Key @())
                $tiles.Add(@{ Label = $pair.Label; Value = $items.Count })
            }
        }

        # Anything the last run flagged from a security step, restated here so the
        # security picture is complete in one place.
        if ($ctx.LastRun) {
            $sources = @('antivirus', 'threats', 'firewall', 'logons', 'drift')
            foreach ($f in @($ctx.LastRun.findings | Where-Object { $sources -contains $_.Source })) {
                $cards.Add(@{
                    Severity = "$($f.Severity)".ToLower()
                    Title    = $f.Title
                    Detail   = $f.Detail
                    Command  = $f.Command
                })
            }
        }

        return @{
            Status = 'ok'
            Tiles  = $tiles.ToArray()
            Cards  = $cards.ToArray()
        }
    }
}
