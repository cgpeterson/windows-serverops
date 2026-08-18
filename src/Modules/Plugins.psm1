<#
    Plugins.psm1

    The only file in this project that knows plugins exist.

    A plugin is a JSON manifest in profile\plugins\ describing where a separate project
    lives and which of its scripts implement which hooks:

        {
          "name": "Game Servers",
          "enabled": true,
          "root": "C:\\PalServerTools",
          "hooks": {
            "beforeMaintenance": "bin\\Stop-Servers.ps1",
            "afterMaintenance":  "bin\\Start-Servers.ps1",
            "blocksReboot":      "bin\\hooks\\Test-RebootSafe.ps1",
            "protectedPaths":    "bin\\hooks\\Get-ProtectedPaths.ps1",
            "backupSets":        "bin\\hooks\\Get-BackupSets.ps1",
            "briefingPanel":     "bin\\hooks\\Get-BriefingPanel.ps1"
          }
        }

    Rules, kept deliberately small:

      - Hook paths are relative to "root". A manifest never contains an absolute path,
        which is what lets a plugin move without editing anything here.
      - A hook is a plain .ps1 that writes an object to the pipeline. Nothing to import,
        nothing to export, no module contract to keep in step.
      - Every hook is optional. A manifest declaring only protectedPaths is valid.
      - A hook that throws, times out, or exits non-zero produces a Warning finding and
        the run continues. A broken game server must never be able to stop PC
        maintenance - that inversion is the entire point of the split.

    The hooks, and what each returns:

        beforeMaintenance   @{ ok = $true; message = '...' }
        afterMaintenance    @{ ok = $true; message = '...' }
        blocksReboot        @{ blocked = $true; reason = '2 players online' }
        protectedPaths      @('C:\PalServer', ...)
        backupSets          @(@{ name; paths; keepDaily; keepSnapshots })
        briefingPanel       a panel object, same shape as src\Panels\*
#>

$script:Plugins = $null

function Get-MaintPlugin {
    <#
    .SYNOPSIS
        Loads every enabled plugin manifest. Cached for the run.

    .DESCRIPTION
        A manifest that is malformed, points at a root that no longer exists, or names a
        hook script that is missing is reported once and then ignored. That last case is
        deliberate self-healing: a plugin whose project has been uninstalled should make
        the briefing say so, not make every subsequent run throw.
    #>
    [CmdletBinding()]
    param([string]$Path, [switch]$Refresh)

    if ($script:Plugins -and -not $Refresh) { return $script:Plugins }
    if (-not $Path) { $Path = Get-MaintPath Plugins }

    $loaded = New-Object System.Collections.Generic.List[object]

    if (-not (Test-Path -LiteralPath $Path)) {
        $script:Plugins = $loaded.ToArray()
        return $script:Plugins
    }

    foreach ($file in (Get-ChildItem -LiteralPath $Path -Filter '*.json' -File | Sort-Object Name)) {
        try {
            $manifest = Get-Content -LiteralPath $file.FullName -Raw -ErrorAction Stop | ConvertFrom-Json
        } catch {
            Add-MaintFinding -Title "Plugin manifest $($file.Name) is not valid JSON" `
                -Detail "$($_.Exception.Message) The plugin was ignored for this run." `
                -Severity 'Warning' -Source 'plugins'
            continue
        }

        if ((Get-ConfigValue $manifest 'enabled' $true) -ne $true) {
            Write-MaintTrace "plugin $($file.Name) is disabled"
            continue
        }

        $name = Get-ConfigValue $manifest 'name' $file.BaseName
        $root = Get-ConfigValue $manifest 'root' $null

        if (-not $root -or -not (Test-Path -LiteralPath $root)) {
            Add-MaintFinding -Title "Plugin '$name' points at a folder that no longer exists" `
                -Detail "The manifest at $($file.FullName) names root '$root'. Either the project moved, or it was uninstalled and this manifest should be deleted." `
                -Severity 'Info' -Source 'plugins'
            continue
        }

        # Resolve hooks to absolute paths once, here, so that no caller ever joins a path.
        $hooks   = @{}
        $missing = New-Object System.Collections.Generic.List[string]
        $declared = Get-ConfigValue $manifest 'hooks' $null

        if ($declared) {
            foreach ($hook in $declared.PSObject.Properties) {
                if ($hook.Name -like '_*') { continue }
                $full = Join-Path $root $hook.Value
                if (Test-Path -LiteralPath $full) {
                    $hooks[$hook.Name] = $full
                } else {
                    $missing.Add("$($hook.Name) -> $($hook.Value)")
                }
            }
        }

        if ($missing.Count) {
            Add-MaintFinding -Title "Plugin '$name' declares hooks that are missing" `
                -Detail ("Not found under {0}: {1}. Those hooks were skipped; the rest of the plugin still ran." -f $root, ($missing -join ', ')) `
                -Severity 'Warning' -Source 'plugins'
        }

        $loaded.Add([pscustomobject]@{
            Name     = $name
            Root     = $root
            Manifest = $file.FullName
            Hooks    = $hooks
        })
        Write-MaintTrace "plugin '$name' loaded from $root with $($hooks.Count) hook(s)"
    }

    $script:Plugins = $loaded.ToArray()
    return $script:Plugins
}

function Invoke-MaintPluginHook {
    <#
    .SYNOPSIS
        Runs one hook across every plugin that implements it, and returns what they
        produced.

    .DESCRIPTION
        Each hook runs in its own process rather than in-session. That is the isolation
        that makes the "a broken plugin cannot stop maintenance" promise real: a hook
        that hangs is killed at the timeout, and one that corrupts its own session state
        cannot corrupt ours.

        Results come back as JSON on stdout, which also keeps the contract honest - a
        hook can be written in anything that can print JSON, and there is no shared
        object model to keep in step across two projects.

    .PARAMETER Name
        beforeMaintenance | afterMaintenance | blocksReboot | protectedPaths |
        cleanupPaths | backupSets | briefingPanel

    .OUTPUTS
        One object per plugin that implements the hook, each carrying the plugin name
        alongside whatever the hook returned.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [int]$TimeoutSeconds = 300,
        [hashtable]$Arguments = @{}
    )

    $results = New-Object System.Collections.Generic.List[object]

    foreach ($plugin in (Get-MaintPlugin)) {
        if (-not $plugin.Hooks.ContainsKey($Name)) { continue }

        $script = $plugin.Hooks[$Name]
        Write-MaintTrace "plugin '$($plugin.Name)': running hook $Name"

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $value = Invoke-HookProcess -ScriptPath $script -TimeoutSeconds $TimeoutSeconds -Arguments $Arguments
            $sw.Stop()
            Write-MaintTrace ("plugin '{0}': hook {1} returned in {2:N1}s" -f $plugin.Name, $Name, $sw.Elapsed.TotalSeconds)
            $results.Add([pscustomobject]@{
                Plugin = $plugin.Name
                Root   = $plugin.Root
                Hook   = $Name
                Ok     = $true
                Value  = $value
            })
        } catch {
            $sw.Stop()
            Write-MaintLog "    plugin '$($plugin.Name)' hook $Name failed: $($_.Exception.Message)" 'WARN'
            Add-MaintFinding -Title "Plugin '$($plugin.Name)' hook '$Name' failed" `
                -Detail "$($_.Exception.Message) Maintenance continued without it." `
                -Severity 'Warning' -Source 'plugins'
            $results.Add([pscustomobject]@{
                Plugin = $plugin.Name
                Root   = $plugin.Root
                Hook   = $Name
                Ok     = $false
                Value  = $null
                Error  = $_.Exception.Message
            })
        }
    }

    return $results.ToArray()
}

function ConvertFrom-HookOutput {
    <#
    .SYNOPSIS
        Parses a hook's stdout as JSON, tolerating incidental output around it.

    .DESCRIPTION
        The contract says stdout carries JSON and nothing else. Hooks break that contract
        routinely and by accident: Write-Host lands on stdout once a process is a child
        with a redirected pipe, so one stray log line - or a PowerShell warning banner, or
        a module's own chatter - makes the whole response unparseable.

        That is not a hypothetical tidy-up. A stop hook that had done its job perfectly
        reported "hook output was not valid JSON: Invalid JSON primitive: 2026-08-18",
        because its first line was a timestamped log entry. The hook worked; only the
        reporting failed, and the failure looked like the hook's fault.

        So: try the whole output first, since a well-behaved hook parses immediately.
        Failing that, walk back from the last line looking for the first line that parses
        on its own - the result is conventionally printed last. Only if nothing parses is
        it an error, and the message then quotes what actually arrived rather than a
        parser complaint about character 3.
    #>
    [CmdletBinding()]
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }

    try { return ($Text | ConvertFrom-Json -ErrorAction Stop) } catch { }

    $lines = @($Text -split "`r?`n" | Where-Object { $_.Trim() })
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        try { return ($lines[$i] | ConvertFrom-Json -ErrorAction Stop) } catch { }
    }

    $sample = ($Text.Trim() -split "`r?`n")[0]
    if ($sample.Length -gt 120) { $sample = $sample.Substring(0, 120) + '...' }
    throw "hook produced no parseable JSON. First line was: $sample"
}

function Invoke-HookProcess {
    <#
    .SYNOPSIS
        Runs a hook script in a separate PowerShell process and parses its JSON output.

    .DESCRIPTION
        Kept private. Two details are load-bearing and both were learned the hard way.

        The timeout: without it, a hook that waits on a network call that never returns
        holds maintenance open indefinitely, and the nightly run silently never finishes.

        System.Diagnostics.Process rather than Start-Process -PassThru: the process
        object Start-Process hands back does not reliably carry ExitCode, so every hook -
        including the ones that succeeded - looked like a non-zero exit. Constructing the
        process directly keeps the handle, which is what makes ExitCode readable.

        Output is drained with ReadToEndAsync on both streams before waiting. Reading one
        stream to the end while the child fills the other deadlocks as soon as a hook
        produces more output than a pipe buffer holds - a bug that only ever shows up in
        production. Register-ObjectEvent handlers were tried first and silently captured
        nothing: the action runs in its own runspace, so the StringBuilder it appends to
        is not the one this scope reads.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [int]$TimeoutSeconds = 300,
        [hashtable]$Arguments = @{}
    )

    $quoted = New-Object System.Collections.Generic.List[string]
    $quoted.Add('-NoProfile')
    $quoted.Add('-NonInteractive')
    $quoted.Add('-ExecutionPolicy Bypass')
    $quoted.Add('-File "{0}"' -f $ScriptPath)
    foreach ($k in $Arguments.Keys) {
        # The extra parentheses are load-bearing. Inside a method call PowerShell parses
        # the argument list in expression mode, so the comma in `-f $k, $value` reads as
        # an argument separator for .Add() rather than as part of the format operand
        # list. The format string then receives exactly one value and {1} throws "Index
        # (zero based) must be greater than or equal to zero and less than the size of
        # the argument list".
        #
        # This only ever broke the two hooks that take arguments - beforeMaintenance and
        # afterMaintenance - so every read-only hook passed while the stop/start pair
        # failed, which read as a fault in the plugin rather than in this line.
        $quoted.Add(('-{0} "{1}"' -f $k, $Arguments[$k]))
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = 'powershell.exe'
    $psi.Arguments              = ($quoted -join ' ')
    $psi.UseShellExecute        = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.CreateNoWindow         = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    try {
        $null = $proc.Start()

        # Start both reads before waiting, so neither stream can fill its buffer and
        # block the child while we wait on the other.
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()

        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            try { $proc.Kill() } catch { }
            throw "hook did not finish within $TimeoutSeconds seconds and was stopped"
        }

        $out      = $outTask.Result
        $err      = $errTask.Result
        $exitCode = $proc.ExitCode

        if ($exitCode -ne 0) {
            $detail = if ($err -and $err.Trim()) { ($err.Trim() -split "`r?`n")[0] } else { "exit code $exitCode" }
            throw "hook exited non-zero: $detail"
        }

        if ([string]::IsNullOrWhiteSpace($out)) { return $null }

        return (ConvertFrom-HookOutput -Text $out)
    } finally {
        try { $proc.Dispose() } catch { }
    }
}

function Test-MaintRebootBlocked {
    <#
    .SYNOPSIS
        Asks every plugin whether it objects to a reboot right now.

    .OUTPUTS
        $null if nothing objects, otherwise the reason to report.

    .DESCRIPTION
        This replaces reboot.skipIfPlayersOnline, which required the maintenance suite to
        know what a player was. It no longer does. It asks, and whoever cares answers.
    #>
    [CmdletBinding()] param()

    foreach ($r in (Invoke-MaintPluginHook -Name 'blocksReboot' -TimeoutSeconds 120)) {
        if (-not $r.Ok -or -not $r.Value) { continue }
        if ((Get-ConfigValue $r.Value 'blocked' $false) -eq $true) {
            $reason = Get-ConfigValue $r.Value 'reason' 'a plugin objected'
            return "$($r.Plugin): $reason"
        }
    }
    return $null
}

function Get-MaintPluginProtectedPath {
    <#
    .SYNOPSIS
        Install paths that plugins depend on and that debloat must never propose removing.

    .DESCRIPTION
        A dedicated game server is installed software that is never "played", so every
        usage heuristic reads it as abandoned. Removing it because nobody launched it
        from Explorer in 14 days would be the worst thing the debloat tooling could do,
        so the running configuration itself is the veto.
    #>
    [CmdletBinding()] param()

    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($r in (Invoke-MaintPluginHook -Name 'protectedPaths' -TimeoutSeconds 120)) {
        if (-not $r.Ok -or -not $r.Value) { continue }
        foreach ($p in @($r.Value)) {
            if ($p -and -not $paths.Contains([string]$p)) { $paths.Add([string]$p) }
        }
    }
    return $paths.ToArray()
}

function Clear-MaintPluginCache {
    [CmdletBinding()] param()
    $script:Plugins = $null
}

Export-ModuleMember -Function Get-MaintPlugin, Invoke-MaintPluginHook,
                              Test-MaintRebootBlocked, Get-MaintPluginProtectedPath,
                              Clear-MaintPluginCache
