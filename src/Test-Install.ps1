<#
.SYNOPSIS
    Checks that this install is intact and reports what is wrong.

.DESCRIPTION
    Answers one question: if the machine were left alone tonight, would maintenance
    actually run and would it be able to do its job.

    That question is worth asking on its own because every failure it detects is silent.
    A scheduled task pointing at a moved directory does not error anywhere a person will
    see; it simply never runs again, and the first symptom is a briefing that quietly
    stops changing. This is the check that turns that into a sentence.

    Reports; changes nothing.
#>

[CmdletBinding()]
param([string]$Root)

$ErrorActionPreference = 'Stop'

if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }

$problems = New-Object System.Collections.Generic.List[object]
$checks   = New-Object System.Collections.Generic.List[object]

function Add-Check {
    param([string]$Name, [bool]$Ok, [string]$Detail, [string]$Fix, [string]$Severity = 'error')
    $checks.Add([pscustomobject]@{ Name = $Name; Ok = $Ok; Detail = $Detail })
    if (-not $Ok) {
        $problems.Add([pscustomobject]@{ Name = $Name; Detail = $Detail; Fix = $Fix; Severity = $Severity })
    }
}

Write-Host ''
Write-Host '  Automated Maintenance - install check' -ForegroundColor Cyan
Write-Host "  Root: $Root"
Write-Host ''

# ------------------------------------------------------------------------ structure

foreach ($rel in @('Maintenance.ps1', 'src\Modules', 'src\Steps', 'src\Panels', 'config\maintenance.json')) {
    $p = Join-Path $Root $rel
    Add-Check -Name "exists: $rel" -Ok (Test-Path -LiteralPath $p) `
        -Detail $p -Fix 'The install is incomplete. Re-clone, or restore from the backup archive.'
}

$stepCount  = @(Get-ChildItem (Join-Path $Root 'src\Steps')  -Filter '*.ps1' -ErrorAction SilentlyContinue).Count
$panelCount = @(Get-ChildItem (Join-Path $Root 'src\Panels') -Filter '*.ps1' -ErrorAction SilentlyContinue).Count

Add-Check -Name 'steps present'  -Ok ($stepCount  -gt 0) -Detail "$stepCount step file(s)"  -Fix 'src\Steps is empty; a run would do nothing.'
Add-Check -Name 'panels present' -Ok ($panelCount -gt 0) -Detail "$panelCount panel file(s)" -Fix 'src\Panels is empty; the briefing would be blank.'

# Every step and panel must parse. A syntax error here costs one check tonight and is
# otherwise only discovered at 02:00, in a log nobody reads until something else breaks.
$broken = New-Object System.Collections.Generic.List[string]
foreach ($f in (Get-ChildItem (Join-Path $Root 'src') -Filter '*.ps1' -Recurse -ErrorAction SilentlyContinue)) {
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errors)
    if ($errors) { $broken.Add($f.Name) }
}
Add-Check -Name 'all scripts parse' -Ok (-not $broken.Count) `
    -Detail $(if ($broken.Count) { $broken -join ', ' } else { 'no syntax errors' }) `
    -Fix 'Fix the syntax error; that step or panel cannot run at all.'

# ------------------------------------------------------------------------- writable

foreach ($rel in @('logs', 'reports', 'backups', 'profile')) {
    $p = Join-Path $Root $rel
    $ok = $false
    try {
        if (-not (Test-Path -LiteralPath $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
        $probe = Join-Path $p ('.write-test-{0}' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        Set-Content -LiteralPath $probe -Value 'x' -ErrorAction Stop
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        $ok = $true
    } catch { }
    Add-Check -Name "writable: $rel" -Ok $ok -Detail $p `
        -Fix 'The run writes here. Without write access it cannot log, report or back up.'
}

# ---------------------------------------------------------------------------- config

try {
    $cfg = Get-Content (Join-Path $Root 'config\maintenance.json') -Raw | ConvertFrom-Json
    Add-Check -Name 'config parses' -Ok $true -Detail 'valid JSON'
} catch {
    Add-Check -Name 'config parses' -Ok $false -Detail $_.Exception.Message `
        -Fix 'maintenance.json is not valid JSON, so every setting falls back to its default.'
}

$local = Join-Path $Root 'profile\maintenance.local.json'
if (Test-Path -LiteralPath $local) {
    try {
        Get-Content $local -Raw | ConvertFrom-Json | Out-Null
        Add-Check -Name 'local overrides parse' -Ok $true -Detail 'valid JSON'
    } catch {
        Add-Check -Name 'local overrides parse' -Ok $false -Detail $_.Exception.Message `
            -Fix 'profile\maintenance.local.json is not valid JSON; every override in it is being ignored.'
    }
}

# -------------------------------------------------------------------------- plugins

$pluginDir = Join-Path $Root 'profile\plugins'
if (Test-Path -LiteralPath $pluginDir) {
    foreach ($f in (Get-ChildItem $pluginDir -Filter '*.json' -ErrorAction SilentlyContinue)) {
        try {
            $m = Get-Content $f.FullName -Raw | ConvertFrom-Json
            $missing = New-Object System.Collections.Generic.List[string]

            if ($m.root -and -not (Test-Path -LiteralPath $m.root)) {
                $missing.Add("root not found: $($m.root)")
            } elseif ($m.hooks) {
                foreach ($h in $m.hooks.PSObject.Properties) {
                    $hookPath = Join-Path $m.root $h.Value
                    if (-not (Test-Path -LiteralPath $hookPath)) { $missing.Add($h.Name) }
                }
            }

            Add-Check -Name "plugin: $($m.name)" -Ok (-not $missing.Count) `
                -Detail $(if ($missing.Count) { 'missing: ' + ($missing -join ', ') } else { "$(@($m.hooks.PSObject.Properties).Count) hook(s) present" }) `
                -Fix 'A missing hook is skipped with a warning; the run continues. Re-run the plugin''s installer to repair it.' `
                -Severity 'warning'
        } catch {
            Add-Check -Name "plugin: $($f.Name)" -Ok $false -Detail $_.Exception.Message `
                -Fix 'The manifest is not valid JSON, so this plugin is ignored entirely.' -Severity 'warning'
        }
    }
}

# ---------------------------------------------------------------------------- tasks

$entry = Join-Path $Root 'Maintenance.ps1'
foreach ($t in @(
    @{ Name = 'Automated Maintenance - Nightly';  Expect = '-Run' }
    @{ Name = 'Automated Maintenance - Briefing'; Expect = '-Briefing' }
)) {
    $task = Get-ScheduledTask -TaskName $t.Name -ErrorAction SilentlyContinue
    if (-not $task) {
        Add-Check -Name "task: $($t.Name)" -Ok $false -Detail 'not registered' `
            -Fix 'Run install\Install.ps1 from an elevated session.'
        continue
    }

    $args = ($task.Actions | ForEach-Object { $_.Arguments }) -join ' '

    # The check that matters most. A task still registered but pointing at the old
    # location after a move or rename does not error - it simply stops working, and the
    # only symptom is a report that quietly stops changing.
    $pointsHere = $args -like "*$entry*"
    $detail = if ($task.State -eq 'Disabled') { 'registered but DISABLED' } else { "state: $($task.State)" }
    if (-not $pointsHere) { $detail += '; points somewhere other than this install' }

    Add-Check -Name "task: $($t.Name)" -Ok ($pointsHere -and $task.State -ne 'Disabled') -Detail $detail `
        -Fix 'Re-run install\Install.ps1 to point it at this directory and enable it.'

    $info = $task | Get-ScheduledTaskInfo
    if ($info.LastTaskResult -ne 0 -and $info.LastTaskResult -ne 267009 -and $info.LastRunTime.Year -gt 2000) {
        Add-Check -Name "task result: $($t.Name)" -Ok $false `
            -Detail ('last run {0} returned 0x{1:X}' -f $info.LastRunTime, $info.LastTaskResult) `
            -Fix 'Check the newest log under logs\ for what failed.' -Severity 'warning'
    }
}

# --------------------------------------------------------------------- last run age

$lastRunFile = Join-Path $Root 'reports\last-run.json'
if (Test-Path -LiteralPath $lastRunFile) {
    try {
        $lr  = Get-Content $lastRunFile -Raw | ConvertFrom-Json
        $age = ((Get-Date) - [datetime]::Parse($lr.timestamp)).TotalDays
        Add-Check -Name 'recent run' -Ok ($age -le 2) -Detail ('{0:N1} days ago' -f $age) `
            -Fix 'Nothing has run recently. Check the nightly task fired.' -Severity 'warning'
    } catch { }
} else {
    Add-Check -Name 'recent run' -Ok $false -Detail 'no completed run on record' `
        -Fix 'Run: Maintenance.ps1 -Run' -Severity 'warning'
}

# --------------------------------------------------------------------------- report

foreach ($c in $checks) {
    $mark  = if ($c.Ok) { 'ok  ' } else { 'FAIL' }
    $color = if ($c.Ok) { 'DarkGray' } else { 'Red' }
    Write-Host ('  [{0}] {1,-38} {2}' -f $mark, $c.Name, $c.Detail) -ForegroundColor $color
}

Write-Host ''
if (-not $problems.Count) {
    Write-Host '  Everything checks out.' -ForegroundColor Green
    Write-Host ''
    return
}

$errors   = @($problems | Where-Object { $_.Severity -eq 'error' })
$warnings = @($problems | Where-Object { $_.Severity -ne 'error' })

Write-Host ('  {0} problem(s): {1} blocking, {2} worth knowing' -f $problems.Count, $errors.Count, $warnings.Count) -ForegroundColor Yellow
Write-Host ''
foreach ($p in @($errors + $warnings)) {
    Write-Host ("  - {0}" -f $p.Name) -ForegroundColor $(if ($p.Severity -eq 'error') { 'Red' } else { 'Yellow' })
    Write-Host ("      {0}" -f $p.Detail) -ForegroundColor DarkGray
    if ($p.Fix) { Write-Host ("      {0}" -f $p.Fix) -ForegroundColor DarkGray }
}
Write-Host ''
