<#
.SYNOPSIS
    Storage cleanup and save management for a Windows Palworld dedicated server.

.DESCRIPTION
    Four jobs, in this order:

      1. Archive  - zip the current SaveGames folder to a backup location.
      2. Rotate   - delete archives older than the retention count.
      3. Prune    - trim Palworld's own "backup" folder, which the game creates a new
                    snapshot in on every world save and NEVER cleans up. On a long-lived
                    server this is usually the single biggest space consumer.
      4. Sweep    - delete stale Logs and Crashes.

    DRY RUN BY DEFAULT. Nothing is deleted unless you pass -Apply.

.PARAMETER ServerRoot
    Path to the PalServer folder (the one containing Pal\Saved). Auto-detected from the
    Steam library if omitted.

.PARAMETER BackupTo
    Where zip archives are written. Defaults to <Documents>\PalworldBackups.

.PARAMETER KeepArchives
    How many zip archives to retain. Default 14.

.PARAMETER KeepAutoBackups
    How many of Palworld's own backup snapshots to retain per world. Default 30.

.PARAMETER LogRetentionDays
    Delete Logs and Crashes older than this many days. Default 7.

.PARAMETER SkipArchive
    Skip creating a new zip. Useful if you only want the pruning half.

.PARAMETER Apply
    Actually make changes. Without this, the script only reports what it would do.

.EXAMPLE
    .\Palworld-Maintenance.ps1
    Dry run. Shows exactly what would be archived and deleted, and how much space it frees.

.EXAMPLE
    .\Palworld-Maintenance.ps1 -Apply

.EXAMPLE
    .\Palworld-Maintenance.ps1 -Apply -KeepAutoBackups 10 -LogRetentionDays 3

.NOTES
    Best run while the server is stopped, e.g. wired into your existing restart window,
    so the zip is guaranteed to be a consistent snapshot. The script warns if the server
    process is live.
#>

[CmdletBinding()]
param(
    [string]$ServerRoot,
    [string]$BackupTo = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PalworldBackups'),
    [int]$KeepArchives = 14,
    [int]$KeepAutoBackups = 30,
    [int]$LogRetentionDays = 7,
    [switch]$SkipArchive,
    [switch]$Apply
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
$script:Freed          = 0.0

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N2} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function Get-DirSizeBytes {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 0.0 }
    try {
        $m = Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue |
             Measure-Object -Property Length -Sum
        if ($null -eq $m.Sum) { return 0.0 }
        return [double]$m.Sum
    } catch { return 0.0 }
}

function Write-Step {
    param([string]$Text)
    Write-Host ''
    Write-Host "== $Text" -ForegroundColor Cyan
}

function Remove-Target {
    <# Deletes a file or folder, accounting for freed space. Honours -Apply. #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Label = ''
    )
    if (-not (Test-Path -LiteralPath $Path)) { return }

    $size = if (Test-Path -LiteralPath $Path -PathType Container) {
        Get-DirSizeBytes $Path
    } else {
        [double](Get-Item -LiteralPath $Path -Force).Length
    }

    $prefix = if ($Apply) { 'DELETE ' } else { 'would delete' }
    Write-Host ("  $prefix {0,10}  {1}{2}" -f (Format-Size $size), $Path, $Label)

    if ($Apply) {
        try {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
            $script:Freed += $size
        } catch {
            Write-Host ("    FAILED: {0}" -f $_.Exception.Message) -ForegroundColor Red
            return
        }
    } else {
        $script:Freed += $size
    }
}

function Get-SteamLibraryPaths {
    $libs = New-Object System.Collections.Generic.List[string]
    $steamRoot = $null
    foreach ($key in 'HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam') {
        try {
            $props = Get-ItemProperty -Path $key -ErrorAction Stop
            $p = if ($props.SteamPath) { $props.SteamPath } else { $props.InstallPath }
            if ($p -and (Test-Path -LiteralPath $p)) { $steamRoot = $p; break }
        } catch { }
    }
    if (-not $steamRoot) {
        foreach ($guess in "${env:ProgramFiles(x86)}\Steam", "$env:ProgramFiles\Steam", 'C:\Steam') {
            if ($guess -and (Test-Path -LiteralPath $guess)) { $steamRoot = $guess; break }
        }
    }
    if ($steamRoot) {
        $libs.Add((Join-Path $steamRoot 'steamapps'))
        $vdf = Join-Path $steamRoot 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $vdf) {
            foreach ($line in (Get-Content -LiteralPath $vdf -ErrorAction SilentlyContinue)) {
                if ($line -match '"path"\s+"(.+?)"') {
                    $sa = Join-Path ($Matches[1] -replace '\\\\', '\') 'steamapps'
                    if (Test-Path -LiteralPath $sa) { $libs.Add($sa) }
                }
            }
        }
    }
    return ($libs | Sort-Object -Unique)
}

function Resolve-ServerRoot {
    param([string]$Hint)
    if ($Hint) {
        if (Test-Path -LiteralPath (Join-Path $Hint 'Pal\Saved')) { return $Hint }
        throw "No Pal\Saved found under '$Hint'. Point -ServerRoot at the PalServer folder."
    }
    foreach ($lib in (Get-SteamLibraryPaths)) {
        foreach ($name in 'PalServer', 'Palworld') {
            $c = Join-Path $lib "common\$name"
            if (Test-Path -LiteralPath (Join-Path $c 'Pal\Saved')) { return $c }
        }
    }
    throw 'Could not auto-detect the PalServer install. Re-run with -ServerRoot "D:\path\to\PalServer".'
}

# ------------------------------------------------------------------------------- start

Write-Host ''
Write-Host '################################################################'
Write-Host '  Palworld Server Maintenance'
if ($Apply) {
    Write-Host '  MODE: APPLY - changes will be made' -ForegroundColor Yellow
} else {
    Write-Host '  MODE: DRY RUN - nothing will be changed. Add -Apply to commit.' -ForegroundColor Green
}
Write-Host '################################################################'

$root = Resolve-ServerRoot -Hint $ServerRoot
$saved = Join-Path $root 'Pal\Saved'
Write-Host ''
Write-Host "Server root : $root"
Write-Host "Saved data  : $saved"
Write-Host "Backups to  : $BackupTo"

$live = @()
foreach ($pname in 'PalServer-Win64-Shipping-Cmd', 'PalServer-Win64-Shipping', 'PalServer') {
    $live += @(Get-Process -Name $pname -ErrorAction SilentlyContinue)
}
if ($live.Count -gt 0) {
    Write-Host ''
    Write-Host 'WARNING: the server is running right now.' -ForegroundColor Yellow
    Write-Host '  Pruning old backups and logs is safe, but a zip taken mid-save can capture' -ForegroundColor Yellow
    Write-Host '  a half-written Level.sav. For a guaranteed-clean archive, run this during' -ForegroundColor Yellow
    Write-Host '  your restart window while the process is down.' -ForegroundColor Yellow
}

$before = @{}
try {
    Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop | ForEach-Object {
        $before[$_.DeviceID] = [double]$_.FreeSpace
    }
} catch { }

# ------------------------------------------------------------------------- 1. archive

$saveGames = Join-Path $saved 'SaveGames'

if ($SkipArchive) {
    Write-Step 'Step 1/4  Archive save data  (skipped)'
} elseif (-not (Test-Path -LiteralPath $saveGames)) {
    Write-Step 'Step 1/4  Archive save data'
    Write-Host "  No SaveGames folder at $saveGames - nothing to archive." -ForegroundColor Yellow
} else {
    Write-Step 'Step 1/4  Archive save data'
    $stamp   = Get-Date -Format 'yyyy-MM-dd_HHmmss'
    $zipPath = Join-Path $BackupTo "palworld-saves_$stamp.zip"
    $srcSize = Get-DirSizeBytes $saveGames
    Write-Host ("  Source  : {0} ({1})" -f $saveGames, (Format-Size $srcSize))
    Write-Host ("  Archive : {0}" -f $zipPath)

    if ($Apply) {
        try {
            if (-not (Test-Path -LiteralPath $BackupTo)) {
                New-Item -ItemType Directory -Path $BackupTo -Force | Out-Null
            }
            # Stage a copy first so an in-flight game save cannot break the zip mid-read.
            $staging = Join-Path $env:TEMP "palsave_stage_$stamp"
            Copy-Item -LiteralPath $saveGames -Destination $staging -Recurse -Force -ErrorAction Stop
            Compress-Archive -Path (Join-Path $staging '*') -DestinationPath $zipPath -CompressionLevel Optimal -Force -ErrorAction Stop
            Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue

            $zipSize = [double](Get-Item -LiteralPath $zipPath).Length
            $ratio = if ($srcSize -gt 0) { 100 * $zipSize / $srcSize } else { 0 }
            Write-Host ("  Created : {0}  ({1:N0}% of source)" -f (Format-Size $zipSize), $ratio) -ForegroundColor Green
        } catch {
            Write-Host ("  FAILED: {0}" -f $_.Exception.Message) -ForegroundColor Red
        }
    } else {
        Write-Host '  would create this archive'
    }
}

# -------------------------------------------------------------------------- 2. rotate

Write-Step "Step 2/4  Rotate archives  (keep newest $KeepArchives)"
if (Test-Path -LiteralPath $BackupTo) {
    $archives = @(Get-ChildItem -LiteralPath $BackupTo -Filter 'palworld-saves_*.zip' -File -ErrorAction SilentlyContinue |
                  Sort-Object -Property LastWriteTime -Descending)
    Write-Host ("  {0} archive(s) present, {1} total" -f $archives.Count, (Format-Size (($archives | Measure-Object -Property Length -Sum).Sum)))
    if ($archives.Count -gt $KeepArchives) {
        foreach ($old in ($archives | Select-Object -Skip $KeepArchives)) {
            Remove-Target -Path $old.FullName -Label ("   [{0:yyyy-MM-dd}]" -f $old.LastWriteTime)
        }
    } else {
        Write-Host '  Nothing to rotate.'
    }
} else {
    Write-Host '  No backup folder yet.'
}

# --------------------------------------------------------------- 3. prune auto-backups

Write-Step "Step 3/4  Prune Palworld's own backup snapshots  (keep newest $KeepAutoBackups per world)"
Write-Host "  Palworld writes a snapshot here on every world save and never removes them."

$worlds = @()
if (Test-Path -LiteralPath $saveGames) {
    $worlds = @(Get-ChildItem -LiteralPath $saveGames -Directory -Recurse -Depth 2 -Force -ErrorAction SilentlyContinue |
                Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'Level.sav') })
}

if ($worlds.Count -eq 0) {
    Write-Host '  No worlds found.'
}

foreach ($world in $worlds) {
    Write-Host ''
    Write-Host ("  World {0}" -f $world.Name)
    $lvl = Join-Path $world.FullName 'Level.sav'
    if (Test-Path -LiteralPath $lvl) {
        Write-Host ("    Level.sav is {0}" -f (Format-Size ([double](Get-Item -LiteralPath $lvl).Length)))
    }

    $bak = Join-Path $world.FullName 'backup'
    if (-not (Test-Path -LiteralPath $bak)) {
        Write-Host '    No backup folder.'
        continue
    }

    $snaps = @(Get-ChildItem -LiteralPath $bak -Force -ErrorAction SilentlyContinue |
               Sort-Object -Property LastWriteTime -Descending)
    Write-Host ("    {0} snapshot(s), {1} total" -f $snaps.Count, (Format-Size (Get-DirSizeBytes $bak)))

    if ($snaps.Count -gt $KeepAutoBackups) {
        $doomed = @($snaps | Select-Object -Skip $KeepAutoBackups)
        Write-Host ("    {0} snapshot(s) beyond the keep count:" -f $doomed.Count)
        foreach ($s in $doomed) { Remove-Target -Path $s.FullName }
    } else {
        Write-Host '    Within the keep count, nothing to prune.'
    }
}

# ---------------------------------------------------------------------------- 4. sweep

Write-Step "Step 4/4  Sweep logs and crash dumps older than $LogRetentionDays day(s)"
$cutoff = (Get-Date).AddDays(-$LogRetentionDays)

foreach ($sub in 'Logs', 'Crashes') {
    $p = Join-Path $saved $sub
    if (-not (Test-Path -LiteralPath $p)) {
        Write-Host "  $sub : not present"
        continue
    }
    Write-Host ("  {0} : {1} currently" -f $sub, (Format-Size (Get-DirSizeBytes $p)))
    $stale = @(Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue |
               Where-Object { $_.LastWriteTime -lt $cutoff })
    if ($stale.Count -eq 0) {
        Write-Host '    Nothing older than the cutoff.'
    }
    foreach ($s in $stale) { Remove-Target -Path $s.FullName }
}

# Steam leftovers that are pure cache and safe to drop.
foreach ($lib in (Get-SteamLibraryPaths)) {
    foreach ($sub in 'downloading', 'temp') {
        $p = Join-Path $lib $sub
        if ((Test-Path -LiteralPath $p) -and ((Get-DirSizeBytes $p) -gt 1MB)) {
            Write-Host ''
            Write-Host "  Steam $sub cache:"
            Remove-Target -Path $p
        }
    }
}

# ------------------------------------------------------------------------------ summary

Write-Host ''
Write-Host '################################################################'
if ($Apply) {
    Write-Host ("  Freed: {0}" -f (Format-Size $script:Freed)) -ForegroundColor Green
} else {
    Write-Host ("  Would free: {0}" -f (Format-Size $script:Freed)) -ForegroundColor Green
    Write-Host '  Re-run with -Apply to actually do it.' -ForegroundColor Yellow
}

try {
    Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop | ForEach-Object {
        $size = [double]$_.Size
        $free = [double]$_.FreeSpace
        $delta = if ($before.ContainsKey($_.DeviceID)) { $free - $before[$_.DeviceID] } else { 0 }
        $note = if ($delta -gt 1MB) { (' (+{0} this run)' -f (Format-Size $delta)) } else { '' }
        Write-Host ("  {0} free {1} of {2}{3}" -f $_.DeviceID, (Format-Size $free), (Format-Size $size), $note)
    }
} catch { }
Write-Host '################################################################'
Write-Host ''
