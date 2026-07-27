<#
    ServerControl.psm1

    Generic start/stop/health for game servers, driven entirely by servers.json.
    Nothing here knows what Palworld is. Adding Minecraft, Conan, Valheim or anything
    else is a config edit, not a code change.

    Stop methods : restApi | rcon | script | process
    Start methods: process | script | service
    Health checks: process | httpGet | tcpPort
#>

# No Set-StrictMode: optional JSON keys are probed throughout.

function Get-ConfigValue {
    <# Safe optional-property read off a ConvertFrom-Json object. #>
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $Default }
    if ($null -eq $prop.Value) { return $Default }
    if ($prop.Value -is [string] -and $prop.Value -eq '') { return $Default }
    return $prop.Value
}

function Write-SrvLog {
    param([string]$Message, [string]$Level = 'INFO')
    if (Get-Command Write-MaintLog -ErrorAction SilentlyContinue) {
        Write-MaintLog $Message $Level
    } else {
        Write-Host ('{0} [{1,-4}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message)
    }
}

# ------------------------------------------------------------------------ definitions

function Get-ServerDefinition {
    <#
    .SYNOPSIS
        Loads server definitions from servers.json.
    .PARAMETER IncludeDisabled
        Return servers with "enabled": false as well.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [switch]$IncludeDisabled,
        [string]$Name
    )

    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        Write-SrvLog "No servers.json at $ConfigPath - treating as no servers configured." 'WARN'
        return @()
    }

    $cfg = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json
    $list = @(Get-ConfigValue $cfg 'servers' @())

    if (-not $IncludeDisabled) {
        $list = @($list | Where-Object { (Get-ConfigValue $_ 'enabled' $true) -eq $true })
    }
    if ($Name) {
        $list = @($list | Where-Object { $_.name -eq $Name })
    }
    return $list
}

function Get-ServerProcess {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Definition)

    $pattern = Get-ConfigValue $Definition 'processPattern'
    if (-not $pattern) { return $null }

    $all = @(Get-Process -Name $pattern -ErrorAction SilentlyContinue)
    if ($all.Count -eq 0) { return $null }
    # A launcher plus the real server both match a wildcard; the real one is heavier.
    return ($all | Sort-Object -Property WorkingSet64 -Descending | Select-Object -First 1)
}

function Test-ServerRunning {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Definition)
    return ($null -ne (Get-ServerProcess -Definition $Definition))
}

# ------------------------------------------------------------------- credential lookup

function Resolve-ServerPassword {
    <#
    .SYNOPSIS
        Resolves a password from an explicit value, an environment variable, or a regex
        capture out of a config file, so credentials need not be duplicated into
        servers.json.
    #>
    param($Spec)

    $direct = Get-ConfigValue $Spec 'password'
    if ($direct) { return $direct }

    $envVar = Get-ConfigValue $Spec 'passwordEnvVar'
    if ($envVar) {
        $val = [Environment]::GetEnvironmentVariable($envVar, 'Machine')
        if (-not $val) { $val = [Environment]::GetEnvironmentVariable($envVar, 'Process') }
        if ($val) { return $val }
    }

    $file = Get-ConfigValue $Spec 'passwordFromFile'
    if ($file -and (Test-Path -LiteralPath $file)) {
        $pattern = Get-ConfigValue $Spec 'passwordPattern' 'AdminPassword\s*=\s*"([^"]*)"'
        try {
            $text = Get-Content -LiteralPath $file -Raw -ErrorAction Stop
            if ($text -match $pattern) { return $Matches[1] }
        } catch { }
    }
    return $null
}

# ------------------------------------------------------------------ source rcon client

function Read-RconExactly {
    param([System.IO.Stream]$Stream, [int]$Count)
    $buf = New-Object byte[] $Count
    $off = 0
    while ($off -lt $Count) {
        $n = $Stream.Read($buf, $off, $Count - $off)
        if ($n -le 0) { throw 'RCON connection closed early.' }
        $off += $n
    }
    return $buf
}

function Invoke-ServerRcon {
    <#
    .SYNOPSIS
        Minimal Source RCON client. Works for Minecraft, Conan Exiles, Valheim, ARK,
        Palworld and anything else speaking the same protocol.
    #>
    [CmdletBinding()]
    param(
        [string]$RconHost = '127.0.0.1',
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][string]$Password,
        [Parameter(Mandatory)][string[]]$Commands,
        [int]$TimeoutMs = 8000
    )

    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($RconHost, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            throw "RCON connect to ${RconHost}:$Port timed out."
        }
        $client.EndConnect($iar)
        $stream = $client.GetStream()
        $stream.ReadTimeout  = $TimeoutMs
        $stream.WriteTimeout = $TimeoutMs

        function Send-Packet {
            param([int]$Id, [int]$Type, [string]$Body)
            $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
            $ms = New-Object System.IO.MemoryStream
            $bw = New-Object System.IO.BinaryWriter($ms)
            $bw.Write([int](10 + $bodyBytes.Length))
            $bw.Write([int]$Id)
            $bw.Write([int]$Type)
            if ($bodyBytes.Length -gt 0) { $bw.Write($bodyBytes) }
            $bw.Write([byte]0); $bw.Write([byte]0); $bw.Flush()
            $a = $ms.ToArray()
            $stream.Write($a, 0, $a.Length); $stream.Flush()
        }

        function Receive-Packet {
            $sizeBytes = Read-RconExactly -Stream $stream -Count 4
            $size = [BitConverter]::ToInt32($sizeBytes, 0)
            if ($size -lt 10 -or $size -gt 8192) { throw "Bad RCON packet size: $size" }
            $p = Read-RconExactly -Stream $stream -Count $size
            return [pscustomobject]@{
                Id   = [BitConverter]::ToInt32($p, 0)
                Type = [BitConverter]::ToInt32($p, 4)
                Body = [System.Text.Encoding]::UTF8.GetString($p, 8, $size - 10)
            }
        }

        Send-Packet -Id 1 -Type 3 -Body $Password
        $auth = Receive-Packet
        if ($auth.Type -eq 0) { $auth = Receive-Packet }   # some servers send a blank first
        if ($auth.Id -eq -1) { throw 'RCON authentication failed.' }

        $replies = New-Object System.Collections.Generic.List[string]
        $id = 10
        foreach ($cmd in $Commands) {
            Send-Packet -Id $id -Type 2 -Body $cmd
            try { $replies.Add((Receive-Packet).Body) } catch { $replies.Add('') }
            $id++
        }
        return $replies.ToArray()
    } finally {
        try { $client.Close() } catch { }
    }
}

# --------------------------------------------------------------------------- rest api

function Invoke-ServerRestApi {
    param(
        [Parameter(Mandatory)]$ApiSpec,
        [Parameter(Mandatory)][string]$Endpoint,
        [string]$Method = 'POST',
        $Body = $null
    )
    $base = Get-ConfigValue $ApiSpec 'base'
    if (-not $base) { throw 'REST API spec has no "base" URL.' }

    $user = Get-ConfigValue $ApiSpec 'user' 'admin'
    $pass = Resolve-ServerPassword $ApiSpec
    $headers = @{}
    if ($pass) {
        $basic = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(('{0}:{1}' -f $user, $pass)))
        $headers['Authorization'] = "Basic $basic"
    }

    $uri = '{0}/{1}' -f $base.TrimEnd('/'), $Endpoint.TrimStart('/')
    if ($null -ne $Body) {
        return Invoke-RestMethod -Uri $uri -Method $Method -Headers $headers `
            -ContentType 'application/json' -Body ($Body | ConvertTo-Json -Compress) -TimeoutSec 20
    }
    return Invoke-RestMethod -Uri $uri -Method $Method -Headers $headers -TimeoutSec 20
}

function Get-ServerPlayerCount {
    <#
    .SYNOPSIS
        Player count, or -1 when it cannot be determined.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Definition)

    $stop = Get-ConfigValue $Definition 'stop'
    $type = Get-ConfigValue $stop 'method' 'process'

    try {
        if ($type -eq 'restApi') {
            $api = Get-ConfigValue $stop 'api'
            $ep  = Get-ConfigValue $api 'playersEndpoint' 'players'
            $r = Invoke-ServerRestApi -ApiSpec $api -Endpoint $ep -Method 'GET'
            $players = Get-ConfigValue $r 'players'
            if ($null -eq $players) { return 0 }
            return @($players).Count
        }
        elseif ($type -eq 'rcon') {
            $r = Get-ConfigValue $stop 'rcon'
            $cmd = Get-ConfigValue $r 'playersCommand'
            if (-not $cmd) { return -1 }
            $pass = Resolve-ServerPassword $r
            if (-not $pass) { return -1 }
            $reply = @(Invoke-ServerRcon -RconHost (Get-ConfigValue $r 'host' '127.0.0.1') `
                        -Port ([int](Get-ConfigValue $r 'port' 25575)) -Password $pass -Commands @($cmd))[0]
            if (-not $reply) { return -1 }
            # Minecraft: "There are 3 of a max of 20 players online: ..."
            if ($reply -match 'There are (\d+)') { return [int]$Matches[1] }
            # CSV style (Palworld ShowPlayers): header row plus one row per player.
            $lines = @($reply -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
            if ($lines.Count -le 1) { return 0 }
            return $lines.Count - 1
        }
    } catch {
        return -1
    }
    return -1
}

# ------------------------------------------------------------------------------- stop

function Stop-GameServer {
    <#
    .SYNOPSIS
        Gracefully stops a server: warn players, save, shut down, verify, escalate.
    .OUTPUTS
        $true if the process is confirmed gone.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$Definition,
        [switch]$SkipWarning
    )

    $name = Get-ConfigValue $Definition 'name' 'server'

    if (-not (Test-ServerRunning -Definition $Definition)) {
        Write-SrvLog "$name is already stopped." 'INFO'
        return $true
    }

    $stop        = Get-ConfigValue $Definition 'stop'
    $method      = Get-ConfigValue $stop 'method' 'process'
    $warnSeconds = [int](Get-ConfigValue $stop 'warnSeconds' 120)
    $grace       = [int](Get-ConfigValue $stop 'gracePeriodSeconds' 180)
    $message     = Get-ConfigValue $stop 'message' 'Server restarting for scheduled maintenance.'

    if (-not $PSCmdlet.ShouldProcess($name, 'stop')) { return $false }

    $players = Get-ServerPlayerCount -Definition $Definition
    if ($players -gt 0) {
        Write-SrvLog "$name has $players player(s) online." 'WARN'
    } elseif ($players -eq 0) {
        Write-SrvLog "$name is empty, skipping the warning window." 'INFO'
        $warnSeconds = 0
    } else {
        Write-SrvLog "$name player count unavailable, warning anyway." 'INFO'
    }
    if ($SkipWarning) { $warnSeconds = 0 }

    Write-SrvLog "Stopping $name via $method."

    try {
        switch ($method) {
            'restApi' {
                $api = Get-ConfigValue $stop 'api'
                if ($warnSeconds -gt 0) {
                    $ep = Get-ConfigValue $api 'announceEndpoint' 'announce'
                    $mins = [math]::Max(1, [int]($warnSeconds / 60))
                    Invoke-ServerRestApi -ApiSpec $api -Endpoint $ep -Body @{
                        message = "$message Restarting in $mins minute(s)."
                    } | Out-Null
                    Write-SrvLog "  announced, waiting $warnSeconds s"
                    Start-Sleep -Seconds $warnSeconds
                }
                $saveEp = Get-ConfigValue $api 'saveEndpoint' 'save'
                if ($saveEp) {
                    Invoke-ServerRestApi -ApiSpec $api -Endpoint $saveEp | Out-Null
                    Write-SrvLog '  world saved'
                    Start-Sleep -Seconds 5
                }
                $shutEp = Get-ConfigValue $api 'shutdownEndpoint' 'shutdown'
                Invoke-ServerRestApi -ApiSpec $api -Endpoint $shutEp -Body @{
                    waittime = 30
                    message  = $message
                } | Out-Null
                Write-SrvLog '  shutdown requested'
            }

            'rcon' {
                $r    = Get-ConfigValue $stop 'rcon'
                $pass = Resolve-ServerPassword $r
                if (-not $pass) { throw 'No RCON password could be resolved.' }
                $rhost = Get-ConfigValue $r 'host' '127.0.0.1'
                $port  = [int](Get-ConfigValue $r 'port' 25575)

                if ($warnSeconds -gt 0) {
                    $sayTemplate = Get-ConfigValue $r 'sayCommand' 'say {0}'
                    $mins = [math]::Max(1, [int]($warnSeconds / 60))
                    $say = $sayTemplate -f "$message Restarting in $mins minute(s)."
                    Invoke-ServerRcon -RconHost $rhost -Port $port -Password $pass -Commands @($say) | Out-Null
                    Write-SrvLog "  announced, waiting $warnSeconds s"
                    Start-Sleep -Seconds $warnSeconds
                }
                $cmds = @()
                $saveCmd = Get-ConfigValue $r 'saveCommand' 'save-all'
                if ($saveCmd) { $cmds += $saveCmd }
                Invoke-ServerRcon -RconHost $rhost -Port $port -Password $pass -Commands $cmds | Out-Null
                Start-Sleep -Seconds 5
                $stopCmd = Get-ConfigValue $r 'stopCommand' 'stop'
                Invoke-ServerRcon -RconHost $rhost -Port $port -Password $pass -Commands @($stopCmd) | Out-Null
                Write-SrvLog '  stop command sent'
            }

            'script' {
                $path = Get-ConfigValue $stop 'path'
                if (-not $path -or -not (Test-Path -LiteralPath $path)) {
                    throw "Stop script not found: $path"
                }
                $args = @(Get-ConfigValue $stop 'args' @())
                Write-SrvLog "  running $path"
                & $path @args
            }

            default {
                $proc = Get-ServerProcess -Definition $Definition
                if ($proc) {
                    Write-SrvLog '  no graceful method configured, closing the process' 'WARN'
                    try { $proc.CloseMainWindow() | Out-Null } catch { }
                }
            }
        }
    } catch {
        Write-SrvLog "  graceful stop failed: $($_.Exception.Message)" 'WARN'
    }

    # Wait for exit, then escalate.
    $deadline = (Get-Date).AddSeconds($grace)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-ServerRunning -Definition $Definition)) {
            Write-SrvLog "$name stopped cleanly." 'OK'
            return $true
        }
        Start-Sleep -Seconds 3
    }

    Write-SrvLog "$name did not exit within ${grace}s. Forcing." 'WARN'
    $pattern = Get-ConfigValue $Definition 'processPattern'
    if ($pattern) {
        Get-Process -Name $pattern -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 6
    }

    if (Test-ServerRunning -Definition $Definition) {
        Write-SrvLog "$name is STILL running after a forced kill." 'FAIL'
        return $false
    }
    Write-SrvLog "$name stopped (forced)." 'WARN'
    return $true
}

# ------------------------------------------------------------------------------ start

function Start-GameServer {
    <#
    .SYNOPSIS
        Starts a server and optionally waits for it to report healthy.
    .DESCRIPTION
        Processes are launched through Win32_Process.Create rather than Start-Process.
        A process started with Start-Process becomes a child of the scheduled task, and
        Windows tears that tree down when the task completes - which looks exactly like
        "the server never came up".
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$Definition,
        [switch]$NoWait
    )

    $name = Get-ConfigValue $Definition 'name' 'server'

    if (Test-ServerRunning -Definition $Definition) {
        Write-SrvLog "$name is already running, nothing to start." 'INFO'
        return $true
    }
    if (-not $PSCmdlet.ShouldProcess($name, 'start')) { return $false }

    $start  = Get-ConfigValue $Definition 'start'
    $method = Get-ConfigValue $start 'method' 'process'
    $delay  = [int](Get-ConfigValue $Definition 'startDelaySeconds' 0)

    if ($delay -gt 0) {
        Write-SrvLog "Waiting ${delay}s before starting $name."
        Start-Sleep -Seconds $delay
    }

    Write-SrvLog "Starting $name via $method."

    try {
        switch ($method) {
            'service' {
                $svc = Get-ConfigValue $start 'serviceName'
                if (-not $svc) { throw 'No serviceName configured.' }
                Start-Service -Name $svc -ErrorAction Stop
            }

            'script' {
                $path = Get-ConfigValue $start 'path'
                if (-not $path -or -not (Test-Path -LiteralPath $path)) {
                    throw "Start script not found: $path"
                }
                $args = @(Get-ConfigValue $start 'args' @())
                & $path @args
            }

            default {
                $path = Get-ConfigValue $start 'path'
                if (-not $path -or -not (Test-Path -LiteralPath $path)) {
                    throw "Start target not found: $path"
                }
                $workDir = Get-ConfigValue $start 'workingDirectory' (Split-Path -Path $path -Parent)
                $argStr  = Get-ConfigValue $start 'args' ''
                $cmdLine = '"{0}"' -f $path
                if ($argStr) { $cmdLine = '{0} {1}' -f $cmdLine, $argStr }

                $launched = $false
                try {
                    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
                        CommandLine      = $cmdLine
                        CurrentDirectory = $workDir
                    } -ErrorAction Stop
                    if ($r.ReturnValue -eq 0) {
                        Write-SrvLog "  launched detached, PID $($r.ProcessId)"
                        $launched = $true
                    } else {
                        Write-SrvLog "  Win32_Process.Create returned $($r.ReturnValue), falling back" 'WARN'
                    }
                } catch {
                    Write-SrvLog "  Win32_Process.Create failed: $($_.Exception.Message). Falling back." 'WARN'
                }
                if (-not $launched) {
                    Start-Process -FilePath $path -WorkingDirectory $workDir -ErrorAction Stop
                }
            }
        }
    } catch {
        Write-SrvLog "Failed to start ${name}: $($_.Exception.Message)" 'FAIL'
        return $false
    }

    if ($NoWait) { return $true }
    return (Wait-ServerHealthy -Definition $Definition)
}

function Wait-ServerHealthy {
    <#
    .SYNOPSIS
        Blocks until the server reports healthy, or the timeout expires.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Definition)

    $name   = Get-ConfigValue $Definition 'name' 'server'
    $health = Get-ConfigValue $Definition 'health'
    $type   = Get-ConfigValue $health 'method' 'process'
    $timeout = [int](Get-ConfigValue $health 'timeoutSeconds' 240)

    $deadline = (Get-Date).AddSeconds($timeout)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 10
        try {
            switch ($type) {
                'httpGet' {
                    $url = Get-ConfigValue $health 'url'
                    $api = Get-ConfigValue (Get-ConfigValue $Definition 'stop') 'api'
                    $headers = @{}
                    if ($api) {
                        $pass = Resolve-ServerPassword $api
                        $user = Get-ConfigValue $api 'user' 'admin'
                        if ($pass) {
                            $basic = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(('{0}:{1}' -f $user, $pass)))
                            $headers['Authorization'] = "Basic $basic"
                        }
                    }
                    Invoke-RestMethod -Uri $url -Method GET -Headers $headers -TimeoutSec 15 -ErrorAction Stop | Out-Null
                    Write-SrvLog "$name is up and answering." 'OK'
                    return $true
                }
                'tcpPort' {
                    $p = [int](Get-ConfigValue $health 'port' 0)
                    $h = Get-ConfigValue $health 'host' '127.0.0.1'
                    $c = New-Object System.Net.Sockets.TcpClient
                    $iar = $c.BeginConnect($h, $p, $null, $null)
                    $ok = $iar.AsyncWaitHandle.WaitOne(5000)
                    if ($ok) { $c.EndConnect($iar); $c.Close(); Write-SrvLog "$name port $p is open." 'OK'; return $true }
                    $c.Close()
                }
                default {
                    if (Test-ServerRunning -Definition $Definition) {
                        Write-SrvLog "$name process is up." 'OK'
                        return $true
                    }
                }
            }
        } catch { }
    }

    Write-SrvLog "$name did not report healthy within ${timeout}s." 'FAIL'
    return $false
}

Export-ModuleMember -Function Get-ServerDefinition, Get-ServerProcess, Test-ServerRunning,
                              Stop-GameServer, Start-GameServer, Wait-ServerHealthy,
                              Get-ServerPlayerCount, Invoke-ServerRcon, Invoke-ServerRestApi,
                              Resolve-ServerPassword, Get-ConfigValue
