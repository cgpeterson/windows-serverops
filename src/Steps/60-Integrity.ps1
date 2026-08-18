<#
    DISM RestoreHealth followed by SFC.

    That order is not arbitrary. SFC repairs system files from the component store, so if
    the store itself is damaged SFC has nothing sound to repair from and reports failures
    it cannot fix. DISM repairs the store first; running them the other way round is the
    usual reason "SFC could not fix it" gets misread as a dying disk.

    Repeated corruption across runs, though, genuinely is a storage symptom rather than a
    Windows one - which is why the finding says so.
#>

@{
    Key      = 'integrity'
    Title    = 'System file integrity (DISM + SFC)'
    DeepOnly = $true

    Action = {
        param($ctx)

        if (-not (Test-MaintChangeAllowed $ctx 'run DISM RestoreHealth and SFC against the component store')) { return }

        $heartbeat = [int](Get-MaintSetting 'logging.heartbeatSeconds' 60)
        $limit     = [int](Get-MaintSetting 'health.integrityTimeoutMinutes' 90)

        Write-MaintLog '  DISM /RestoreHealth'
        $dism = "$(Invoke-MaintLongOperation -Label 'DISM RestoreHealth' -TimeoutMinutes $limit -HeartbeatSeconds $heartbeat -Action {
            & dism.exe /Online /Cleanup-Image /RestoreHealth 2>&1 | Out-String
        })"

        if ($dism -match 'The restore operation completed successfully|The operation completed successfully') {
            Write-MaintLog '  DISM reports the component store is healthy' 'OK'
        } else {
            Write-MaintLog '  DISM did not report clean success' 'WARN'
            Add-MaintFinding -Title 'DISM RestoreHealth did not report success' `
                -Detail 'Check the deep maintenance log, and DISM''s own log under %SystemRoot%\Logs\DISM\dism.log.' `
                -Severity 'Warning' -Source 'integrity'
        }

        Write-MaintLog '  SFC /scannow'
        $sfc = "$(Invoke-MaintLongOperation -Label 'SFC scannow' -TimeoutMinutes $limit -HeartbeatSeconds $heartbeat -Action {
            & sfc.exe /scannow 2>&1 | Out-String
        })"

        if ($sfc -match 'did not find any integrity violations') {
            Write-MaintLog '  SFC found no integrity violations' 'OK'
        } elseif ($sfc -match 'successfully repaired') {
            Add-MaintFinding -Title 'SFC repaired corrupted system files' `
                -Detail 'Files were found damaged and repaired. Worth noting if it recurs: on an aging drive, repeated corruption is a storage symptom rather than a Windows one.' `
                -Severity 'Warning' -Source 'integrity'
        } elseif ($sfc -match 'unable to fix') {
            Add-MaintFinding -Title 'SFC found corruption it could not repair' `
                -Detail 'See the CBS log under %SystemRoot%\Logs\CBS\CBS.log for the specific files.' `
                -Severity 'Critical' -Source 'integrity'
        }
    }
}
