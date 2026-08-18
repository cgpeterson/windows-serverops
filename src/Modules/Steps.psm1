<#
    Steps.psm1

    Discovery and execution of maintenance steps.

    A step is one file in src\Steps that returns a descriptor:

        @{
            Key      = 'disk'                 # stable id used by -Only / -Skip
            Title    = 'Disk space and health'
            Order    = 10                      # optional; defaults to the filename prefix
            DeepOnly = $false                  # runs only on the fortnightly deep run
            Action   = { param($ctx) ... }
        }

    Why a registry rather than one long linear script
    -------------------------------------------------
    The previous design was deliberately a single top-to-bottom runbook, and the reason
    given was sound: nothing else needed to enumerate the steps, so decomposing them
    would have added indirection for no reuse.

    Three things now need to enumerate them, which is what changed the answer:

        - -Only / -Skip needs the real key list. The hand-maintained comment listing them
          had already drifted: it omitted temps, whea, restorepoint and memtest.
        - plugins insert work before and after the server-affecting steps, which needs a
          defined ordering rather than a position in a file.
        - the briefing builds panels from what steps produced.

    Execution order stays obvious because it is the filename prefix, which reads
    top-to-bottom in any directory listing. Reading the run in order means reading the
    folder in order.

    The run context
    ---------------
    Each Action receives $ctx, a hashtable shared across the whole run. Steps that need
    to hand data onward write into it.

    This is not incidental. Step bodies used to be scriptblocks invoked in a child scope,
    where `$x += ...` silently created a local copy and the caller never saw it - a trap
    that had already caused a real bug: servers were stopped inside a step, collected
    into a variable the restart loop outside the step could not see, and on any run that
    did not reboot they were never restarted. A hashtable mutates in place and crosses
    the boundary correctly, so the trap cannot recur.
#>

$script:StepOnly = @()
$script:StepSkip = @()

function Get-MaintStep {
    <#
    .SYNOPSIS
        Loads every step descriptor from a directory, in execution order.

    .DESCRIPTION
        A step file that fails to load is reported and skipped rather than aborting
        discovery: one malformed step must not take the whole run with it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        Write-MaintLog "No step directory at $Path" 'WARN'
        return @()
    }

    $steps = New-Object System.Collections.Generic.List[object]

    foreach ($file in (Get-ChildItem -LiteralPath $Path -Filter '*.ps1' -File | Sort-Object Name)) {
        try {
            $descriptor = & $file.FullName
            if (-not $descriptor) {
                Write-MaintLog "  step $($file.Name) returned nothing; ignored" 'WARN'
                continue
            }
            foreach ($required in @('Key', 'Title', 'Action')) {
                if (-not $descriptor.$required) {
                    throw "descriptor is missing '$required'"
                }
            }
            if (-not $descriptor.Contains('Order') -or $null -eq $descriptor.Order) {
                # Filename prefix is the default order, so renaming a file re-sequences it.
                $prefix = ($file.BaseName -split '-')[0]
                $descriptor.Order = if ($prefix -match '^\d+$') { [int]$prefix } else { 500 }
            }
            $descriptor.File = $file.Name
            $steps.Add([pscustomobject]$descriptor)
        } catch {
            Write-MaintLog "  step $($file.Name) failed to load: $($_.Exception.Message)" 'FAIL'
            Add-MaintFinding -Title "Step $($file.Name) could not be loaded" `
                -Detail "$($_.Exception.Message) That step did not run. The rest of maintenance continued." `
                -Severity 'Warning'
        }
    }

    return ($steps | Sort-Object Order, File)
}

function Set-MaintStepFilter {
    <#
    .SYNOPSIS
        Restricts which steps run, so one concern can be exercised on a live box.
    #>
    [CmdletBinding()]
    param([string[]]$Only, [string[]]$Skip)
    $script:StepOnly = @($Only | Where-Object { $_ })
    $script:StepSkip = @($Skip | Where-Object { $_ })
}

function Test-MaintStepEnabled {
    [CmdletBinding()]
    param([string]$Key)
    if (-not $Key) { return $true }
    if ($script:StepSkip -and ($script:StepSkip -contains $Key)) { return $false }
    if ($script:StepOnly -and $script:StepOnly.Count -gt 0) {
        return ($script:StepOnly -contains $Key)
    }
    return $true
}

function Test-MaintStepKey {
    <#
    .SYNOPSIS
        Validates -Only / -Skip against the real key list and reports anything unknown.

    .DESCRIPTION
        A typo in -Only silently runs nothing at all, which reads exactly like a run that
        found nothing to do. Catching it up front is the difference between a clear error
        and twenty minutes of confusion.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Steps, [string[]]$Only, [string[]]$Skip)

    $known   = @($Steps | ForEach-Object { $_.Key } | Sort-Object -Unique)
    $unknown = @(@($Only) + @($Skip) | Where-Object { $_ -and $known -notcontains $_ } | Sort-Object -Unique)

    if ($unknown.Count) {
        throw ("Unknown step key(s): {0}`nKnown keys: {1}" -f ($unknown -join ', '), ($known -join ' '))
    }
    return $true
}

function Invoke-MaintStep {
    <#
    .SYNOPSIS
        Runs one step, times it, and never lets a failure kill the whole run.

    .DESCRIPTION
        Maintenance that aborts halfway leaves the machine worse off than maintenance
        that skips one step and says so. Every step is isolated.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Step,
        [Parameter(Mandatory)][hashtable]$Context
    )

    if (-not (Test-MaintStepEnabled -Key $Step.Key)) {
        Write-MaintLog "--- $($Step.Title) (skipped by filter)" 'INFO'
        return $true
    }
    if ($Step.DeepOnly -and -not $Context.IsDeep) {
        Write-MaintTrace "$($Step.Title) is deep-run only; not a deep run"
        return $true
    }

    # Set here, not only in the caller: preference variables do NOT flow from a script
    # into a module's scope, so a cmdlet called from inside this function still draws its
    # own progress bar unless the module suppresses it too. That is what paints
    # Defender's scanning banner over the log.
    $ProgressPreference = 'SilentlyContinue'
    Update-MaintenanceLock

    Write-MaintLog "--- $($Step.Title)" 'STEP'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        & $Step.Action $Context
        $sw.Stop()
        Write-MaintLog ('    done in {0:N1}s' -f $sw.Elapsed.TotalSeconds) 'OK'
        return $true
    } catch {
        $sw.Stop()
        Write-MaintLog ("    FAILED after {0:N1}s: {1}" -f $sw.Elapsed.TotalSeconds, $_.Exception.Message) 'FAIL'
        Add-MaintFinding -Title "Step failed: $($Step.Title)" -Detail $_.Exception.Message `
            -Severity 'Warning' -Source $Step.Key
        return $false
    }
}

function Invoke-MaintLongOperation {
    <#
    .SYNOPSIS
        Runs something slow while proving it is still alive.

    .DESCRIPTION
        A full antivirus scan, SFC, or DISM can run for an hour with no output. Silence
        for that long is indistinguishable from a hang, and the natural response to a
        hang is to kill it - which is how a half-finished DISM run happens.

        So the work goes into a background job and this polls it, logging elapsed time at
        a steady interval. An optional probe adds live detail from the current session,
        which is how the antivirus step can say the scan really is running rather than
        just that time is passing.

    .PARAMETER TimeoutMinutes
        Zero means wait indefinitely. Otherwise the job is stopped and the caller told.

    .OUTPUTS
        Whatever the scriptblock produced. $null if it timed out.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][scriptblock]$Action,
        [int]$HeartbeatSeconds = 60,

        # 0 means wait indefinitely. A fractional value binds to 0 on an [int], which
        # would silently turn a short limit into no limit, so this is a [double] and
        # anything negative is rejected rather than quietly ignored.
        [double]$TimeoutMinutes = 0,

        [scriptblock]$StatusProbe
    )

    if ($TimeoutMinutes -lt 0)   { throw "TimeoutMinutes cannot be negative (got $TimeoutMinutes)." }
    if ($HeartbeatSeconds -lt 1) { $HeartbeatSeconds = 1 }

    $sw  = [System.Diagnostics.Stopwatch]::StartNew()
    $job = $null
    try {
        $job = Start-Job -ScriptBlock $Action -ErrorAction Stop
    } catch {
        Write-MaintLog "    could not start '$Label' as a job: $($_.Exception.Message)" 'WARN'
        Write-MaintLog '    running it inline instead - no progress will be shown until it finishes' 'WARN'
        return (& $Action)
    }

    Write-MaintLog "    $Label started; progress every $HeartbeatSeconds s"

    while ($true) {
        if (Wait-Job -Job $job -Timeout $HeartbeatSeconds -ErrorAction SilentlyContinue) { break }

        $extra = ''
        if ($StatusProbe) {
            try {
                $probe = & $StatusProbe
                if ($probe) { $extra = " - $probe" }
            } catch { }
        }
        Update-MaintenanceLock
        Write-MaintLog ('    still running: {0:N1} min elapsed{1}' -f $sw.Elapsed.TotalMinutes, $extra)

        if ($TimeoutMinutes -gt 0 -and $sw.Elapsed.TotalMinutes -ge $TimeoutMinutes) {
            Write-MaintLog "    '$Label' passed its $TimeoutMinutes minute limit. Stopping it." 'WARN'
            Add-MaintFinding -Title "$Label timed out" `
                -Detail "Stopped after $TimeoutMinutes minutes so the rest of maintenance could finish. On a slow or very full disk this can be normal; raise the limit in maintenance.json if it recurs." `
                -Severity 'Warning'
            try { Stop-Job   -Job $job -ErrorAction SilentlyContinue } catch { }
            try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
            $sw.Stop()
            return $null
        }
    }

    $sw.Stop()
    $out = $null
    try { $out = Receive-Job -Job $job -ErrorAction SilentlyContinue } catch { }
    try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
    Write-MaintLog ('    {0} finished in {1:N1} min' -f $Label, $sw.Elapsed.TotalMinutes) 'OK'
    return $out
}

function Test-MaintChangeAllowed {
    <#
    .SYNOPSIS
        Whether a step may actually change something, logging the intent under -WhatIf.

    .DESCRIPTION
        Steps cannot use $PSCmdlet.ShouldProcess: their bodies are scriptblocks invoked
        by the runner, so there is no cmdlet of their own to ask. This is the one
        replacement, deliberately a single predicate rather than a $ctx.WhatIf test
        written out at each of the thirty-odd call sites - because the value of -WhatIf
        is entirely in it being honoured *everywhere*, and a check that is easy to write
        correctly is a check that gets written.

        Phrase the action as the verb it would perform: "update Defender signatures",
        "delete 412 MB of temporary files". Under -WhatIf that string is the whole
        report, so it should read as a sentence a human can judge.

    .EXAMPLE
        if (Test-MaintChangeAllowed $ctx 'update Defender signatures') {
            Update-MpSignature
        }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][hashtable]$Context,
        [Parameter(Mandatory, Position = 1)][string]$Action
    )

    if ($Context.WhatIf) {
        Write-MaintLog "  [WhatIf] would $Action"
        return $false
    }
    return $true
}

Export-ModuleMember -Function Get-MaintStep, Set-MaintStepFilter, Test-MaintStepEnabled,
                              Test-MaintStepKey, Invoke-MaintStep, Invoke-MaintLongOperation,
                              Test-MaintChangeAllowed
