<#
.SYNOPSIS
    Handles automaint: links clicked from the briefing.

.DESCRIPTION
    A briefing card can offer an action as a link rather than a command to copy and
    paste. The URL is parsed conservatively and mapped onto a small fixed set of verbs;
    it is never passed to a shell.

    That restraint is the whole design. A protocol handler is reachable by any web page
    the user visits, so the URL has to be treated as hostile input: only known verbs run,
    step keys must match a strict pattern, and nothing from the URL ever reaches
    Invoke-Expression or a command line.

.EXAMPLE
    automaint:run
    automaint:run?only=cleanup,deepcache
    automaint:briefing
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Url,
    [string]$Root
)

$ErrorActionPreference = 'Stop'

if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }
$entry = Join-Path $Root 'Maintenance.ps1'

if (-not $Url) { return }

# automaint:run?only=cleanup  ->  verb 'run', query 'only=cleanup'
$stripped = $Url -replace '^automaint:', '' -replace '^//', ''
$verb     = ($stripped -split '\?', 2)[0].Trim('/').ToLower()
$query    = if ($stripped -match '\?') { ($stripped -split '\?', 2)[1] } else { '' }

$argList = New-Object System.Collections.Generic.List[string]
$argList.Add('-ExecutionPolicy'); $argList.Add('Bypass')
$argList.Add('-NoProfile')
$argList.Add('-File');            $argList.Add($entry)

switch ($verb) {
    'run'      { $argList.Add('-Run') }
    'briefing' { $argList.Add('-Briefing') }
    'debloat'  { $argList.Add('-Debloat') }
    'verify'   { $argList.Add('-Verify') }
    default {
        # An unknown verb is silently ignored rather than guessed at. This handler can be
        # invoked by any page the browser loads.
        return
    }
}

if ($verb -eq 'run' -and $query -match '(?:^|&)only=([^&]+)') {
    # Step keys only: lowercase letters, digits and hyphens, comma separated. Anything
    # else is discarded rather than sanitised, because a "cleaned" value that still runs
    # is a worse outcome than one that does not run at all.
    $only = [uri]::UnescapeDataString($Matches[1])
    if ($only -match '^[a-z0-9,\-]+$') {
        $argList.Add('-Only')
        $argList.Add($only)
    }
}

Start-Process -FilePath 'powershell.exe' -ArgumentList $argList.ToArray() -Verb RunAs
