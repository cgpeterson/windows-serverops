<#
    Paths.psm1

    The only module in this project allowed to produce a filesystem path.

    Everything else asks for a path by name. That is what makes the suite survive being
    moved to another drive, cloned to a new machine, or reinstalled around: there is
    exactly one file to reason about when a location changes, and `Select-String` for a
    drive letter across src\ should match nothing but this file.

    Two rules hold the guarantee up:

      1. No caller ever builds a path from a literal. It calls Get-MaintPath.
      2. Volumes are identified by their UniqueId, never by drive letter. A letter is a
         label Windows hands out in mount order; it is not identity. Re-image a machine
         and C: may be a different disk, while the UniqueId still names the same one.
#>

# Deliberately no Set-StrictMode: config objects come from ConvertFrom-Json and are
# probed for optional keys throughout. Strict mode turns every absent optional key into
# a terminating error.

$script:Paths      = @{}
$script:Root       = $null
$script:VolumeCache = $null

function Initialize-MaintPaths {
    <#
    .SYNOPSIS
        Resolves every named location once, at startup. Must run before Get-MaintPath.

    .DESCRIPTION
        Order of precedence for each location:

            1. an absolute path in profile\maintenance.local.json under "paths"
            2. the default, which is always relative to the install root

        The install root is derived from this module's own location, not from the
        current directory and not from a literal. Move the folder and it follows.

    .PARAMETER Root
        Override the install root. Used by tests; not used in normal operation.
    #>
    [CmdletBinding()]
    param([string]$Root)

    if (-not $Root) {
        # $PSScriptRoot is src\Modules; the install root is two levels up.
        $Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    }
    $script:Root = $Root

    $profileDir = Join-Path $Root 'profile'
    $localCfg   = $null
    $localPath  = Join-Path $profileDir 'maintenance.local.json'
    if (Test-Path -LiteralPath $localPath) {
        try {
            $localCfg = Get-Content -LiteralPath $localPath -Raw -ErrorAction Stop | ConvertFrom-Json
        } catch {
            Write-Warning "profile\maintenance.local.json is not valid JSON and was ignored: $($_.Exception.Message)"
        }
    }

    $defaults = [ordered]@{
        Root     = $Root
        Profile  = $profileDir
        Plugins  = Join-Path $profileDir 'plugins'
        Logs     = Join-Path $Root 'logs'
        Reports  = Join-Path $Root 'reports'
        Backups  = Join-Path $Root 'backups'
        Steps    = Join-Path $Root 'src\Steps'
        Panels   = Join-Path $Root 'src\Panels'
        Config   = Join-Path $Root 'config'
    }

    foreach ($name in @($defaults.Keys)) {
        $configured = $null
        if ($localCfg -and $localCfg.paths) {
            $configured = $localCfg.paths.PSObject.Properties |
                          Where-Object { $_.Name -eq $name } |
                          Select-Object -ExpandProperty Value -ErrorAction SilentlyContinue
        }
        $script:Paths[$name] = Resolve-WritableDirectory -Configured $configured -Fallback $defaults[$name] -Label $name
    }

    # Single files, derived rather than configured, so they cannot drift apart from the
    # directory they belong to.
    $script:Paths['State']    = Join-Path $script:Paths['Profile'] 'state.json'
    $script:Paths['LockFile'] = Join-Path $script:Paths['Logs']    'maintenance.lock'
    $script:Paths['History']  = Join-Path $script:Paths['Reports'] 'history.jsonl'

    return $script:Paths
}

function Resolve-WritableDirectory {
    <#
    .SYNOPSIS
        Returns a directory that exists and can be written to, creating it if needed.

    .DESCRIPTION
        If the configured location cannot be created - a drive letter that no longer
        exists, a permissions problem, a disconnected share - it falls back to the
        default rather than losing the run's output. That case is not hypothetical: it
        is exactly what replacing a disk does.

        The fallback is announced, not silent. A run that quietly writes its reports
        somewhere other than where you configured them is worse than one that says so.
    #>
    [CmdletBinding()]
    param([string]$Configured, [Parameter(Mandatory)][string]$Fallback, [string]$Label)

    foreach ($candidate in @($Configured, $Fallback)) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        try {
            if (-not (Test-Path -LiteralPath $candidate)) {
                New-Item -ItemType Directory -Path $candidate -Force -ErrorAction Stop | Out-Null
            }
            if ($Configured -and $candidate -ne $Configured) {
                Write-Warning "$Label path '$Configured' is unusable; falling back to '$candidate'."
            }
            return $candidate
        } catch { }
    }
    throw "No usable directory for '$Label'. Tried '$Configured' then '$Fallback'."
}

function Get-MaintPath {
    <#
    .SYNOPSIS
        Returns a named location. The only supported way to obtain a path.

    .PARAMETER Name
        Root, Profile, Plugins, Logs, Reports, Backups, Steps, Panels, Config,
        State, LockFile, History.

    .PARAMETER ChildPath
        Optional leaf appended to the named location.

    .EXAMPLE
        Get-MaintPath Reports -ChildPath 'latest.html'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Name,
        [Parameter(Position = 1)][string]$ChildPath
    )

    if (-not $script:Paths.Count) {
        throw 'Initialize-MaintPaths has not run. Call it before any path is requested.'
    }
    if (-not $script:Paths.ContainsKey($Name)) {
        throw "Unknown path '$Name'. Known: $(($script:Paths.Keys | Sort-Object) -join ', ')"
    }

    $base = $script:Paths[$Name]
    if ($ChildPath) { return (Join-Path $base $ChildPath) }
    return $base
}

function Get-MaintPathTable {
    <#
    .SYNOPSIS
        Every resolved location, for the report and for -Verify.
    #>
    [CmdletBinding()] param()
    $script:Paths.GetEnumerator() | Sort-Object Name | ForEach-Object {
        [pscustomobject]@{
            Name   = $_.Key
            Path   = $_.Value
            Exists = Test-Path -LiteralPath $_.Value
        }
    }
}

# ------------------------------------------------------------------- volume identity

function Get-MaintVolume {
    <#
    .SYNOPSIS
        Fixed volumes, keyed by a stable identity rather than by drive letter.

    .DESCRIPTION
        Returns one row per fixed volume carrying both the identity that persists
        (UniqueId, and the disk serial behind it) and the label that does not
        (DriveLetter). History and trending key on VolumeId; only display uses the
        letter.

        This is what stops a re-lettered or re-imaged disk from starting a fresh trend
        line and silently discarding months of history.
    #>
    [CmdletBinding()] param([switch]$Refresh)

    if ($script:VolumeCache -and -not $Refresh) { return $script:VolumeCache }

    $rows = New-Object System.Collections.Generic.List[object]

    # Map partition -> disk once, so each volume can name the physical device under it.
    $diskByPartition = @{}
    try {
        foreach ($p in (Get-Partition -ErrorAction Stop)) {
            if ($p.DriveLetter) { $diskByPartition[[string]$p.DriveLetter] = $p.DiskNumber }
        }
    } catch { }

    $physicalBySerial = @{}
    try {
        foreach ($d in (Get-PhysicalDisk -ErrorAction Stop)) {
            $physicalBySerial[[string]$d.DeviceId] = $d
        }
    } catch { }

    foreach ($v in (Get-Volume -ErrorAction SilentlyContinue |
                    Where-Object { $_.DriveType -eq 'Fixed' -and $_.DriveLetter })) {

        $letter   = [string]$v.DriveLetter
        $diskNum  = if ($diskByPartition.ContainsKey($letter)) { $diskByPartition[$letter] } else { $null }
        $physical = if ($null -ne $diskNum -and $physicalBySerial.ContainsKey([string]$diskNum)) {
                        $physicalBySerial[[string]$diskNum]
                    } else { $null }

        # UniqueId is the volume's own stable identity. Fall back through decreasingly
        # stable options rather than giving up - a volume with no usable identity would
        # be excluded from trending entirely, which is worse than a weaker key.
        $volumeId = $v.UniqueId
        if (-not $volumeId) { $volumeId = $v.Path }
        if (-not $volumeId) { $volumeId = "letter:$letter" }

        $rows.Add([pscustomobject]@{
            VolumeId     = $volumeId
            DriveLetter  = $letter
            Label        = $v.FileSystemLabel
            SizeBytes    = [double]$v.Size
            FreeBytes    = [double]$v.SizeRemaining
            FileSystem   = $v.FileSystem
            DiskNumber   = $diskNum
            Model        = if ($physical) { $physical.FriendlyName } else { $null }
            MediaType    = if ($physical) { [string]$physical.MediaType } else { 'Unknown' }
            BusType      = if ($physical) { [string]$physical.BusType }   else { 'Unknown' }
            SerialNumber = if ($physical) { $physical.SerialNumber }      else { $null }
        })
    }

    $script:VolumeCache = $rows.ToArray()
    return $script:VolumeCache
}

function Get-MaintMachineFingerprint {
    <#
    .SYNOPSIS
        A stable identifier for "this set of hardware".

    .DESCRIPTION
        Written into every history record. When it changes, the machine underneath the
        history changed, and trends must not be drawn across the boundary.

        This project's own history contains exactly that discontinuity: the run on
        2026-07-27 recorded three volumes across two spinning disks and an SSD; every
        run after it recorded one NVMe. Averaging free space or temperature across that
        line produces a number describing no machine that ever existed.

        Built from disk serials plus the motherboard serial. Adding a disk changes it,
        which is intended - a new disk is a different machine for trending purposes.
    #>
    [CmdletBinding()] param()

    $parts = New-Object System.Collections.Generic.List[string]
    try {
        foreach ($d in (Get-PhysicalDisk -ErrorAction Stop | Sort-Object DeviceId)) {
            $id = if ($d.SerialNumber) { $d.SerialNumber.Trim() } else { $d.FriendlyName }
            if ($id) { $parts.Add($id) }
        }
    } catch { }
    try {
        $bb = Get-CimInstance Win32_BaseBoard -ErrorAction Stop
        if ($bb.SerialNumber) { $parts.Add($bb.SerialNumber.Trim()) }
    } catch { }

    if (-not $parts.Count) { return 'unknown' }

    $raw  = ($parts | Sort-Object) -join '|'
    $sha  = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($raw))
        return -join ($hash[0..7] | ForEach-Object { $_.ToString('x2') })
    } finally { $sha.Dispose() }
}

Export-ModuleMember -Function Initialize-MaintPaths, Get-MaintPath, Get-MaintPathTable,
                              Resolve-WritableDirectory, Get-MaintVolume,
                              Get-MaintMachineFingerprint
