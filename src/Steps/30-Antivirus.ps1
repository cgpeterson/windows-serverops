<#
    Defender status, signature freshness, and the scheduled scan.

    The scan runs through Invoke-MaintLongOperation because a full scan can take hours
    with no output, and silence that long is indistinguishable from a hang.
#>

@{
    Key      = 'antivirus'
    Title    = 'Antivirus status and scan'
    DeepOnly = $false

    Action = {
        param($ctx)

        $rows = New-Object System.Collections.Generic.List[object]

        try {
            $mp = Get-MpComputerStatus -ErrorAction Stop
        } catch {
            Write-MaintLog "  Defender cmdlets unavailable: $($_.Exception.Message)" 'WARN'
            Add-MaintSection -Title 'Antivirus' -Body 'Windows Defender cmdlets are not available on this machine.'
            return
        }

        foreach ($pair in @(
            @{ Check = 'Real-time protection'; Value = $mp.RealTimeProtectionEnabled }
            @{ Check = 'Antivirus enabled';    Value = $mp.AntivirusEnabled }
            @{ Check = 'Signature age (days)'; Value = $mp.AntivirusSignatureAge }
            @{ Check = 'Last quick scan';      Value = $mp.QuickScanEndTime }
            @{ Check = 'Last full scan';       Value = $mp.FullScanEndTime }
            @{ Check = 'Tamper protection';    Value = $mp.IsTamperProtected }
        )) { $rows.Add([pscustomobject]$pair) }

        if (-not $mp.RealTimeProtectionEnabled) {
            Add-MaintFinding -Title 'Real-time protection is OFF' `
                -Detail 'Windows Defender real-time protection is disabled. Turn it back on unless a third-party antivirus has deliberately taken over.' `
                -Severity 'Critical' -Source 'antivirus' `
                -Command 'Set-MpPreference -DisableRealtimeMonitoring $false'
        }
        if ($mp.AntivirusSignatureAge -gt 3) {
            Add-MaintFinding -Title 'Antivirus signatures are stale' `
                -Detail "Definitions are $($mp.AntivirusSignatureAge) days old." `
                -Severity 'Warning' -Source 'antivirus' -Command 'Update-MpSignature'
        }

        Add-MaintSection -Title 'Antivirus' -Body $rows.ToArray()

        if (Test-MaintChangeAllowed $ctx 'update Defender signatures') {
            Update-MpSignature -ErrorAction SilentlyContinue
            Write-MaintLog '  signatures updated'
        }

        # Reports what Defender itself thinks it is doing, so the heartbeat can say the
        # scan really is running rather than only that time is passing.
        $probe = {
            try {
                $st = Get-MpComputerStatus -ErrorAction Stop
                if ($st.ScanInProgress) { 'Defender reports a scan in progress' }
                else { 'Defender no longer reports a scan running' }
            } catch { $null }
        }

        $heartbeat = [int](Get-MaintSetting 'logging.heartbeatSeconds' 60)
        $doFull    = $ctx.IsDeep -and (Get-MaintSetting 'security.runFullScanOnDeep' $true)
        $doQuick   = Get-MaintSetting 'security.runQuickScanDaily' $true

        if ($doFull) {
            if (Test-MaintChangeAllowed $ctx 'run a full antivirus scan') {
                $limit = [int](Get-MaintSetting 'security.fullScanTimeoutMinutes' 240)
                Write-MaintLog "  full scan - this is the long one. Limit $limit min."
                Invoke-MaintLongOperation -Label 'Full antivirus scan' -TimeoutMinutes $limit `
                    -HeartbeatSeconds $heartbeat -StatusProbe $probe -Action {
                        Start-MpScan -ScanType FullScan -ErrorAction Stop
                    } | Out-Null
            }
        } elseif ($doQuick) {
            if (Test-MaintChangeAllowed $ctx 'run a quick antivirus scan') {
                Write-MaintLog '  quick scan'
                Invoke-MaintLongOperation -Label 'Quick antivirus scan' -TimeoutMinutes 60 `
                    -HeartbeatSeconds $heartbeat -StatusProbe $probe -Action {
                        Start-MpScan -ScanType QuickScan -ErrorAction Stop
                    } | Out-Null
            }
        }
    }
}
