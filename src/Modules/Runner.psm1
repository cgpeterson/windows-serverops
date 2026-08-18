<#
    Runner.psm1

    Assembles a run: build the context, load the steps, execute them in order, and
    record the result.

    Kept separate from Maintenance.ps1 so that the front door stays argument parsing and
    nothing else, and so a run can be driven from a test without a process boundary.
#>

function New-MaintContext {
    <#
    .SYNOPSIS
        The shared state one run passes between its steps.

    .DESCRIPTION
        A hashtable, deliberately. Step bodies are scriptblocks invoked in a child scope,
        where `$x += ...` silently creates a local copy the caller never sees. That trap
        had already caused a real bug - servers stopped inside a step, collected into a
        variable the restart loop outside could not see, and on any run that did not
        reboot they were never restarted. A hashtable mutates in place.

        Lists rather than arrays for the same reason: .Add() crosses the scope boundary,
        `+=` does not.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('Daily', 'Deep')][string]$Mode = 'Daily',
        [switch]$WhatIf,
        [switch]$NoPlugins,
        [switch]$NoReboot
    )

    return @{
        Mode           = $Mode
        IsDeep         = ($Mode -eq 'Deep')
        WhatIf         = [bool]$WhatIf
        NoPlugins      = [bool]$NoPlugins
        NoReboot       = [bool]$NoReboot
        StartedAt      = Get-Date

        DiskFree       = @{}
        DriveHealth    = New-Object System.Collections.Generic.List[object]
        Temperatures   = New-Object System.Collections.Generic.List[object]
        Fans           = New-Object System.Collections.Generic.List[object]
        BackupSets     = New-Object System.Collections.Generic.List[object]
        ProtectedPaths = New-Object System.Collections.Generic.List[string]

        UpdatesInstalled  = 0
        WheaCorrected     = 0
        WheaFatal         = 0
        StorageErrors     = 0
        RestorePointTaken = $false
        WillReboot        = $false
        RebootBlockedBy   = $null
    }
}

function Get-MaintRunMode2 {
    <#
    .SYNOPSIS
        Decides whether tonight is also a deep-maintenance night.

    .OUTPUTS
        @{ Mode; Reason }

    .DESCRIPTION
        One scheduled task covers both cadences, so a daily and a deep run can never
        collide or double up. The cadence is measured from the last deep run rather than
        from a calendar, so a machine that was off for a fortnight still gets its deep
        run on the next night it is awake.
    #>
    [CmdletBinding()]
    param([ValidateSet('Auto', 'Daily', 'Deep')][string]$Requested = 'Auto')

    if ($Requested -eq 'Deep')  { return @{ Mode = 'Deep';  Reason = 'forced with -Mode Deep'  } }
    if ($Requested -eq 'Daily') { return @{ Mode = 'Daily'; Reason = 'forced with -Mode Daily' } }

    $every    = [int](Get-MaintSetting 'schedule.deepEveryDays' 14)
    $lastDeep = Get-ConfigValue (Get-MaintState) 'lastDeepRun' $null

    if (-not $lastDeep) {
        return @{ Mode = 'Deep'; Reason = 'no deep run on record, running one now' }
    }
    try {
        $days = ((Get-Date) - [datetime]::Parse($lastDeep)).TotalDays
        if ($days -ge $every) {
            return @{ Mode = 'Deep'; Reason = ('{0:N1} days since the last deep run (cadence {1})' -f $days, $every) }
        }
        return @{ Mode = 'Daily'; Reason = ('{0:N1} of {1} days since the last deep run' -f $days, $every) }
    } catch {
        return @{ Mode = 'Deep'; Reason = 'last deep run timestamp unreadable, running one now' }
    }
}

function Invoke-MaintRun {
    <#
    .SYNOPSIS
        Executes every enabled step in order and returns the run context.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Context,
        [string[]]$Only,
        [string[]]$Skip
    )

    $steps = @(Get-MaintStep -Path (Get-MaintPath Steps))
    if (-not $steps.Count) {
        throw "No steps found in $(Get-MaintPath Steps). The install is incomplete."
    }

    Test-MaintStepKey -Steps $steps -Only $Only -Skip $Skip | Out-Null
    Set-MaintStepFilter -Only $Only -Skip $Skip

    if ($Only) { Write-MaintLog ('Step filter: running ONLY {0}' -f ($Only -join ', ')) 'WARN' }
    if ($Skip) { Write-MaintLog ('Step filter: skipping {0}'     -f ($Skip -join ', ')) 'WARN' }

    Write-MaintLog "$($steps.Count) step(s) registered."

    foreach ($step in $steps) {
        $null = Invoke-MaintStep -Step $step -Context $Context
    }

    return $Context
}

function Get-MaintStepSummary {
    <#
    .SYNOPSIS
        Every registered step, for -Verify and for the -Only/-Skip help text.

    .DESCRIPTION
        The key list used to be a hand-maintained comment in the script header, and it
        had drifted: it omitted temps, whea, restorepoint and memtest. Generating it
        from the steps themselves is the only way it stays true.
    #>
    [CmdletBinding()] param()
    Get-MaintStep -Path (Get-MaintPath Steps) |
        Select-Object @{n='Key';e={$_.Key}},
                      @{n='Title';e={$_.Title}},
                      @{n='Order';e={$_.Order}},
                      @{n='When';e={ if ($_.DeepOnly) { 'deep only' } else { 'every run' } }},
                      @{n='File';e={$_.File}}
}

Export-ModuleMember -Function New-MaintContext, Get-MaintRunMode2, Invoke-MaintRun, Get-MaintStepSummary
