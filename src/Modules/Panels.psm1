<#
    Panels.psm1

    Discovery and the shared context for briefing panels.

    A panel is one file in src\Panels\ that returns a descriptor and knows nothing about
    HTML. The renderer walks whatever it is handed, so no panel name, metric name, drive
    letter or machine-specific value appears anywhere in the rendering code. Adding a
    panel means adding a file.

    ------------------------------------------------------------------ panel contract

    Each file returns a hashtable:

        @{
            Id     = 'drives'              # stable, unique, used as the anchor
            Title  = 'Drive health'
            Order  = 20                    # defaults to the filename prefix
            Build  = { param($ctx) ... }   # returns the panel body below
        }

    Build returns:

        @{
            Status = 'ok' | 'degraded' | 'unavailable'
            Note   = 'one line under the title'
            Tiles  = @(@{ Label; Value; Note; Severity })
            Cards  = @(@{ Severity; Title; Detail; Command })
            Table  = @{ Columns = @('A','B'); Rows = @(@{A=1;B=2}) }
            Charts = @(@{ Type='line'; Title; Unit; Series=@(@{ Name; Points=@(@{x;y}) }) })
        }

    Every field is optional. A panel that returns nothing at all is dropped from the
    layout rather than rendered empty.

    Status = 'unavailable' is how self-healing surfaces. A panel whose data source has
    gone away says so and steps aside, instead of throwing or rendering a box full of
    zeroes that reads like a measurement.
#>

# No Set-StrictMode here, for the same reason History.psm1 gives: panels probe history
# records that came back from JSON for keys older records simply do not have. Under
# strict mode a missing key is a terminating error, so every panel would need a
# defensive test around every optional field - and the first record written before a
# field existed would take the whole briefing down.

function Get-MaintPanel {
    <#
    .SYNOPSIS
        Every panel descriptor found in a directory, in render order.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return , @() }

    $panels = New-Object System.Collections.Generic.List[object]

    foreach ($file in (Get-ChildItem -LiteralPath $Path -Filter '*.ps1' -File | Sort-Object Name)) {
        try {
            $descriptor = & $file.FullName
        } catch {
            Write-MaintLog "Panel $($file.Name) failed to load: $($_.Exception.Message)" 'WARN'
            continue
        }
        if (-not $descriptor -or -not $descriptor.Id) {
            Write-MaintLog "Panel $($file.Name) returned no descriptor, ignoring." 'WARN'
            continue
        }

        # Order defaults to the filename's numeric prefix, so the directory listing and
        # the render order are the same thing and cannot drift apart.
        if (-not $descriptor.Contains('Order')) {
            $descriptor.Order = if ($file.Name -match '^(\d+)') { [int]$Matches[1] } else { 500 }
        }
        $descriptor.File = $file.Name
        $panels.Add([pscustomobject]$descriptor)
    }

    return , @($panels | Sort-Object Order, File)
}

function New-MaintBriefingContext {
    <#
    .SYNOPSIS
        Everything the panels read, gathered once.

    .DESCRIPTION
        Gathered here rather than per panel so that eight panels do not each pay for
        their own history parse, and so two panels can never disagree about what "now"
        was.

        History is exposed twice on purpose. Segments carries the hardware boundaries,
        and Runs holds only the current machine's records - which is what any trend must
        be drawn from. Handing panels the full history and trusting each to re-derive the
        boundary is how the averaging bug this project already had comes back.
    #>
    [CmdletBinding()]
    param([switch]$NoPlugins)

    $historyPath = Get-MaintPath History
    $all         = @(Get-MaintHistory -Path $historyPath)
    $segments    = @(Get-MaintHistorySegment -History $all)
    $runs        = @(Get-MaintCurrentSegment -History $all | Where-Object { $_.kind -ne 'monthly' })

    $lastRun = $null
    $lastRunPath = Get-MaintPath Reports 'last-run.json'
    if (Test-Path -LiteralPath $lastRunPath) {
        try { $lastRun = Get-Content -LiteralPath $lastRunPath -Raw | ConvertFrom-Json } catch { }
    }

    return @{
        Now           = Get-Date
        Machine       = $env:COMPUTERNAME
        NoPlugins     = [bool]$NoPlugins
        History       = $all
        Segments      = $segments
        Runs          = $runs
        LastRun       = $lastRun
        Volumes       = @(Get-MaintVolume)
        Fingerprint   = Get-MaintMachineFingerprint
    }
}

function Invoke-MaintPanel {
    <#
    .SYNOPSIS
        Builds one panel, converting a failure into a visible, harmless panel.

    .DESCRIPTION
        A panel that throws must not take the briefing with it. The briefing is what gets
        read when something is already wrong, so the one time a panel is most likely to
        hit unexpected data is exactly the time the report matters most.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Panel,
        [Parameter(Mandatory)]$Context
    )

    try {
        $body = & $Panel.Build $Context
    } catch {
        return [pscustomobject]@{
            Id     = $Panel.Id
            Title  = $Panel.Title
            Status = 'unavailable'
            Note   = "This panel could not be built: $($_.Exception.Message)"
            Tiles  = @(); Cards = @(); Charts = @(); Table = $null
        }
    }

    if (-not $body) { return $null }

    return [pscustomobject]@{
        Id     = $Panel.Id
        Title  = $Panel.Title
        Status = $(if ($body.Contains('Status')) { $body.Status } else { 'ok' })
        Note   = $(if ($body.Contains('Note'))   { $body.Note }   else { $null })
        Tiles  = @(if ($body.Contains('Tiles'))  { $body.Tiles })
        Cards  = @(if ($body.Contains('Cards'))  { $body.Cards })
        Charts = @(if ($body.Contains('Charts')) { $body.Charts })
        Table  = $(if ($body.Contains('Table'))  { $body.Table }  else { $null })
    }
}

Export-ModuleMember -Function Get-MaintPanel, New-MaintBriefingContext, Invoke-MaintPanel
