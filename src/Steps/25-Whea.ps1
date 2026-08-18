<#
    Machine Check Architecture errors, and the memory diagnostic result.

    Corrected WHEA errors mean the hardware noticed a fault and recovered from it, so
    nothing looked wrong from userland. They are the earliest software-visible sign of
    failing silicon, and a count that climbs run over run often precedes real failure by
    weeks. That is why the trend is reported and not just the instantaneous count.
#>

@{
    Key      = 'whea'
    Title    = 'Hardware error events (WHEA)'
    DeepOnly = $false

    Action = {
        param($ctx)

        $hours = [int](Get-MaintSetting 'health.eventLogLookbackHours' 26)
        $whea  = Get-WheaEvent -LookbackHours $hours

        if (-not $whea.available) {
            Write-MaintLog '  WHEA log unreadable (needs elevation)' 'WARN'
            Add-MaintFinding -Title 'Hardware error log could not be read' `
                -Detail 'The WHEA event log needs an elevated session. The scheduled task runs as SYSTEM and does have access, so this reads clean on a real run. No reading is not the same as no errors.' `
                -Severity 'Info' -Source 'whea'
            return
        }

        $ctx.WheaCorrected = [int]$whea.corrected
        $ctx.WheaFatal     = [int]$whea.fatal
        Write-MaintLog ('  {0} corrected, {1} fatal in the last {2}h' -f $whea.corrected, $whea.fatal, $hours)

        if ($whea.fatal -gt 0) {
            Add-MaintFinding -Title "$($whea.fatal) FATAL hardware error(s) logged" `
                -Detail 'WHEA recorded an uncorrectable hardware error. This is CPU, memory or PCIe level and is not a Windows problem. Treat memory and power delivery as the prime suspects.' `
                -Severity 'Critical' -Source 'whea'
        } elseif ($whea.corrected -gt 0) {
            Add-MaintFinding -Title "$($whea.corrected) corrected hardware error(s) logged" `
                -Detail 'The machine recovered, so nothing looked wrong at the time. Corrected errors are the earliest software-visible sign of failing hardware, and a count that climbs run over run often precedes real failure by weeks. One-off entries are common and not alarming.' `
                -Severity 'Warning' -Source 'whea'
        }

        Add-MaintSection -Title 'Hardware errors (WHEA)' `
            -Body $(if ($whea.events.Count -gt 0) { $whea.events } else { "No WHEA events in the last $hours hours." }) `
            -Note 'Windows Hardware Error Architecture. Corrected entries mean the hardware recovered; the count over time matters more than any single event.'

        $mem = Get-MemoryDiagnosticResult -LookbackDays 45
        if ($mem) {
            $when = $mem.when.ToString('yyyy-MM-dd HH:mm')
            if ($mem.passed) {
                Add-MaintSection -Title 'Memory diagnostic' -Body "Last run $when - no errors detected."
                Write-MaintLog "  memory diagnostic $when : passed" 'OK'
            } else {
                Add-MaintFinding -Title 'Memory diagnostic found errors' `
                    -Detail "Run at $when. Failing RAM corrupts data silently long before it crashes anything. Test the sticks individually to find the bad one." `
                    -Severity 'Critical' -Source 'whea'
                Add-MaintSection -Title 'Memory diagnostic' -Body "Last run $when - ERRORS DETECTED."
            }
        }
    }
}
