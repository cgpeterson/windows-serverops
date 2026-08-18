<#
.SYNOPSIS
    Renders the morning briefing from whatever panels are installed.

.DESCRIPTION
    The renderer walks the panel descriptors and knows nothing about what any of them
    contain. There is no panel name, metric name, drive letter, sensor name or service
    name anywhere in this file - if one appears here, the design has been broken.

    Charts are inline SVG built here rather than a charting library: it keeps the
    briefing a single self-contained file that opens from a scheduled task with no
    network, and it is far less code than wiring up a dependency.

.PARAMETER Root
    Install root. Defaults to the parent of this script's directory.
#>

[CmdletBinding()]
param(
    [string]$Root,
    [switch]$NoPlugins,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'

# No Set-StrictMode: panel bodies execute in this scope, and they read history records
# deserialised from JSON where older records legitimately lack newer keys. Strict mode
# turns every such absence into a terminating error, which would make the briefing fail
# hardest on exactly the machines with the longest history.

if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }

foreach ($m in @('Paths', 'Config', 'Logging', 'Findings', 'Util', 'System',
                 'Telemetry', 'Report', 'History', 'Plugins', 'Panels')) {
    Import-Module (Join-Path $Root "src\Modules\$m.psm1") -Force -DisableNameChecking
}

$null = Initialize-MaintPaths -Root $Root
Initialize-MaintConfig -DefaultsPath (Get-MaintPath Config 'maintenance.json') `
                       -LocalPath   (Get-MaintPath Profile 'maintenance.local.json') | Out-Null
Initialize-MaintState -Path (Get-MaintPath State) | Out-Null

if (-not $OutputPath) { $OutputPath = Get-MaintPath Reports 'briefing.html' }

# ------------------------------------------------------------------------- helpers

function ConvertTo-Html {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return [System.Net.WebUtility]::HtmlEncode([string]$Text)
}

function Get-Field {
    <#
    .SYNOPSIS
        Reads a key from either a hashtable or an object, or returns the default.

    .DESCRIPTION
        Panels are written as hashtables; anything that has been through ConvertTo-Json
        and back - a plugin's output, for instance - arrives as a PSCustomObject. The
        renderer should not care which it is handed.
    #>
    param($Item, [string]$Name, $Default = $null)
    if ($null -eq $Item) { return $Default }
    if ($Item -is [System.Collections.IDictionary]) {
        if ($Item.Contains($Name)) { return $Item[$Name] }
        return $Default
    }
    $p = $Item.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $Default
}

function Get-SeverityClass {
    param($Value)
    switch ("$Value".ToLower()) {
        'critical' { 'critical' }
        'serious'  { 'serious' }
        'warning'  { 'warning' }
        'good'     { 'good' }
        'ok'       { 'good' }
        'info'     { 'info' }
        default    { 'neutral' }
    }
}

function New-SvgLineChart {
    <#
    .SYNOPSIS
        One inline SVG line chart from a chart descriptor.

    .DESCRIPTION
        Points carry an ISO timestamp on x, so the horizontal axis is real elapsed time
        rather than sample index. Runs are not evenly spaced - a machine that was off for
        a week leaves a gap - and drawing them evenly spaced would flatten exactly the
        discontinuity worth seeing.
    #>
    param($Chart)

    $series = @(Get-Field $Chart 'Series' @())
    if (-not $series.Count) { return '' }

    $w = 720; $h = 200
    $padL = 48; $padR = 16; $padT = 16; $padB = 28

    $xs = New-Object System.Collections.Generic.List[double]
    $ys = New-Object System.Collections.Generic.List[double]

    $parsed = New-Object System.Collections.Generic.List[object]
    foreach ($s in $series) {
        $pts = New-Object System.Collections.Generic.List[object]
        foreach ($p in @(Get-Field $s 'Points' @())) {
            $rawX = Get-Field $p 'x'
            $rawY = Get-Field $p 'y'
            if ($null -eq $rawY) { continue }
            $t = $null
            try { $t = [datetime]::Parse($rawX) } catch { continue }
            $tick = [double]$t.Ticks
            $val  = [double]$rawY
            $xs.Add($tick); $ys.Add($val)
            $pts.Add(@{ t = $tick; v = $val; when = $t })
        }
        if ($pts.Count) { $parsed.Add(@{ Name = (Get-Field $s 'Name' ''); Points = $pts }) }
    }
    if (-not $parsed.Count -or $xs.Count -lt 2) { return '' }

    $minX = ($xs | Measure-Object -Minimum).Minimum
    $maxX = ($xs | Measure-Object -Maximum).Maximum
    $minY = ($ys | Measure-Object -Minimum).Minimum
    $maxY = ($ys | Measure-Object -Maximum).Maximum

    # A flat line should sit in the middle of the plot rather than divide by zero or hug
    # an edge, so give a zero-height range some artificial room.
    if ($maxY -eq $minY) { $minY = $minY - 1; $maxY = $maxY + 1 }
    if ($maxX -eq $minX) { $maxX = $minX + 1 }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("<figure class='chart'>")
    $title = Get-Field $Chart 'Title' ''
    $unit  = Get-Field $Chart 'Unit' ''
    if ($title) { [void]$sb.Append("<figcaption>$(ConvertTo-Html $title)$(if ($unit) { " ($(ConvertTo-Html $unit))" })</figcaption>") }
    [void]$sb.Append("<svg viewBox='0 0 $w $h' role='img' preserveAspectRatio='none'>")

    # horizontal guides
    for ($i = 0; $i -le 4; $i++) {
        $y = $padT + ($h - $padT - $padB) * $i / 4
        $v = $maxY - ($maxY - $minY) * $i / 4
        [void]$sb.Append("<line class='grid' x1='$padL' y1='$([math]::Round($y,1))' x2='$($w - $padR)' y2='$([math]::Round($y,1))' />")
        [void]$sb.Append("<text class='axis' x='$($padL - 6)' y='$([math]::Round($y + 4,1))' text-anchor='end'>$([math]::Round($v,1))</text>")
    }

    $idx = 0
    foreach ($s in $parsed) {
        $idx++
        $d = New-Object System.Text.StringBuilder
        $first = $true
        foreach ($p in ($s.Points | Sort-Object { $_.t })) {
            $x = $padL + ($w - $padL - $padR) * (($p.t - $minX) / ($maxX - $minX))
            $y = $padT + ($h - $padT - $padB) * (1 - (($p.v - $minY) / ($maxY - $minY)))
            [void]$d.Append($(if ($first) { 'M' } else { ' L' }))
            [void]$d.Append("$([math]::Round($x,1)) $([math]::Round($y,1))")
            $first = $false
        }
        [void]$sb.Append("<path class='s$idx' d='$($d.ToString())' fill='none' />")
    }

    # x axis end labels only: a run-per-day series would otherwise overlap itself
    $firstWhen = ($parsed[0].Points | Sort-Object { $_.t } | Select-Object -First 1).when
    $lastWhen  = ($parsed[0].Points | Sort-Object { $_.t } | Select-Object -Last 1).when
    [void]$sb.Append("<text class='axis' x='$padL' y='$($h - 8)'>$(ConvertTo-Html $firstWhen.ToString('MMM d'))</text>")
    [void]$sb.Append("<text class='axis' x='$($w - $padR)' y='$($h - 8)' text-anchor='end'>$(ConvertTo-Html $lastWhen.ToString('MMM d'))</text>")
    [void]$sb.Append('</svg>')

    if ($parsed.Count -gt 1) {
        [void]$sb.Append("<div class='legend'>")
        $i = 0
        foreach ($s in $parsed) {
            $i++
            [void]$sb.Append("<span class='key'><i class='s$i'></i>$(ConvertTo-Html $s.Name)</span>")
        }
        [void]$sb.Append('</div>')
    }

    [void]$sb.Append('</figure>')
    return $sb.ToString()
}

function New-PanelHtml {
    param($Panel)

    $sb = New-Object System.Text.StringBuilder
    $status = "$($Panel.Status)"

    [void]$sb.Append("<section class='panel $status' id='$(ConvertTo-Html $Panel.Id)'>")
    [void]$sb.Append("<h2>$(ConvertTo-Html $Panel.Title)</h2>")
    if ($Panel.Note) { [void]$sb.Append("<p class='note'>$(ConvertTo-Html $Panel.Note)</p>") }

    if ($status -eq 'unavailable' -and -not $Panel.Tiles.Count) {
        [void]$sb.Append('</section>')
        return $sb.ToString()
    }

    if ($Panel.Tiles.Count) {
        [void]$sb.Append("<div class='tiles'>")
        foreach ($t in $Panel.Tiles) {
            $sev = Get-SeverityClass (Get-Field $t 'Severity' 'neutral')
            [void]$sb.Append("<div class='tile $sev'>")
            [void]$sb.Append("<span class='label'>$(ConvertTo-Html (Get-Field $t 'Label'))</span>")
            [void]$sb.Append("<span class='value'>$(ConvertTo-Html (Get-Field $t 'Value'))</span>")
            $n = Get-Field $t 'Note'
            if ($n) { [void]$sb.Append("<span class='sub'>$(ConvertTo-Html $n)</span>") }
            [void]$sb.Append('</div>')
        }
        [void]$sb.Append('</div>')
    }

    foreach ($c in $Panel.Cards) {
        $sev = Get-SeverityClass (Get-Field $c 'Severity' 'info')
        [void]$sb.Append("<div class='card $sev'>")
        [void]$sb.Append("<h3>$(ConvertTo-Html (Get-Field $c 'Title'))</h3>")
        $d = Get-Field $c 'Detail'
        if ($d) { [void]$sb.Append("<p>$(ConvertTo-Html $d)</p>") }
        $cmd = Get-Field $c 'Command'
        if ($cmd) { [void]$sb.Append("<pre><code>$(ConvertTo-Html $cmd)</code></pre>") }
        [void]$sb.Append('</div>')
    }

    foreach ($chart in $Panel.Charts) {
        [void]$sb.Append((New-SvgLineChart $chart))
    }

    if ($Panel.Table) {
        $cols = @(Get-Field $Panel.Table 'Columns' @())
        $rows = @(Get-Field $Panel.Table 'Rows' @())
        if ($cols.Count -and $rows.Count) {
            [void]$sb.Append("<div class='scroll'><table><thead><tr>")
            foreach ($c in $cols) { [void]$sb.Append("<th>$(ConvertTo-Html $c)</th>") }
            [void]$sb.Append('</tr></thead><tbody>')
            foreach ($r in $rows) {
                [void]$sb.Append('<tr>')
                foreach ($c in $cols) { [void]$sb.Append("<td>$(ConvertTo-Html (Get-Field $r $c))</td>") }
                [void]$sb.Append('</tr>')
            }
            [void]$sb.Append('</tbody></table></div>')
        }
    }

    [void]$sb.Append('</section>')
    return $sb.ToString()
}

# ---------------------------------------------------------------------------- build

$context = New-MaintBriefingContext -NoPlugins:$NoPlugins
$built   = New-Object System.Collections.Generic.List[object]

foreach ($panel in (Get-MaintPanel -Path (Get-MaintPath Panels))) {
    $result = Invoke-MaintPanel -Panel $panel -Context $context
    if ($result) { $built.Add($result) }
}

if (-not $built.Count) { throw "No panels produced output. Check $(Get-MaintPath Panels)." }

$worst = 'ok'
foreach ($p in $built) {
    if ($p.Cards | Where-Object { (Get-SeverityClass (Get-Field $_ 'Severity')) -eq 'critical' }) { $worst = 'critical'; break }
    if ($p.Cards | Where-Object { (Get-SeverityClass (Get-Field $_ 'Severity')) -eq 'warning' }) { $worst = 'warning' }
}

$css = @'
:root{
  --surface:#fcfcfb; --plane:#fff; --ink:#111; --ink2:#55534e; --muted:#8a8880;
  --grid:#e6e5df; --line:#dcdbd4;
  --good:#0f9d58; --warning:#e8a33d; --serious:#e3733f; --critical:#cf3b3b; --info:#4a7fd0;
  --s1:#2a78d6; --s2:#eb6834; --s3:#1baf7a; --s4:#eda100; --s5:#b06cd0;
  color-scheme:light;
}
@media (prefers-color-scheme:dark){
  :root{ --surface:#141414; --plane:#1c1c1c; --ink:#f2f1ee; --ink2:#bdbbb4;
         --muted:#8c8a83; --grid:#2c2c2c; --line:#333; color-scheme:dark; }
}
*{box-sizing:border-box}
body{margin:0;padding:32px 20px 64px;background:var(--surface);color:var(--ink);
  font:15px/1.55 ui-sans-serif,-apple-system,"Segoe UI",system-ui,sans-serif}
.wrap{max-width:960px;margin:0 auto}
header{margin-bottom:28px;padding-bottom:20px;border-bottom:1px solid var(--line)}
h1{margin:0 0 4px;font-size:26px;letter-spacing:-.02em}
.when{color:var(--muted);font-size:14px}
.verdict{display:inline-block;margin-top:12px;padding:6px 14px;border-radius:999px;
  font-weight:600;font-size:14px}
.verdict.ok{background:color-mix(in srgb,var(--good) 14%,transparent);color:var(--good)}
.verdict.warning{background:color-mix(in srgb,var(--warning) 18%,transparent);color:var(--warning)}
.verdict.critical{background:color-mix(in srgb,var(--critical) 14%,transparent);color:var(--critical)}
.panel{background:var(--plane);border:1px solid var(--line);border-radius:12px;
  padding:20px 22px;margin-bottom:18px}
.panel.unavailable{opacity:.72}
h2{margin:0 0 6px;font-size:17px;letter-spacing:-.01em}
.note{margin:0 0 16px;color:var(--muted);font-size:13.5px;max-width:70ch}
.tiles{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px;margin-bottom:16px}
.tile{background:var(--surface);border:1px solid var(--line);border-radius:9px;padding:11px 13px;
  display:flex;flex-direction:column;gap:3px}
.tile .label{font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.04em}
.tile .value{font-size:19px;font-weight:600;letter-spacing:-.01em}
.tile .sub{font-size:12px;color:var(--ink2)}
.tile.good .value{color:var(--good)}
.tile.warning .value{color:var(--warning)}
.tile.serious .value{color:var(--serious)}
.tile.critical .value{color:var(--critical)}
.card{border-left:3px solid var(--muted);background:var(--surface);border-radius:0 9px 9px 0;
  padding:12px 15px;margin:10px 0}
.card.critical{border-left-color:var(--critical)}
.card.serious{border-left-color:var(--serious)}
.card.warning{border-left-color:var(--warning)}
.card.info{border-left-color:var(--info)}
.card.good{border-left-color:var(--good)}
.card h3{margin:0 0 5px;font-size:14.5px}
.card p{margin:0;color:var(--ink2);font-size:13.5px;max-width:75ch}
.card pre{margin:9px 0 0;background:var(--plane);border:1px solid var(--line);border-radius:6px;
  padding:8px 10px;overflow-x:auto}
.card code{font:12.5px/1.5 ui-monospace,Consolas,monospace}
.scroll{overflow-x:auto;margin-top:12px}
table{border-collapse:collapse;width:100%;font-size:13px}
th,td{padding:7px 10px;text-align:left;border-bottom:1px solid var(--line);white-space:nowrap}
th{color:var(--muted);font-weight:600;font-size:11.5px;text-transform:uppercase;letter-spacing:.04em}
.chart{margin:16px 0 4px}
.chart figcaption{font-size:12px;color:var(--muted);margin-bottom:6px;
  text-transform:uppercase;letter-spacing:.04em}
.chart svg{width:100%;height:200px;overflow:visible}
.chart .grid{stroke:var(--grid);stroke-width:1}
.chart .axis{fill:var(--muted);font-size:10px}
.chart path{stroke-width:2;stroke-linejoin:round;stroke-linecap:round}
path.s1,i.s1{stroke:var(--s1);background:var(--s1)}
path.s2,i.s2{stroke:var(--s2);background:var(--s2)}
path.s3,i.s3{stroke:var(--s3);background:var(--s3)}
path.s4,i.s4{stroke:var(--s4);background:var(--s4)}
path.s5,i.s5{stroke:var(--s5);background:var(--s5)}
.legend{display:flex;flex-wrap:wrap;gap:14px;margin-top:8px}
.key{display:flex;align-items:center;gap:6px;font-size:12px;color:var(--ink2)}
.key i{width:11px;height:3px;border-radius:2px;display:inline-block}
footer{margin-top:28px;color:var(--muted);font-size:12.5px;text-align:center}
'@

$verdictText = switch ($worst) {
    'critical' { 'Needs attention' }
    'warning'  { 'Worth a look' }
    default    { 'All clear' }
}
$verdictClass = if ($worst -eq 'critical') { 'critical' } elseif ($worst -eq 'warning') { 'warning' } else { 'ok' }

$html = New-Object System.Text.StringBuilder
[void]$html.Append("<!doctype html><html lang='en'><head><meta charset='utf-8'>")
[void]$html.Append("<meta name='viewport' content='width=device-width,initial-scale=1'>")
[void]$html.Append("<title>Briefing - $(ConvertTo-Html $context.Machine)</title>")
[void]$html.Append("<style>$css</style></head><body><div class='wrap'>")
[void]$html.Append("<header><h1>Good morning</h1>")
[void]$html.Append("<div class='when'>$(ConvertTo-Html $context.Machine) &middot; $(ConvertTo-Html $context.Now.ToString('dddd, MMMM d')) at $(ConvertTo-Html $context.Now.ToString('HH:mm'))</div>")
[void]$html.Append("<div class='verdict $verdictClass'>$verdictText</div></header>")

foreach ($p in $built) { [void]$html.Append((New-PanelHtml $p)) }

[void]$html.Append("<footer>$($built.Count) panel(s) &middot; generated by Automated Maintenance</footer>")
[void]$html.Append('</div></body></html>')

$dir = Split-Path -Parent $OutputPath
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
Set-Content -LiteralPath $OutputPath -Value $html.ToString() -Encoding UTF8

Write-Host "Briefing written to $OutputPath" -ForegroundColor Green
return $OutputPath
