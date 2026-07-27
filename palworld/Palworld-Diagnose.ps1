<#
.SYNOPSIS
    Read-only health and performance report for a Windows PC running a Palworld dedicated server.

.DESCRIPTION
    Collects hardware, memory, disk, storage-hog, Palworld install/save/backup, server
    process, and Windows performance-setting information into a single text report.

    This script CHANGES NOTHING. It only reads and reports.

.PARAMETER OutFile
    Where to write the report. Defaults to the Desktop.

.PARAMETER SkipDriveScan
    Skip the "largest folders" scan, which is the slow part (can take several minutes
    on a large drive).

.PARAMETER TopFolders
    How many of the largest folders to list per drive. Default 20.

.EXAMPLE
    .\Palworld-Diagnose.ps1

.EXAMPLE
    .\Palworld-Diagnose.ps1 -SkipDriveScan

.NOTES
    Run from PowerShell. Running as Administrator gives a more complete report but is
    not required. If Windows blocks the script, run:
        powershell -ExecutionPolicy Bypass -File .\Palworld-Diagnose.ps1
#>

[CmdletBinding()]
param(
    [string]$OutFile = (Join-Path ([Environment]::GetFolderPath('Desktop')) 'palworld-diagnostic-report.txt'),
    [switch]$SkipDriveScan,
    [int]$TopFolders = 20
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
$script:Report         = New-Object System.Collections.Generic.List[string]

# ----------------------------------------------------------------------------- helpers

function Add-Line {
    param([string]$Text = '')
    $script:Report.Add($Text)
    Write-Host $Text
}

function Add-Section {
    param([string]$Title)
    Add-Line ''
    Add-Line ('=' * 78)
    Add-Line ("  $Title")
    Add-Line ('=' * 78)
}

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { return ('{0,8:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0,8:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0,8:N2} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0,8:N2} KB' -f ($Bytes / 1KB)) }
    return ('{0,8:N0} B ' -f $Bytes)
}

function Get-DirSizeBytes {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    try {
        $m = Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue |
             Measure-Object -Property Length -Sum
        if ($null -eq $m.Sum) { return 0 }
        return [double]$m.Sum
    } catch { return 0 }
}

function Get-DirFileCount {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    try {
        return @(Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue).Count
    } catch { return 0 }
}

function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

# ------------------------------------------------------------------- steam / palworld

function Get-SteamLibraryPaths {
    $libs = New-Object System.Collections.Generic.List[string]

    $steamRoot = $null
    foreach ($key in 'HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam') {
        try {
            $p = (Get-ItemProperty -Path $key -ErrorAction Stop).SteamPath
            if (-not $p) { $p = (Get-ItemProperty -Path $key -ErrorAction Stop).InstallPath }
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
                    $p = $Matches[1] -replace '\\\\', '\'
                    $sa = Join-Path $p 'steamapps'
                    if (Test-Path -LiteralPath $sa) { $libs.Add($sa) }
                }
            }
        }
    }

    return ($libs | Sort-Object -Unique)
}

function Find-PalServerRoots {
    $roots = New-Object System.Collections.Generic.List[string]

    foreach ($lib in (Get-SteamLibraryPaths)) {
        foreach ($name in 'PalServer', 'Palworld') {
            $candidate = Join-Path $lib "common\$name"
            if (Test-Path -LiteralPath (Join-Path $candidate 'Pal\Saved')) { $roots.Add($candidate) }
        }
    }

    # Also catch a server launched from somewhere unusual, via its running process.
    foreach ($pname in 'PalServer-Win64-Shipping-Cmd', 'PalServer-Win64-Shipping', 'PalServer') {
        foreach ($proc in (Get-Process -Name $pname -ErrorAction SilentlyContinue)) {
            try {
                $exe = $proc.Path
                if ($exe) {
                    $dir = Split-Path $exe -Parent
                    while ($dir -and (Split-Path $dir -Parent)) {
                        if (Test-Path -LiteralPath (Join-Path $dir 'Pal\Saved')) { $roots.Add($dir); break }
                        $dir = Split-Path $dir -Parent
                    }
                }
            } catch { }
        }
    }

    return ($roots | Sort-Object -Unique)
}

# ------------------------------------------------------------------------------ report

Add-Line "Palworld Server / PC Diagnostic Report"
Add-Line ("Generated : {0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
Add-Line ("Computer  : {0}" -f $env:COMPUTERNAME)
Add-Line ("User      : {0}" -f $env:USERNAME)
Add-Line ("PS version: {0}" -f $PSVersionTable.PSVersion)
Add-Line ("Elevated  : {0}" -f (Test-IsAdmin))

# ---- system
Add-Section 'SYSTEM'
try {
    $os  = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $cs  = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    $cpu = Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1

    $totalRamBytes = [double]$cs.TotalPhysicalMemory
    $freeRamBytes  = [double]$os.FreePhysicalMemory * 1KB
    $usedRamBytes  = $totalRamBytes - $freeRamBytes
    $uptime        = (Get-Date) - $os.LastBootUpTime

    Add-Line ("OS            : {0} (build {1})" -f $os.Caption, $os.BuildNumber)
    Add-Line ("Model         : {0} {1}" -f $cs.Manufacturer, $cs.Model)
    Add-Line ("CPU           : {0}" -f $cpu.Name.Trim())
    Add-Line ("  Cores       : {0} physical / {1} logical @ {2} MHz base" -f $cpu.NumberOfCores, $cpu.NumberOfLogicalProcessors, $cpu.MaxClockSpeed)
    Add-Line ("RAM total     : {0}" -f (Format-Size $totalRamBytes))
    Add-Line ("RAM in use    : {0} ({1:N1}%)" -f (Format-Size $usedRamBytes), (100 * $usedRamBytes / $totalRamBytes))
    Add-Line ("RAM free      : {0}" -f (Format-Size $freeRamBytes))
    Add-Line ("Uptime        : {0}d {1}h {2}m" -f $uptime.Days, $uptime.Hours, $uptime.Minutes)
} catch {
    Add-Line "Could not read system info: $($_.Exception.Message)"
}

try {
    Add-Line ''
    Add-Line 'Installed memory modules:'
    Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop | ForEach-Object {
        Add-Line ("  {0,-12} {1,-10} {2} MT/s  slot {3}" -f (Format-Size ([double]$_.Capacity)).Trim(), $_.Manufacturer, $_.Speed, $_.DeviceLocator)
    }
} catch { }

# ---- memory pressure
Add-Section 'MEMORY PRESSURE'
try {
    $os = Get-CimInstance Win32_OperatingSystem
    $commitTotal = [double]$os.TotalVirtualMemorySize * 1KB
    $commitFree  = [double]$os.FreeVirtualMemory * 1KB
    Add-Line ("Commit limit  : {0}" -f (Format-Size $commitTotal))
    Add-Line ("Commit in use : {0}" -f (Format-Size ($commitTotal - $commitFree)))
    Add-Line ''

    $pf = Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue
    if ($pf) {
        foreach ($p in $pf) {
            Add-Line ("Page file     : {0} - allocated {1}, peak used {2}" -f $p.Name, (Format-Size ([double]$p.AllocatedBaseSize * 1MB)), (Format-Size ([double]$p.PeakUsage * 1MB)))
        }
    } else {
        Add-Line 'Page file     : none reported (system-managed or disabled)'
    }
    $auto = (Get-CimInstance Win32_ComputerSystem).AutomaticManagedPagefile
    Add-Line ("Auto-managed  : {0}" -f $auto)
} catch {
    Add-Line "Could not read memory pressure info: $($_.Exception.Message)"
}

Add-Line ''
Add-Line 'Top 15 processes by working set:'
Add-Line ('{0,-34} {1,>7} {2,>13} {3,>13}' -f 'Process', 'PID', 'WorkingSet', 'Private')
Get-Process -ErrorAction SilentlyContinue |
    Sort-Object -Property WorkingSet64 -Descending |
    Select-Object -First 15 |
    ForEach-Object {
        Add-Line ('{0,-34} {1,7} {2,13} {3,13}' -f $_.ProcessName, $_.Id, (Format-Size $_.WorkingSet64).Trim(), (Format-Size $_.PrivateMemorySize64).Trim())
    }

# ---- disks
Add-Section 'DISKS'
try {
    Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop | ForEach-Object {
        $size = [double]$_.Size
        $free = [double]$_.FreeSpace
        $pct  = if ($size -gt 0) { 100 * $free / $size } else { 0 }
        $flag = if ($pct -lt 10) { '  <-- LOW SPACE' } elseif ($pct -lt 20) { '  <-- getting tight' } else { '' }
        Add-Line ("{0} {1,-14} total {2}   free {3}  ({4:N1}% free){5}" -f $_.DeviceID, $_.VolumeName, (Format-Size $size), (Format-Size $free), $pct, $flag)
    }
} catch {
    Add-Line "Could not read logical disks: $($_.Exception.Message)"
}

Add-Line ''
try {
    Add-Line 'Physical disks:'
    Get-PhysicalDisk -ErrorAction Stop | ForEach-Object {
        Add-Line ("  {0,-40} {1,-8} {2,-8} health={3}" -f $_.FriendlyName, $_.MediaType, (Format-Size ([double]$_.Size)).Trim(), $_.HealthStatus)
    }
} catch {
    Add-Line '  (Get-PhysicalDisk unavailable - needs a newer Windows or elevation)'
}

# ---- storage hogs
if (-not $SkipDriveScan) {
    Add-Section 'LARGEST FOLDERS'
    Add-Line 'Scanning. This is the slow part; a few minutes per drive is normal.'
    $drives = Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue |
              Select-Object -ExpandProperty DeviceID

    foreach ($d in $drives) {
        Add-Line ''
        Add-Line ("--- $d\ ---")
        $results = New-Object System.Collections.Generic.List[object]
        $tops = Get-ChildItem -LiteralPath "$d\" -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -notin @('$Recycle.Bin', 'System Volume Information', 'Config.Msi') }

        foreach ($top in $tops) {
            Write-Host ("    sizing {0} ..." -f $top.FullName) -ForegroundColor DarkGray
            # For big container folders, report one level deeper so the result is actionable.
            if ($top.Name -in @('Program Files', 'Program Files (x86)', 'Users', 'ProgramData', 'SteamLibrary', 'Games', 'steamapps')) {
                $kids = Get-ChildItem -LiteralPath $top.FullName -Directory -Force -ErrorAction SilentlyContinue
                foreach ($kid in $kids) {
                    $results.Add([pscustomobject]@{ Path = $kid.FullName; Bytes = (Get-DirSizeBytes $kid.FullName) })
                }
            } else {
                $results.Add([pscustomobject]@{ Path = $top.FullName; Bytes = (Get-DirSizeBytes $top.FullName) })
            }
        }

        $results | Sort-Object -Property Bytes -Descending | Select-Object -First $TopFolders | ForEach-Object {
            Add-Line ("  {0}  {1}" -f (Format-Size $_.Bytes), $_.Path)
        }
    }
} else {
    Add-Section 'LARGEST FOLDERS'
    Add-Line 'Skipped (-SkipDriveScan).'
}

# ---- recycle bin + temp
Add-Section 'RECLAIMABLE SPACE'
foreach ($item in @(
    @{ Name = 'User TEMP';            Path = $env:TEMP },
    @{ Name = 'Windows TEMP';         Path = "$env:SystemRoot\Temp" },
    @{ Name = 'Windows Update cache'; Path = "$env:SystemRoot\SoftwareDistribution\Download" },
    @{ Name = 'CrashDumps';           Path = "$env:LOCALAPPDATA\CrashDumps" },
    @{ Name = 'Recycle Bin';          Path = 'C:\$Recycle.Bin' }
)) {
    if (Test-Path -LiteralPath $item.Path) {
        Add-Line ("{0}  {1,-22} {2}" -f (Format-Size (Get-DirSizeBytes $item.Path)), $item.Name, $item.Path)
    }
}

foreach ($lib in (Get-SteamLibraryPaths)) {
    foreach ($sub in 'downloading', 'temp', 'shadercache') {
        $p = Join-Path $lib $sub
        if (Test-Path -LiteralPath $p) {
            Add-Line ("{0}  {1,-22} {2}" -f (Format-Size (Get-DirSizeBytes $p)), "Steam $sub", $p)
        }
    }
}

# ---- palworld
Add-Section 'PALWORLD DEDICATED SERVER'
$roots = Find-PalServerRoots
if (-not $roots -or $roots.Count -eq 0) {
    Add-Line 'No PalServer installation found in any detected Steam library.'
    Add-Line 'Steam libraries checked:'
    foreach ($l in (Get-SteamLibraryPaths)) { Add-Line "  $l" }
    Add-Line ''
    Add-Line 'If the server lives elsewhere, note its folder path and re-run against it manually.'
} else {
    foreach ($root in $roots) {
        Add-Line ''
        Add-Line ("Server root : {0}" -f $root)
        Add-Line ("Install size: {0}" -f (Format-Size (Get-DirSizeBytes $root)))

        $saved = Join-Path $root 'Pal\Saved'
        foreach ($sub in 'SaveGames', 'Logs', 'Crashes', 'Config') {
            $p = Join-Path $saved $sub
            if (Test-Path -LiteralPath $p) {
                Add-Line ("  {0,-10} {1}   ({2} files)" -f $sub, (Format-Size (Get-DirSizeBytes $p)), (Get-DirFileCount $p))
            }
        }

        # World-by-world breakdown
        $sg = Join-Path $saved 'SaveGames'
        if (Test-Path -LiteralPath $sg) {
            foreach ($worldDir in (Get-ChildItem -LiteralPath $sg -Directory -Recurse -Depth 1 -Force -ErrorAction SilentlyContinue |
                                   Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'Level.sav') })) {
                Add-Line ''
                Add-Line ("  World: {0}" -f $worldDir.Name)
                Add-Line ("    path        : {0}" -f $worldDir.FullName)
                Add-Line ("    total size  : {0}" -f (Format-Size (Get-DirSizeBytes $worldDir.FullName)))

                foreach ($f in 'Level.sav', 'LevelMeta.sav', 'WorldOption.sav') {
                    $fp = Join-Path $worldDir.FullName $f
                    if (Test-Path -LiteralPath $fp) {
                        $len = (Get-Item -LiteralPath $fp).Length
                        $warn = if ($f -eq 'Level.sav' -and $len -gt 100MB) { '  <-- very large, expect long save pauses' }
                                elseif ($f -eq 'Level.sav' -and $len -gt 50MB) { '  <-- large' }
                                else { '' }
                        Add-Line ("    {0,-14}: {1}{2}" -f $f, (Format-Size ([double]$len)), $warn)
                    }
                }

                $players = Join-Path $worldDir.FullName 'Players'
                if (Test-Path -LiteralPath $players) {
                    $pc = @(Get-ChildItem -LiteralPath $players -Filter '*.sav' -File -ErrorAction SilentlyContinue).Count
                    Add-Line ("    Players     : {0} save files, {1}" -f $pc, (Format-Size (Get-DirSizeBytes $players)))
                }

                $bak = Join-Path $worldDir.FullName 'backup'
                if (Test-Path -LiteralPath $bak) {
                    $bc  = @(Get-ChildItem -LiteralPath $bak -Directory -Force -ErrorAction SilentlyContinue).Count
                    $bsz = Get-DirSizeBytes $bak
                    $warn = if ($bc -gt 200) { '  <-- Palworld never prunes this; prime cleanup target' } else { '' }
                    Add-Line ("    backup/     : {0} snapshots, {1}{2}" -f $bc, (Format-Size $bsz), $warn)
                }
            }
        }

        # Config files, echoed verbatim
        $cfg = Join-Path $saved 'Config\WindowsServer'
        foreach ($name in 'PalWorldSettings.ini', 'Engine.ini', 'Game.ini') {
            $cp = Join-Path $cfg $name
            Add-Line ''
            if (Test-Path -LiteralPath $cp) {
                Add-Line ("  --- $name ---")
                foreach ($line in (Get-Content -LiteralPath $cp -ErrorAction SilentlyContinue)) {
                    Add-Line ("    $line")
                }
            } else {
                Add-Line ("  --- $name --- (not present)")
            }
        }
    }
}

# ---- server processes
Add-Section 'SERVER PROCESSES'
$found = $false
foreach ($pname in 'PalServer-Win64-Shipping-Cmd', 'PalServer-Win64-Shipping', 'PalServer', 'steamcmd') {
    foreach ($proc in (Get-Process -Name $pname -ErrorAction SilentlyContinue)) {
        $found = $true
        $start = $null
        try { $start = $proc.StartTime } catch { }
        Add-Line ("{0} (PID {1})" -f $proc.ProcessName, $proc.Id)
        Add-Line ("  working set   : {0}" -f (Format-Size $proc.WorkingSet64))
        Add-Line ("  private bytes : {0}" -f (Format-Size $proc.PrivateMemorySize64))
        Add-Line ("  peak WS       : {0}" -f (Format-Size $proc.PeakWorkingSet64))
        Add-Line ("  threads       : {0}" -f $proc.Threads.Count)
        Add-Line ("  handles       : {0}" -f $proc.HandleCount)
        Add-Line ("  priority      : {0}" -f $proc.PriorityClass)
        Add-Line ("  affinity mask : {0}" -f $proc.ProcessorAffinity)
        if ($start) {
            $run = (Get-Date) - $start
            Add-Line ("  started       : {0}  (running {1}d {2}h {3}m)" -f $start, $run.Days, $run.Hours, $run.Minutes)
        } else {
            Add-Line '  started       : unavailable'
        }
        try { Add-Line ("  total CPU time: {0}" -f $proc.TotalProcessorTime) } catch { }
        try { Add-Line ("  image         : {0}" -f $proc.Path) } catch { }
        Add-Line ''
    }
}
if (-not $found) { Add-Line 'No Palworld server process is currently running.' }

# ---- windows performance settings
Add-Section 'WINDOWS PERFORMANCE SETTINGS'
try {
    $plans = powercfg /list 2>$null
    foreach ($l in $plans) { if ($l.Trim()) { Add-Line "  $l" } }
} catch { Add-Line '  powercfg unavailable' }

Add-Line ''
try {
    $mem = Get-CimInstance Win32_OperatingSystem
    Add-Line ("Free physical memory : {0}" -f (Format-Size ([double]$mem.FreePhysicalMemory * 1KB)))
} catch { }

try {
    $defender = Get-MpPreference -ErrorAction Stop
    Add-Line ''
    Add-Line 'Defender exclusion paths:'
    if ($defender.ExclusionPath) {
        foreach ($e in $defender.ExclusionPath) { Add-Line "  $e" }
    } else {
        Add-Line '  (none) <-- adding the PalServer folder usually helps disk/CPU'
    }
    Add-Line ("Real-time monitoring disabled: {0}" -f $defender.DisableRealtimeMonitoring)
} catch {
    Add-Line ''
    Add-Line 'Defender settings unavailable (needs elevation, or a third-party AV is active).'
}

Add-Line ''
Add-Line 'Startup programs (these compete for RAM on a server box):'
try {
    Get-CimInstance Win32_StartupCommand -ErrorAction Stop |
        Sort-Object -Property Name |
        ForEach-Object { Add-Line ("  {0,-34} {1}" -f $_.Name, $_.Command) }
} catch { Add-Line '  (unavailable)' }

Add-Line ''
Add-Line 'Scheduled tasks that mention Palworld or Pal:'
try {
    Get-ScheduledTask -ErrorAction Stop |
        Where-Object { $_.TaskName -match 'pal' -or $_.TaskPath -match 'pal' } |
        ForEach-Object {
            $info = $_ | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
            Add-Line ("  {0,-40} state={1} last={2}" -f $_.TaskName, $_.State, $info.LastRunTime)
        }
} catch { Add-Line '  (unavailable)' }

# ---- recent stability events
Add-Section 'RECENT STABILITY EVENTS (last 7 days)'
try {
    $since = (Get-Date).AddDays(-7)
    $events = Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2; StartTime = $since } -MaxEvents 40 -ErrorAction Stop
    if ($events) {
        foreach ($e in $events) {
            $msg = ($e.Message -split "`n")[0]
            if ($msg.Length -gt 110) { $msg = $msg.Substring(0, 110) + '...' }
            Add-Line ("  {0}  [{1}] {2}" -f $e.TimeCreated.ToString('MM-dd HH:mm'), $e.ProviderName, $msg)
        }
    } else {
        Add-Line '  No critical or error events in the System log. Good sign.'
    }
} catch {
    Add-Line '  Could not read the System event log (usually needs elevation).'
}

# ---- write out
Add-Section 'END OF REPORT'
try {
    $script:Report | Set-Content -LiteralPath $OutFile -Encoding UTF8
    Write-Host ''
    Write-Host "Report saved to: $OutFile" -ForegroundColor Green
    Write-Host 'Send that file back to Claude and it can tune from real numbers.' -ForegroundColor Green
} catch {
    Write-Host "Could not write report to $OutFile : $($_.Exception.Message)" -ForegroundColor Red
}
