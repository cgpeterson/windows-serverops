<#
    Report.psm1

    Renders accumulated sections and findings to a self-contained HTML run report.

    Extracted from MaintenanceCore.psm1. Two changes:

      - it reads findings and sections through Findings.psm1 rather than off module
        state it happened to share, so the reporter no longer has to live in the same
        file as the thing collecting them.
      - it takes the run start time as a parameter instead of reading a variable set by
        whichever module happened to initialise the log.
#>

# No Set-StrictMode: report bodies are arbitrary objects probed for optional properties.

function ConvertTo-MaintHtmlText {
    <#
    .SYNOPSIS
        HTML-escapes a string without depending on System.Web, which is not reliably
        present outside Windows PowerShell 5.1.
    #>
    param([Parameter(ValueFromPipeline)][AllowNull()][string]$Text)
    if ($null -eq $Text) { return '' }
    $t = $Text -replace '&', '&amp;'
    $t = $t -replace '<', '&lt;'
    $t = $t -replace '>', '&gt;'
    $t = $t -replace '"', '&quot;'
    $t = $t -replace "'", '&#39;'
    return $t
}

function ConvertTo-MaintHtml {
    param($Body)

    if ($null -eq $Body) { return '<p class="muted">No data.</p>' }

    if ($Body -is [string]) {
        return '<pre>' + (ConvertTo-MaintHtmlText $Body) + '</pre>'
    }

    # NOT @($Body). PowerShell's array subexpression routes a generic collection through
    # the non-generic ICollection.CopyTo, which throws "Argument types do not match" on a
    # List[object] no matter what it holds. Callers legitimately build sections with a
    # List, so enumerate by hand and never trip over the container type.
    $items = @()
    if ($Body -is [System.Collections.IEnumerable] -and $Body -isnot [string]) {
        foreach ($x in $Body) { $items += , $x }
    } else {
        $items = , $Body
    }

    if ($items.Count -eq 0) { return '<p class="muted">Nothing to report.</p>' }

    if ($items[0] -is [string]) {
        $enc = $items | ForEach-Object { ConvertTo-MaintHtmlText $_ }
        return '<pre>' + ($enc -join "`n") + '</pre>'
    }

    # Object array -> table
    $props = $items[0].PSObject.Properties.Name
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<table><thead><tr>')
    foreach ($p in $props) {
        [void]$sb.Append('<th>' + (ConvertTo-MaintHtmlText $p) + '</th>')
    }
    [void]$sb.Append('</tr></thead><tbody>')
    foreach ($row in $items) {
        [void]$sb.Append('<tr>')
        foreach ($p in $props) {
            $v = $row.$p
            if ($null -eq $v) { $v = '' }
            [void]$sb.Append('<td>' + (ConvertTo-MaintHtmlText ([string]$v)) + '</td>')
        }
        [void]$sb.Append('</tr>')
    }
    [void]$sb.Append('</tbody></table>')
    return $sb.ToString()
}

function Save-MaintReport {
    <#
    .SYNOPSIS
        Renders the accumulated sections and findings to a self-contained HTML file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Title = 'Maintenance Report',

        # Render something other than the current run. Used by the trend view, which is
        # a report over history rather than over what just happened.
        #
        # These exist so that rendering a second report does not require swapping module
        # state out and back. That is what the history report used to do, and a renderer
        # that mutates the collector it reads from is one early return away from leaving
        # the run's real findings replaced by an empty list.
        $Sections,
        $Findings,
        [string]$Mode,
        [Nullable[double]]$FreedBytes
    )

    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    if ($null -eq $Sections)   { $Sections   = Get-MaintSections }
    if ($null -eq $Findings)   { $Findings   = Get-MaintFindings }
    if (-not $Mode)            { $Mode       = Get-MaintRunMode }
    if ($null -eq $FreedBytes) { $FreedBytes = Get-MaintFreed }

    $duration = (Get-Date) - (Get-MaintStartTime)
    $crit = @($Findings | Where-Object { $_.Severity -eq 'Critical' }).Count
    $warn = @($Findings | Where-Object { $_.Severity -eq 'Warning' }).Count

    $status = 'All clear'
    $statusClass = 'ok'
    if ($warn -gt 0) { $status = "$warn warning$(if($warn -ne 1){'s'})"; $statusClass = 'warn' }
    if ($crit -gt 0) { $status = "$crit critical, $warn warning$(if($warn -ne 1){'s'})"; $statusClass = 'crit' }

    $css = @'
:root{color-scheme:light dark}
*{box-sizing:border-box}
body{font:14px/1.55 -apple-system,Segoe UI,Roboto,sans-serif;margin:0;padding:32px;
     background:#f6f7f9;color:#16181d}
.wrap{max-width:1100px;margin:0 auto}
h1{font-size:22px;margin:0 0 4px}
h2{font-size:15px;margin:32px 0 10px;padding-bottom:6px;border-bottom:1px solid #dfe2e8;
   text-transform:uppercase;letter-spacing:.06em;color:#5b6270}
.meta{color:#6b7280;font-size:13px;margin-bottom:22px}
.badge{display:inline-block;padding:3px 11px;border-radius:99px;font-weight:600;font-size:12px}
.badge.ok{background:#dcf5e4;color:#186a3b}
.badge.warn{background:#fdf0d5;color:#8a5a00}
.badge.crit{background:#fde0e0;color:#94202a}
.card{background:#fff;border:1px solid #e3e6eb;border-radius:10px;padding:16px 18px;margin-bottom:14px}
.find{border-left:4px solid #d9a441;padding:11px 15px;margin-bottom:9px;background:#fff;
      border-radius:0 8px 8px 0;border-top:1px solid #e3e6eb;border-right:1px solid #e3e6eb;
      border-bottom:1px solid #e3e6eb}
.find.Critical{border-left-color:#c0392b}
.find.Info{border-left-color:#5b8def}
.find b{display:block;margin-bottom:2px}
.find span{color:#5b6270;font-size:13px}
table{border-collapse:collapse;width:100%;font-size:13px}
th{text-align:left;background:#f0f2f5;padding:7px 10px;font-weight:600;border-bottom:1px solid #dfe2e8}
td{padding:6px 10px;border-bottom:1px solid #eef0f3;vertical-align:top}
tr:last-child td{border-bottom:none}
pre{background:#f0f2f5;padding:12px 14px;border-radius:8px;overflow-x:auto;font-size:12.5px;
    margin:0;white-space:pre-wrap;word-break:break-word}
.muted{color:#8b919c;font-style:italic}
.note{color:#6b7280;font-size:12.5px;margin:0 0 9px}
.tiles{display:flex;gap:12px;flex-wrap:wrap;margin-bottom:8px}
.tile{background:#fff;border:1px solid #e3e6eb;border-radius:10px;padding:13px 17px;min-width:150px}
.tile .k{color:#6b7280;font-size:11.5px;text-transform:uppercase;letter-spacing:.05em}
.tile .v{font-size:19px;font-weight:600;margin-top:3px}
@media(prefers-color-scheme:dark){
 body{background:#111318;color:#e6e8ec}
 .card,.find,.tile{background:#1a1d24;border-color:#2a2f39}
 h2{border-color:#2a2f39;color:#9aa3b2}
 th{background:#20242c;border-color:#2a2f39}
 td{border-color:#232830}
 pre{background:#20242c}
 .badge.ok{background:#12381f;color:#7ee2a2}
 .badge.warn{background:#3a2c0d;color:#f0c674}
 .badge.crit{background:#3d1518;color:#f28b8b}
}
'@

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<!doctype html><html><head><meta charset="utf-8">')
    [void]$sb.AppendLine("<title>$(ConvertTo-MaintHtmlText $Title)</title>")
    [void]$sb.AppendLine("<style>$css</style></head><body><div class=""wrap"">")
    [void]$sb.AppendLine("<h1>$(ConvertTo-MaintHtmlText $Title)</h1>")
    [void]$sb.AppendLine("<div class=""meta"">$env:COMPUTERNAME &middot; $Mode run &middot; $(Get-Date -Format 'dddd, MMMM d yyyy, HH:mm') &middot; took $([math]::Round($duration.TotalMinutes,1)) min &middot; <span class=""badge $statusClass"">$status</span></div>")

    # Tiles
    [void]$sb.AppendLine('<div class="tiles">')
    [void]$sb.AppendLine("<div class=""tile""><div class=""k"">Space reclaimed</div><div class=""v"">$(Format-MaintSize $FreedBytes)</div></div>")
    # Decorative tiles only. Never let them take the whole report down with them - the
    # report is the deliverable, the tiles are garnish.
    try {
        foreach ($d in (Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue)) {
            $pct = 0
            if ($d.Size -gt 0) { $pct = [math]::Round(100 * $d.FreeSpace / $d.Size) }
            [void]$sb.AppendLine("<div class=""tile""><div class=""k"">$($d.DeviceID) free</div><div class=""v"">$(Format-MaintSize ([double]$d.FreeSpace)) <span style=""font-size:13px;color:#6b7280"">($pct%)</span></div></div>")
        }
    } catch { }
    [void]$sb.AppendLine('</div>')

    # Findings
    if ($Findings.Count -gt 0) {
        [void]$sb.AppendLine('<h2>Needs your attention</h2>')
        foreach ($f in ($Findings | Sort-Object @{E={switch($_.Severity){'Critical'{0}'Warning'{1}default{2}}}})) {
            [void]$sb.AppendLine("<div class=""find $($f.Severity)""><b>$(ConvertTo-MaintHtmlText $f.Title)</b><span>$(ConvertTo-MaintHtmlText $f.Detail)</span></div>")
        }
    } else {
        [void]$sb.AppendLine('<h2>Needs your attention</h2><div class="card"><span class="muted">Nothing flagged this run.</span></div>')
    }

    foreach ($sec in $Sections) {
        [void]$sb.AppendLine("<h2>$(ConvertTo-MaintHtmlText $sec.Title)</h2>")
        [void]$sb.AppendLine('<div class="card">')
        if ($sec.Note) {
            [void]$sb.AppendLine("<p class=""note"">$(ConvertTo-MaintHtmlText $sec.Note)</p>")
        }
        [void]$sb.AppendLine((ConvertTo-MaintHtml $sec.Body))
        [void]$sb.AppendLine('</div>')
    }

    [void]$sb.AppendLine('</div></body></html>')

    Set-Content -LiteralPath $Path -Value $sb.ToString() -Encoding UTF8 -WhatIf:$false
    Write-MaintLog "Report written to $Path" 'OK'
    return $Path
}

# ----------------------------------------------------------------------------- history


Export-ModuleMember -Function ConvertTo-MaintHtml, ConvertTo-MaintHtmlText, Save-MaintReport
