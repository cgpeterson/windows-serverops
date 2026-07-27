<#
.SYNOPSIS
    Builds the morning briefing: what maintenance did overnight, what state the machine
    is in now, and what - if anything - needs a human.

.DESCRIPTION
    Run after servers come back up post-reboot, so it reports the machine as it actually
    is this morning rather than as it was before the restart.

    The briefing leads with a single number: how many things need attention. If that is
    zero, the rest is confirmation and you can close it. If it is not, every item is an
    action card with a link to the detail or a one-click copy of the command that fixes
    it.

.PARAMETER Open
    Open the finished briefing in the default browser.

.EXAMPLE
    .\New-MorningBriefing.ps1
    .\New-MorningBriefing.ps1 -Open
#>

[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config\maintenance.json'),
    [string]$ServersConfigPath = (Join-Path $PSScriptRoot 'config\servers.json'),
    [string]$OutputPath,
    [switch]$Open
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

Import-Module (Join-Path $PSScriptRoot 'Modules\MaintenanceCore.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Modules\ServerControl.psm1')   -Force -ErrorAction Stop

$cfg = Get-MaintConfig -Path $ConfigPath
if (-not $cfg) { throw "Missing config at $ConfigPath" }

$reportDir = Get-ConfigValue $cfg.paths 'reports'
if (-not $reportDir) { $reportDir = Join-Path $PSScriptRoot 'reports' }
$logDir    = Get-ConfigValue $cfg.paths 'logs'
if (-not $logDir) { $logDir = Join-Path $PSScriptRoot 'logs' }
$backupDir = Get-ConfigValue $cfg.paths 'backups'
if (-not $backupDir) { $backupDir = Join-Path $PSScriptRoot 'backups' }

if (-not $OutputPath) { $OutputPath = Join-Path $reportDir 'briefing.html' }
if (-not (Test-Path -LiteralPath $reportDir)) { New-Item -ItemType Directory -Path $reportDir -Force | Out-Null }

$trendPoints = [int](Get-ConfigValue $cfg.briefing 'trendPoints' 30)
$scriptRoot  = $PSScriptRoot

function Esc { param([AllowNull()][string]$t) if ($null -eq $t) { return '' } ; ($t -replace '&','&amp;' -replace '<','&lt;' -replace '>','&gt;' -replace '"','&quot;') }

# ========================================================================== gather

$actions = New-Object System.Collections.Generic.List[object]
function Add-Action {
    param(
        [string]$Severity,   # critical | serious | warning | good
        [string]$Title,
        [string]$Detail,
        [string]$Link,
        [string]$LinkLabel,
        [string]$Command
    )
    $actions.Add([pscustomobject]@{
        severity = $Severity; title = $Title; detail = $Detail
        link = $Link; linkLabel = $LinkLabel; command = $Command
    })
}

# ---- uptime and boot
$uptimeText = 'unknown'; $bootText = 'unknown'; $uptimeHours = 0
try {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $up = (Get-Date) - $os.LastBootUpTime
    $uptimeHours = $up.TotalHours
    $uptimeText = if ($up.TotalDays -ge 1) { '{0}d {1}h' -f $up.Days, $up.Hours } else { '{0}h {1}m' -f $up.Hours, $up.Minutes }
    $bootText = $os.LastBootUpTime.ToString('HH:mm')
} catch { }

# ---- disks
$disks = @()
try {
    foreach ($d in (Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)) {
        if ([double]$d.Size -le 0) { continue }
        $pct = 100 * [double]$d.FreeSpace / [double]$d.Size
        $disks += [pscustomobject]@{
            drive = $d.DeviceID
            freeText = Format-MaintSize ([double]$d.FreeSpace)
            totalText = Format-MaintSize ([double]$d.Size)
            pct = [math]::Round($pct, 1)
        }
        $critPct = [double](Get-ConfigValue $cfg.health 'lowDiskCriticalPercent' 8)
        $warnPct = [double](Get-ConfigValue $cfg.health 'lowDiskWarnPercent' 15)
        if ($pct -lt $critPct) {
            Add-Action -Severity 'critical' -Title "$($d.DeviceID) is nearly full" `
                -Detail ("Only {0:N1}% free. Maintenance cleanup is not keeping up with growth." -f $pct) `
                -Link 'history.html' -LinkLabel 'See the space trend' `
                -Command ('& "{0}\Invoke-Maintenance.ps1" -Only storage,cleanup' -f $scriptRoot)
        } elseif ($pct -lt $warnPct) {
            Add-Action -Severity 'warning' -Title "$($d.DeviceID) is getting tight" `
                -Detail ("{0:N1}% free of {1}." -f $pct, (Format-MaintSize ([double]$d.Size))) `
                -Link 'history.html' -LinkLabel 'See the space trend'
        }
    }
} catch { }

# ---- physical drive health
$drives = @()
try {
    foreach ($pd in (Get-PhysicalDisk -ErrorAction Stop)) {
        $rc = $null
        try { $rc = $pd | Get-StorageReliabilityCounter -ErrorAction Stop } catch { }
        $drives += [pscustomobject]@{
            name = $pd.FriendlyName; media = "$($pd.MediaType)"; health = "$($pd.HealthStatus)"
            temp = if ($rc) { $rc.Temperature } else { $null }
            wear = if ($rc) { $rc.Wear } else { $null }
        }
        if ($pd.HealthStatus -ne 'Healthy') {
            Add-Action -Severity 'critical' -Title "Drive reporting $($pd.HealthStatus): $($pd.FriendlyName)" `
                -Detail 'Get anything you care about off this disk. Backups on the same machine do not help if the machine is the thing failing.' `
                -Link 'history.html' -LinkLabel 'See the health trend'
        }
    }
} catch { }

# ---- servers
$serverRows = @()
try {
    foreach ($s in @(Get-ServerDefinition -ConfigPath $ServersConfigPath)) {
        $running = Test-ServerRunning -Definition $s
        $players = -1
        if ($running) { $players = Get-ServerPlayerCount -Definition $s }
        $serverRows += [pscustomobject]@{
            name = $s.name; running = $running
            players = if ($players -lt 0) { $null } else { $players }
        }
        if (-not $running) {
            Add-Action -Severity 'critical' -Title "$($s.name) is not running" `
                -Detail 'It did not come back after the maintenance reboot. Starting it by hand is safe - the boot task and any watchdog both check first and will not double-start it.' `
                -Command ('& "{0}\Start-Servers.ps1" -Only "{1}" -Wait 0' -f $scriptRoot, $s.name)
        }
    }
} catch { }

# ---- pending reboot
try {
    if (Get-MaintPendingReboot) {
        Add-Action -Severity 'warning' -Title 'A reboot is still pending' `
            -Detail 'Something installed since the restart wants another one. Tonight''s run will handle it, or you can restart now.' `
            -Command 'shutdown.exe /r /t 60 /c "Manual restart"'
    }
} catch { }

# ---- last maintenance run, from the history
$historyPath = Join-Path $reportDir 'history.jsonl'
$history = @(Get-MaintHistory -Path $historyPath)
$last = $null
$runs = @($history | Where-Object { $_.kind -ne 'monthly' })
if ($runs.Count -gt 0) { $last = $runs[-1] }

$lastText = 'no run recorded'; $lastMode = ''; $lastFreed = ''; $lastDuration = ''; $lastUpdates = 0
$lastRunStale = $false
if ($last) {
    try {
        $lt = [datetime]::Parse($last.timestamp)
        $lastText = $lt.ToString('HH:mm')
        $lastRunStale = ((Get-Date) - $lt).TotalHours -gt 30
    } catch { }
    $lastMode = $last.mode
    $lastFreed = Format-MaintSize ([double]$last.freedBytes)
    $lastDuration = '{0} min' -f $last.durationMin
    $lastUpdates = [int]$last.updatesInstalled

    foreach ($c in @($last.criticalTitles)) {
        if (-not $c) { continue }
        # Drive-health criticals already produced a live card above; do not double up.
        if ($c -match 'Drive not healthy|Drive reporting') { continue }
        Add-Action -Severity 'serious' -Title $c -Detail 'Flagged by last night''s maintenance run.' `
            -Link 'latest.html' -LinkLabel 'Open the full report'
    }
    if ($lastUpdates -gt 0) {
        Add-Action -Severity 'good' -Title "$lastUpdates update(s) installed overnight" `
            -Detail 'A restore point was taken first. If anything is misbehaving this morning, that is the first thing to suspect and the easiest to undo.' `
            -Link 'latest.html' -LinkLabel 'See what was installed' `
            -Command 'rstrui.exe'
    }
}
if ($lastRunStale -or -not $last) {
    Add-Action -Severity 'serious' -Title 'Maintenance has not run recently' `
        -Detail 'The last recorded run is over 30 hours old. Check that the ServerOps Nightly Maintenance task is enabled and succeeding.' `
        -Command 'Get-ScheduledTask -TaskName "ServerOps Nightly Maintenance" | Get-ScheduledTaskInfo'
}

# ---- debloat report waiting for review
$debloatCsv = Join-Path $reportDir 'debloat-candidates.csv'
if (Test-Path -LiteralPath $debloatCsv) {
    $rowCount = 0
    try { $rowCount = @(Import-Csv -LiteralPath $debloatCsv -ErrorAction Stop).Count } catch { }
    $age = [int]((Get-Date) - (Get-Item -LiteralPath $debloatCsv).LastWriteTime).TotalDays
    Add-Action -Severity 'good' -Title "Debloat list ready: $rowCount candidate(s)" `
        -Detail "Refreshed $age day(s) ago. Delete the rows you want to keep, then run the apply script." `
        -Link 'debloat-candidates.csv' -LinkLabel 'Open the CSV' `
        -Command ('& "{0}\Invoke-Debloat.ps1" -ReportPath "{1}" -WhatIf' -f $scriptRoot, $debloatCsv)
}

# ---- backups
$backupInfo = @()
try {
    foreach ($dir in (Get-ChildItem -LiteralPath $backupDir -Directory -ErrorAction SilentlyContinue)) {
        $newest = Get-ChildItem -LiteralPath $dir.FullName -Filter '*.zip' -File -ErrorAction SilentlyContinue |
                  Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($newest) {
            $backupInfo += [pscustomobject]@{
                name = $dir.Name
                when = $newest.LastWriteTime.ToString('MMM d HH:mm')
                size = Format-MaintSize ([double]$newest.Length)
                hours = [int]((Get-Date) - $newest.LastWriteTime).TotalHours
            }
        }
    }
} catch { }
foreach ($b in $backupInfo) {
    if ($b.hours -gt 30) {
        Add-Action -Severity 'warning' -Title "$($b.name) backup is stale" `
            -Detail "Newest archive is $($b.hours) hours old. The backup step may be failing." `
            -Link 'latest.html' -LinkLabel 'Check the run report'
    }
}

# ---- antivirus
$avText = 'unknown'
try {
    $mp = Get-MpComputerStatus -ErrorAction Stop
    $avText = if ($mp.RealTimeProtectionEnabled) { 'Protected' } else { 'OFF' }
    if (-not $mp.RealTimeProtectionEnabled) {
        Add-Action -Severity 'critical' -Title 'Real-time protection is off' `
            -Detail 'Windows Defender real-time protection is disabled.' `
            -Command 'Set-MpPreference -DisableRealtimeMonitoring $false'
    }
    if ($mp.AntivirusSignatureAge -gt 3) {
        Add-Action -Severity 'warning' -Title "Antivirus signatures are $($mp.AntivirusSignatureAge) days old" `
            -Detail 'Definitions should update daily.' -Command 'Update-MpSignature'
    }
} catch { }

# ---- trend series for the chart
$trend = @()
foreach ($r in ($runs | Select-Object -Last $trendPoints)) {
    if (-not $r.diskFree) { continue }
    $label = ''
    try { $label = ([datetime]::Parse($r.timestamp)).ToString('MMM d') } catch { }
    $point = [ordered]@{ label = $label }
    foreach ($p in $r.diskFree.PSObject.Properties) {
        $point[$p.Name] = [math]::Round([double]$p.Value / 1GB, 1)
    }
    $trend += [pscustomobject]$point
}
$trendDrives = @()
if ($trend.Count -gt 0) {
    $trendDrives = @($trend[-1].PSObject.Properties.Name | Where-Object { $_ -ne 'label' } | Sort-Object)
}

# ---- severity ranking
$rank = @{ critical = 0; serious = 1; warning = 2; good = 3 }
$sortedActions = @($actions | Sort-Object { $rank[$_.severity] })
$needAttention = @($actions | Where-Object { $_.severity -in @('critical', 'serious', 'warning') }).Count
$criticalCount = @($actions | Where-Object { $_.severity -eq 'critical' }).Count

$overall = 'good'
if ($needAttention -gt 0) { $overall = 'warning' }
if ($criticalCount -gt 0) { $overall = 'critical' }

# ---- available detail reports
$links = @()
foreach ($l in @(
    @{ file = 'latest.html';  label = 'Last run, in full';    note = 'Every step, every finding' },
    @{ file = 'history.html'; label = 'Trends over time';     note = 'Space, drive health, findings' },
    @{ file = 'debloat-candidates.csv'; label = 'Debloat candidates'; note = 'Edit, then apply' }
)) {
    if (Test-Path -LiteralPath (Join-Path $reportDir $l.file)) {
        $links += [pscustomobject]@{ href = $l.file; label = $l.label; note = $l.note }
    }
}
$liveLog = Join-Path $logDir (Get-ConfigValue $cfg.logging 'liveLogName' 'current.log')
if (Test-Path -LiteralPath $liveLog) {
    $rel = 'file:///' + ($liveLog -replace '\\', '/')
    $links += [pscustomobject]@{ href = $rel; label = 'Live trace log'; note = 'What the last run actually did, line by line' }
}

# ========================================================================== payload

$payload = [ordered]@{
    generated     = (Get-Date).ToString('dddd, MMMM d')
    generatedTime = (Get-Date).ToString('HH:mm')
    machine       = $env:COMPUTERNAME
    overall       = $overall
    needAttention = $needAttention
    uptime        = $uptimeText
    bootTime      = $bootText
    lastRun       = $lastText
    lastMode      = $lastMode
    lastFreed     = $lastFreed
    lastDuration  = $lastDuration
    av            = $avText
    disks         = $disks
    drives        = $drives
    servers       = $serverRows
    backups       = $backupInfo
    actions       = $sortedActions
    links         = $links
    trend         = $trend
    trendDrives   = $trendDrives
} | ConvertTo-Json -Depth 8 -Compress

# ========================================================================== render

$css = @'
:root{
  --surface:#fcfcfb; --plane:#f9f9f7;
  --ink:#0b0b0b; --ink-2:#52514e; --muted:#898781;
  --grid:#e1e0d9; --axis:#c3c2b7; --ring:rgba(11,11,11,.10);
  --good:#0ca30c; --warning:#fab219; --serious:#ec835a; --critical:#d03b3b;
  --s1:#2a78d6; --s2:#eb6834; --s1-dim:#b7d3f6; --s2-dim:#f7c9b6;
  color-scheme:light;
}
@media (prefers-color-scheme:dark){
  :root:where(:not([data-theme=light])){
    --surface:#1a1a19; --plane:#0d0d0d;
    --ink:#fff; --ink-2:#c3c2b7; --muted:#898781;
    --grid:#2c2c2a; --axis:#383835; --ring:rgba(255,255,255,.10);
    --s1:#3987e5; --s2:#d95926; --s1-dim:#1c3f6b; --s2-dim:#6b2f18;
    color-scheme:dark;
  }
}
*{box-sizing:border-box}
body{margin:0;padding:40px 24px 64px;background:var(--plane);color:var(--ink);
     font:15px/1.55 system-ui,-apple-system,"Segoe UI",sans-serif}
.wrap{max-width:1080px;margin:0 auto}
header{margin-bottom:28px}
.eyebrow{color:var(--muted);font-size:13px;letter-spacing:.04em;text-transform:uppercase;margin-bottom:10px}
.hero{display:flex;align-items:baseline;gap:16px;flex-wrap:wrap}
.hero .fig{font-size:56px;font-weight:650;line-height:1;letter-spacing:-.02em}
.hero .say{font-size:19px;color:var(--ink-2);font-weight:500}
.pill{display:inline-flex;align-items:center;gap:7px;padding:5px 13px;border-radius:99px;
      font-size:13px;font-weight:600;border:1px solid var(--ring)}
.dot{width:9px;height:9px;border-radius:50%;flex:none}
h2{font-size:13px;letter-spacing:.07em;text-transform:uppercase;color:var(--muted);
   font-weight:600;margin:38px 0 12px}
.tiles{display:grid;grid-template-columns:repeat(auto-fit,minmax(184px,1fr));gap:12px}
.tile{background:var(--surface);border:1px solid var(--ring);border-radius:12px;padding:15px 17px}
.tile .k{font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.05em}
.tile .v{font-size:25px;font-weight:600;margin-top:5px;line-height:1.2}
.tile .sub{font-size:13px;color:var(--ink-2);margin-top:3px}
.card{display:block;background:var(--surface);border:1px solid var(--ring);border-radius:12px;
      padding:15px 17px;margin-bottom:10px;border-left:4px solid var(--muted);
      text-decoration:none;color:inherit;transition:transform .12s ease,box-shadow .12s ease}
a.card:hover{transform:translateY(-1px);box-shadow:0 4px 14px rgba(0,0,0,.09)}
.card.critical{border-left-color:var(--critical)}
.card.serious{border-left-color:var(--serious)}
.card.warning{border-left-color:var(--warning)}
.card.good{border-left-color:var(--good)}
.card .row{display:flex;align-items:center;gap:9px;margin-bottom:4px;flex-wrap:wrap}
.card .icon{font-size:14px;flex:none;width:17px;text-align:center}
.card .t{font-weight:600}
.card .tag{font-size:11px;font-weight:700;letter-spacing:.06em;text-transform:uppercase;
           padding:2px 7px;border-radius:5px;border:1px solid var(--ring);color:var(--ink-2)}
.card .d{color:var(--ink-2);font-size:14px}
.card .go{display:inline-block;margin-top:9px;font-size:13px;font-weight:600;color:var(--s1)}
.cmd{display:flex;align-items:center;gap:9px;margin-top:10px;background:var(--plane);
     border:1px solid var(--ring);border-radius:8px;padding:8px 10px}
.cmd code{font:12.5px/1.4 ui-monospace,Consolas,monospace;color:var(--ink-2);
          overflow-x:auto;white-space:nowrap;flex:1}
.cmd button{font:600 12px system-ui,sans-serif;padding:5px 11px;border-radius:6px;cursor:pointer;
            border:1px solid var(--ring);background:var(--surface);color:var(--ink);flex:none}
.cmd button:hover{background:var(--plane)}
.links{display:grid;grid-template-columns:repeat(auto-fit,minmax(230px,1fr));gap:10px}
.links a{display:block;background:var(--surface);border:1px solid var(--ring);border-radius:12px;
         padding:14px 16px;text-decoration:none;color:inherit;transition:transform .12s ease,box-shadow .12s ease}
.links a:hover{transform:translateY(-1px);box-shadow:0 4px 14px rgba(0,0,0,.09)}
.links .l{font-weight:600;font-size:14px}
.links .n{color:var(--muted);font-size:12.5px;margin-top:2px}
table{border-collapse:collapse;width:100%;font-size:13.5px;background:var(--surface);
      border:1px solid var(--ring);border-radius:12px;overflow:hidden}
th{text-align:left;padding:9px 13px;color:var(--muted);font-size:11.5px;font-weight:600;
   text-transform:uppercase;letter-spacing:.05em;border-bottom:1px solid var(--grid)}
td{padding:9px 13px;border-bottom:1px solid var(--grid);font-variant-numeric:tabular-nums}
tr:last-child td{border-bottom:none}
.chart{background:var(--surface);border:1px solid var(--ring);border-radius:12px;padding:16px 18px}
.swatch{width:11px;height:11px;border-radius:3px;flex:none;display:inline-block}
.facet+.facet{margin-top:6px;padding-top:14px;border-top:1px solid var(--grid)}
.facet-head{display:flex;align-items:baseline;justify-content:space-between;gap:12px;margin-bottom:2px;flex-wrap:wrap}
.facet-t{display:inline-flex;align-items:center;gap:8px;font-size:13.5px;font-weight:600}
.facet-d{font-size:12.5px;font-weight:600;font-variant-numeric:tabular-nums}
.empty{color:var(--muted);font-style:italic;padding:18px 0}
footer{margin-top:44px;color:var(--muted);font-size:12.5px;text-align:center}
#tip{position:fixed;pointer-events:none;opacity:0;background:var(--surface);color:var(--ink);
     border:1px solid var(--ring);border-radius:9px;padding:9px 12px;font-size:12.5px;
     box-shadow:0 6px 20px rgba(0,0,0,.16);transition:opacity .1s;z-index:20;
     font-variant-numeric:tabular-nums}
@media print{a.card:hover,.links a:hover{transform:none;box-shadow:none}}
'@

$js = @'
const S = { critical:{c:'var(--critical)',i:'✕',t:'Critical'},
            serious :{c:'var(--serious)', i:'⚠',t:'Needs action'},
            warning :{c:'var(--warning)', i:'⚠',t:'Watch'},
            good    :{c:'var(--good)',    i:'✓',t:'For info'} };

function el(h){const d=document.createElement('div');d.innerHTML=h.trim();return d.firstChild}
function esc(s){return String(s??'').replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]))}

// ---------- hero
const st = S[D.overall];
document.getElementById('fig').textContent = D.needAttention;
document.getElementById('say').textContent =
  D.needAttention === 0 ? 'Nothing needs you this morning.'
  : D.needAttention === 1 ? 'thing needs your attention.' : 'things need your attention.';
if (D.needAttention === 0) document.getElementById('fig').textContent = 'All clear';
const pill = document.getElementById('pill');
pill.innerHTML = `<span class="dot" style="background:${st.c}"></span>${st.i} ${esc(st.t==='For info'?'All good':st.t)}`;

// ---------- tiles
const tiles = document.getElementById('tiles');
const upServers = D.servers.filter(s=>s.running).length;
const t = [
  ['Uptime', D.uptime, 'since ' + D.bootTime],
  ['Servers up', `${upServers} of ${D.servers.length}`,
      D.servers.map(s=>s.name + (s.running ? (s.players!=null?` (${s.players})`:'') : ' — down')).join(', ') || 'none configured'],
  ['Last run', D.lastRun, `${D.lastMode||'—'} · ${D.lastDuration||''} · ${D.lastFreed||''} freed`],
  ['Defender', D.av, D.av==='Protected' ? 'real-time protection on' : 'check security settings']
];
D.disks.forEach(d=>t.push([`${d.drive} free`, d.freeText, `${d.pct}% of ${d.totalText}`]));
tiles.innerHTML = t.map(([k,v,s])=>
  `<div class="tile"><div class="k">${esc(k)}</div><div class="v">${esc(v)}</div><div class="sub">${esc(s)}</div></div>`).join('');

// ---------- action cards
const wrap = document.getElementById('actions');
if (!D.actions.length) {
  wrap.innerHTML = `<div class="card good"><div class="row"><span class="icon" style="color:var(--good)">✓</span>
    <span class="t">Everything checked out</span></div>
    <div class="d">Maintenance ran, servers are up, disks and drive health are within limits.</div></div>`;
} else {
  D.actions.forEach((a,i)=>{
    const s = S[a.severity] || S.warning;
    const inner = `<div class="row">
        <span class="icon" style="color:${s.c}">${s.i}</span>
        <span class="t">${esc(a.title)}</span>
        <span class="tag">${esc(s.t)}</span>
      </div>
      <div class="d">${esc(a.detail)}</div>
      ${a.link ? `<span class="go">${esc(a.linkLabel||'Open')} →</span>` : ''}`;
    const card = a.link
      ? el(`<a class="card ${a.severity}" href="${esc(a.link)}">${inner}</a>`)
      : el(`<div class="card ${a.severity}">${inner}</div>`);
    if (a.command) {
      const box = el(`<div class="cmd"><code>${esc(a.command)}</code><button type="button">Copy</button></div>`);
      const btn = box.querySelector('button');
      btn.addEventListener('click', ev=>{
        ev.preventDefault(); ev.stopPropagation();
        navigator.clipboard.writeText(a.command).then(()=>{
          btn.textContent='Copied'; setTimeout(()=>btn.textContent='Copy',1400);
        }).catch(()=>{ btn.textContent='Select it'; });
      });
      card.appendChild(box);
    }
    wrap.appendChild(card);
  });
}

// ---------- links
document.getElementById('links').innerHTML = D.links.map(l=>
  `<a href="${esc(l.href)}"><div class="l">${esc(l.label)} →</div><div class="n">${esc(l.note)}</div></a>`).join('');

// ---------- drive table
const dt = document.getElementById('drives');
if (D.drives.length) {
  dt.innerHTML = `<table><thead><tr><th>Drive</th><th>Type</th><th>Health</th><th>Temp</th><th>Wear</th></tr></thead><tbody>`
    + D.drives.map(d=>{
        const bad = d.health && d.health!=='Healthy';
        return `<tr><td>${esc(d.name)}</td><td>${esc(d.media)}</td>
          <td style="color:${bad?'var(--critical)':'inherit'};font-weight:${bad?600:400}">${bad?'⚠ ':''}${esc(d.health)}</td>
          <td>${d.temp!=null?esc(d.temp)+' °C':'—'}</td>
          <td>${d.wear!=null&&d.wear!==''?esc(d.wear)+'%':'—'}</td></tr>`;
      }).join('') + `</tbody></table>`;
} else { dt.innerHTML = `<div class="empty">No physical drive data available.</div>`; }

// ---------- free-space trend, as small multiples
// One facet per drive, each on its OWN scale. A 240GB SSD and a 3.8TB array cannot
// share a y-axis: the small drive flattens against the baseline and its trend - the
// thing worth watching - becomes invisible. Small multiples is the fix; a second
// y-axis is never the fix.
const SER = ['var(--s1)','var(--s2)'];
const box = document.getElementById('trend');
const pts = D.trend;
const names = D.trendDrives.slice(0,2);

if (pts.length < 2 || !names.length) {
  box.innerHTML = `<div class="empty">The trend needs at least two maintenance runs. It fills in over the next few nights.</div>`;
} else {
  const W=980,H=150,P={t:14,r:74,b:26,l:56};
  const X=i=>P.l+i*(W-P.l-P.r)/Math.max(1,pts.length-1);
  const fmt=v=>v>=1024?(v/1024).toFixed(2)+' TB':v.toFixed(0)+' GB';

  box.innerHTML = names.map((n,si)=>{
    const vals=pts.map(p=>p[n]).filter(v=>v!=null);
    let lo=Math.min(...vals), hi=Math.max(...vals);
    const pad=(hi-lo)*0.25||Math.max(1,hi*0.05);
    lo=Math.max(0,lo-pad); hi=hi+pad;
    const Y=v=>P.t+(H-P.t-P.b)*(1-(v-lo)/(hi-lo||1));

    let g='';
    for(let k=0;k<=2;k++){
      const v=lo+(hi-lo)*k/2, y=Y(v);
      g+=`<line x1="${P.l}" y1="${y}" x2="${W-P.r}" y2="${y}" stroke="var(--grid)" stroke-width="1"/>
          <text x="${P.l-9}" y="${y+4}" text-anchor="end" fill="var(--muted)" font-size="11">${fmt(v)}</text>`;
    }
    const step=Math.ceil(pts.length/7);
    pts.forEach((p,i)=>{ if(i%step===0||i===pts.length-1)
      g+=`<text x="${X(i)}" y="${H-7}" text-anchor="middle" fill="var(--muted)" font-size="11">${esc(p.label)}</text>`; });

    const d=pts.map((p,i)=>(p[n]==null?null:`${i===0?'M':'L'}${X(i)},${Y(p[n])}`)).filter(Boolean).join(' ');
    g+=`<path d="${d}" fill="none" stroke="${SER[si]}" stroke-width="2" stroke-linejoin="round" stroke-linecap="round"/>`;
    const li=pts.length-1;
    if(pts[li][n]!=null)
      g+=`<circle cx="${X(li)}" cy="${Y(pts[li][n])}" r="4" fill="${SER[si]}" stroke="var(--surface)" stroke-width="2"/>
          <text x="${X(li)+10}" y="${Y(pts[li][n])+4}" fill="var(--ink-2)" font-size="12" font-weight="600">${fmt(pts[li][n])}</text>`;

    const first=vals[0], lastv=pts[li][n], delta=lastv-first;
    const dtxt = Math.abs(delta)<0.05 ? 'flat over this window'
      : (delta>0?'+':'−') + fmt(Math.abs(delta)) + ' over this window';
    const dcol = delta>=0 ? 'var(--good)' : 'var(--serious)';

    // Single series per facet, so the facet title names it and no legend box is needed.
    return `<div class="facet">
      <div class="facet-head">
        <span class="facet-t"><span class="swatch" style="background:${SER[si]}"></span>${esc(n)} free space</span>
        <span class="facet-d" style="color:${dcol}">${dtxt}</span>
      </div>
      <svg viewBox="0 0 ${W} ${H}" style="width:100%;height:auto;display:block" class="fsvg" data-drive="${esc(n)}">
        ${g}<line class="cross" x1="0" y1="${P.t}" x2="0" y2="${H-P.b}" stroke="var(--axis)" stroke-width="1" opacity="0"/>
      </svg></div>`;
  }).join('');

  // crosshair + tooltip, linked across facets so one hover reads every drive at once
  const tip=document.getElementById('tip');
  const svgs=[...document.querySelectorAll('.fsvg')];
  const idxAt=(svg,clientX)=>{
    const r=svg.getBoundingClientRect(), sx=(clientX-r.left)*W/r.width;
    let i=Math.round((sx-P.l)/((W-P.l-P.r)/Math.max(1,pts.length-1)));
    return Math.max(0,Math.min(pts.length-1,i));
  };
  svgs.forEach(svg=>{
    svg.addEventListener('mousemove',e=>{
      const i=idxAt(svg,e.clientX);
      svgs.forEach(s=>{const c=s.querySelector('.cross');c.setAttribute('x1',X(i));c.setAttribute('x2',X(i));c.setAttribute('opacity','1');});
      tip.innerHTML=`<b>${esc(pts[i].label)}</b><br>`+names.map((n,si)=>
        `<span style="color:${SER[si]}">●</span> ${esc(n)} ${pts[i][n]!=null?fmt(pts[i][n]):'—'}`).join('<br>');
      tip.style.left=Math.min(window.innerWidth-200,e.clientX+14)+'px';
      tip.style.top=(e.clientY-10)+'px'; tip.style.opacity='1';
    });
    svg.addEventListener('mouseleave',()=>{
      svgs.forEach(s=>s.querySelector('.cross').setAttribute('opacity','0'));
      tip.style.opacity='0';
    });
  });
}
'@

$html = @"
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Morning briefing - $(Esc $env:COMPUTERNAME)</title>
<style>$css</style>
</head>
<body>
<div class="wrap">
  <header>
    <div class="eyebrow">$(if ($env:COMPUTERNAME) { (Esc $env:COMPUTERNAME) + ' &middot; ' })$((Get-Date).ToString('dddd, MMMM d')) &middot; generated $((Get-Date).ToString('HH:mm'))</div>
    <div class="hero">
      <span class="fig" id="fig"></span>
      <span class="say" id="say"></span>
      <span class="pill" id="pill"></span>
    </div>
  </header>

  <h2>This morning</h2>
  <div class="tiles" id="tiles"></div>

  <h2>Actions</h2>
  <div id="actions"></div>

  <h2>Free space over recent runs</h2>
  <div class="chart" id="trend"></div>

  <h2>Drive health</h2>
  <div id="drives"></div>

  <h2>Detail</h2>
  <div class="links" id="links"></div>

  <footer>ServerOps &middot; regenerated after every maintenance reboot</footer>
</div>
<div id="tip"></div>
<script>const D = $payload;</script>
<script>$js</script>
</body>
</html>
"@

Set-Content -LiteralPath $OutputPath -Value $html -Encoding UTF8
Write-Host "Briefing written to $OutputPath" -ForegroundColor Green
Write-Host ("  {0} action(s), {1} needing attention" -f $actions.Count, $needAttention) -ForegroundColor Gray

if ($Open) {
    try { Start-Process $OutputPath } catch { Write-Host "Could not open it: $($_.Exception.Message)" -ForegroundColor Yellow }
}
