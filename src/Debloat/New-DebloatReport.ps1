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

    The Decision column is pre-filled. Which way it leans is the -Policy parameter:

      Balanced (default)
        REMOVE only where removal is well understood and low risk; KEEP for everything
        else, including anything with no launch record at all. Delete nothing, run the
        apply script, and you get a conservative outcome rather than a scorched machine.

      Aggressive
        The default inverts. Every row is a removal candidate unless it ran inside
        -UnusedAfterDays, is part of the software-engineering toolchain, is a game you
        still play, is the control panel for hardware you own, or is named on the keep
        list. Store apps carry no launch record at all, so under this policy they are
        removed rather than kept. Reinstallable software is not precious; disk space and
        attack surface are.

    Under either policy the protected list is absolute, and the server veto still runs
    last so nothing a configured, enabled game server depends on can be marked REMOVE.

.PARAMETER OutputPath
    Where the CSV goes.

.PARAMETER UnusedAfterDays
    A program not run in this many days is flagged as unused. Default 14.

.PARAMETER Policy
    Balanced (default) or Aggressive. See above.

.PARAMETER AlwaysKeep
    Regex patterns matched against the display name. Forces KEEP, beating every heuristic.

.PARAMETER AlwaysRemove
    Regex patterns matched against the display name. Forces REMOVE, beating every
    heuristic except the server veto.

.PARAMETER Quiet
    Suppress the console table.

.EXAMPLE
    .\New-DebloatReport.ps1

.EXAMPLE
    .\New-DebloatReport.ps1 -Policy Aggressive

.EXAMPLE
    .\New-DebloatReport.ps1 -Policy Aggressive -AlwaysKeep 'Spotify','Photoshop 2026'
#>

[CmdletBinding()]
param(
    [string]$OutputPath,
    # Positive evidence of non-use for this long pre-marks a row REMOVE. Only applies
    # where a real last-run time exists; no evidence is never treated as evidence.
    [int]$UnusedAfterDays = 14,

    # Superseded builds sitting beside a newer one are pre-marked REMOVE too.
    [switch]$KeepSuperseded,

    # Balanced   : no usage record means KEEP. Absence of evidence is not evidence.
    # Aggressive : no usage record means REMOVE. Everything is a removal candidate
    #              unless it was used inside -UnusedAfterDays, is part of the
    #              software-engineering toolchain, is a game you still play, or is
    #              on the short keep list below. Reinstallable software is not
    #              precious; disk space and attack surface are.
    [ValidateSet('Balanced', 'Aggressive')]
    [string]$Policy = 'Balanced',

    # Escape hatches, matched as regex against DisplayName. AlwaysKeep beats every
    # heuristic; AlwaysRemove beats every heuristic except the server veto, which is
    # always last (edit the CSV by hand to override that one).
    [string[]]$AlwaysKeep   = @(),
    [string[]]$AlwaysRemove = @(),

    # Paths that must never be offered for removal, supplied by the caller.
    #
    # This used to read servers.json directly, which meant the debloat tooling had to
    # understand game-server configuration to do its job. It no longer does: whoever
    # owns a thing declares that it is protected, and this only has to honour the list.
    #
    # Two forms are accepted:
    #   a directory path   - vetoes anything installed at or under it
    #   ::name::Something  - vetoes by display-name substring
    #
    # The name form is powerful enough to be wrong, so only supply one for software
    # that is actually configured to run. A disabled entry pointing at a real directory
    # is a service that has been turned off and will be turned back on; a name veto
    # derived from an example block once protected real, unplayed software the example
    # had nothing to do with.
    [string[]]$ProtectedPath = @(),

    [switch]$Quiet
)
# --- $PSScriptRoot-based defaults ------------------------------------------------
# Resolved here rather than in param(): Windows PowerShell 5.1 binds parameter
# defaults before $PSScriptRoot exists when this script is launched via
# `powershell.exe -File`, which made these blow up at binding time (and silently
# killed the scheduled tasks). Doing it in the body behaves the same under -File,
# -Command and dot-sourcing.
if ([string]::IsNullOrEmpty($OutputPath)) {
    $OutputPath = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'reports\debloat-candidates.csv')
}


$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

# ============================================================ protected: never offered

# Removing any of these breaks Windows, the Store, app authentication, or the security
# UI. They are filtered out before the CSV is written, and Invoke-Debloat re-checks this
# same list independently.
$ProtectedAppxPatterns = @(
    # Store, installer, runtimes
    'Microsoft\.WindowsStore', 'Microsoft\.StorePurchaseApp', 'Microsoft\.DesktopAppInstaller'
    'Microsoft\.VCLibs', 'Microsoft\.NET\.', 'Microsoft\.UI\.Xaml'
    'Microsoft\.WindowsAppRuntime', 'MicrosoftCorporationII\.WinAppRuntime'
    'Microsoft\.WidgetsPlatformRuntime', 'Microsoft\.Services\.Store\.Engagement'

    # Security and sign-in. Removing any of these degrades protection silently.
    'Microsoft\.SecHealthUI', 'Microsoft\.Windows\.Apprep', 'Microsoft\.BioEnrollment'
    'Microsoft\.AAD\.BrokerPlugin', 'Microsoft\.AccountsControl', 'Microsoft\.CredDialogHost'
    'Microsoft\.LockApp', 'Microsoft\.ECApp', 'Microsoft\.Win32WebViewHost'
    'Microsoft\.XboxIdentityProvider'

    # Shell and settings. immersivecontrolpanel IS the Settings app.
    'Microsoft\.Windows\.ShellExperienceHost', 'Microsoft\.Windows\.StartMenuExperienceHost'
    'Microsoft\.Windows\.Search', 'immersivecontrolpanel', 'Microsoft\.StartExperiencesApp'
    'Microsoft\.Windows\.CloudExperienceHost', 'Microsoft\.Windows\.ContentDeliveryManager'
    'Microsoft\.Windows\.PeopleExperienceHost', 'Microsoft\.Windows\.OOBENetwork'
    'Microsoft\.Windows\.CapturePicker', 'Microsoft\.Windows\.PinningConfirmationDialog'
    'Microsoft\.Windows\.PrintQueueActionCenter', 'Windows\.PrintDialog'
    'Microsoft\.Windows\.XGpuEjectDialog', 'Microsoft\.AsyncTextService'
    'Microsoft\.Ink\.', 'Microsoft\.ApplicationCompatibilityEnhancements'
    'Windows\.CBSPreview'

    # Accessibility. Never remove without a deliberate decision.
    'Microsoft\.Windows\.NarratorQuickStart', 'Microsoft\.Windows\.ParentalControls'

    # Codecs. Removing these breaks video and image playback in ways that look like
    # "the file is corrupt" rather than "a codec is missing".
    'VideoExtension', 'ImageExtension', 'MediaExtensions', 'WebMediaExtensions'

    # Browser engine
    'Microsoft\.MicrosoftEdge', 'Microsoft\.Edge', 'MicrosoftEdge'

    # Platform packages Windows ships and services itself
    'MicrosoftWindows\.Client', 'MicrosoftWindows\.UndockedDevKit'
    '^MicrosoftWindows\.\d+\.'          # numbered system UI packages
    '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-'      # GUID-named system packages
    'MicrosoftWindows\.CrossDevice', 'Microsoft\.OfficePushNotificationUtility'
    'Microsoft\.Office\.ActionsServer', 'Microsoft\.XboxGameCallableUI'
    'Microsoft\.GamingServices'           # Game Pass installs break without it
    '^aimgr$', '^MdOdr'

    # Terminal / shell tooling
    'Microsoft\.WindowsTerminal', 'Microsoft\.Winget', 'Microsoft\.PowerShell'

    # Hardware vendor control panels: tied to the driver, not optional software
    '^NVIDIACorp\.', '^AdvancedMicroDevices', '^IntelCorporation'
    'RealtekSemiconductor'

    # WSL - Docker Desktop depends on it
    'WindowsSubsystemForLinux', 'WindowsSubsystemForAndroid'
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

# What each third-party app actually is. "Not on any known list - decide for yourself"
# is a useless thing to tell someone about 70 rows; a one-line description of what the
# software does is the difference between a reviewable list and an unreviewable one.
$KnownApps = @{
    'WisprFlow.WisprFlow'                = 'Wispr Flow - voice dictation'
    'Claude'                             = 'Claude desktop app'
    'SpotifyAB.SpotifyMusic'             = 'Spotify'
    'ZedIndustries.Zed'                  = 'Zed code editor'
    'AD2F1837.HPPrinterControl'          = 'HP printer control panel - needed for HP printer features'
    'CreativeTechnologyLtd.SoundBlasterConnect' = 'Sound Blaster control panel - sound card settings'
    'Microsoft.Windows.Photos'           = 'Photos - the default image viewer; removing changes what opens .jpg'
    'Microsoft.WindowsCamera'            = 'Camera app'
    'Microsoft.M365Companions'           = 'Microsoft 365 companion panes for Office'
    'PythonSoftwareFoundation.PythonManager' = 'Python version manager (Store edition)'
    'Microsoft.Copilot'                  = 'Windows Copilot'
    'JAMSoftware.TreeSizeFreeContextMenu'= 'TreeSize right-click menu entry'
    'AdobeNotificationClient'            = 'Adobe notification tray agent'
    'Docker Desktop'                     = 'Docker containers - also pulls in WSL'
    'Ollama'                             = 'Local LLM runtime - models live separately in ~/.ollama'
    'Adobe Creative Cloud'               = 'Adobe launcher/updater - required by Photoshop and Lightroom'
    'UXP WebView Support'                = 'Adobe plugin runtime - required by Photoshop'
    'Epic Online Services'               = 'Epic multiplayer services - some non-Epic games need it'
    'Epic Games Launcher'                = 'Epic Games store'
    'CurseForge'                         = 'Minecraft/game mod manager'
    'Thunderstore Mod Manager'           = 'Game mod manager'
    'Foundry Virtual Tabletop'           = 'Foundry VTT - tabletop RPG server'
    'Safe Exam Browser'                  = 'Locked-down exam browser - only needed if you sit proctored exams'
    'GoTo'                               = 'GoTo meetings/remote access'
    'GoTo Opener'                        = 'GoTo helper that launches sessions'
    'Zoom Workplace'                     = 'Zoom'
    'Mudlet'                             = 'MUD client'
    'LycheeSlicer'                       = 'Resin 3D printer slicer'
    'Unity Hub'                          = 'Unity version manager'
    'Android Studio'                     = 'Android IDE - large, and pulls an SDK alongside it'
    'IIS 10.0 Express'                   = 'Local IIS web server for development'
    'Microsoft Web Deploy'               = 'IIS deployment tooling'
    'MSYS2'                              = 'Unix toolchain for Windows'
    'NVM for Windows'                    = 'Node version manager'
    'GitHub CLI'                         = 'gh command line'
    'GitHub Desktop'                     = 'Git GUI'
    'CrystalDiskInfo'                    = 'Drive SMART monitor'
    'TreeSize Free'                      = 'Disk usage explorer'
    'Logi Download Assistant'            = 'Logitech installer helper - safe to remove, reappears with Logitech software'
    'Microsoft GameInput'                = 'Controller input runtime some games require'
}

# =================================================== aggressive policy: what survives it

# Under -Policy Aggressive the default flips: anything without a recent launch is a
# removal candidate. These four lists are the whole of what stands against that, so each
# one exists for a stated reason rather than out of caution.

# 1. The software-engineering toolchain. A compiler you touch twice a year is still a
#    compiler, and re-establishing a dev environment costs hours, not minutes. Matched as
#    regex against the display name. Deliberately NOT applied to games: 'Rust' and 'Unity'
#    are both a language and a title, and an unplayed game must not be rescued by them.
$DevKeepPatterns = @(
    # editors and IDEs
    'Visual Studio', 'VS Code', 'JetBrains', 'IntelliJ', 'PyCharm', 'WebStorm', 'Rider'
    'CLion', 'GoLand', 'DataGrip', 'Android Studio', 'Zed', 'Neovim', 'Notepad\+\+'
    'Sublime Text', 'Cursor', 'Eclipse', 'NetBeans'
    # engines and SDK front ends
    'Unity', 'Unreal Engine', 'Godot', 'Epic Games.*Engine'
    # source control and diff
    '\bGit\b', 'GitHub', 'GitKraken', 'Tortoise', 'Sourcetree', 'WinMerge', 'Beyond Compare'
    # languages, runtimes, SDKs
    'Python', 'Node\.js', '\bnvm\b', 'NVM for Windows', 'Java', 'JDK', 'JRE', 'OpenJDK'
    'Temurin', 'Corretto', 'Zulu', 'Rust', '\bGo\b', 'Ruby', 'Perl', 'PHP', 'Erlang'
    'Elixir', 'Dart', 'Flutter', '\bSDK\b', 'CMake', 'LLVM', 'Clang', 'MinGW', 'MSYS2'
    'Cygwin', 'Strawberry'
    # containers, VMs, cloud
    'Docker', 'Podman', 'Kubernetes', 'kubectl', 'Vagrant', 'VirtualBox', 'VMware'
    'Terraform', 'Azure', '\bAWS\b', 'Google Cloud'
    # databases
    'SQL Server', 'SQL Management', 'SSMS', 'MySQL', 'MariaDB', 'PostgreSQL', 'pgAdmin'
    'SQLite', 'MongoDB', 'Redis', 'DBeaver'
    # APIs, networking, web servers, debugging
    'Postman', 'Insomnia', 'Fiddler', 'Wireshark', 'PuTTY', 'WinSCP', 'FileZilla'
    'OpenSSH', 'ngrok', '\bIIS\b', 'Web Deploy', 'nginx', 'Apache'
    # local AI tooling used for work
    'Ollama', 'Claude', 'LM Studio'
    # shells. PowerShell 7 installs as a Win32 program called "PowerShell 7.5.3.0-x64",
    # which matches none of the Appx-shaped protections, and the maintenance scripts
    # themselves may be running under it.
    'PowerShell', '^pwsh', 'Windows Terminal'
    # Visual Studio ships its parts as separate uninstall entries named vs_something.
    # Removing one is a broken VS, not a smaller one.
    '^vs_', 'Microsoft Visual Studio'
)

# 1b. Game launchers and store clients. A launcher is not an app you use, it is the thing
#     that owns tens or hundreds of gigabytes of installed games and knows how to get them
#     back. Removing one orphans its whole library. Steam additionally hosts the dedicated
#     servers on this machine, and is separately protected by the veto at the end.
$LauncherKeepPatterns = @(
    '^Steam$', 'Steam Client', 'Epic Games Launcher', 'CurseForge', 'GOG Galaxy'
    'Battle\.net', 'EA app', '^Origin$', 'Ubisoft Connect', 'Rockstar Games Launcher'
    'itch', 'Thunderstore', 'Vortex', 'Mod Organizer', 'Prism Launcher', 'MultiMC'
)

# 1c. The machine's own administration toolkit - including the tools this maintenance
#     system reports with. Removing CrystalDiskInfo to save 14 MB while relying on it for
#     SMART data every night is not a trade worth making.
$AdminToolKeepPatterns = @(
    'CrystalDiskInfo', 'TreeSize', 'WinDirStat', 'HWiNFO', 'LibreHardwareMonitor'
    'OpenHardwareMonitor', '7-Zip', 'WinRAR', 'Sysinternals', 'Process Explorer'
    'Autoruns', 'Notepad\+\+', 'Everything', 'rufus', 'Ventoy'
)

# 1d. Cloud sync clients, but only when a shell folder actually lives inside one. That is
#     the difference between "an app I never open" and "the process that owns my Desktop".
$CloudSyncKeepPatterns = @(
    'OneDrive', 'Dropbox', 'Google Drive', 'Box Sync', 'iCloud', 'Nextcloud', 'Sync\.com'
)

function Get-RedirectedCloudRoot {
    <#
    .SYNOPSIS
        Cloud-sync roots that a Windows shell folder is redirected into.
    .DESCRIPTION
        Desktop, Documents and Pictures can all be redirected under OneDrive (or another
        sync client). When they are, uninstalling that client is not a debloat - it is a
        data event, and the user finds out by looking at an empty Desktop. Read the actual
        shell folder registry rather than assuming.
    #>
    $roots = New-Object System.Collections.Generic.List[string]
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
    $names = 'Desktop', 'Personal', 'My Pictures', 'My Music', 'My Video', '{374DE290-123F-4565-9164-39C4925E467B}'
    try {
        $props = Get-ItemProperty -Path $key -ErrorAction Stop
        foreach ($n in $names) {
            $v = $props.$n
            if (-not $v) { continue }
            $expanded = [Environment]::ExpandEnvironmentVariables($v)
            foreach ($p in $CloudSyncKeepPatterns) {
                if ($expanded -match $p) { $roots.Add($p); break }
            }
        }
    } catch { }
    if ($env:OneDrive -and (Test-Path -LiteralPath $env:OneDrive)) { $roots.Add('OneDrive') }
    return ($roots | Sort-Object -Unique)
}

# 2. Hardware control panels. Same rationale as the NVIDIA and Realtek entries in the
#    protected list above: this is the software half of a device you own. Removing it does
#    not free meaningful space, it just costs you the printer's scan features or the sound
#    card's mixer.
$HardwareKeepPatterns = @(
    'HPPrinterControl', 'HP Smart', 'SoundBlaster', 'Sound Blaster'
    'Logitech G HUB', 'Corsair iCUE', 'SteelSeries', 'Elgato'
)

# 3. Runtimes that games you are keeping call into. These never appear in a launch record
#    because a game loads them, you do not.
$GameRuntimeKeep = @(
    'Epic Online Services'
    'Microsoft GameInput'
    'Steamworks Common Redistributables'
    'EasyAntiCheat', 'BattlEye'
)

# 4. Named keeps. Small, useful, asked for by name.
$AggressiveKeepNames = @(
    'Microsoft.WindowsCalculator'
    'Microsoft.WindowsNotepad'
)

# ================================================= aggressive policy: what it forces out

# Removed regardless of how recently it ran. Everything here is either explicitly unwanted
# or reinstallable in a couple of minutes from the Store or the vendor.
$AggressiveRemovePatterns = @(
    # Adobe, all of it, including the launcher and the plugin runtime that only exist to
    # serve Photoshop and Lightroom.
    '^Adobe', 'Adobe ', 'AdobeNotification', 'UXP WebView', 'Creative Cloud'

    # Copilot in every shape it ships as.
    'Microsoft\.Copilot', 'Copilot', 'Microsoft\.MicrosoftOfficeHub', 'M365Companions'
    'Microsoft\.BingSearch', 'Microsoft\.Windows\.Ai\.'

    # Store apps that came with the machine rather than being chosen.
    'Microsoft\.ZuneMusic', 'Microsoft\.ZuneVideo', 'Microsoft\.WindowsCommunicationsApps'
    'Microsoft\.MicrosoftStickyNotes', 'Microsoft\.WindowsAlarms'
    'Microsoft\.WindowsSoundRecorder', 'Microsoft\.Paint', 'Microsoft\.Office\.OneNote'
    'Microsoft\.Windows\.Photos', 'Microsoft\.WindowsCamera', 'Microsoft\.ScreenSketch'
    'Microsoft\.MicrosoftEdgeDevToolsClient'

    # Xbox social and overlay layer. GamingServices stays - it is in the protected list,
    # because Game Pass installs break without it.
    'Microsoft\.XboxGamingOverlay', 'Microsoft\.XboxGameOverlay'
    'Microsoft\.XboxSpeechToTextOverlay', 'Microsoft\.Xbox\.TCUI', 'Microsoft\.XboxApp'
    'Microsoft\.GamingApp'

    # Office and Teams stubs. Windows ships these preinstalled or reinstalls them at
    # feature updates whether or not a licence exists, and the stub is an advert with a
    # progress bar. A real, licensed Office install has a different display name
    # ("Microsoft 365 Apps for enterprise", "Microsoft Office Professional...") and is
    # deliberately NOT matched here.
    'Microsoft\.MicrosoftOfficeHub', 'Microsoft\.Office\.Desktop'
    'MicrosoftTeams', 'MSTeams', 'Microsoft\.Teams'
    'Microsoft\.SkypeApp', 'Microsoft\.YourPhone', 'Microsoft\.Windows\.DevHome'

    # Consumer-experience apps that arrive uninvited and reappear after feature updates.
    'Microsoft\.BingNews', 'Microsoft\.BingWeather', 'Microsoft\.BingFinance'
    'Microsoft\.BingSports', 'Microsoft\.WindowsMaps', 'Microsoft\.WindowsFeedbackHub'
    'Microsoft\.GetHelp', 'Microsoft\.Getstarted', 'Microsoft\.MicrosoftSolitaireCollection'
    'Microsoft\.People', 'Microsoft\.Todos', 'Microsoft\.PowerAutomateDesktop'
    'Microsoft\.MixedReality\.Portal', 'Microsoft\.3DBuilder', 'Microsoft\.Print3D'
    'Microsoft\.OutlookForWindows', 'Clipchamp', 'LinkedIn'
    'Microsoft\.WindowsMeetNow', 'Microsoft\.Wallet'
)

# Some of the above are not slop, they are defaults you will miss the first time you reach
# for them. Saying so in the CSV is the difference between an informed removal and a
# surprise. These rows get their own category so they sort to the top of the report.
$RemovalConsequence = @{
    'Microsoft.ScreenSketch'              = 'Snipping Tool. Print Screen and Win+Shift+S stop capturing until something else claims them.'
    'Microsoft.Windows.Photos'            = 'Photos, the default image viewer. Afterwards .jpg and .png have no default app and Windows asks you to pick one.'
    'Microsoft.Paint'                     = 'Paint. Nothing else on the machine opens .bmp or does a quick crop.'
    'Microsoft.GamingApp'                 = 'The Xbox app. Any Game Pass title you have installed stops launching.'
    'Microsoft.XboxGamingOverlay'         = 'Game Bar. Win+G, its FPS counter, and per-title capture stop working.'
    'Microsoft.ZuneMusic'                 = 'Media Player, the default audio player. Audio files lose their default app.'
    'Microsoft.ZuneVideo'                 = 'Films and TV, the default video player.'
    'Microsoft.WindowsCommunicationsApps' = 'Mail and Calendar. Check no account is configured only there before removing.'
    'Microsoft.MicrosoftStickyNotes'      = 'Sticky Notes. Any notes still in it go with it.'
    'Microsoft.WindowsCamera'             = 'Camera. Webcam test and capture move to whatever app you install next.'
    'Microsoft.Office.OneNote'            = 'OneNote for Windows 10. Notebooks are in the cloud, but check for local-only ones.'
}

function Test-PatternMatch {
    <# True if $Name matches any regex in $Patterns. #>
    param([string]$Name, [string[]]$Patterns)
    if (-not $Name) { return $false }
    foreach ($p in $Patterns) {
        if (-not $p) { continue }
        if ($Name -match $p) { return $true }
    }
    return $false
}

function Get-PatternMatch {
    <# The first regex in $Patterns that matches, or $null. Used so the CSV can say which
       rule fired rather than just asserting a verdict. #>
    param([string]$Name, [string[]]$Patterns)
    if (-not $Name) { return $null }
    foreach ($p in $Patterns) {
        if (-not $p) { continue }
        if ($Name -match $p) { return $p }
    }
    return $null
}

function Get-SteamLibraryPaths {
    <#
        Every steamapps folder Steam knows about, including libraries on other drives.
        Duplicated rather than shared because this script is meant to be runnable on its
        own, without the ServerOps modules present.
    #>
    $libs = New-Object System.Collections.Generic.List[string]
    $steamRoot = $null
    foreach ($key in 'HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam') {
        try {
            $props = Get-ItemProperty -Path $key -ErrorAction Stop
            $v = if ($props.SteamPath) { $props.SteamPath } else { $props.InstallPath }
            if ($v -and (Test-Path -LiteralPath $v)) { $steamRoot = $v; break }
        } catch { }
    }
    if (-not $steamRoot) {
        # Program Files first, then a Steam folder at the root of any fixed volume.
        # Enumerated rather than listed: the previous version guessed 'C:\Steam' and
        # 'D:\Steam' literally, which found nothing once this machine was rebuilt onto a
        # single drive - and a Steam library it cannot see is a library whose games it
        # will cheerfully propose for removal.
        $guesses = New-Object System.Collections.Generic.List[string]
        if (${env:ProgramFiles(x86)}) { $guesses.Add((Join-Path ${env:ProgramFiles(x86)} 'Steam')) }
        if ($env:ProgramFiles)        { $guesses.Add((Join-Path $env:ProgramFiles 'Steam')) }
        try {
            foreach ($v in (Get-Volume -ErrorAction Stop |
                            Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' })) {
                $guesses.Add((Join-Path ("$($v.DriveLetter):\") 'Steam'))
            }
        } catch { }

        foreach ($guess in $guesses) {
            if ($guess -and (Test-Path -LiteralPath $guess)) { $steamRoot = $guess; break }
        }
    }
    if ($steamRoot) {
        $sa = Join-Path $steamRoot 'steamapps'
        if (Test-Path -LiteralPath $sa) { $libs.Add($sa) }
        $vdf = Join-Path $steamRoot 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $vdf) {
            foreach ($line in (Get-Content -LiteralPath $vdf -ErrorAction SilentlyContinue)) {
                if ($line -match '"path"\s+"(.+?)"') {
                    $lp = Join-Path ($Matches[1] -replace '\\\\', '\') 'steamapps'
                    if (Test-Path -LiteralPath $lp) { $libs.Add($lp) }
                }
            }
        }
    }
    return ($libs | Sort-Object -Unique)
}

function Get-SteamGameIndex {
    <#
    .SYNOPSIS
        appid -> name and real on-disk size, read from Steam's own manifests.
    .DESCRIPTION
        Steam writes no EstimatedSize into the uninstall registry, so every installed
        game shows as 0 MB - which makes the biggest reclaimable items on the machine
        look like the smallest. The appmanifest files carry SizeOnDisk, so read those.
    #>
    $index = @{}
    foreach ($lib in (Get-SteamLibraryPaths)) {
        foreach ($mf in (Get-ChildItem -LiteralPath $lib -Filter 'appmanifest_*.acf' -File -ErrorAction SilentlyContinue)) {
            try {
                $txt = Get-Content -LiteralPath $mf.FullName -Raw -ErrorAction Stop
                $id = $null; $nm = $null; $sz = 0
                if ($txt -match '"appid"\s+"(\d+)"')      { $id = $Matches[1] }
                if ($txt -match '"name"\s+"([^"]*)"')      { $nm = $Matches[1] }
                if ($txt -match '"SizeOnDisk"\s+"(\d+)"') { $sz = [double]$Matches[1] }
                # Steam records LastPlayed itself. That beats guessing from Prefetch,
                # and it is the only reliable "have I used this" signal for a game.
                $played = $null
                if ($txt -match '"LastPlayed"\s+"(\d+)"') {
                    $epoch = [double]$Matches[1]
                    if ($epoch -gt 0) { $played = [datetimeoffset]::FromUnixTimeSeconds($epoch).LocalDateTime }
                }
                if ($id) {
                    $index[$id] = @{
                        name       = $nm
                        sizeMB     = [math]::Round($sz / 1MB, 1)
                        drive      = ($lib.Substring(0,2))
                        lastPlayed = $played
                    }
                }
            } catch { }
        }
    }
    return $index
}

function Get-UserAssistIndex {
    <#
    .SYNOPSIS
        Last-run times from UserAssist: executable path -> DateTime.
    .DESCRIPTION
        Prefetch only covers what it happened to keep, which is why most rows come back
        with no usage data. UserAssist is what Explorer itself records every time you
        launch something, so it covers the desktop applications Prefetch misses. The
        value names are ROT13-encoded paths and the last-run time is a FILETIME at a
        fixed offset in the binary blob.

        This matters more than it sounds: without it, "remove anything unused" has no
        idea what is unused, and silence gets mistaken for absence.
    #>
    $index = @{}
    $roots = @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\UserAssist'
    )
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($guid in (Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $count = Join-Path $guid.PSPath 'Count'
            if (-not (Test-Path -LiteralPath $count)) { continue }
            try { $key = Get-Item -LiteralPath $count -ErrorAction Stop } catch { continue }
            foreach ($valueName in $key.GetValueNames()) {
                try {
                    # ROT13: Explorer's idea of obfuscation.
                    $decoded = -join ($valueName.ToCharArray() | ForEach-Object {
                        $c = $_
                        if     ($c -cge 'a' -and $c -cle 'z') { [char](((([int]$c - 97) + 13) % 26) + 97) }
                        elseif ($c -cge 'A' -and $c -cle 'Z') { [char](((([int]$c - 65) + 13) % 26) + 65) }
                        else { $c }
                    })
                    if ($decoded -notmatch '\.exe$') { continue }

                    $data = $key.GetValue($valueName)
                    if ($null -eq $data -or $data.Length -lt 68) { continue }
                    $ft = [BitConverter]::ToInt64($data, 60)
                    if ($ft -le 0) { continue }
                    $when = [datetime]::FromFileTime($ft)
                    if ($when.Year -lt 2000 -or $when -gt (Get-Date).AddDays(1)) { continue }

                    $exe = (Split-Path $decoded -Leaf).ToUpperInvariant()
                    if (-not $index.ContainsKey($exe) -or $index[$exe] -lt $when) {
                        $index[$exe] = $when
                    }
                } catch { }
            }
        }
    }
    return $index
}

function Get-AppDescription {
    param([string]$Name)
    if ($KnownApps.ContainsKey($Name)) { return $KnownApps[$Name] }
    foreach ($k in $KnownApps.Keys) {
        if ($Name -like "$k*") { return $KnownApps[$k] }
    }
    return $null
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
    Write-Host '  Prefetch unreadable (needs elevation, or it is disabled).' -ForegroundColor Yellow
}

Write-Host 'Reading launch history from UserAssist...' -ForegroundColor Cyan
$userAssistIndex = @{}
try {
    $userAssistIndex = Get-UserAssistIndex
    Write-Host "  $($userAssistIndex.Count) executable(s) with a recorded launch time" -ForegroundColor Green
} catch {
    Write-Host "  UserAssist unreadable: $($_.Exception.Message)" -ForegroundColor Yellow
}


function Get-LastRun {
    <# Newest evidence from either source wins. #>
    param([string]$InstallLocation, [string]$DisplayName)
    $best = $null
    if ($InstallLocation -and (Test-Path -LiteralPath $InstallLocation)) {
        try {
            $exes = Get-ChildItem -LiteralPath $InstallLocation -Filter '*.exe' -File -Recurse -Depth 2 -ErrorAction SilentlyContinue |
                    Select-Object -First 60
            foreach ($e in $exes) {
                $key = $e.Name.ToUpperInvariant()
                foreach ($src in @($prefetchIndex, $userAssistIndex)) {
                    if ($src.ContainsKey($key) -and (-not $best -or $src[$key] -gt $best)) { $best = $src[$key] }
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

$seenAppx = @{}
foreach ($p in $packages) {
    # -AllUsers returns one entry per user profile, so the same package can appear
    # several times. The list is for deciding, not for auditing installs - one row each.
    if ($seenAppx.ContainsKey($p.Name)) { continue }
    $seenAppx[$p.Name] = $true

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
        $desc = Get-AppDescription -Name $p.Name
        if ($desc) {
            $reason = $desc
            $category = 'Known program'
        } else {
            $reason = 'Store app, not on any known list. If you do not recognise the publisher, look it up before removing it.'
            $category = 'Unclassified'
        }
        $decision = 'KEEP'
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
        Drive           = 'C:'
        InstallDate     = ''
        LastUsed        = ''
        DaysSinceUsed   = ''
        InstallLocation = $p.InstallLocation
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
            Drive           = 'C:'
            InstallDate     = ''
            LastUsed        = ''
            DaysSinceUsed   = ''
            InstallLocation = ''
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

$serverPaths = @($ProtectedPath | Where-Object { $_ })
if ($serverPaths.Count -gt 0) {
    Write-Host "Vetoing $($serverPaths.Count) caller-protected path(s)" -ForegroundColor Cyan
}

Write-Host 'Reading Steam manifests for real game sizes...' -ForegroundColor Cyan
$steamIndex = Get-SteamGameIndex
Write-Host "  $($steamIndex.Count) installed Steam title(s)" -ForegroundColor Green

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
        $drive    = ''
        if ($k.InstallLocation -and $k.InstallLocation -match '^([A-Za-z]:)') { $drive = $Matches[1].ToUpper() }

        $desc = Get-AppDescription -Name $name

        # A Steam title uninstalls through Steam and reports no size in the registry, so
        # take the real figure from Steam's own manifest. Otherwise the largest things on
        # the disk appear as the smallest.
        if ($uninstallString -match 'steam://uninstall/(\d+)') {
            $appid = $Matches[1]
            $category = 'Steam game'
            $reason   = "Steam title (app $appid) - uninstalls through Steam"
            $silent = 'Yes'
            $method = 'Steam'
            if ($steamIndex.ContainsKey($appid)) {
                $sizeMB = $steamIndex[$appid].sizeMB
                $drive  = $steamIndex[$appid].drive
                $gb     = [math]::Round($sizeMB / 1024, 1)
                # Steam's own LastPlayed beats every other signal for a game.
                $lp = $steamIndex[$appid].lastPlayed
                if ($lp) {
                    $daysSince = [int]((Get-Date) - $lp).TotalDays
                    $lastUsed  = $lp.ToString('yyyy-MM-dd')
                    if ($daysSince -ge $UnusedAfterDays) {
                        $decision = 'REMOVE'
                        $category = 'Unused game'
                        $reason   = "$gb GB on $drive, not played in $daysSince days (Steam's own record)"
                    } else {
                        $reason = "$gb GB on $drive, played $daysSince day(s) ago"
                    }
                } else {
                    $reason = "$gb GB on $drive, never launched through Steam - could be a server or a tool rather than a game"
                }
            }
        }
        # "$daysSince" -ne '' rather than $daysSince -ne '': PowerShell coerces the right
        # operand to the left operand's type, so a bare `0 -ne ''` is $false and a program
        # launched TODAY reads as having no usage data at all.
        elseif (("$daysSince" -ne '') -and $daysSince -ge $UnusedAfterDays) {
            $category = 'Unused'
            $decision = 'REMOVE'
            $reason   = "Not launched in $daysSince days" + $(if ($desc) { " - $desc" } else { '' })
        } elseif ($desc) {
            $category = 'Known program'
            $reason   = $desc + $(if ("$daysSince" -ne '') { " (last run $daysSince d ago)" } else { '' })
        } elseif ("$daysSince" -eq '') {
            $category = 'No usage data'
            $reason   = 'No launch record in Prefetch or UserAssist. That is NOT evidence of disuse - background components and anything started by a service or shortcut chain never appear. Kept for that reason; decide it yourself.'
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
            Drive           = $drive
            InstallDate     = $installDate
            LastUsed        = $lastUsed
            DaysSinceUsed   = $daysSince
            InstallLocation = $k.InstallLocation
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

# ---- flag superseded versions: two of the same thing installed side by side is one of
# the few genuinely large, genuinely safe wins, and it is invisible in an alphabetical list.
$byBase = @{}
foreach ($r in $rows) {
    if ($r.Type -ne 'Win32' -or $r.Category -eq 'Steam game') { continue }
    $base = $r.DisplayName
    $base = $base -replace '\s*\((?:x86|x64|32-bit|64-bit)\)\s*$', ''
    $base = $base -replace '\s*\b(19|20)\d{2}\b', ''          # year editions
    $base = $base -replace '\s+v?\d+(\.\d+)*([a-z0-9+._-]*)?\s*$', ''  # trailing version
    $base = $base.Trim()
    if (-not $base) { continue }
    if (-not $byBase.ContainsKey($base)) { $byBase[$base] = @() }
    $byBase[$base] += $r
}
foreach ($base in $byBase.Keys) {
    $group = @($byBase[$base])
    if ($group.Count -lt 2) { continue }
    $ranked = @($group | Sort-Object @{ E = { "$($_.Version)$($_.DisplayName)" } } -Descending)
    $newest = $ranked[0]
    foreach ($old in ($ranked | Select-Object -Skip 1)) {
        $old.Category = 'Superseded version'
        $old.Reason   = "Older build alongside '$($newest.DisplayName)'. Confirm nothing pins you to this exact version before removing."
        if (-not $KeepSuperseded) { $old.Decision = 'REMOVE' }
    }
}

# ---- aggressive pass: invert the default. Under Balanced, a row with no launch record
# stays KEEP because absence of evidence is not evidence of disuse. That is the right
# default for a machine you are still learning. It is the wrong default for one you know,
# where "I have never heard of this" is itself the finding. Order inside the loop is the
# policy, so it is written top to bottom in precedence order.
if ($Policy -eq 'Aggressive') {
    $flipped = 0
    $forced  = 0

    $cloudRoots = @(Get-RedirectedCloudRoot)
    if ($cloudRoots.Count -gt 0) {
        Write-Host "  shell folders are redirected into: $($cloudRoots -join ', ') - those sync clients are kept" -ForegroundColor Cyan
    }
    foreach ($r in $rows) {
        $n = $r.DisplayName

        # 1. User overrides beat every heuristic in both directions.
        if ($AlwaysKeep.Count -gt 0 -and (Test-PatternMatch $n $AlwaysKeep)) {
            $r.Decision = 'KEEP'
            $r.Category = 'Kept - you said so'
            $r.Reason   = 'Matched -AlwaysKeep.'
            continue
        }
        if ($AlwaysRemove.Count -gt 0 -and (Test-PatternMatch $n $AlwaysRemove)) {
            $r.Decision = 'REMOVE'
            $r.Category = 'Aggressive - you said so'
            $r.Reason   = 'Matched -AlwaysRemove.'
            $forced++
            continue
        }

        # 2. Things you named as unwanted go, however recently they ran.
        $slopHit = Get-PatternMatch $n $AggressiveRemovePatterns
        if ($slopHit) {
            # Anything with a known removal consequence is held back, however aggressive
            # the policy. $RemovalConsequence is precisely the set this tool already knows
            # you would notice losing: the Xbox app that Game Pass titles launch through,
            # the default image viewer, the thing Win+Shift+S hands a screenshot to.
            #
            # The rule being enforced is that everything reaching this list is safe to
            # apply - the machine still boots, still runs games, still opens a browser.
            # A list you must audit for landmines first is a list nobody applies, which
            # defeats the point of making real bloat easy to remove.
            #
            # Naming one in -AlwaysRemove still removes it; that check runs above this
            # block, so the deliberate path is always open.
            if ($RemovalConsequence.ContainsKey($n)) {
                $r.Category = 'Kept - you would notice'
                $r.Reason   = 'The aggressive policy would remove this, but you would notice: ' +
                              $RemovalConsequence[$n] +
                              ' Held back so everything on this list is safe to apply. Add it to debloat.alwaysRemove if you want it gone.'
                continue
            }

            $r.Decision = 'REMOVE'
            $forced++
            $r.Category = 'Aggressive - unwanted'
            $r.Reason   = "On the always-remove list (rule: $slopHit). Reinstallable from the Store or the vendor if you change your mind."
            continue
        }

        # 3. A game already judged unused stays judged unused. Checked before the keep
        #    lists on purpose: 'Rust', 'Unity' and 'Go' are titles as well as tooling, and
        #    a dev-tool pattern must never resurrect a game you have not played.
        if ($r.Category -eq 'Unused game') { continue }

        # 4. Keep lists.
        $keepWhy = $null
        if ($AggressiveKeepNames -contains $n) {
            $keepWhy = 'you asked to keep this one by name'
        } elseif ($r.Category -eq 'Steam game') {
            $keepWhy = 'a game inside the play window, or one Steam has no play record for'
        } elseif (Test-PatternMatch $n $GameRuntimeKeep) {
            $keepWhy = 'a runtime the games you kept load - it never shows a launch record of its own'
        } elseif (Test-PatternMatch $n $LauncherKeepPatterns) {
            $keepWhy = 'a game launcher - it owns an installed library, and removing it orphans every game in it'
        } elseif (Test-PatternMatch $n $DevKeepPatterns) {
            $keepWhy = 'part of the software-engineering toolchain - rebuilding a dev environment costs hours'
        } elseif (Test-PatternMatch $n $AdminToolKeepPatterns) {
            $keepWhy = 'part of this machine''s administration toolkit - the nightly maintenance reports lean on some of these'
        } elseif ($cloudRoots.Count -gt 0 -and (Test-PatternMatch $n $cloudRoots)) {
            $keepWhy = 'the sync client that owns a redirected shell folder - uninstalling it is a data event, not a debloat'
        } elseif (Test-PatternMatch $n $HardwareKeepPatterns) {
            $keepWhy = 'the software half of hardware you own - removing it costs device features, not disk space'
        }
        if ($keepWhy) {
            $r.Decision = 'KEEP'
            $r.Category = 'Kept - allowlisted'
            $r.Reason   = "Kept because it is $keepWhy."
            continue
        }

        # 5. Everything still standing: used recently stays, everything else goes.
        if ($r.Decision -ne 'KEEP') { continue }

        # DaysSinceUsed is an int when we know, and '' when we do not. Compare it as a
        # STRING to decide which: PowerShell coerces the right operand to the left
        # operand's type, so `0 -eq ''` is $true, and a naive emptiness test throws away
        # every program used today - Steam included.
        $days    = $r.DaysSinceUsed
        $hasDays = ($null -ne $days) -and ("$days" -ne '')

        if ($hasDays -and [int]$days -lt $UnusedAfterDays) {
            $r.Category = 'Kept - in use'
            $r.Reason   = "Launched $days day(s) ago."
            continue
        }

        # No launch record is not evidence of disuse, under any policy.
        #
        # Prefetch and UserAssist only see what was started the way they watch for.
        # Store apps carry no record at all; nor does anything opened by file
        # association, launched by another program, or run as a service. Treating that
        # silence as proof put Pandoc, a virtual tabletop and a vendor updater on the
        # removal list beside genuine bloat - all of them working software, none of them
        # with anything to declare.
        #
        # Removal now needs positive evidence: a real last-run date older than the
        # window, or a name on the curated bloat list. Everything else is kept and says
        # why, which is what keeps this list safe to apply without auditing it first.
        if (-not $hasDays) {
            $r.Category = 'Kept - no usage record either way'
            $r.Reason   = 'Nothing launched this in a way Prefetch or UserAssist records, but that is silence rather than evidence - Store apps, file associations and background services all look identical here. Kept. If you know you do not want it, name it in debloat.alwaysRemove.'
            continue
        }

        $r.Decision = 'REMOVE'
        $flipped++
        $r.Category = 'Aggressive - unused'
        $r.Reason   = "Not launched in $days days, on the evidence of its own last-run record, and not on any keep list."
    }
    Write-Host "Aggressive policy: $flipped row(s) flipped to REMOVE, $forced forced by name" -ForegroundColor Yellow
}

# ---- veto anything the running server configuration depends on. Applied AFTER every
# other rule, so no heuristic can talk its way past it.
$vetoNames = @($serverPaths | Where-Object { $_ -like '::name::*' } | ForEach-Object { $_.Substring(8) })
$vetoDirs  = @($serverPaths | Where-Object { $_ -notlike '::name::*' -and $_ })

function Get-ComparablePath {
    <# Lower-cased, separator-normalised, no trailing slash, no surrounding quotes. #>
    param([string]$Path)
    if (-not $Path) { return '' }
    return ($Path.Trim().Trim('"').Replace('/', '\').TrimEnd('\')).ToLowerInvariant()
}

function Test-ContainerPath {
    <#
        True for paths too broad to reason about ownership with: a drive root, or one of
        the shared containers everything installs into. 'C:\Program Files' is an ancestor
        of nearly everything, so treating an ancestor relationship as ownership there
        would veto the entire report.
    #>
    param([string]$Normalised)
    if (-not $Normalised) { return $true }
    if ($Normalised -match '^[a-z]:$') { return $true }
    $containers = @(
        'c:\program files', 'c:\program files (x86)', 'c:\programdata', 'c:\windows'
        'c:\users', "$(Get-ComparablePath $env:LOCALAPPDATA)", "$(Get-ComparablePath $env:APPDATA)"
    )
    return ($containers -contains $Normalised)
}

$vetoDirsNorm = @($vetoDirs | ForEach-Object { Get-ComparablePath $_ } | Where-Object { $_ })
$vetoed = 0
foreach ($r in $rows) {
    $hit = $null
    foreach ($n in $vetoNames) {
        if ($n -and ($r.DisplayName -like "*$n*")) { $hit = "matches configured server '$n'"; break }
    }
    if (-not $hit) {
        foreach ($d in $vetoDirs) {
            if (-not $d) { continue }
            if (($r.UninstallString -and $r.UninstallString -like "*$d*") -or
                ($r.Id -and "$($r.Id)" -like "*$d*")) { $hit = "installed under $d, which a configured server uses"; break }
        }
    }
    # Ancestors, not just descendants. Steam lives at D:\Steam and the Palworld dedicated
    # server lives at D:\Steam\steamapps\common\PalServer, so nothing about Steam's own
    # registry entry mentions the server - yet uninstalling Steam takes the server with
    # it. Anything whose install directory CONTAINS a server path owns that server.
    if (-not $hit -and $r.InstallLocation) {
        $inst = Get-ComparablePath $r.InstallLocation
        if ($inst -and -not (Test-ContainerPath $inst)) {
            foreach ($d in $vetoDirsNorm) {
                if ($d -eq $inst -or $d.StartsWith($inst + '\')) {
                    $hit = "installed at $($r.InstallLocation), which contains a configured server's files"
                    break
                }
            }
        }
    }
    if ($hit) {
        $r.Decision = 'KEEP'
        $r.Category = 'Server dependency'
        $r.Reason   = "PROTECTED: $hit. A dedicated server is never 'played', so usage heuristics read it as abandoned - the running config vetoes them."
        $vetoed++
    }
}
if ($vetoed -gt 0) { Write-Host "  $vetoed row(s) vetoed as server dependencies" -ForegroundColor Green }

# Sort so the rows that need a human decision are at the top and the rows that need none
# are at the bottom: things whose removal you will feel, then bulk removals, then keeps.
$sorted = $rows | Sort-Object `
    @{ Expression = { switch ($_.Category) {
        'Aggressive - check consequence' { 0 }
        'Aggressive - you said so'       { 1 }
        'Aggressive - unwanted'          { 1 }
        'Known bloat'                    { 2 }
        'Known bloat (provisioned)'      { 3 }
        'Superseded version'             { 4 }
        'Unused'                         { 5 }
        'Unused game'                    { 5 }
        'Aggressive - unused'            { 6 }
        'Aggressive - no evidence of use' { 7 }
        'Kept - you said so'             { 8 }
        'Kept - allowlisted'             { 8 }
        'Kept - in use'                  { 8 }
        'Steam game'                     { 9 }
        'Server dependency'              { 9 }
        'Known program'                  { 10 }
        'Review - may be in use'         { 11 }
        'Review - provisioned'           { 12 }
        'No usage data'                  { 13 }
        default                          { 14 }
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
$removeMB = ($sorted | Where-Object { $_.Decision -eq 'REMOVE' -and $_.SizeMB -ne '' -and $null -ne $_.SizeMB } | Measure-Object -Property SizeMB -Sum).Sum
Write-Host ("Rows   : {0} total, {1} pre-marked REMOVE ({2:N1} GB), {3:N0} MB catalogued" -f $sorted.Count, $removeCount, ($removeMB/1024), $totalMB) -ForegroundColor Green
if ($Policy -eq 'Aggressive') {
    Write-Host ("Policy : AGGRESSIVE. Everything is a removal candidate unless it ran inside {0} days," -f $UnusedAfterDays) -ForegroundColor Yellow
    Write-Host '         is dev tooling, is a game you still play, is a hardware control panel, or was' -ForegroundColor Yellow
    Write-Host '         named as a keep. Rows with NO usage record are REMOVED, not kept.' -ForegroundColor Yellow
    $consequence = @($sorted | Where-Object { $_.Category -eq 'Aggressive - check consequence' })
    if ($consequence.Count -gt 0) {
        Write-Host ''
        Write-Host "READ THESE $($consequence.Count) FIRST - removing them changes something you will notice:" -ForegroundColor Red
        foreach ($c in $consequence) { Write-Host ("  {0,-40} {1}" -f $c.DisplayName, $c.Reason) -ForegroundColor Gray }
    }
} else {
    Write-Host ("Policy : BALANCED. Anything with a recorded last-run older than {0} days is pre-marked REMOVE." -f $UnusedAfterDays) -ForegroundColor Gray
    Write-Host '         Rows with NO usage record stay KEEP - absence of evidence is not evidence of disuse.' -ForegroundColor Gray
    Write-Host '         Run with -Policy Aggressive to invert that and treat unknown software as removable.' -ForegroundColor Gray
}
Write-Host ''
Write-Host 'Next: open the CSV, delete the rows you want to keep (or set Decision to KEEP),' -ForegroundColor Cyan
Write-Host '      then run Invoke-Debloat.ps1 -ReportPath "<this file>" -WhatIf' -ForegroundColor Cyan
