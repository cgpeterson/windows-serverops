<#
.SYNOPSIS
    Moves the newest fortnightly snapshot backups onto a removable drive.

.DESCRIPTION
    Launched from the button in the maintenance report, or by hand. It:

      1. waits for a removable drive if one is not already plugged in
      2. copies each server's newest snapshot_ archive to <drive>\backups\
      3. verifies the copy by SHA-256 before touching the original
      4. deletes the local copy only after that hash matches

    Verify-then-delete is the whole point. A move that trusts the copy silently is how
    people end up with a corrupt archive on a thumb drive and nothing at home.

    Daily backups are left alone - they are replaced nightly anyway. Only the
    fortnightly snapshots are worth carrying off the machine.

.PARAMETER KeepLocal
    Copy instead of move: leave the local snapshot in place.

.PARAMETER DriveLetter
    Target a specific removable drive instead of auto-detecting.

.PARAMETER WaitSeconds
    How long to wait for a drive to be plugged in. Default 120. Zero means do not wait.

.EXAMPLE
    .\Copy-BackupToUsb.ps1
    .\Copy-BackupToUsb.ps1 -KeepLocal
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigPath,
    [string]$DriveLetter,
    [switch]$KeepLocal,
    [int]$WaitSeconds = 120,
    [switch]$NoPause
)
# --- $PSScriptRoot-based defaults ------------------------------------------------
# Resolved here rather than in param(): Windows PowerShell 5.1 binds parameter
# defaults before $PSScriptRoot exists when this script is launched via
# `powershell.exe -File`, which made these blow up at binding time (and silently
# killed the scheduled tasks). Doing it in the body behaves the same under -File,
# -Command and dot-sourcing.
$ProjectRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if ([string]::IsNullOrEmpty($ConfigPath)) { $ConfigPath = (Join-Path $ProjectRoot 'config\maintenance.json') }


$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

function Say { param([string]$m, [string]$c = 'Gray') Write-Host $m -ForegroundColor $c }
function Size { param([double]$b)
    if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    return ('{0:N0} KB' -f ($b / 1KB))
}

$host.UI.RawUI.WindowTitle = 'Automated Maintenance - backup to USB'
Say ''
Say '  Move fortnightly backups to a removable drive' 'Cyan'
Say '  ---------------------------------------------' 'Cyan'
Say ''

# ---------------------------------------------------------------- where the backups are

$backupDir = Join-Path $ProjectRoot 'backups'
try {
    $cfg = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json
    if ($cfg.paths -and $cfg.paths.backups) { $backupDir = $cfg.paths.backups }
} catch { }

if (-not (Test-Path -LiteralPath $backupDir)) {
    Say "  No backup folder found at $backupDir" 'Red'
    if (-not $NoPause) { Read-Host '  Press Enter to close' }
    exit 1
}

$snapshots = @(Get-ChildItem -LiteralPath $backupDir -Recurse -Filter '*_snapshot_*.zip' -File -ErrorAction SilentlyContinue |
               Group-Object DirectoryName |
               ForEach-Object { $_.Group | Sort-Object LastWriteTime -Descending | Select-Object -First 1 })

if ($snapshots.Count -eq 0) {
    Say '  No snapshot backups found yet.' 'Yellow'
    Say '  Snapshots are created by the 14-day deep maintenance run.' 'Gray'
    Say "  Looked in: $backupDir" 'Gray'
    if (-not $NoPause) { Read-Host '  Press Enter to close' }
    exit 0
}

$totalBytes = ($snapshots | Measure-Object -Property Length -Sum).Sum
Say ("  Found {0} snapshot(s), {1} total:" -f $snapshots.Count, (Size $totalBytes))
foreach ($s in $snapshots) {
    Say ("    {0,-46} {1,10}  {2:yyyy-MM-dd}" -f $s.Name, (Size $s.Length), $s.LastWriteTime)
}
Say ''

# ------------------------------------------------------------------- find the USB drive

function Get-RemovableDrive {
    try {
        return @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=2' -ErrorAction Stop |
                 Where-Object { $_.Size -gt 0 })
    } catch { return @() }
}

$target = $null

if ($DriveLetter) {
    $dl = $DriveLetter.TrimEnd(':', '\') + ':'
    $target = Get-RemovableDrive | Where-Object { $_.DeviceID -eq $dl } | Select-Object -First 1
    if (-not $target) {
        Say "  $dl is not a removable drive." 'Red'
        if (-not $NoPause) { Read-Host '  Press Enter to close' }
        exit 1
    }
} else {
    $drives = @(Get-RemovableDrive)
    if ($drives.Count -eq 0 -and $WaitSeconds -gt 0) {
        Say '  Plug in a thumb drive now. Waiting...' 'Yellow'
        $deadline = (Get-Date).AddSeconds($WaitSeconds)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 2
            $drives = @(Get-RemovableDrive)
            if ($drives.Count -gt 0) { Say '  Drive detected.' 'Green'; break }
        }
    }

    if ($drives.Count -eq 0) {
        Say '  No removable drive found.' 'Red'
        if (-not $NoPause) { Read-Host '  Press Enter to close' }
        exit 1
    }
    if ($drives.Count -eq 1) {
        $target = $drives[0]
    } else {
        Say '  More than one removable drive is connected:' 'Yellow'
        for ($i = 0; $i -lt $drives.Count; $i++) {
            Say ("    [{0}] {1} {2}  {3} free" -f ($i + 1), $drives[$i].DeviceID, $drives[$i].VolumeName, (Size ([double]$drives[$i].FreeSpace)))
        }
        $pick = Read-Host '  Which one? Enter the number'
        $idx = 0
        if (-not [int]::TryParse($pick, [ref]$idx) -or $idx -lt 1 -or $idx -gt $drives.Count) {
            Say '  Not a valid choice.' 'Red'
            if (-not $NoPause) { Read-Host '  Press Enter to close' }
            exit 1
        }
        $target = $drives[$idx - 1]
    }
}

$freeSpace = [double]$target.FreeSpace
Say ("  Target: {0} {1} ({2} free)" -f $target.DeviceID, $target.VolumeName, (Size $freeSpace)) 'Green'

if ($freeSpace -lt ($totalBytes * 1.05)) {
    Say ("  Not enough room: need about {0}, have {1}." -f (Size ($totalBytes * 1.05)), (Size $freeSpace)) 'Red'
    Say '  Free some space on the drive, or use a bigger one.' 'Gray'
    if (-not $NoPause) { Read-Host '  Press Enter to close' }
    exit 1
}

$destDir = Join-Path "$($target.DeviceID)\" 'backups'
if (-not (Test-Path -LiteralPath $destDir)) {
    if ($PSCmdlet.ShouldProcess($destDir, 'create folder')) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    }
}
Say ''

# --------------------------------------------------------------- copy, verify, then move

$copied = 0; $failed = 0; $removed = 0
foreach ($s in $snapshots) {
    $dest = Join-Path $destDir $s.Name
    Say ("  {0}" -f $s.Name)
    Say ("    copying {0} ..." -f (Size $s.Length))

    if (-not $PSCmdlet.ShouldProcess($s.FullName, "copy to $dest")) { continue }

    try {
        Copy-Item -LiteralPath $s.FullName -Destination $dest -Force -ErrorAction Stop
    } catch {
        Say "    COPY FAILED: $($_.Exception.Message)" 'Red'
        $failed++
        continue
    }

    Say '    verifying hash ...'
    try {
        $srcHash = (Get-FileHash -LiteralPath $s.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
        $dstHash = (Get-FileHash -LiteralPath $dest        -Algorithm SHA256 -ErrorAction Stop).Hash
    } catch {
        Say "    could not hash: $($_.Exception.Message)" 'Red'
        $failed++
        continue
    }

    if ($srcHash -ne $dstHash) {
        Say '    HASH MISMATCH - the copy is not identical. Local file left alone.' 'Red'
        Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
        $failed++
        continue
    }

    Say '    verified' 'Green'
    $copied++

    if (-not $KeepLocal) {
        try {
            Remove-Item -LiteralPath $s.FullName -Force -ErrorAction Stop
            Say '    local copy removed' 'Gray'
            $removed++
        } catch {
            Say "    could not remove the local copy: $($_.Exception.Message)" 'Yellow'
        }
    }
    Say ''
}

# ------------------------------------------------------------------------------ summary

Say ''
Say '  ---------------------------------------------' 'Cyan'
Say ("  Verified onto {0}: {1}" -f $target.DeviceID, $copied) $(if ($copied) { 'Green' } else { 'Yellow' })
if ($removed -gt 0) { Say ("  Removed locally    : {0}" -f $removed) }
if ($KeepLocal)     { Say '  Local copies kept (-KeepLocal)' }
if ($failed -gt 0)  { Say ("  Failed             : {0}" -f $failed) 'Red' }
Say ("  Destination        : {0}" -f $destDir)
Say '  ---------------------------------------------' 'Cyan'
Say ''
Say '  Eject the drive before unplugging it.' 'Gray'
Say ''

if (-not $NoPause) { Read-Host '  Press Enter to close' }
