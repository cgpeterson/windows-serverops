<#
    Performance settings, recorded and compared against the last run.

    This is not tuning. The measured baseline on this class of machine already sits at or
    near spec, and the two goals pull against each other anyway - holding a high-performance
    power plan around the clock keeps clock and voltage up while the machine idles, which
    is heat and wear bought for nothing.

    So the job here is noticing when something moves. A Windows update that resets the
    power plan, a driver install that turns off write caching, memory that comes back at
    a lower speed after a reseat: each is invisible day to day and each costs performance
    permanently. Recording them and reporting the delta is the whole feature.

    Memory speed is the one absolute check, because a module running below the speed the
    rest are running at is a real fault rather than a preference.
#>

@{
    Key      = 'performance'
    Title    = 'Performance settings and drift'
    DeepOnly = $false

    Action = {
        param($ctx)

        $current = [ordered]@{}
        $rows    = New-Object System.Collections.Generic.List[object]

        # ---- power plan
        try {
            $plan = (powercfg.exe /getactivescheme 2>$null) -join ' '
            if ($plan -match '\(([^)]+)\)\s*$') { $current['powerPlan'] = $Matches[1] }
        } catch { }

        # ---- hibernation: worth knowing about because hiberfil.sys is sized from RAM,
        # so on a large-memory machine it is tens of gigabytes of system drive.
        try {
            $current['hibernation'] = [bool](Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' `
                -Name 'HibernateEnabled' -ErrorAction Stop).HibernateEnabled
        } catch { }

        # ---- memory: speed, channels, and how much of the board is populated
        try {
            $dimms = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop)
            if ($dimms.Count) {
                $speeds = @($dimms | ForEach-Object { [int]$_.Speed } | Sort-Object -Unique)
                $current['memorySpeed']    = ($speeds -join '/')
                $current['memoryModules']  = $dimms.Count
                $current['memoryTotalGB']  = [math]::Round((($dimms | Measure-Object Capacity -Sum).Sum) / 1GB, 0)

                if ($speeds.Count -gt 1) {
                    Add-MaintFinding -Title 'Memory modules are running at different speeds' `
                        -Detail ("Reported speeds: {0} MT/s. Mixed speeds mean every module runs at the slowest one, so the faster sticks are being wasted." -f ($speeds -join ', ')) `
                        -Severity 'Warning' -Source 'performance'
                }
            }
        } catch { }

        # ---- pagefile: peak usage is the number that matters. A peak of zero on a
        # machine that has been up for weeks means RAM is genuinely sufficient.
        try {
            $pf = @(Get-CimInstance Win32_PageFileUsage -ErrorAction Stop)
            if ($pf.Count) {
                $current['pagefileMB']     = ($pf | Measure-Object AllocatedBaseSize -Sum).Sum
                $current['pagefilePeakMB'] = ($pf | Measure-Object PeakUsage -Sum).Sum
            }
        } catch { }

        # ---- hardware-accelerated GPU scheduling. A driver install can flip this, and
        # it changes latency behaviour without announcing itself anywhere visible.
        try {
            $current['gpuScheduling'] = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' `
                -Name 'HwSchMode' -ErrorAction Stop).HwSchMode
        } catch { }

        # ---- startup programs: a count that climbs is the usual reason boots get slower
        try {
            $current['startupCount'] = @(Get-CimInstance Win32_StartupCommand -ErrorAction Stop).Count
        } catch { }

        foreach ($k in $current.Keys) {
            $rows.Add([pscustomobject]@{ Setting = $k; Value = $current[$k] })
        }

        # ---- compare against what was recorded last time
        $previous = Get-ConfigValue (Get-MaintState) 'performanceBaseline'
        if ($previous) {
            foreach ($k in $current.Keys) {
                $old = Get-ConfigValue $previous $k
                if ($null -eq $old) { continue }
                if ("$old" -ne "$($current[$k])") {
                    Add-MaintFinding -Title "Performance setting changed: $k" `
                        -Detail "Was '$old', now '$($current[$k])'. Nothing here changed it, so a Windows update, a driver install, or a hardware change did." `
                        -Severity 'Warning' -Source 'performance'
                }
            }
        } else {
            Write-MaintLog '  performance baseline recorded'
        }

        Set-MaintStateValue -Name 'performanceBaseline' -Value ([pscustomobject]$current)

        Add-MaintSection -Title 'Performance settings' -Body $rows.ToArray() `
            -Note 'Recorded and compared run to run. The point is not that these values are optimal but that they stop changing without anyone noticing.'
    }
}
