<#
    HardwareTelemetry.psm1

    Temperature collection, creep analysis, and hardware-error reading.

    ON TEMPERATURES, HONESTLY: Windows has no universal API for CPU or GPU temperature.
    What is available depends on what is installed, so this module layers four sources
    and reports which one each reading came from rather than pretending they are
    equivalent:

      1. LibreHardwareMonitor / OpenHardwareMonitor WMI  - best. Per-core CPU, GPU,
         motherboard, VRM. Needs the app running with WMI enabled.
      2. nvidia-smi                                       - reliable GPU temperature on
         any machine with NVIDIA drivers. No install needed.
      3. MSAcpi_ThermalZoneTemperature                    - ACPI thermal zones. Present
         on most systems but often reports a chipset zone rather than the CPU die, and
         some boards report a constant. Treated as a fallback and labelled as such.
      4. Get-StorageReliabilityCounter                    - drive temperatures. Reliable.

    Without LibreHardwareMonitor you will usually get GPU and drive temperatures but a
    vague or missing CPU figure. That is a limitation of the platform, not of this code.
#>

# No Set-StrictMode: WMI objects are probed for properties that may not exist.

function Get-LhmTemperature {
    <# LibreHardwareMonitor or OpenHardwareMonitor, if either is running. #>
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($ns in 'root/LibreHardwareMonitor', 'root/OpenHardwareMonitor') {
        try {
            $sensors = @(Get-CimInstance -Namespace $ns -ClassName Sensor -ErrorAction Stop |
                         Where-Object { $_.SensorType -eq 'Temperature' })
            if ($sensors.Count -eq 0) { continue }

            foreach ($s in $sensors) {
                $kind = 'Other'
                $id = "$($s.Identifier)".ToLower()
                if     ($id -match '/amdcpu/|/intelcpu/|/cpu/') { $kind = 'CPU' }
                elseif ($id -match '/gpu-nvidia/|/gpu-amd/|/gpu/') { $kind = 'GPU' }
                elseif ($id -match '/lpc/|/mainboard/')         { $kind = 'Board' }
                elseif ($id -match '/hdd/|/nvme/|/ssd/')        { $kind = 'Drive' }

                # One reading per component: the package/core-max sensor, not all 12 cores.
                $isSummary = $s.Name -match 'Package|Total|Core Max|CPU Package|GPU Core|^Temperature$'
                $out.Add([pscustomobject]@{
                    name      = $s.Name
                    kind      = $kind
                    celsius   = [math]::Round([double]$s.Value, 1)
                    source    = ($ns -split '/')[-1]
                    isSummary = [bool]$isSummary
                })
            }
            if ($out.Count -gt 0) { return $out.ToArray() }
        } catch { }
    }
    return @()
}

function Get-NvidiaTemperature {
    <# nvidia-smi. Present wherever NVIDIA drivers are, no extra install. #>
    $exe = $null
    foreach ($candidate in @(
        "$env:SystemRoot\System32\nvidia-smi.exe",
        "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe"
    )) {
        if (Test-Path -LiteralPath $candidate) { $exe = $candidate; break }
    }
    if (-not $exe) {
        $cmd = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
        if ($cmd) { $exe = $cmd.Source }
    }
    if (-not $exe) { return @() }

    try {
        $raw = & $exe --query-gpu=name,temperature.gpu --format=csv,noheader,nounits 2>$null
        $out = New-Object System.Collections.Generic.List[object]
        foreach ($line in @($raw)) {
            if (-not $line -or $line -notmatch ',') { continue }
            $parts = $line -split ',\s*'
            $t = 0.0
            if ([double]::TryParse($parts[1], [ref]$t)) {
                $out.Add([pscustomobject]@{
                    name = $parts[0].Trim(); kind = 'GPU'
                    celsius = [math]::Round($t, 1); source = 'nvidia-smi'; isSummary = $true
                })
            }
        }
        return $out.ToArray()
    } catch { return @() }
}

function Get-AcpiTemperature {
    <#
        ACPI thermal zones. Widely present, frequently not the CPU die - many desktop
        boards expose a chipset or ambient zone here, and some report a fixed value.
        Labelled 'acpi' so a reading of unknown provenance is never mistaken for a
        measured CPU package temperature.
    #>
    try {
        $zones = @(Get-CimInstance -Namespace 'root/wmi' -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop)
        $out = New-Object System.Collections.Generic.List[object]
        $i = 0
        foreach ($z in $zones) {
            # CurrentTemperature is tenths of a Kelvin.
            $c = ([double]$z.CurrentTemperature / 10) - 273.15
            if ($c -lt 5 -or $c -gt 125) { continue }   # obviously bogus
            $i++
            $out.Add([pscustomobject]@{
                name = "Thermal zone $i"; kind = 'System'
                celsius = [math]::Round($c, 1); source = 'acpi'; isSummary = $true
            })
        }
        return $out.ToArray()
    } catch { return @() }
}

function Get-DriveTemperature {
    try {
        $out = New-Object System.Collections.Generic.List[object]
        foreach ($pd in (Get-PhysicalDisk -ErrorAction Stop)) {
            $rc = $null
            try { $rc = $pd | Get-StorageReliabilityCounter -ErrorAction Stop } catch { }
            if ($rc -and $null -ne $rc.Temperature -and $rc.Temperature -gt 0) {
                $out.Add([pscustomobject]@{
                    name = $pd.FriendlyName; kind = 'Drive'
                    celsius = [math]::Round([double]$rc.Temperature, 1)
                    source = 'storage'; isSummary = $true
                })
            }
        }
        return $out.ToArray()
    } catch { return @() }
}

function Get-HardwareTemperature {
    <#
    .SYNOPSIS
        One temperature reading per component, from the best source available.
    .OUTPUTS
        Objects with name, kind (CPU/GPU/Drive/Board/System), celsius, source.
    #>
    [CmdletBinding()]
    param()

    $lhm = @(Get-LhmTemperature)
    $result = New-Object System.Collections.Generic.List[object]

    if ($lhm.Count -gt 0) {
        # Prefer the summary sensor per component; fall back to the hottest reading.
        foreach ($group in ($lhm | Group-Object kind)) {
            $summary = @($group.Group | Where-Object { $_.isSummary })
            $pick = if ($summary.Count -gt 0) { $summary } else { @($group.Group | Sort-Object celsius -Descending | Select-Object -First 1) }
            foreach ($p in $pick) { $result.Add($p) }
        }
    }

    # GPU from nvidia-smi if LHM did not supply one.
    if (-not ($result | Where-Object { $_.kind -eq 'GPU' })) {
        foreach ($g in (Get-NvidiaTemperature)) { $result.Add($g) }
    }

    # ACPI only when nothing better produced a CPU or system figure.
    if (-not ($result | Where-Object { $_.kind -in @('CPU', 'System') })) {
        foreach ($a in (Get-AcpiTemperature)) { $result.Add($a) }
    }

    if (-not ($result | Where-Object { $_.kind -eq 'Drive' })) {
        foreach ($d in (Get-DriveTemperature)) { $result.Add($d) }
    }

    return $result.ToArray()
}

function Get-TemperatureSeverity {
    <#
    .SYNOPSIS
        Absolute-threshold check for one reading.
    .DESCRIPTION
        Thresholds are per component kind, because 70 C is unremarkable on a GPU core
        and alarming on a spinning disk.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Reading,
        $Thresholds
    )

    $defaults = @{
        CPU    = @{ warn = 80; crit = 92 }
        GPU    = @{ warn = 80; crit = 88 }
        Board  = @{ warn = 60; crit = 70 }
        System = @{ warn = 65; crit = 75 }
        Drive  = @{ warn = 50; crit = 60 }   # SSD and HDD alike; NVMe runs hotter, see below
        Other  = @{ warn = 85; crit = 95 }
    }

    $kind = "$($Reading.kind)"
    # NVMe legitimately idles warmer than a SATA SSD or a spinning disk.
    if ($kind -eq 'Drive' -and "$($Reading.name)" -match 'NVMe|PCIe|SSD 9|980|990|SN\d{3}') {
        $defaults.Drive = @{ warn = 70; crit = 80 }
    }

    $t = $defaults[$kind]
    if (-not $t) { $t = $defaults['Other'] }

    if ($Thresholds) {
        $override = $Thresholds.PSObject.Properties[$kind]
        if ($override -and $override.Value) {
            if ($null -ne $override.Value.warn) { $t = @{ warn = [double]$override.Value.warn; crit = $t.crit } }
            if ($null -ne $override.Value.crit) { $t = @{ warn = $t.warn; crit = [double]$override.Value.crit } }
        }
    }

    $c = [double]$Reading.celsius
    if ($c -ge $t.crit) { return @{ severity = 'Critical'; warn = $t.warn; crit = $t.crit } }
    if ($c -ge $t.warn) { return @{ severity = 'Warning';  warn = $t.warn; crit = $t.crit } }
    return @{ severity = 'OK'; warn = $t.warn; crit = $t.crit }
}

function Get-TemperatureCreep {
    <#
    .SYNOPSIS
        Compares a recent window of readings against an older baseline window.
    .DESCRIPTION
        This is the measurement that actually matters for a machine's lifespan. Any
        single reading is weather. A component that has drifted several degrees warmer
        over weeks, at the same workload, is dust, a dying fan, or thermal compound
        giving up - and it is invisible unless something is comparing windows.

        Deliberately compares means of two windows rather than fitting a slope: it is
        robust to one hot night, and it produces a number a human can act on ("GPU is
        running 6 C warmer than it was a month ago").
    .OUTPUTS
        Hashtable with enoughData, recentMean, baselineMean, deltaC.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Series,        # chronological array of [double] or $null
        [int]$RecentRuns = 7,
        [int]$BaselineRuns = 21,
        [int]$MinimumRuns = 14
    )

    $vals = @($Series | Where-Object { $null -ne $_ } | ForEach-Object { [double]$_ })
    if ($vals.Count -lt $MinimumRuns) {
        return @{ enoughData = $false; runs = $vals.Count; needed = $MinimumRuns }
    }

    $recent = @($vals | Select-Object -Last $RecentRuns)
    $older  = @($vals | Select-Object -SkipLast $RecentRuns)
    if ($older.Count -eq 0) { return @{ enoughData = $false; runs = $vals.Count; needed = $MinimumRuns } }
    $baseline = @($older | Select-Object -Last $BaselineRuns)

    $rm = ($recent   | Measure-Object -Average).Average
    $bm = ($baseline | Measure-Object -Average).Average

    return @{
        enoughData   = $true
        runs         = $vals.Count
        recentMean   = [math]::Round($rm, 1)
        baselineMean = [math]::Round($bm, 1)
        deltaC       = [math]::Round($rm - $bm, 1)
    }
}

function Get-WheaEvent {
    <#
    .SYNOPSIS
        Windows Hardware Error Architecture events from the System log.
    .DESCRIPTION
        WHEA is the earliest software-visible sign of failing hardware. Corrected errors
        are the interesting ones: the machine recovered, so nothing looked wrong, but a
        rising corrected-error count often precedes an uncorrectable failure by weeks or
        months. Fatal entries mean something already went wrong badly enough to matter.
    #>
    [CmdletBinding()]
    param([int]$LookbackHours = 26)

    $result = @{ corrected = 0; fatal = 0; events = @(); available = $false }

    try {
        $events = @(Get-WinEvent -FilterHashtable @{
            LogName      = 'System'
            ProviderName = 'Microsoft-Windows-WHEA-Logger'
            StartTime    = (Get-Date).AddHours(-$LookbackHours)
        } -ErrorAction Stop)
        $result.available = $true
    } catch {
        # "No events were found" is a success case, not a failure.
        if ("$($_.Exception.Message)" -match 'No events were found') {
            $result.available = $true
            return $result
        }
        return $result
    }

    # 17/19/47 corrected; 18/20/1 fatal or uncorrectable.
    $fatalIds = @(1, 18, 20, 23, 24)
    $rows = New-Object System.Collections.Generic.List[object]

    foreach ($e in $events) {
        $isFatal = $fatalIds -contains $e.Id -or $e.Level -eq 1 -or $e.Level -eq 2
        if ($isFatal) { $result.fatal++ } else { $result.corrected++ }
        $msg = ($e.Message -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
        if ($msg -and $msg.Length -gt 150) { $msg = $msg.Substring(0, 150) + '...' }
        $rows.Add([pscustomobject]@{
            When    = $e.TimeCreated.ToString('MM-dd HH:mm')
            EventId = $e.Id
            Type    = if ($isFatal) { 'FATAL' } else { 'corrected' }
            Detail  = $msg
        })
    }

    $result.events = @($rows | Select-Object -First 25)
    return $result
}

function Get-MemoryDiagnosticResult {
    <#
    .SYNOPSIS
        Reads the outcome of the last boot-time Windows Memory Diagnostic.
    .DESCRIPTION
        Event 1201 = completed, no errors. 1202 = errors detected. The test itself runs
        before Windows loads, so this is the only way to see how it went.
    #>
    [CmdletBinding()]
    param([int]$LookbackDays = 30)

    try {
        $events = @(Get-WinEvent -FilterHashtable @{
            LogName   = 'System'
            Id        = 1201, 1202
            StartTime = (Get-Date).AddDays(-$LookbackDays)
        } -ErrorAction Stop | Sort-Object TimeCreated -Descending)

        if ($events.Count -eq 0) { return $null }
        $e = $events[0]
        return @{
            when    = $e.TimeCreated
            passed  = ($e.Id -eq 1201)
            message = (($e.Message -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1))
        }
    } catch { return $null }
}

function Request-MemoryDiagnostic {
    <#
    .SYNOPSIS
        Queues the Windows Memory Diagnostic to run at the next boot.
    .DESCRIPTION
        Uses bcdedit /bootsequence, which is consumed by that single boot and clears
        itself - so a queued test can never turn into a boot loop. Intended to be called
        immediately before a scheduled reboot the machine was going to do anyway.
    .OUTPUTS
        $true if the test was queued.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([ValidateSet('Basic', 'Standard', 'Extended')][string]$TestMix = 'Standard')

    if (-not $PSCmdlet.ShouldProcess('next boot', 'queue Windows Memory Diagnostic')) { return $false }

    try {
        # Test mix and a single pass, so it cannot run all night on 64 GB.
        $mix = switch ($TestMix) { 'Basic' { 0 } 'Extended' { 2 } default { 1 } }
        & bcdedit.exe /set '{memdiag}' testmix $mix 2>&1 | Out-Null
        & bcdedit.exe /set '{memdiag}' passcount 1 2>&1 | Out-Null
        $out = & bcdedit.exe /bootsequence '{memdiag}' 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { throw ($out.Trim()) }
        return $true
    } catch {
        return $false
    }
}

Export-ModuleMember -Function Get-HardwareTemperature, Get-TemperatureSeverity, Get-TemperatureCreep,
                              Get-WheaEvent, Get-MemoryDiagnosticResult, Request-MemoryDiagnostic,
                              Get-LhmTemperature, Get-NvidiaTemperature, Get-AcpiTemperature, Get-DriveTemperature
