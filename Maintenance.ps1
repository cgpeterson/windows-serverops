<#
.SYNOPSIS
    Automated Windows maintenance. One front door for every mode.

.DESCRIPTION
    Keeps this machine healthy, and proves that nothing has silently degraded. Anything
    else running on the box - game servers included - attaches through the plugin
    contract and is a footnote here, not the subject.

    This script parses arguments, wires paths, and hands off. All the actual work lives
    in src\Steps\*.ps1, discovered and ordered at run time, so adding a check means
    adding a file rather than editing this one.

.PARAMETER Run
    Perform a maintenance run. -Mode Auto decides Daily or Deep from the configured
    cadence, measured from the last deep run rather than from a calendar - a machine
    that was off for a fortnight still gets its deep run on the next night it is awake.

.PARAMETER Briefing
    Render the briefing from the most recent run. Reads; changes nothing.

.PARAMETER Debloat
    Regenerate the debloat candidate list only.

.PARAMETER Verify
    Check the install - paths, config, steps, plugins, scheduled tasks - and report what
    is wrong without changing anything.

.PARAMETER Only
    Run only these step keys. Unknown keys are an error rather than a silent no-op.

.PARAMETER Skip
    Run everything except these step keys.

.PARAMETER NoPlugins
    Ignore every registered plugin. The PC-health run must be complete and sensible on a
    machine with nothing else installed, and this is how that stays true.

.PARAMETER NoReboot
    Never restart, whatever the run finds.

.EXAMPLE
    .\Maintenance.ps1 -Run -WhatIf
    Full dry run. Changes nothing, reports everything it would do.

.EXAMPLE
    .\Maintenance.ps1 -Run -Only disk,smart,temps
    Just the hardware health checks.

.EXAMPLE
    .\Maintenance.ps1 -Verify
    Is this install intact?
#>

[CmdletBinding(DefaultParameterSetName = 'Run', SupportsShouldProcess)]
param(
    [Parameter(ParameterSetName = 'Run')][switch]$Run,
    [Parameter(ParameterSetName = 'Run')][ValidateSet('Auto', 'Daily', 'Deep')][string]$Mode = 'Auto',
    [Parameter(ParameterSetName = 'Run')][string[]]$Only,
    [Parameter(ParameterSetName = 'Run')][string[]]$Skip,
    [Parameter(ParameterSetName = 'Run')][switch]$NoReboot,

    [Parameter(ParameterSetName = 'Briefing')][switch]$Briefing,
    [Parameter(ParameterSetName = 'Debloat')][switch]$Debloat,
    [Parameter(ParameterSetName = 'Verify')][switch]$Verify,

    [switch]$NoPlugins,
    [switch]$Trace,

    # Everything is resolved from here. Passing it lets the tree be run from anywhere,
    # including a copy on a USB stick during a rebuild.
    [string]$Root
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is empty when a script is piped rather than invoked by path, so this
# default is resolved in the body rather than in param(), where it would bind to $null
# under `powershell.exe -File`.
if (-not $Root) { $Root = $PSScriptRoot }
if (-not $Root) { $Root = (Get-Location).Path }

function Split-KeyList {
    <#
    .SYNOPSIS
        Normalises -Only / -Skip into individual keys.

    .DESCRIPTION
        Under `powershell.exe -File` every argument arrives as a plain string, so
        `-Only disk,smart` binds a one-element array holding the literal "disk,smart"
        rather than two keys. Called from the console it binds as two. Both spellings
        have to mean the same thing, because -File is how the scheduled tasks run.

        Left alone this fails in the worst available way: the key list is validated, the
        single joined key matches nothing, and the run aborts saying "disk,smart" is
        unknown - which reads like a typo in something you just typed correctly.
    #>
    param([string[]]$Value)
    if (-not $Value) { return $null }
    return @($Value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

$Only = Split-KeyList $Only
$Skip = Split-KeyList $Skip

# ------------------------------------------------------------------ load the modules

# Order matters only in that Paths must come first; everything else resolves its
# locations through it.
$moduleOrder = @(
    'Paths', 'Config', 'Logging', 'Findings', 'Util', 'System',
    'Telemetry', 'Report', 'History', 'Plugins', 'Drivers', 'Steps', 'Debloat', 'Runner'
)
foreach ($m in $moduleOrder) {
    $path = Join-Path $Root "src\Modules\$m.psm1"
    if (-not (Test-Path -LiteralPath $path)) { throw "Missing module: $path. The install is incomplete." }
    Import-Module $path -Force -DisableNameChecking
}

$null = Initialize-MaintPaths -Root $Root
Initialize-MaintConfig -DefaultsPath (Get-MaintPath Config 'maintenance.json') `
                       -LocalPath   (Get-MaintPath Profile 'maintenance.local.json') | Out-Null
Initialize-MaintState -Path (Get-MaintPath State) | Out-Null

# ------------------------------------------------------------------------- dispatch

function Invoke-MaintenanceRun {
    [CmdletBinding()] param()

    $decision = Get-MaintRunMode2 -Requested $Mode
    $runMode  = $decision.Mode
    $stamp    = (Get-Date).ToString('yyyyMMdd_HHmmss')

    Initialize-MaintLog -Path (Get-MaintPath Logs "maintenance_$($runMode.ToLower())_$stamp.log") `
        -Mode $runMode -LivePath (Get-MaintPath Logs 'current.log') -Trace:$Trace

    Write-MaintLog '=================================================================='
    Write-MaintLog "$runMode maintenance on $env:COMPUTERNAME - $($decision.Reason)"
    if ($WhatIfPreference) { Write-MaintLog 'DRY RUN: nothing will actually be changed.' 'WARN' }
    Write-MaintLog '=================================================================='

    Reset-MaintFindings

    if (-not (Test-MaintAdmin)) {
        Add-MaintFinding -Title 'Not running elevated' `
            -Detail 'SMART counters, the Security event log, restore points and most repairs need elevation. The scheduled task runs as SYSTEM; a hand-run session usually does not.' `
            -Severity 'Warning' -Source 'runner'
    }

    $ctx = New-MaintContext -Mode $runMode -WhatIf:$WhatIfPreference `
        -NoPlugins:$NoPlugins -NoReboot:$NoReboot

    # Held from before anything is stopped until the machine is back up - across the
    # reboot, released by whatever brings services back. A watchdog checks this before
    # concluding that a missing process is a crash.
    $lock = Get-MaintPath LockFile
    Set-MaintenanceLock -Path $lock -Reason "$runMode maintenance" -WhatIf:$WhatIfPreference

    try {
        Invoke-MaintRun -Context $ctx -Only $Only -Skip $Skip | Out-Null
    } finally {
        Complete-MaintenanceRun -Context $ctx -RunMode $runMode -Stamp $stamp -Decision $decision
    }

    if ($ctx.WillReboot) {
        Write-MaintLog 'Rebooting in 60 seconds.' 'WARN'
        if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'reboot')) {
            & shutdown.exe /r /t 60 /c 'Scheduled maintenance reboot' /d p:4:1
        }
    } else {
        Remove-MaintenanceLock -Path $lock -WhatIf:$WhatIfPreference
    }

    return $ctx
}

function Complete-MaintenanceRun {
    <#
    .SYNOPSIS
        Writes the summary, report and history record.

    .DESCRIPTION
        Called from a finally block, so a run that dies half way through still leaves a
        report describing how far it got. A crash that also destroys the evidence of the
        crash is the worst of both.
    #>
    [CmdletBinding()]
    param($Context, [string]$RunMode, [string]$Stamp, $Decision)

    $findings = Get-MaintFindings
    $freed    = Get-MaintFreed

    Set-MaintStateValue -Name 'lastRun' -Value (Get-Date).ToString('o')
    if ($Context.IsDeep) { Set-MaintStateValue -Name 'lastDeepRun' -Value (Get-Date).ToString('o') }
    if (-not $WhatIfPreference) { Save-MaintState -Path (Get-MaintPath State) -State (Get-MaintState) }

    $nextDeep = 'unknown'
    try {
        $every = [int](Get-MaintSetting 'schedule.deepEveryDays' 14)
        $last  = if ($Context.IsDeep) { Get-Date } else { [datetime]::Parse((Get-ConfigValue (Get-MaintState) 'lastDeepRun')) }
        $nextDeep = $last.AddDays($every).ToString('yyyy-MM-dd')
    } catch { }

    Add-MaintSection -Title 'Run summary' -Body @(
        [pscustomobject]@{ Item = 'Mode';              Value = "$RunMode ($($Decision.Reason))" }
        [pscustomobject]@{ Item = $(if ($WhatIfPreference) { 'Space that would be reclaimed' } else { 'Space reclaimed' }); Value = (Format-MaintSize $freed) }
        [pscustomobject]@{ Item = 'Reboot';            Value = $(if ($Context.WillReboot) { 'yes' } else { "no - $($Context.RebootBlockedBy)" }) }
        [pscustomobject]@{ Item = 'Next deep run due'; Value = $nextDeep }
        [pscustomobject]@{ Item = 'Log file';          Value = (Get-MaintLogPath) }
    )

    $reportPath = Get-MaintPath Reports ('maintenance_{0}_{1}.html' -f $RunMode.ToLower(), $Stamp)
    Save-MaintReport -Path $reportPath -Title "$RunMode Maintenance - $env:COMPUTERNAME"

    if (-not $WhatIfPreference) {
        Add-MaintHistoryRecord -Path (Get-MaintPath History) -Record @{
            timestamp          = (Get-Date).ToString('o')
            machineFingerprint = Get-MaintMachineFingerprint
            mode               = $RunMode
            durationMin        = [math]::Round(((Get-Date) - (Get-MaintStartTime)).TotalMinutes, 1)
            freedBytes         = $freed
            findingsCritical   = @($findings | Where-Object { $_.Severity -eq 'Critical' }).Count
            findingsWarning    = @($findings | Where-Object { $_.Severity -eq 'Warning' }).Count
            criticalTitles     = @($findings | Where-Object { $_.Severity -eq 'Critical' } | ForEach-Object { $_.Title })
            diskFree           = $Context.DiskFree
            temperatures       = $Context.Temperatures.ToArray()
            fans               = $Context.Fans.ToArray()
            drives             = $Context.DriveHealth.ToArray()
            wheaCorrected      = $Context.WheaCorrected
            wheaFatal          = $Context.WheaFatal
            storageErrors      = $Context.StorageErrors
            updatesInstalled   = $Context.UpdatesInstalled
            rebooted           = $Context.WillReboot
        }
    }

    # The briefing's input. History keeps one compact row per run for trending; this
    # keeps the last run in full, so a panel can show the actual findings and their
    # suggested commands without re-deriving them or parsing the HTML back.
    if (-not $WhatIfPreference) {
        try {
            [pscustomobject]@{
                timestamp        = (Get-Date).ToString('o')
                mode             = $RunMode
                machine          = $env:COMPUTERNAME
                durationMin      = [math]::Round(((Get-Date) - (Get-MaintStartTime)).TotalMinutes, 1)
                freedBytes       = $freed
                reportPath       = $reportPath
                logPath          = Get-MaintLogPath
                rebooted         = $Context.WillReboot
                rebootBlockedBy  = $Context.RebootBlockedBy
                updatesInstalled = $Context.UpdatesInstalled
                findings         = $findings
            } | ConvertTo-Json -Depth 6 |
                Set-Content -LiteralPath (Get-MaintPath Reports 'last-run.json') -Encoding UTF8
        } catch {
            Write-MaintLog "Could not write last-run.json: $($_.Exception.Message)" 'WARN'
        }
    }

    # A stable filename that always points at the newest report.
    try {
        Copy-Item -LiteralPath $reportPath -Destination (Get-MaintPath Reports 'latest.html') -Force -ErrorAction SilentlyContinue
    } catch { }

    $verb = if ($WhatIfPreference) { 'Would reclaim' } else { 'Reclaimed' }
    Write-MaintLog '=================================================================='
    Write-MaintLog ('Finished. {0} {1}. Findings: {2}.' -f $verb, (Format-MaintSize $freed), $findings.Count)
    Write-MaintLog "Report: $reportPath"
    Write-MaintLog '=================================================================='
}

# ------------------------------------------------------------------------ entry point

switch ($PSCmdlet.ParameterSetName) {

    'Briefing' {
        $renderer = Join-Path $Root 'src\New-Briefing.ps1'
        if (-not (Test-Path -LiteralPath $renderer)) { throw "Missing briefing renderer: $renderer" }
        & $renderer -Root $Root -NoPlugins:$NoPlugins
    }

    'Debloat' {
        Initialize-MaintLog -Path (Get-MaintPath Logs ('debloat_{0}.log' -f (Get-Date).ToString('yyyyMMdd_HHmmss'))) -Trace:$Trace
        Reset-MaintFindings
        $ctx = New-MaintContext -Mode 'Daily' -WhatIf:$WhatIfPreference -NoPlugins:$NoPlugins
        $step = Get-MaintStep -Path (Get-MaintPath Steps) | Where-Object { $_.Key -eq 'debloat' }
        if (-not $step) { throw 'The debloat step is missing from src\Steps.' }
        Invoke-MaintStep -Step $step -Context $ctx | Out-Null
    }

    'Verify' {
        $verifier = Join-Path $Root 'src\Test-Install.ps1'
        if (-not (Test-Path -LiteralPath $verifier)) { throw "Missing verifier: $verifier" }
        & $verifier -Root $Root
    }

    default {
        if (-not $Run) {
            Write-Host ''
            Write-Host '  Automated Maintenance' -ForegroundColor Cyan
            Write-Host ''
            Write-Host '    -Run [-Mode Auto|Daily|Deep] [-Only k1,k2] [-Skip k1,k2] [-WhatIf]'
            Write-Host '    -Briefing        render the briefing from the last run'
            Write-Host '    -Debloat         regenerate the debloat candidate list'
            Write-Host '    -Verify          check this install and report what is wrong'
            Write-Host ''
            Write-Host '  Steps:' -ForegroundColor Cyan
            Get-MaintStepSummary | Format-Table -AutoSize
            return
        }
        Invoke-MaintenanceRun | Out-Null
    }
}
