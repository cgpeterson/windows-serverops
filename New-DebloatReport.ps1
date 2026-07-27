<#
.SYNOPSIS
    Builds a CSV of removal candidates: Store apps and desktop programs that look like
    bloat or look unused.

.DESCRIPTION
    Inventories three sources:
      - Store/UWP packages installed for users (Get-AppxPackage)
      - Store/UWP packages provisioned for future users (Get-AppxProvisionedPackage)
      - Desktop programs from the three registry uninstall hives

    For each it works out size, install date, and - where Prefetch can tell us - when it
    last actually ran. Anything on the protected list is excluded outright and never
    appears in the CSV, so it cannot be removed by accident.

    THE WORKFLOW
      1. Run this (the deep maintenance run does it automatically).
      2. Open the CSV in Excel.
      3. Either delete the rows for things you want to KEEP, or set their Decision cell
         to KEEP. Both work.
      4. Run Invoke-Debloat.ps1 against the edited file.

    The Decision column is pre-filled: REMOVE only where removal is well understood and
    low risk, KEEP for everything else. So if you delete nothing and just run the apply
    script, you get the conservative outcome rather than a scorched machine.

.PARAMETER OutputPath
    Where the CSV goes.

.PARAMETER UnusedAfterDays
    A program not run in this many days is flagged as unused. Default 120.

.PARAMETER Quiet
    Suppress the console table.

.EXAMPLE
    .\New-DebloatReport.ps1
    .\New-DebloatReport.ps1 -OutputPath C:\ServerOps\reports\debloat-candidates.csv -UnusedAfterDays 90
#>

[CmdletBinding()]
param(
    [string]$OutputPath = (Join-Path $PSScriptRoot 'reports\debloat-candidates.csv'),
    [int]$UnusedAfterDays = 120,
    [switch]$Quiet
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

# ============================================================ protected: never offered

# Removing any of these breaks Windows, the Store, app authentication, or the security
# UI. They are filtered out before the CSV is written, and Invoke-Debloat re-checks this
# same list independently.
$ProtectedAppxPatterns = @(
    'Microsoft\.WindowsStore'
    'Microsoft\.StorePurchaseApp'
    'Microsoft\.DesktopAppInstaller'
    'Microsoft\.VCLibs'
    'Microsoft\.NET\.'
    'Microsoft\.UI\.Xaml'
    'Microsoft\.WindowsAppRuntime'
    'Microsoft\.SecHealthUI'
    'Microsoft\.Windows\.ShellExperienceHost'
    'Microsoft\.Windows\.StartMenuExperienceHost'
    'Microsoft\.Windows\.Search'
    'Microsoft\.Windows\.immersivecontrolpanel'
    'Microsoft\.Windows\.CloudExperienceHost'
    'Microsoft\.Windows\.ContentDeliveryManager'
    'Microsoft\.Windows\.PeopleExperienceHost'
    'Microsoft\.Windows\.OOBENetworkConnectionFlow'
    'Microsoft\.AAD\.BrokerPlugin'
    'Microsoft\.AccountsControl'
    'Microsoft\.CredDialogHost'
    'Microsoft\.LockApp'
    'Microsoft\.ECApp'
    'Microsoft\.Win32WebViewHost'
    'Microsoft\.XboxIdentityProvider'      # auth dependency; removal causes odd crashes
    'Microsoft\.WebpImageExtension'
    'Microsoft\.HEIFImageExtension'
    'Microsoft\.VP9VideoExtensions'
    'Microsoft\.WebMediaExtensions'
    'Microsoft\.RawImageExtension'
    'Microsoft\.MicrosoftEdge'
    'Microsoft\.Edge'
    'MicrosoftWindows\.Client'
    'MicrosoftWindows\.UndockedDevKit'
    'Windows\.CBSPreview'
    'Microsoft\.WindowsTerminal'
    'Microsoft\.Winget'
    'Microsoft\.PowerShell'
)

$ProtectedWin32Patterns = @(
    'driver', 'redistributable', 'runtime', 'Visual C\+\+', '\.NET', 'Windows SDK',
    'Security Update', 'Update for', 'Hotfix', 'Service Pack',
    'NVIDIA', 'Intel\(R\)', 'Realtek', 'AMD ', 'Chipset', 'Firmware',
    'Windows Software Development Kit', 'Microsoft Edge', 'WebView2',
    'Microsoft Visual Studio.*Redistributable'
)

# ==================================================== known low-risk removal candidates

# Value is the reason shown in the CSV.
$KnownBloat = @{
    'Microsoft.BingNews'                     = 'Microsoft News feed app'
    'Microsoft.BingWeather'                  = 'Weather app'
    'Microsoft.BingFinance'                  = 'Finance app'
    'Microsoft.BingSports'                   = 'Sports app'
    'Microsoft.GetHelp'                      = 'Get Help support app'
    'Microsoft.Getstarted'                   = 'Windows Tips'
    'Microsoft.MicrosoftSolitaireCollection' = 'Solitaire with ads'
    'Microsoft.MicrosoftOfficeHub'           = 'Office upsell tile, not Office itself'
    'Microsoft.SkypeApp'                     = 'Skype consumer app'
    'Microsoft.MixedReality.Portal'          = 'Windows Mixed Reality, discontinued'
    'Microsoft.Microsoft3DViewer'            = '3D Viewer'
    'Microsoft.Print3D'                      = 'Print 3D, discontinued'
    'Microsoft.People'                       = 'People contacts app'
    'Microsoft.WindowsMaps'                  = 'Maps app'
    'Microsoft.WindowsFeedbackHub'           = 'Feedback Hub'
    'Microsoft.YourPhone'                    = 'Phone Link'
    'Microsoft.Todos'                        = 'Microsoft To Do'
    'Microsoft.PowerAutomateDesktop'         = 'Power Automate Desktop'
    'MicrosoftTeams'                         = 'Teams consumer edition'
    'MSTeams'                                = 'Teams consumer edition'
    'Clipchamp.Clipchamp'                    = 'Clipchamp video editor'
    'Microsoft.Wallet'                       = 'Microsoft Pay, discontinued'
    'Microsoft.OneConnect'                   = 'Mobile Plans'
    'Microsoft.549981C3F5F10'                = 'Cortana'
    'MicrosoftCorporationII.QuickAssist'     = 'Quick Assist remote support'
    'Microsoft.Windows.DevHome'              = 'Dev Home'
    'Microsoft.OutlookForWindows'            = 'New Outlook web wrapper'
    'Microsoft.MicrosoftJournal'             = 'Journal note app'
    'Microsoft.Whiteboard'                   = 'Whiteboard'
    'Microsoft.MicrosoftPowerBIForWindows'   = 'Power BI'
    'Microsoft.RemoteDesktop'                = 'Remote Desktop store app'
    'Microsoft.MicrosoftFamily'              = 'Family Safety'
}

# On this machine specifically: it is a gaming box with Steam and game servers, so Xbox
# components get flagged for review rather than auto-marked REMOVE. Game Bar in
# particular is used by some titles for overlays and capture.
$ReviewOnly = @{
    'Microsoft.XboxGamingOverlay'      = 'Xbox Game Bar - some games use its overlay/capture'
    'Microsoft.XboxGameOverlay'        = 'Xbox overlay component'
    'Microsoft.GamingApp'              = 'Xbox app - needed for Game Pass titles'
    'Microsoft.XboxApp'                = 'Legacy Xbox app'
    'Microsoft.XboxSpeechToTextOverlay'= 'Xbox accessibility overlay'
    'Microsoft.Xbox.TCUI'              = 'Xbox UI component, some games call it'
    'Microsoft.ZuneMusic'              = 'Media Player - it is the default audio player'
    'Microsoft.ZuneVideo'              = 'Films and TV - default video player'
    'Microsoft.WindowsCommunicationsApps' = 'Mail and Calendar'
    'Microsoft.MicrosoftStickyNotes'   = 'Sticky Notes - check you have no notes in it'
    'Microsoft.WindowsAlarms'          = 'Alarms and Clock'
    'Microsoft.WindowsSoundRecorder'   = 'Sound Recorder'
    'Microsoft.ScreenSketch'           = 'Snipping Tool - Print Screen depends on it'
    'Microsoft.Paint'                  = 'Paint'
    'Microsoft.WindowsNotepad'         = 'Notepad'
    'Microsoft.WindowsCalculator'      = 'Calculator'
    'Microsoft.Office.OneNote'         = 'OneNote for Windows 10'
}

function Test-Protected {
    param([string]$Name, [string]$Type)
    $patterns = if ($Type -eq 'Appx') { $ProtectedAppxPatterns } else { $ProtectedWin32Patterns }
    foreach ($p in $patterns) {
        if ($Name -match $p) { return $true }
    }
    return $false
}

# ================================================================= last-run via Prefetch

Write-Host 'Building last-run index from Prefetch...' -ForegroundColor Cyan
$prefetchIndex = @{}
try {
    foreach ($pf in (Get-ChildItem -LiteralPath "$env:SystemRoot\Prefetch" -Filter '*.pf' -File -ErrorAction Stop)) {
        # NAME.EXE-1A2B3C4D.pf
        $exe = ($pf.BaseName -split '-')[0].ToUpperInvariant()
        if (-not $prefetchIndex.ContainsKey($exe) -or $prefetchIndex[$exe] -lt $pf.LastWriteTime) {
            $prefetchIndex[$exe] = $pf.LastWriteTime
        }
    }
    Write-Host "  indexed $($prefetchIndex.Count) executable(s)" -ForegroundColor Green
} catch {
    Write-Host '  Prefetch unreadable (needs elevation, or is disabled). LastUsed will be blank.' -ForegroundColor Yellow
}

function Get-LastRun {
    param([string]$InstallLocation, [string]$DisplayName)
    $best = $null
    if ($InstallLocation -and (Test-Path -LiteralPath $InstallLocation)) {
        try {
            $exes = Get-ChildItem -LiteralPath $InstallLocation -Filter '*.exe' -File -Recurse -Depth 2 -ErrorAction SilentlyContinue |
                    Select-Object -First 40
            foreach ($e in $exes) {
                $key = $e.Name.ToUpperInvariant()
                if ($prefetchIndex.ContainsKey($key)) {
                    if (-not $best -or $prefetchIndex[$key] -gt $best) { $best = $prefetchIndex[$key] }
                }
            }
        } catch { }
    }
    return $best
}

function Get-DirSizeMB {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $m = Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue |
             Measure-Object -Property Length -Sum
        if ($null -eq $m.Sum) { return 0 }
        return [math]::Round($m.Sum / 1MB, 1)
    } catch { return $null }
}

$rows = New-Object System.Collections.Generic.List[object]
$skippedProtected = New-Object System.Collections.Generic.List[string]

# ============================================================================ 1. AppX

Write-Host 'Inventorying Store / UWP packages...' -ForegroundColor Cyan
$appxCount = 0
try {
    $packages = @(Get-AppxPackage -AllUsers -ErrorAction Stop)
} catch {
    Write-Host '  -AllUsers needs elevation, falling back to current user.' -ForegroundColor Yellow
    $packages = @(Get-AppxPackage -ErrorAction SilentlyContinue)
}

foreach ($p in $packages) {
    if ($p.IsFramework -or $p.SignatureKind -eq 'System' -and $p.Name -match 'Microsoft\.Windows\.') {
        # frameworks and core shell packages are never candidates
    }
    if ($p.IsFramework) { continue }

    if (Test-Protected -Name $p.Name -Type 'Appx') {
        $skippedProtected.Add("AppX: $($p.Name)")
        continue
    }

    $reason   = $null
    $decision = 'KEEP'
    $category = 'Store app'

    if ($KnownBloat.ContainsKey($p.Name)) {
        $reason = $KnownBloat[$p.Name]
        $decision = 'REMOVE'
        $category = 'Known bloat'
    } elseif ($ReviewOnly.ContainsKey($p.Name)) {
        $reason = $ReviewOnly[$p.Name]
        $decision = 'KEEP'
        $category = 'Review - may be in use'
    } else {
        $reason = 'Not on any known list - decide for yourself'
        $decision = 'KEEP'
        $category = 'Unclassified'
    }

    $sizeMB = Get-DirSizeMB $p.InstallLocation

    $rows.Add([pscustomobject]@{
        Decision        = $decision
        Name            = $p.Name
        DisplayName     = $p.Name
        Type            = 'Appx'
        Category        = $category
        Reason          = $reason
        Publisher       = ($p.Publisher -replace '^CN=([^,]+).*$', '$1')
        Version         = $p.Version
        SizeMB          = $sizeMB
        InstallDate     = ''
        LastUsed        = ''
        DaysSinceUsed   = ''
        Id              = $p.PackageFullName
        UninstallMethod = 'Remove-AppxPackage'
        UninstallString = ''
        SilentCapable   = 'Yes'
    })
    $appxCount++
}
Write-Host "  $appxCount candidate package(s)" -ForegroundColor Green

# Provisioned packages: these reinstall themselves for any new user account, so removing
# the installed copy without the provisioned copy is a game of whack-a-mole.
Write-Host 'Inventorying provisioned packages...' -ForegroundColor Cyan
$provCount = 0
try {
    foreach ($pp in (Get-AppxProvisionedPackage -Online -ErrorAction Stop)) {
        if (Test-Protected -Name $pp.DisplayName -Type 'Appx') { continue }
        if (-not ($KnownBloat.ContainsKey($pp.DisplayName) -or $ReviewOnly.ContainsKey($pp.DisplayName))) { continue }
        # Skip if we already have the installed copy - the apply script handles both.
        if ($rows | Where-Object { $_.Name -eq $pp.DisplayName -and $_.Type -eq 'Appx' }) { continue }

        $isBloat = $KnownBloat.ContainsKey($pp.DisplayName)
        $rows.Add([pscustomobject]@{
            Decision        = if ($isBloat) { 'REMOVE' } else { 'KEEP' }
            Name            = $pp.DisplayName
            DisplayName     = $pp.DisplayName
            Type            = 'AppxProvisioned'
            Category        = if ($isBloat) { 'Known bloat (provisioned)' } else { 'Review - provisioned' }
            Reason          = if ($isBloat) { $KnownBloat[$pp.DisplayName] } else { $ReviewOnly[$pp.DisplayName] }
            Publisher       = ''
            Version         = $pp.Version
            SizeMB          = ''
            InstallDate     = ''
            LastUsed        = ''
            DaysSinceUsed   = ''
            Id              = $pp.PackageName
            UninstallMethod = 'Remove-AppxProvisionedPackage'
            UninstallString = ''
            SilentCapable   = 'Yes'
        })
        $provCount++
    }
} catch {
    Write-Host '  provisioned package list needs elevation.' -ForegroundColor Yellow
}
Write-Host "  $provCount provisioned candidate(s)" -ForegroundColor Green

# =========================================================================== 2. Win32

Write-Host 'Inventorying desktop programs...' -ForegroundColor Cyan
$uninstallKeys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
)

$win32Count = 0
$seen = @{}

foreach ($keyPattern in $uninstallKeys) {
    foreach ($k in (Get-ItemProperty -Path $keyPattern -ErrorAction SilentlyContinue)) {

        $name = $k.DisplayName
        if (-not $name) { continue }
        if ($k.SystemComponent -eq 1) { continue }
        if ($k.ParentKeyName) { continue }
        if ($k.ReleaseType -in @('Update', 'Hotfix', 'Security Update')) { continue }
        if ($seen.ContainsKey($name)) { continue }
        $seen[$name] = $true

        if (Test-Protected -Name $name -Type 'Win32') {
            $skippedProtected.Add("Win32: $name")
            continue
        }

        $installDate = ''
        if ($k.InstallDate -and $k.InstallDate -match '^\d{8}$') {
            try { $installDate = [datetime]::ParseExact($k.InstallDate, 'yyyyMMdd', $null).ToString('yyyy-MM-dd') } catch { }
        }

        $sizeMB = ''
        if ($k.EstimatedSize) { $sizeMB = [math]::Round($k.EstimatedSize / 1024, 1) }

        $lastRun = Get-LastRun -InstallLocation $k.InstallLocation -DisplayName $name
        $lastUsed = ''
        $daysSince = ''
        if ($lastRun) {
            $lastUsed = $lastRun.ToString('yyyy-MM-dd')
            $daysSince = [int]((Get-Date) - $lastRun).TotalDays
        }

        $uninstallString = $k.UninstallString
        $silent = 'No - will prompt'
        $method = 'UninstallString'
        if ($k.QuietUninstallString) {
            $uninstallString = $k.QuietUninstallString
            $silent = 'Yes'
            $method = 'QuietUninstallString'
        } elseif ($uninstallString -match 'MsiExec') {
            $silent = 'Yes'
            $method = 'MSI'
        }

        # Decision: only unused things get pre-marked, and only when we are confident
        # they have not run in a long while.
        $category = 'Installed program'
        $reason   = 'Review - decide for yourself'
        $decision = 'KEEP'

        if ($daysSince -ne '' -and $daysSince -ge $UnusedAfterDays) {
            $category = 'Unused'
            $reason   = "Not launched in $daysSince days"
            $decision = 'KEEP'   # still conservative: you confirm, we do not guess
        } elseif ($daysSince -eq '') {
            $category = 'No usage data'
            $reason   = 'Never seen in Prefetch - either unused, or it is a background/service component'
        } else {
            $reason = "Last launched $daysSince day(s) ago"
        }

        $rows.Add([pscustomobject]@{
            Decision        = $decision
            Name            = $name
            DisplayName     = $name
            Type            = 'Win32'
            Category        = $category
            Reason          = $reason
            Publisher       = $k.Publisher
            Version         = $k.DisplayVersion
            SizeMB          = $sizeMB
            InstallDate     = $installDate
            LastUsed        = $lastUsed
            DaysSinceUsed   = $daysSince
            Id              = $k.PSChildName
            UninstallMethod = $method
            UninstallString = $uninstallString
            SilentCapable   = $silent
        })
        $win32Count++
    }
}
Write-Host "  $win32Count desktop program(s)" -ForegroundColor Green

# =========================================================================== 3. output

$sorted = $rows | Sort-Object `
    @{ Expression = { switch ($_.Category) {
        'Known bloat'               { 0 }
        'Known bloat (provisioned)' { 1 }
        'Unused'                    { 2 }
        'Review - may be in use'    { 3 }
        'Review - provisioned'      { 4 }
        'No usage data'             { 5 }
        default                     { 6 }
    } } },
    @{ Expression = { if ($_.SizeMB -eq '' -or $null -eq $_.SizeMB) { 0 } else { [double]$_.SizeMB } }; Descending = $true }

$outDir = Split-Path -Path $OutputPath -Parent
if ($outDir -and -not (Test-Path -LiteralPath $outDir)) {
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
}

$sorted | Export-Csv -LiteralPath $OutputPath -NoTypeInformation -Encoding UTF8

# Companion file listing what was deliberately withheld, so the exclusions are auditable
# rather than invisible.
$protPath = [System.IO.Path]::ChangeExtension($OutputPath, $null) + 'protected.txt'
$header = @(
    'Items excluded from the debloat report because removing them breaks Windows,'
    'the Store, app sign-in, or the security UI. They cannot be removed by the'
    'apply script even if you add them back to the CSV by hand.'
    ''
)
($header + ($skippedProtected | Sort-Object -Unique)) | Set-Content -LiteralPath $protPath -Encoding UTF8

if (-not $Quiet) {
    Write-Host ''
    $sorted | Select-Object Decision, Category, DisplayName, SizeMB, DaysSinceUsed |
        Format-Table -AutoSize | Out-Host
}

$removeCount = @($sorted | Where-Object { $_.Decision -eq 'REMOVE' }).Count
$totalMB = ($sorted | Where-Object { $_.SizeMB -ne '' -and $null -ne $_.SizeMB } | Measure-Object -Property SizeMB -Sum).Sum

Write-Host ''
Write-Host "Report : $OutputPath" -ForegroundColor Green
Write-Host "Withheld as protected: $protPath ($($skippedProtected.Count) items)" -ForegroundColor Gray
Write-Host ("Rows   : {0} total, {1} pre-marked REMOVE, {2:N0} MB catalogued" -f $sorted.Count, $removeCount, $totalMB) -ForegroundColor Green
Write-Host ''
Write-Host 'Next: open the CSV, delete the rows you want to keep (or set Decision to KEEP),' -ForegroundColor Cyan
Write-Host '      then run Invoke-Debloat.ps1 -ReportPath "<this file>" -WhatIf' -ForegroundColor Cyan
