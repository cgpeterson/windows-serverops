<#
    Drivers.psm1

    Which offered driver updates are held back from unattended installs.

    drivers.installFromWindowsUpdate is all or nothing, and for most drivers "all" is
    right: a network or chipset fix is worth having and a restore point is taken first.
    A GPU driver is the exception. It is the one most likely to break something that
    was working - a machine learning stack pinned to a CUDA version, a card whose
    support is ending in a newer driver branch - and it is the one the vendor's own
    tool usually updates anyway. So a machine can name drivers to hold, and the rest
    still install.

        "drivers": {
          "hold": [
            { "match": "NVIDIA", "class": "Display", "reason": "GPU drivers are updated by hand" }
          ]
        }

    A rule matches an offered update when EVERY field it gives matches:
      match   a case-insensitive substring of the title, manufacturer, provider or model
      class   the driver class ("Display", "Net", ...), compared case-insensitively
    A rule with neither field matches nothing -- an empty rule holding every driver
    would be a silent way to turn driver installs off.

    Held updates are still reported, with the reason, so a hold is never invisible.
#>

function Get-MaintDriverHold {
    <#
    .SYNOPSIS
        The configured hold rules, normalised. Malformed entries are skipped with a log line.
    #>
    [CmdletBinding()] param()

    $rules = New-Object System.Collections.Generic.List[object]
    foreach ($r in @(Get-MaintSetting 'drivers.hold' @())) {
        if ($null -eq $r) { continue }
        $match = [string](Get-ConfigValue $r 'match' '')
        $class = [string](Get-ConfigValue $r 'class' '')
        if (-not $match -and -not $class) {
            Write-MaintLog '  a drivers.hold rule names neither match nor class; ignored' 'WARN'
            continue
        }
        $rules.Add([pscustomobject]@{
            Match  = $match
            Class  = $class
            Reason = [string](Get-ConfigValue $r 'reason' 'held by drivers.hold')
        })
    }
    return $rules.ToArray()
}

function Test-MaintDriverHeld {
    <#
    .SYNOPSIS
        The reason an offered driver update is held, or $null if it may install.

    .PARAMETER Update
        A Windows Update driver update (IWindowsDriverUpdate) or anything with the same
        property names: Title, DriverManufacturer, DriverProvider, DriverModel, DriverClass.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Update,
        [object[]]$Rules = @()
    )

    $text = @($Update.Title, $Update.DriverManufacturer, $Update.DriverProvider, $Update.DriverModel) |
            Where-Object { $_ } | ForEach-Object { [string]$_ }
    $class = [string]$Update.DriverClass

    foreach ($rule in $Rules) {
        if ($rule.Match -and -not ($text | Where-Object { $_.IndexOf($rule.Match, [StringComparison]::OrdinalIgnoreCase) -ge 0 })) {
            continue
        }
        if ($rule.Class -and -not [string]::Equals($class, $rule.Class, [StringComparison]::OrdinalIgnoreCase)) {
            continue
        }
        return $rule.Reason
    }
    return $null
}

Export-ModuleMember -Function Get-MaintDriverHold, Test-MaintDriverHeld
