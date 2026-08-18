<#
    Debloat.psm1

    A thin front for the debloat report generator.

    The generator itself stays a standalone script under src\Debloat\ rather than being
    folded in here, and that is deliberate. It is long, it is careful, and its value is
    almost entirely in accumulated judgement about which of several hundred pieces of
    software are safe to propose removing. Rewriting that into module functions would
    risk all of it to gain nothing a caller can see.

    It also has to stay runnable by hand. Reviewing removal candidates is something you
    do interactively, and a script you can run and read beats a module you have to import
    and call.

    So this module owns the wiring - where the generator lives, where its output goes,
    who is allowed to veto - and the generator owns the judgement.
#>

function New-MaintDebloatReport {
    <#
    .SYNOPSIS
        Regenerates the debloat candidate list.

    .PARAMETER ProtectedPath
        Paths that must never be offered for removal. Directory paths veto by location;
        entries of the form '::name::Something' veto by display-name substring.

    .DESCRIPTION
        Nothing here removes anything. The generator only ever writes a CSV, and applying
        it is a separate, deliberate, interactive act - which is why the two live in
        separate scripts with independently maintained protected lists.

        That duplication is intentional and documented: a stale, hand-edited or swapped
        CSV still cannot talk the applier into removing the Store. Merging the two lists
        would mean one bad edit disarms both sides of the check.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OutputPath,
        [ValidateSet('Balanced', 'Aggressive')][string]$Policy = 'Balanced',
        [int]$UnusedAfterDays = 14,
        [string[]]$ProtectedPath = @(),

        # Regex patterns matched against the display name. AlwaysKeep beats every
        # heuristic; AlwaysRemove beats every heuristic except the protected list and the
        # plugin veto, so neither can talk the tool into removing something a running
        # service depends on.
        [string[]]$AlwaysKeep = @(),
        [string[]]$AlwaysRemove = @(),

        [switch]$Quiet
    )

    $generator = Get-MaintPath Root 'src\Debloat\New-DebloatReport.ps1'
    if (-not (Test-Path -LiteralPath $generator)) {
        throw "Missing debloat generator: $generator. The install is incomplete."
    }

    $dir = Split-Path -Parent $OutputPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    & $generator -OutputPath $OutputPath -Policy $Policy `
        -UnusedAfterDays $UnusedAfterDays -ProtectedPath $ProtectedPath `
        -AlwaysKeep $AlwaysKeep -AlwaysRemove $AlwaysRemove -Quiet:$Quiet
}

Export-ModuleMember -Function New-MaintDebloatReport
