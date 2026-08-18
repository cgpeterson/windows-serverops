<#
    Read-only filesystem scan.

    -Scan only, never -OfflineScanAndFix. An offline fix dismounts the volume, and on the
    system drive that means a reboot into chkdsk that can run for hours with the machine
    unreachable. Detecting the problem unattended and repairing it deliberately is the
    right split, so the finding carries the repair command rather than running it.
#>

@{
    Key      = 'chkdsk'
    Title    = 'Read-only filesystem scan'
    DeepOnly = $true

    Action = {
        param($ctx)

        $rows = New-Object System.Collections.Generic.List[object]

        foreach ($vol in (Get-MaintVolume)) {
            if (-not $vol.DriveLetter) { continue }
            $letter = $vol.DriveLetter

            if (-not (Test-MaintChangeAllowed $ctx "scan ${letter}: for filesystem errors")) { continue }

            try {
                $scan = Repair-Volume -DriveLetter $letter -Scan -ErrorAction Stop
                $rows.Add([pscustomobject]@{ Volume = "${letter}:"; Result = $scan })

                if ($scan -ne 'NoErrorsFound') {
                    Add-MaintFinding -Title "Filesystem errors on ${letter}:" `
                        -Detail "Repair-Volume -Scan returned '$scan'. The repair dismounts the volume, so run it during a maintenance window rather than unattended." `
                        -Severity 'Critical' -Source 'chkdsk' `
                        -Command "Repair-Volume -DriveLetter $letter -OfflineScanAndFix"
                }
            } catch {
                $rows.Add([pscustomobject]@{ Volume = "${letter}:"; Result = "scan failed: $($_.Exception.Message)" })
            }
        }

        Add-MaintSection -Title 'Filesystem scan' -Body $rows.ToArray() `
            -Note 'Read-only. Anything found is reported with the repair command rather than repaired unattended, because the repair needs the volume dismounted.'
    }
}
