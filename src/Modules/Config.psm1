<#
    Config.psm1

    Loading, merging and reading configuration, plus persisting run state.

    Configuration comes from two files and they have different jobs:

        config\maintenance.json          defaults, tracked in git, edited by the project
        profile\maintenance.local.json   your overrides, never tracked, survives a reinstall

    Merging them means the defaults can improve without stepping on local choices, and
    the local file stays small enough to actually read - it holds only what differs.
    That is what makes profile\ portable: it is the diff between this machine and the
    project's defaults, not a second copy of everything.

    Get-ConfigValue lives here rather than in ServerControl.psm1, where it used to be.
    It is a general accessor and had no business living in the game-server module; that
    placement was the reason a pure PC-health run still had to import server code.
#>

$script:Config = $null
$script:State  = $null

function Get-MaintConfig {
    <#
    .SYNOPSIS
        Loads a JSON config file and returns it as an object. Returns $null if absent.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json)
    } catch {
        throw "Config at $Path is not valid JSON: $($_.Exception.Message)"
    }
}

function Initialize-MaintConfig {
    <#
    .SYNOPSIS
        Loads defaults, applies local overrides, and caches the result for the run.

    .DESCRIPTION
        Overrides are merged key by key, recursing into nested objects. A local file
        that sets only `temperature.thresholds.NVMe.warn` changes exactly that and
        inherits everything else.

        Arrays replace rather than merge. An override that says "these are my backup
        sets" means those and not those-plus-the-defaults; appending would make it
        impossible to remove a default entry.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$DefaultsPath,
        [string]$LocalPath
    )

    $defaults = Get-MaintConfig -Path $DefaultsPath
    if (-not $defaults) { throw "Missing the default config at $DefaultsPath" }

    if ($LocalPath -and (Test-Path -LiteralPath $LocalPath)) {
        $local = Get-MaintConfig -Path $LocalPath
        if ($local) { $defaults = Merge-ConfigObject -Base $defaults -Override $local }
    }

    $script:Config = $defaults
    return $script:Config
}

function Merge-ConfigObject {
    <#
    .SYNOPSIS
        Returns Base with Override applied, recursing into nested objects.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Base, [Parameter(Mandatory)]$Override)

    foreach ($prop in $Override.PSObject.Properties) {
        # Keys beginning with _ are commentary. maintenance.json uses them heavily to
        # explain why each default is what it is; they must not become settings.
        if ($prop.Name -like '_*') { continue }

        $existing = $Base.PSObject.Properties[$prop.Name]

        $bothObjects = $existing -and
                       $existing.Value -is [psobject] -and
                       $prop.Value     -is [psobject] -and
                       $existing.Value -isnot [array] -and
                       $prop.Value     -isnot [array]

        if ($bothObjects) {
            $merged = Merge-ConfigObject -Base $existing.Value -Override $prop.Value
            $Base | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $merged -Force
        } else {
            $Base | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value -Force
        }
    }
    return $Base
}

function Get-MaintSetting {
    <#
    .SYNOPSIS
        Reads a setting from the merged config by dotted path, with a default.

    .DESCRIPTION
        Replaces the `Get-ConfigValue $cfg.health 'lowDiskWarnPercent' 15` pattern, which
        needed the caller to hold a reference to the right sub-object and blew up when an
        intermediate key was absent.

    .EXAMPLE
        Get-MaintSetting 'temperature.thresholds.NVMe.warn' 70
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Path,
        [Parameter(Position = 1)]$Default = $null
    )

    if (-not $script:Config) { return $Default }

    $node = $script:Config
    foreach ($part in ($Path -split '\.')) {
        if ($null -eq $node) { return $Default }
        $prop = $node.PSObject.Properties[$part]
        if (-not $prop) { return $Default }
        $node = $prop.Value
    }
    if ($null -eq $node) { return $Default }
    return $node
}

function Get-ConfigValue {
    <#
    .SYNOPSIS
        Reads one key off an arbitrary object, with a default. For config objects that
        are not the merged run config - plugin manifests, server definitions.

    .DESCRIPTION
        Kept because it is genuinely useful on any ConvertFrom-Json object, not only on
        the run config. ServerControl.psm1 carries its own private copy of this rather
        than importing it, so the plugin stays runnable with this suite uninstalled.
        That duplication is deliberate; see the design notes in README.md.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)]$Object,
        [Parameter(Mandatory, Position = 1)][string]$Name,
        [Parameter(Position = 2)]$Default = $null
    )

    if ($null -eq $Object) { return $Default }
    $prop = $Object.PSObject.Properties[$Name]
    if (-not $prop) { return $Default }
    if ($null -eq $prop.Value) { return $Default }
    return $prop.Value
}

function Get-MaintConfigObject { return $script:Config }

# ------------------------------------------------------------------------------- state

function Initialize-MaintState {
    <#
    .SYNOPSIS
        Loads run state, creating a blank one on first run.

    .DESCRIPTION
        State is mutable machine data - last run, deep-run cadence, disk trend, the
        security drift baseline. It lives in profile\ rather than config\ because it is
        written by the tool and read by the tool, and mixing it in with hand-edited
        files made it unclear which of the two a given file was.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $state = Get-MaintConfig -Path $Path
    if (-not $state) {
        $state = [pscustomobject]@{
            firstRun    = (Get-Date).ToString('o')
            lastRun     = $null
            lastDeepRun = $null
            diskFree    = [pscustomobject]@{}
            baseline    = $null
        }
    }
    $script:State = $state
    return $script:State
}

function Save-MaintState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$State)

    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $State | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Set-MaintStateValue {
    <#
    .SYNOPSIS
        Sets one top-level key on the run state.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, $Value)
    if (-not $script:State) { throw 'Initialize-MaintState has not run.' }
    $script:State | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
}

function Get-MaintState { return $script:State }

Export-ModuleMember -Function Get-MaintConfig, Initialize-MaintConfig, Merge-ConfigObject,
                              Get-MaintSetting, Get-ConfigValue, Get-MaintConfigObject,
                              Initialize-MaintState, Save-MaintState, Set-MaintStateValue,
                              Get-MaintState
