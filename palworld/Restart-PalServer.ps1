<#
    Restart-PalServer.ps1

    Scheduled restart for a Palworld 1.0 dedicated server on Windows.
    Warns players, saves the world, shuts down gracefully via the REST API,
    waits for the process to exit, then relaunches the server.

    Edit $ServerExe below to match your install path, then register the
    scheduled task (see the companion instructions).
#>

[CmdletBinding()]
param(
    [string]   $ApiBase       = 'http://127.0.0.1:8212/v1/api',
    [string]   $AdminUser     = 'admin',
    # No default on purpose. The password is read from the server's own
    # PalWorldSettings.ini below, so it lives in exactly one place and never
    # ends up committed to source control.
    [string]   $AdminPassword,
    [string]   $ServerExe     = 'C:\PalServer\PalServer.exe',
    [string[]] $ServerArgs    = @(),
    [int]      $WarnSeconds   = 300,   # warning window when players are online
    [int]      $FinalSeconds  = 60,    # countdown handed to /shutdown
    [int]      $ExitTimeout   = 120,   # grace period before force killing
    [string]   $LogPath
)

# Resolved here rather than in param(): Windows PowerShell 5.1 binds parameter defaults
# before $PSScriptRoot exists when this script is launched via `powershell.exe -File`,
# which kills it at binding time. Doing it in the body keeps the default portable and
# works under -File, -Command and dot-sourcing alike.
if ([string]::IsNullOrEmpty($LogPath)) { $LogPath = Join-Path $PSScriptRoot 'restart.log' }

# Resolve the admin password from PalWorldSettings.ini unless one was passed in.
# Order: explicit parameter, then PALSERVER_ADMIN_PASSWORD, then the ini.
if (-not $AdminPassword) {
    $AdminPassword = [Environment]::GetEnvironmentVariable('PALSERVER_ADMIN_PASSWORD', 'Machine')
}
if (-not $AdminPassword) {
    $ini = Join-Path (Split-Path -Path $ServerExe -Parent) 'Pal\Saved\Config\WindowsServer\PalWorldSettings.ini'
    if (Test-Path -LiteralPath $ini) {
        $iniText = Get-Content -LiteralPath $ini -Raw -ErrorAction SilentlyContinue
        if ($iniText -match 'AdminPassword\s*=\s*"([^"]*)"') { $AdminPassword = $Matches[1] }
    }
}
if (-not $AdminPassword) {
    Write-Host 'No admin password could be resolved. Set AdminPassword in PalWorldSettings.ini, or pass -AdminPassword.' -ForegroundColor Red
    exit 1
}

$logDir = Split-Path -Path $LogPath -Parent
if ($logDir -and -not (Test-Path $logDir)) {
    New-Item -Path $logDir -ItemType Directory -Force | Out-Null
}

function Write-Log {
    param([string] $Message)
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    try { Add-Content -Path $LogPath -Value $line -ErrorAction Stop } catch { }
}

$pair    = '{0}:{1}' -f $AdminUser, $AdminPassword
$basic   = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair))
$headers = @{ Authorization = "Basic $basic" }

function Invoke-Pal {
    param(
        [string] $Path,
        [string] $Method = 'POST',
        $Body = $null
    )
    $uri = '{0}/{1}' -f $ApiBase, $Path
    if ($null -ne $Body) {
        Invoke-RestMethod -Uri $uri -Method $Method -Headers $headers `
            -ContentType 'application/json' `
            -Body ($Body | ConvertTo-Json -Compress) -TimeoutSec 15
    }
    else {
        Invoke-RestMethod -Uri $uri -Method $Method -Headers $headers -TimeoutSec 15
    }
}

function Get-OnlineCount {
    try {
        $r = Invoke-Pal -Path 'players' -Method 'GET'
        if ($null -eq $r.players) { return 0 }
        return @($r.players).Count
    }
    catch {
        return -1   # API not answering, treat the server as down
    }
}

# Wildcard on purpose: the real binary is PalServer-Win64-Shipping-Cmd, and PalServer.exe
# is only a launcher that exits early. Matching just the launcher would report a clean
# exit while the server is still shutting down and writing saves.
$procNames = @('PalServer*')

Write-Log '--- scheduled restart triggered ---'

$online = Get-OnlineCount

if ($online -lt 0) {
    Write-Log 'REST API did not answer. Assuming the server is down, skipping to launch.'
}
else {
    Write-Log "Players online: $online"

    if ($online -gt 0) {
        $mins = [int]($WarnSeconds / 60)
        try {
            Invoke-Pal -Path 'announce' -Body @{
                message = "Scheduled restart in $mins minutes. Find somewhere safe and log off."
            } | Out-Null
            Write-Log "Warning announced, waiting $WarnSeconds seconds."
        }
        catch { Write-Log "announce failed: $($_.Exception.Message)" }

        Start-Sleep -Seconds $WarnSeconds
    }
    else {
        Write-Log 'Nobody online, skipping the warning window.'
    }

    try {
        Invoke-Pal -Path 'save' | Out-Null
        Write-Log 'World saved.'
    }
    catch { Write-Log "save failed: $($_.Exception.Message)" }

    Start-Sleep -Seconds 5

    try {
        Invoke-Pal -Path 'shutdown' -Body @{
            waittime = $FinalSeconds
            message  = 'Restarting now, back in about a minute.'
        } | Out-Null
        Write-Log "Shutdown requested with a $FinalSeconds second countdown."
    }
    catch { Write-Log "shutdown failed: $($_.Exception.Message)" }
}

# Wait for the process to go away on its own.
$deadline = (Get-Date).AddSeconds($FinalSeconds + $ExitTimeout)
while ((Get-Process -Name $procNames -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 5
}

$stuck = Get-Process -Name $procNames -ErrorAction SilentlyContinue
if ($stuck) {
    Write-Log 'Process still running past the deadline, forcing it down.'
    $stuck | Stop-Process -Force
    Start-Sleep -Seconds 10
}
else {
    Write-Log 'Server process exited cleanly.'
}

Start-Sleep -Seconds 5

if (-not (Test-Path $ServerExe)) {
    Write-Log "ServerExe not found at $ServerExe. Nothing launched, fix the path."
    exit 1
}

$workDir = Split-Path -Path $ServerExe -Parent
Write-Log "Starting $ServerExe"

# Launch detached from the scheduled task's job object. A process started with
# Start-Process is a child of the task, and Windows tears the tree down when the
# task completes, which looks exactly like "the server never came up".
# Win32_Process.Create hands the launch to WMI, so the new process outlives this script.
$cmdLine = '"{0}"' -f $ServerExe
if ($ServerArgs.Count -gt 0) {
    $cmdLine = '{0} {1}' -f $cmdLine, ($ServerArgs -join ' ')
}

$launched = $false
try {
    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine      = $cmdLine
        CurrentDirectory = $workDir
    }
    if ($r.ReturnValue -eq 0) {
        Write-Log "Launched detached, PID $($r.ProcessId)."
        $launched = $true
    }
    else {
        Write-Log "Win32_Process.Create returned $($r.ReturnValue), falling back to Start-Process."
    }
}
catch {
    Write-Log "Win32_Process.Create failed: $($_.Exception.Message). Falling back to Start-Process."
}

if (-not $launched) {
    Start-Process -FilePath $ServerExe -WorkingDirectory $workDir
}

# Confirm it actually came up instead of assuming.
$up = $false
$healthDeadline = (Get-Date).AddSeconds(180)
while ((Get-Date) -lt $healthDeadline) {
    Start-Sleep -Seconds 10
    try {
        $info = Invoke-Pal -Path 'info' -Method 'GET'
        Write-Log "Server is up: $($info.servername) $($info.version)"
        $up = $true
        break
    }
    catch { }
}

if (-not $up) {
    Write-Log 'Server did not answer the API within 3 minutes. Check Pal\Saved\Logs for the cause.'
}

Write-Log '--- restart complete ---'
