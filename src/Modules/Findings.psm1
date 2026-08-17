<#
    Findings.psm1

    Findings are the things a human should actually look at. Sections are the supporting
    detail. Keeping them apart is what stops a 200-line log from burying the one line
    that mattered.

    Both are collected here rather than in the reporter, so that a step can record a
    finding without knowing whether anything will ever render it. That is what lets the
    same step run under -WhatIf, under -Verify, or from a plugin.
#>

$script:Findings   = New-Object System.Collections.Generic.List[object]
$script:Sections   = New-Object System.Collections.Generic.List[object]
$script:FreedBytes = 0.0

function Reset-MaintFindings {
    <#
    .SYNOPSIS
        Clears collected findings, sections and reclaimed-space total. Called once at
        the start of a run.
    #>
    [CmdletBinding()] param()
    $script:Findings   = New-Object System.Collections.Generic.List[object]
    $script:Sections   = New-Object System.Collections.Generic.List[object]
    $script:FreedBytes = 0.0
}

function Add-MaintFinding {
    <#
    .SYNOPSIS
        Records something the human should look at.

    .PARAMETER Command
        Optional. A command that addresses the finding, surfaced with a copy button in
        the briefing. Omit it rather than inventing one - a command that does not
        actually fix the thing is worse than no command.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Detail,
        [ValidateSet('Critical', 'Warning', 'Info')][string]$Severity = 'Warning',
        [string]$Command,
        [string]$Source
    )

    $script:Findings.Add([pscustomobject]@{
        Severity = $Severity
        Title    = $Title
        Detail   = $Detail
        Command  = $Command
        Source   = $Source
        Time     = Get-Date
    })

    $level = switch ($Severity) {
        'Critical' { 'FAIL' }
        'Info'     { 'INFO' }
        default    { 'WARN' }
    }
    Write-MaintLog "FINDING [$Severity] $Title - $Detail" $level
}

function Get-MaintFindings { return $script:Findings }

function Add-MaintSection {
    <#
    .SYNOPSIS
        Adds a titled block to the run report. Body can be text, or an array of objects
        rendered as a table.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Title,
        $Body,
        [string]$Note
    )
    $script:Sections.Add([pscustomobject]@{ Title = $Title; Body = $Body; Note = $Note })
}

function Get-MaintSections { return $script:Sections }

function Add-MaintFreed {
    [CmdletBinding()]
    param([Parameter(Mandatory)][double]$Bytes)
    $script:FreedBytes += $Bytes
}

function Get-MaintFreed { return $script:FreedBytes }

Export-ModuleMember -Function Reset-MaintFindings, Add-MaintFinding, Get-MaintFindings,
                              Add-MaintSection, Get-MaintSections,
                              Add-MaintFreed, Get-MaintFreed
