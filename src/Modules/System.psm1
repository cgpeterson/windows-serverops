<#
    System.psm1

    Windows-level state that maintenance both depends on and changes: the maintenance
    lock, System Restore checkpoints, elevation, and pending-reboot detection.
#>

$script:ActiveLockPath = $null

# -------------------------------------------------------------------- maintenance lock

function Set-MaintenanceLock {
    <#
    .SYNOPSIS
        Declares that maintenance owns the servers right now.

    .DESCRIPTION
        External watchdogs poll for a missing server process and restart it. During
        maintenance the process is missing ON PURPOSE, and a watchdog that does not know
        that will restart the server mid-backup and leave it running into the reboot.

        This lock is the signal. It is a file rather than a mutex so that a separate
        process, started at a different time by a different account, can see it.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path, [string]$Reason = 'maintenance')

    if (-not $PSCmdlet.ShouldProcess($Path, 'take maintenance lock')) { return }
    try {
        $dir = Split-Path -Path $Path -Parent
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        [pscustomobject]@{
            taken   = (Get-Date).ToString('o')
            pid     = $PID
            reason  = $Reason
            machine = $env:COMPUTERNAME
        } | ConvertTo-Json -Compress | Set-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop
        $script:ActiveLockPath = $Path
        Write-MaintLog "Maintenance lock taken: $Path" 'INFO'
    } catch {
        Write-MaintLog "Could not take the maintenance lock: $($_.Exception.Message)" 'WARN'
    }
}

function Update-MaintenanceLock {
    <#
    .SYNOPSIS
        Touches the active lock so it stays fresh while the run is alive.

    .DESCRIPTION
        The lock is read by age, so a one-shot write is a promise with an expiry date -
        and a full antivirus scan across a few terabytes outlives any sane expiry. Once
        it lapses, a watchdog concludes the missing server is a crash and restarts it
        mid-maintenance, which is precisely what the lock exists to prevent.

        Refreshing on every step and every heartbeat makes the staleness window mean what
        it should: "no sign of life from maintenance in N minutes", not "maintenance
        started more than N minutes ago".
    #>
    [CmdletBinding()]
    param([string]$Path)
    if (-not $Path) { $Path = $script:ActiveLockPath }
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return }
    try { (Get-Item -LiteralPath $Path).LastWriteTime = Get-Date } catch { }
}

function Remove-MaintenanceLock {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    if (-not $PSCmdlet.ShouldProcess($Path, 'release maintenance lock')) { return }
    try {
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
        $script:ActiveLockPath = $null
        Write-MaintLog 'Maintenance lock released.' 'INFO'
    } catch {
        Write-MaintLog "Could not release the maintenance lock: $($_.Exception.Message)" 'WARN'
    }
}

function Test-MaintenanceLock {
    <#
    .SYNOPSIS
        True when maintenance currently owns the servers.

    .PARAMETER MaxAgeMinutes
        A lock older than this is treated as stale and ignored. Without this, a run that
        died before releasing its lock would silently disable the watchdog forever -
        trading one failure mode for a worse, quieter one.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [int]$MaxAgeMinutes = 90)

    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        return ((((Get-Date) - (Get-Item -LiteralPath $Path).LastWriteTime).TotalMinutes) -lt $MaxAgeMinutes)
    } catch { return $false }
}

# ---------------------------------------------------------------------- restore points

function Get-MaintShadowUsage {
    <#
    .SYNOPSIS
        How much disk System Restore is currently holding, and its ceiling.
    #>
    [CmdletBinding()] param()
    try {
        $ss = Get-CimInstance Win32_ShadowStorage -ErrorAction Stop | Select-Object -First 1
        if (-not $ss) { return $null }
        return @{
            Used      = [double]$ss.UsedSpace
            Allocated = [double]$ss.AllocatedSpace
            Max       = [double]$ss.MaxSpace
        }
    } catch { return $null }
}

function New-MaintRestorePoint {
    <#
    .SYNOPSIS
        Takes a System Restore checkpoint. This is what makes unattended driver and
        update installs safe rather than reckless.

    .OUTPUTS
        $true if a checkpoint exists to fall back on.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$Description = 'Automated maintenance',
        [switch]$SkipRateLimit,
        [double]$MinFreeSpaceGB = 10,
        [double]$MaxShadowStorageGB = 10
    )

    # A restore point on a nearly-full disk either fails or evicts the older points you
    # were relying on. Better to say so than to pretend one was taken.
    try {
        $sys = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'" -ErrorAction Stop
        $freeGB = [double]$sys.FreeSpace / 1GB
        if ($freeGB -lt $MinFreeSpaceGB) {
            Write-MaintLog ('  only {0:N1} GB free on {1}; skipping the restore point (needs {2} GB)' -f $freeGB, $env:SystemDrive, $MinFreeSpaceGB) 'WARN'
            Add-MaintFinding -Title 'No restore point taken - low disk space' `
                -Detail ('Only {0:N1} GB free on {1}. Automatic driver and update installs are running WITHOUT a rollback point until this is resolved.' -f $freeGB, $env:SystemDrive) `
                -Severity 'Critical'
            return $false
        }
    } catch { }

    if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'create system restore point')) { return $false }

    # Bound how much disk restore points may ever consume. Without a cap, a nightly
    # checkpoint on a small system drive quietly eats the free space it depends on - and
    # a restore point you cannot create because the disk is full is worth nothing.
    # Resizing also evicts older shadow copies immediately to fit the new ceiling.
    if ($MaxShadowStorageGB -gt 0) {
        try {
            $before = Get-MaintShadowUsage
            & vssadmin.exe resize shadowstorage /for="$env:SystemDrive" /on="$env:SystemDrive" /maxsize=${MaxShadowStorageGB}GB 2>&1 | Out-Null
            $after = Get-MaintShadowUsage
            if ($before -and $after) {
                Write-MaintLog ('  restore point storage capped at {0} GB (was using {1}, now {2})' -f $MaxShadowStorageGB, (Format-MaintSize $before.Used), (Format-MaintSize $after.Used))
            } else {
                Write-MaintLog "  restore point storage capped at $MaxShadowStorageGB GB"
            }
        } catch {
            Write-MaintLog "  could not cap restore point storage: $($_.Exception.Message)" 'WARN'
        }
    }

    try {
        if ($SkipRateLimit) {
            New-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' `
                -Name 'SystemRestorePointCreationFrequency' -Value 0 -PropertyType DWord -Force -ErrorAction SilentlyContinue | Out-Null
        }
        Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction SilentlyContinue
        Checkpoint-Computer -Description $Description -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
        Write-MaintLog '  restore point created' 'OK'
        return $true
    } catch {
        Write-MaintLog "  restore point FAILED: $($_.Exception.Message)" 'WARN'
        Add-MaintFinding -Title 'Restore point could not be created' `
            -Detail "$($_.Exception.Message) Updates and drivers still installed, but without a one-click rollback. Check that System Protection is enabled on $env:SystemDrive." `
            -Severity 'Warning'
        return $false
    }
}

# --------------------------------------------------------------------------- machine

function Test-MaintAdmin {
    [CmdletBinding()] param()
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Get-MaintPendingReboot {
    <#
    .SYNOPSIS
        True if Windows has a reboot pending from updates, servicing, or a rename queue.
    #>
    [CmdletBinding()] param()
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootInProgress'
    )
    foreach ($k in $keys) {
        if (Test-Path -LiteralPath $k) { return $true }
    }
    try {
        $v = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' `
                              -Name PendingFileRenameOperations -ErrorAction Stop
        if ($v.PendingFileRenameOperations) { return $true }
    } catch { }
    return $false
}

function Get-MaintUptime {
    <#
    .SYNOPSIS
        How long the machine has been up, as a TimeSpan. $null if it cannot be read.
    #>
    [CmdletBinding()] param()
    try {
        return ((Get-Date) - (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime)
    } catch { return $null }
}

Export-ModuleMember -Function Set-MaintenanceLock, Update-MaintenanceLock,
                              Remove-MaintenanceLock, Test-MaintenanceLock,
                              Get-MaintShadowUsage, New-MaintRestorePoint,
                              Test-MaintAdmin, Get-MaintPendingReboot, Get-MaintUptime
