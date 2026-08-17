<#
    Util.psm1

    Sizing, formatting and guarded deletion. No knowledge of what is being maintained.
#>

function Format-MaintSize {
    [CmdletBinding()]
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function Get-MaintDirSize {
    [CmdletBinding()]
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return 0.0 }
    try {
        $m = Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue |
             Measure-Object -Property Length -Sum
        if ($null -eq $m -or $null -eq $m.Sum) { return 0.0 }
        return [double]$m.Sum
    } catch { return 0.0 }
}

function Clear-MaintPath {
    <#
    .SYNOPSIS
        Deletes files under a path, optionally only those older than N days, accounting
        for freed space and honouring -WhatIf.

    .DESCRIPTION
        Files in use are skipped silently rather than treated as errors, which is normal
        for temp folders on a running system.

    .OUTPUTS
        Bytes freed.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        # AllowEmptyString, because an unset environment variable in the SYSTEM context
        # should skip one target rather than abort the entire cleanup step.
        [Parameter(Mandatory)][AllowEmptyString()][string]$Path,
        [int]$OlderThanDays = 0,
        [string]$Label,
        [switch]$RemoveEmptyDirs
    )

    if ([string]::IsNullOrWhiteSpace($Path)) { return 0.0 }
    if (-not (Test-Path -LiteralPath $Path)) { return 0.0 }
    if (-not $Label) { $Label = $Path }

    $cutoff  = (Get-Date).AddDays(-$OlderThanDays)
    $freed   = 0.0
    $skipped = 0
    $removed = 0

    try {
        $files = Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue
    } catch {
        Write-MaintLog "    cannot enumerate $Path" 'WARN'
        return 0.0
    }

    foreach ($f in $files) {
        if ($OlderThanDays -gt 0 -and $f.LastWriteTime -ge $cutoff) { continue }
        $len = [double]$f.Length
        if ($PSCmdlet.ShouldProcess($f.FullName, 'delete')) {
            try {
                Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
                $freed += $len
                $removed++
            } catch {
                $skipped++
            }
        } else {
            $freed += $len
            $removed++
        }
    }

    if ($RemoveEmptyDirs) {
        try {
            Get-ChildItem -LiteralPath $Path -Recurse -Force -Directory -ErrorAction SilentlyContinue |
                Sort-Object -Property { $_.FullName.Length } -Descending |
                ForEach-Object {
                    $hasChildren = @(Get-ChildItem -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue).Count
                    if ($hasChildren -eq 0 -and $PSCmdlet.ShouldProcess($_.FullName, 'remove empty dir')) {
                        Remove-Item -LiteralPath $_.FullName -Force -Recurse -ErrorAction SilentlyContinue
                    }
                }
        } catch { }
    }

    $msg = "    $Label - freed $(Format-MaintSize $freed) from $removed file(s)"
    if ($skipped -gt 0) { $msg += ", $skipped in use and skipped" }
    Write-MaintLog $msg
    Add-MaintFreed $freed
    return $freed
}

function Get-MaintFileAge {
    <#
    .SYNOPSIS
        Age of a file in days, or $null if it does not exist.

    .DESCRIPTION
        Used by the freshness checks that keep generated artefacts from going stale -
        the debloat list in particular, which was regenerating only on the fortnightly
        deep run and so described a machine two weeks out of date.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        return ((Get-Date) - (Get-Item -LiteralPath $Path).LastWriteTime).TotalDays
    } catch { return $null }
}

Export-ModuleMember -Function Format-MaintSize, Get-MaintDirSize, Clear-MaintPath, Get-MaintFileAge
