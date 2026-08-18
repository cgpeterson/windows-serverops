<#
    Telemetry.psm1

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
                # NVMe before the general storage match, so it keeps its own band. LHM
                # names the namespace after the bus, so this is the same fact BusType
                # gives us on the Get-PhysicalDisk path - not a model-name guess.
                elseif ($id -match '/nvme/')                    { $kind = 'NVMe'  }
                elseif ($id -match '/hdd/|/ssd/')               { $kind = 'Drive' }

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

function Get-DriveKind {
    <#
    .SYNOPSIS
        'NVMe' or 'Drive', decided from the bus type rather than the model name.

    .DESCRIPTION
        NVMe legitimately idles and loads much warmer than a SATA SSD or a spinning
        disk, so the two need different thresholds. Deciding which was which from a
        regex over the model name was wrong twice over:

          - it matched substrings like 'SN\d{3}', which is a naming convention rather
            than a fact about the device. A model without a matching substring silently
            got spinning-disk thresholds and would alarm constantly.
          - the reading still carried kind 'Drive', so a config override under
            temperature.thresholds.Drive replaced the NVMe band that had just been
            chosen. The shipped config sets Drive to warn 50 / crit 60, which cancelled
            the NVMe band on every run - meaning a 70 C NVMe under load reads Critical
            while doing nothing unusual.

        BusType comes from the storage stack and needs no pattern matching. Returning a
        distinct kind means maintenance.json can target NVMe directly, and the two bands
        can no longer overwrite one another.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$PhysicalDisk)

    if ("$($PhysicalDisk.BusType)" -eq 'NVMe') { return 'NVMe' }
    return 'Drive'
}

function Get-DriveTemperature {
    try {
        $out = New-Object System.Collections.Generic.List[object]
        foreach ($pd in (Get-PhysicalDisk -ErrorAction Stop)) {
            $rc = $null
            try { $rc = $pd | Get-StorageReliabilityCounter -ErrorAction Stop } catch { }
            if ($rc -and $null -ne $rc.Temperature -and $rc.Temperature -gt 0) {

                # TemperatureMax is the drive's RATED ceiling, not a high-water mark of
                # what it has actually reached. This machine's NVMe reports 90 while
                # sitting at 31 after weeks of uptime - it is the manufacturer's limit.
                #
                # Worth carrying even so, and arguably worth more: it is the drive
                # telling us where its own danger line is, which beats a threshold
                # guessed in a config file. Named for what it is, because presenting a
                # spec sheet number as an observed peak would read as an emergency.
                $rated = $null
                if ($null -ne $rc.TemperatureMax -and $rc.TemperatureMax -gt 0) {
                    $rated = [math]::Round([double]$rc.TemperatureMax, 1)
                }

                $out.Add([pscustomobject]@{
                    name            = $pd.FriendlyName
                    kind            = (Get-DriveKind -PhysicalDisk $pd)
                    celsius         = [math]::Round([double]$rc.Temperature, 1)
                    ratedMaxCelsius = $rated
                    source          = 'storage'
                    isSummary       = $true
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

    # Kinds are distinct all the way through, so an override for one can never silently
    # replace the band belonging to another. NVMe is its own kind, not a Drive with a
    # special case applied afterwards - which is what previously let the shipped
    # Drive band cancel it.
    $defaults = @{
        CPU    = @{ warn = 80; crit = 92 }
        GPU    = @{ warn = 80; crit = 88 }
        Board  = @{ warn = 60; crit = 70 }
        System = @{ warn = 65; crit = 75 }
        Drive  = @{ warn = 50; crit = 60 }   # SATA SSD and spinning disks
        NVMe   = @{ warn = 70; crit = 80 }   # runs far hotter by design; throttles ~80
        Other  = @{ warn = 85; crit = 95 }
    }

    $kind = "$($Reading.kind)"
    $t = $defaults[$kind]
    if (-not $t) { $t = $defaults['Other'] }

    if ($Thresholds) {
        $override = $Thresholds.PSObject.Properties[$kind]
        if ($override -and $override.Value) {
            $warn = if ($null -ne $override.Value.warn) { [double]$override.Value.warn } else { $t.warn }
            $crit = if ($null -ne $override.Value.crit) { [double]$override.Value.crit } else { $t.crit }
            $t = @{ warn = $warn; crit = $crit }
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

function Get-FanSpeed {
    <#
    .SYNOPSIS
        Fan RPM per sensor, from LibreHardwareMonitor. Empty when LHM is not running.

    .DESCRIPTION
        Fan speed declining at an unchanged temperature is a bearing wearing out, and it
        leads the temperature creep it eventually causes by weeks. It is the earliest
        mechanical warning this machine can give.

        There is no way to read fan speed on Windows without a kernel-level helper, so
        this is LHM-only and returns nothing when LHM is absent. Reported as unavailable
        rather than as zero: a fan reading 0 RPM and a fan that cannot be read are very
        different facts.
    #>
    [CmdletBinding()] param()

    $out = New-Object System.Collections.Generic.List[object]
    foreach ($ns in 'root/LibreHardwareMonitor', 'root/OpenHardwareMonitor') {
        try {
            $sensors = @(Get-CimInstance -Namespace $ns -ClassName Sensor -ErrorAction Stop |
                         Where-Object { $_.SensorType -eq 'Fan' })
            foreach ($s in $sensors) {
                if ($null -eq $s.Value) { continue }
                $out.Add([pscustomobject]@{
                    name = $s.Name
                    rpm  = [int][math]::Round([double]$s.Value, 0)
                })
            }
            if ($out.Count) { return $out.ToArray() }
        } catch { }
    }
    return @()
}

function Get-DriveEndurance {
    <#
    .SYNOPSIS
        Wear, power-on hours and error counters per physical disk.

    .DESCRIPTION
        On a DRAM-less consumer NVMe doing 24/7 server work, write endurance is the
        likely limiting factor on lifespan - ahead of temperature, ahead of mechanical
        failure. Wear is the percentage of rated endurance consumed, so trending it
        across runs turns "the drive is fine" into a projected date.

        Get-StorageReliabilityCounter requires elevation. Under the SYSTEM scheduled
        task it returns data; from an ordinary session it throws access-denied. That is
        reported as unavailable rather than as healthy, because "I could not look" and
        "I looked and it is fine" must not produce the same briefing.
    #>
    [CmdletBinding()] param()

    $rows = New-Object System.Collections.Generic.List[object]

    try {
        $disks = @(Get-PhysicalDisk -ErrorAction Stop)
    } catch {
        return @()
    }

    foreach ($pd in $disks) {
        $rc        = $null
        $available = $true
        try {
            $rc = $pd | Get-StorageReliabilityCounter -ErrorAction Stop
        } catch {
            $available = $false
        }

        $rows.Add([pscustomobject]@{
            Name          = $pd.FriendlyName
            SerialNumber  = $pd.SerialNumber
            Kind          = (Get-DriveKind -PhysicalDisk $pd)
            BusType       = "$($pd.BusType)"
            MediaType     = "$($pd.MediaType)"
            HealthStatus  = "$($pd.HealthStatus)"
            SizeBytes     = [double]$pd.Size
            Available     = $available
            Wear          = if ($rc) { $rc.Wear }             else { $null }
            PowerOnHours  = if ($rc) { $rc.PowerOnHours }     else { $null }
            ReadErrors    = if ($rc) { $rc.ReadErrorsTotal }  else { $null }
            WriteErrors   = if ($rc) { $rc.WriteErrorsTotal } else { $null }
            Temperature   = if ($rc) { $rc.Temperature }      else { $null }
            TemperatureMax= if ($rc) { $rc.TemperatureMax }   else { $null }
        })
    }

    return $rows.ToArray()
}

function Get-EnduranceProjection {
    <#
    .SYNOPSIS
        Projects when a drive will exhaust its rated write endurance.

    .DESCRIPTION
        Takes a chronological series of @{ when; wear } samples and extrapolates the
        wear rate forward to 100%.

        Deliberately linear, and deliberately refuses to guess. Wear reported in whole
        percent barely moves on a healthy drive, so a projection built from a handful of
        samples is noise wearing a number's clothes. It returns enoughData = $false until
        the wear figure has actually changed and enough time has passed to measure the
        rate - which on a healthy NVMe can take months. Saying "not yet" for a year is
        correct; inventing a date from two identical readings is not.

    .OUTPUTS
        Hashtable: enoughData, wearPercent, perYear, yearsRemaining, exhaustedOn.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Series,
        [int]$MinimumDays = 30
    )

    $pts = @($Series |
             Where-Object { $_ -and $null -ne $_.wear -and $_.when } |
             ForEach-Object {
                 [pscustomobject]@{ when = [datetime]$_.when; wear = [double]$_.wear }
             } | Sort-Object when)

    if ($pts.Count -lt 2) {
        return @{ enoughData = $false; reason = 'need at least two readings' }
    }

    $first = $pts[0]
    $last  = $pts[-1]
    $days  = ($last.when - $first.when).TotalDays
    $delta = $last.wear - $first.wear

    if ($days -lt $MinimumDays) {
        return @{ enoughData = $false; wearPercent = $last.wear
                  reason = ('need {0:N0} more days of readings' -f ($MinimumDays - $days)) }
    }
    if ($delta -le 0) {
        # Genuinely good news, and the honest answer is still "cannot project yet".
        return @{ enoughData = $false; wearPercent = $last.wear
                  reason = ('wear has not moved off {0}% in {1:N0} days' -f $last.wear, $days) }
    }

    $perYear   = $delta / $days * 365.0
    $remaining = (100.0 - $last.wear) / $perYear

    return @{
        enoughData     = $true
        wearPercent    = $last.wear
        perYear        = [math]::Round($perYear, 2)
        yearsRemaining = [math]::Round($remaining, 1)
        exhaustedOn    = (Get-Date).AddDays($remaining * 365.0).ToString('yyyy-MM')
        basedOnDays    = [math]::Round($days, 0)
    }
}

function Get-StorageErrorEvent {
    <#
    .SYNOPSIS
        Disk timeout, reset and filesystem-corruption events from the System log.

    .DESCRIPTION
        Promoted out of the general event-log sweep because these are the leading
        indicators of a drive failing, and they need to be counted and trended rather
        than listed once and scrolled past. Event 129 (controller reset) and 153 (IO
        retried) in particular show up months before a drive dies, while everything else
        still looks healthy.

        Filtered by explicit event ID rather than by provider and level. Sweeping the
        storage providers at Level 1-3 looks thorough and is not: it caught volmgr 162,
        "Dump file generation succeded", which is a Warning-level note that a crash dump
        was written successfully. A check that reports a success as a disk error trains
        you to ignore it, which costs more than the check was ever worth.
    #>
    [CmdletBinding()]
    param([int]$LookbackHours = 26)

    # Only IDs that mean the storage stack was actually in trouble.
    #   disk      7 bad block, 11 controller error, 15 not ready,
    #            51 paging error, 52 SMART predicts failure
    #   stornvme/storahci  129 reset to device, 153 IO retried
    #   Ntfs      55 corruption, 130/137/140 volume or metadata trouble
    $interesting = @{
        'disk'     = @(7, 11, 15, 51, 52)
        'stornvme' = @(129, 153)
        'storahci' = @(129, 153)
        'Ntfs'     = @(55, 130, 137, 140)
    }

    $result = @{ count = 0; events = @(); available = $false }

    try {
        $events = @(Get-WinEvent -FilterHashtable @{
            LogName      = 'System'
            ProviderName = @($interesting.Keys)
            StartTime    = (Get-Date).AddHours(-$LookbackHours)
        } -ErrorAction Stop | Where-Object {
            $ids = $interesting[$_.ProviderName]
            $ids -and ($ids -contains $_.Id)
        })
        $result.available = $true
    } catch {
        if ("$($_.Exception.Message)" -match 'No events were found') {
            $result.available = $true
        }
        return $result
    }

    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($e in $events) {
        $msg = ($e.Message -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
        if ($msg -and $msg.Length -gt 150) { $msg = $msg.Substring(0, 150) + '...' }
        $rows.Add([pscustomobject]@{
            When     = $e.TimeCreated.ToString('MM-dd HH:mm')
            Provider = $e.ProviderName
            EventId  = $e.Id
            Detail   = $msg
        })
    }

    $result.count  = $rows.Count
    $result.events = @($rows | Select-Object -First 25)
    return $result
}

function Get-UnexpectedShutdown {
    <#
    .SYNOPSIS
        Count of unexpected shutdowns (kernel-power event 41) in the lookback window.

    .DESCRIPTION
        A rising count is a power supply on the way out, a thermal cutout, or memory.
        Worth trending rather than reading once: one is a power cut, a pattern is a part.
    #>
    [CmdletBinding()]
    param([int]$LookbackDays = 30)

    try {
        return @(Get-WinEvent -FilterHashtable @{
            LogName   = 'System'
            Id        = 41
            StartTime = (Get-Date).AddDays(-$LookbackDays)
        } -ErrorAction Stop).Count
    } catch {
        return 0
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
                              Get-LhmTemperature, Get-NvidiaTemperature, Get-AcpiTemperature,
                              Get-DriveTemperature, Get-DriveKind, Get-FanSpeed,
                              Get-DriveEndurance, Get-EnduranceProjection,
                              Get-StorageErrorEvent, Get-UnexpectedShutdown
