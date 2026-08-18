<#
    Defender threat detections over the last 30 days.

    Kept separate from the antivirus status step because it answers a different question:
    not "is protection on" but "has anything actually been caught". Repeated detections
    of the same item are the interesting case - something is re-introducing it.
#>

@{
    Key      = 'threats'
    Title    = 'Threat history'
    DeepOnly = $false

    Action = {
        param($ctx)

        $days = [int](Get-MaintSetting 'security.threatHistoryDays' 30)
        $rows = New-Object System.Collections.Generic.List[object]

        try {
            $threats = @(Get-MpThreatDetection -ErrorAction Stop |
                         Where-Object { $_.InitialDetectionTime -gt (Get-Date).AddDays(-$days) } |
                         Sort-Object InitialDetectionTime -Descending |
                         Select-Object -First 25)
        } catch {
            Add-MaintSection -Title 'Threat history' -Body 'Defender threat history is unavailable on this machine.'
            return
        }

        foreach ($t in $threats) {
            $name = $t.ThreatID
            try {
                $info = Get-MpThreat -ThreatID $t.ThreatID -ErrorAction SilentlyContinue
                if ($info) { $name = $info.ThreatName }
            } catch { }

            $rows.Add([pscustomobject]@{
                Detected = $t.InitialDetectionTime
                Threat   = $name
                Action   = $t.CleaningActionID
                Status   = $t.ThreatStatusID
                Resource = ($t.Resources -join '; ')
            })
        }

        if ($threats.Count -gt 0) {
            Add-MaintFinding -Title "$($threats.Count) threat detection(s) in the last $days days" `
                -Detail 'Most are handled automatically, but repeated detections of the same item mean something is re-introducing it rather than that it keeps being defeated.' `
                -Severity 'Warning' -Source 'threats'
        }

        Add-MaintSection -Title 'Threat history' `
            -Body $(if ($rows.Count) { $rows.ToArray() } else { "No threat detections in the last $days days." })
    }
}
