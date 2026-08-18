<#
    Logging.psm1

    Timestamped logging to console, an archive file, and a single always-current live
    file that can be tailed while a run is in progress.

    Lifted from MaintenanceCore.psm1 unchanged in behaviour. The only difference is that
    it no longer builds any path itself - callers pass paths obtained from Paths.psm1.
#>

$script:LogPath     = $null
$script:LiveLogPath = $null
$script:TraceOn     = $false
$script:RunMode     = 'Daily'
$script:StartTime   = Get-Date

function Initialize-MaintLog {
    <#
    .SYNOPSIS
        Opens the log for a run.

    .PARAMETER LivePath
        A single always-current log that mirrors this run line by line. Truncated at the
        start of each run, so `Get-Content -Wait` on it shows whatever is running now
        without having to work out tonight's archive filename first.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Mode = 'Daily',
        [string]$LivePath,
        [switch]$Trace
    )

    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $script:LogPath     = $Path
    $script:LiveLogPath = $LivePath
    $script:TraceOn     = [bool]$Trace
    $script:RunMode     = $Mode
    $script:StartTime   = Get-Date

    if ($LivePath) {
        try {
            $ldir = Split-Path -Path $LivePath -Parent
            if ($ldir -and -not (Test-Path -LiteralPath $ldir)) {
                New-Item -ItemType Directory -Path $ldir -Force | Out-Null
            }
            Set-Content -LiteralPath $LivePath -Encoding UTF8 -ErrorAction Stop -WhatIf:$false -Value (
                '=== run started {0} ({1}) - archive: {2} ===' -f `
                (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Mode, $Path)
        } catch {
            $script:LiveLogPath = $null
        }
    }
}

function Write-MaintLog {
    <#
    .SYNOPSIS
        Timestamped log line to console, archive and live file.

    .PARAMETER Level
        INFO, OK, WARN, FAIL, STEP. Levels other than INFO/OK also surface in the report.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Message,

        # Position is load-bearing: this is called as `Write-MaintLog 'text' 'WARN'`
        # throughout. Without it the second argument has nowhere to bind and every
        # non-INFO log line throws instead of logging.
        [Parameter(Position = 1)]
        [ValidateSet('INFO', 'OK', 'WARN', 'FAIL', 'STEP')][string]$Level = 'INFO'
    )

    $line = '{0} [{1,-4}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message

    $color = switch ($Level) {
        'OK'   { 'Green'  }
        'WARN' { 'Yellow' }
        'FAIL' { 'Red'    }
        'STEP' { 'Cyan'   }
        default { 'Gray'  }
    }
    Write-Host $line -ForegroundColor $color

    # -WhatIf:$false throughout, deliberately. -WhatIf means "do not change the machine
    # you are maintaining", and a log is not part of that machine - it is the record of
    # what the run decided. Without this the preference propagates into every write and a
    # dry run produces no log at all, while burying its actual output under a "What if:
    # Performing the operation Add Content" line for each of its own log lines. The one
    # mode whose entire purpose is to be read became the one mode you could not read.
    if ($script:LogPath) {
        try { Add-Content -LiteralPath $script:LogPath -Value $line -ErrorAction Stop -WhatIf:$false } catch { }
    }

    # Mirrored, not moved: if the run dies the archive still holds everything written up
    # to that point, and the live file still shows where it stopped.
    if ($script:LiveLogPath) {
        try { Add-Content -LiteralPath $script:LiveLogPath -Value $line -ErrorAction Stop -WhatIf:$false } catch { }
    }
}

function Write-MaintTrace {
    <#
    .SYNOPSIS
        Detail-level line, written only when tracing is on. Use for per-operation noise
        that would drown the normal log but is what you want when diagnosing.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Message)
    if (-not $script:TraceOn) { return }
    Write-MaintLog "    . $Message" 'INFO'
}

function Get-MaintRunMode   { return $script:RunMode }
function Get-MaintStartTime { return $script:StartTime }
function Get-MaintLogPath   { return $script:LogPath }

Export-ModuleMember -Function Initialize-MaintLog, Write-MaintLog, Write-MaintTrace,
                              Get-MaintRunMode, Get-MaintStartTime, Get-MaintLogPath
